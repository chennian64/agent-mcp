import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:stream_channel/stream_channel.dart';

import 'auth.dart';
import 'config.dart';
import 'file_tools.dart';
import 'logging_utils.dart';
import 'ngrok_tunnel.dart';
import 'playit_tunnel.dart';
import 'privileged_exec.dart';
import 'qr_svg.dart';
import 'tool_types.dart';
import 'tunnel.dart';

class _SingleDigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

const Map<String, String> _shareCorsHeaders = {
  'access-control-allow-origin': '*',
  'access-control-allow-methods': 'GET, HEAD, POST, PUT, OPTIONS',
  'access-control-allow-headers':
      'Content-Type, Range, X-Share-Pin, X-Upload-Filename, X-Expected-Sha256, X-Upload-Offset, X-Upload-Append, X-Upload-Overwrite',
  'access-control-expose-headers':
      'Content-Length, Content-Range, Content-Disposition, X-Saved-Filename, X-Sha256',
  'access-control-max-age': '86400',
};

Future<void> _ensureShareDirectory(String dirPath) async {
  if ((await PrivFs.stat(dirPath)).isDirectory) return;
  if (await PrivFs.useBridgeForPath(dirPath)) {
    final marker = p.join(dirPath, '.mcp_dir_init');
    await PrivFs.writeBytes(marker, const <int>[], createParents: true);
    await PrivFs.delete(marker);
  } else {
    Directory(dirPath).createSync(recursive: true);
  }
}

int _indexOfBytes(Uint8List haystack, List<int> needle, [int start = 0]) {
  final nLen = needle.length;
  if (nLen == 0) return start;
  final maxStart = haystack.length - nLen;
  if (start > maxStart) return -1;
  final first = needle[0];
  for (var i = start; i <= maxStart; i++) {
    if (haystack[i] != first) continue;
    var matched = true;
    for (var j = 1; j < nLen; j++) {
      if (haystack[i + j] != needle[j]) {
        matched = false;
        break;
      }
    }
    if (matched) return i;
  }
  return -1;
}

String? _extractMultipartBoundary(String contentType) {
  for (final rawPart in contentType.split(';').skip(1)) {
    final part = rawPart.trim();
    if (part.toLowerCase().startsWith('boundary=')) {
      var b = part.substring('boundary='.length).trim();
      if (b.length >= 2 && b.startsWith('"') && b.endsWith('"')) {
        b = b.substring(1, b.length - 1);
      }
      if (b.isNotEmpty) return b;
    }
  }
  return null;
}

String? _extractDispositionFilename(String headersBlock) {
  for (final rawLine in headersBlock.split(RegExp(r'\r?\n'))) {
    final colon = rawLine.indexOf(':');
    if (colon <= 0) continue;
    if (rawLine.substring(0, colon).trim().toLowerCase() !=
        'content-disposition') {
      continue;
    }
    final val = rawLine.substring(colon + 1);
    final extMatch =
        RegExp(r"filename\*\s*=\s*UTF-8''([^;\r\n]+)", caseSensitive: false)
            .firstMatch(val);
    if (extMatch != null) {
      try {
        return Uri.decodeComponent(extMatch.group(1)!.trim());
      } catch (_) {}
    }
    final qMatch =
        RegExp(r'filename\s*=\s*"([^"]*)"', caseSensitive: false).firstMatch(val);
    if (qMatch != null) {
      return qMatch.group(1)!.trim();
    }
    final plainMatch =
        RegExp(r'filename\s*=\s*([^;\s\r\n]+)', caseSensitive: false)
            .firstMatch(val);
    if (plainMatch != null) {
      return plainMatch.group(1)!.trim();
    }
  }
  return null;
}

class _MultipartFileSink {
  final Future<void> Function(Uint8List chunk) onChunk;
  final Future<Map<String, dynamic>> Function() onFinish;
  final Future<void> Function() onAbort;
  const _MultipartFileSink({
    required this.onChunk,
    required this.onFinish,
    required this.onAbort,
  });
}

/// Streams a `multipart/form-data` request body in O(boundary_len) heap memory
/// (~64KB per chunk), invoking [openFileSink] for each file part with a filename.
Future<List<Map<String, dynamic>>> _streamMultipartUploads({
  required Stream<List<int>> bodyStream,
  required String boundary,
  required Future<_MultipartFileSink> Function(String partFilename) openFileSink,
}) async {
  final firstBoundary = utf8.encode('--$boundary');
  final partDelim = utf8.encode('\r\n--$boundary');
  const hdrEnd = <int>[13, 10, 13, 10];
  const lfHdrEnd = <int>[10, 10];

  var buf = Uint8List(0);
  var state = 0; // 0 = seek first boundary, 1 = headers, 2 = body, 3 = done
  _MultipartFileSink? activeSink;
  final savedResults = <Map<String, dynamic>>[];

  Uint8List concatBytes(Uint8List a, List<int> b) {
    if (a.isEmpty) return b is Uint8List ? b : Uint8List.fromList(b);
    if (b.isEmpty) return a;
    final out = Uint8List(a.length + b.length);
    out.setRange(0, a.length, a);
    out.setRange(a.length, out.length, b);
    return out;
  }

  try {
    await for (final chunk in bodyStream) {
      if (state == 3) continue;
      buf = concatBytes(buf, chunk);

      var progressed = true;
      while (progressed && state != 3) {
        progressed = false;
        if (state == 0) {
          final idx = _indexOfBytes(buf, firstBoundary);
          if (idx < 0) {
            if (buf.length > 65536) {
              throw const FormatException('Invalid multipart preamble.');
            }
            break;
          }
          final after = idx + firstBoundary.length;
          if (buf.length < after + 2) break;
          if (buf[after] == 45 && buf[after + 1] == 45) {
            state = 3;
            buf = Uint8List(0);
            break;
          }
          if (buf[after] == 13 && buf[after + 1] == 10) {
            buf = Uint8List.sublistView(buf, after + 2);
            state = 1;
            progressed = true;
          } else if (buf[after] == 10) {
            buf = Uint8List.sublistView(buf, after + 1);
            state = 1;
            progressed = true;
          } else {
            throw const FormatException('Malformed multipart boundary line.');
          }
        } else if (state == 1) {
          var hIdx = _indexOfBytes(buf, hdrEnd);
          var skip = 4;
          if (hIdx < 0) {
            hIdx = _indexOfBytes(buf, lfHdrEnd);
            skip = 2;
          }
          if (hIdx < 0) {
            if (buf.length > 32768) {
              throw const FormatException('Multipart part headers too large.');
            }
            break;
          }
          final hdrStr =
              utf8.decode(Uint8List.sublistView(buf, 0, hIdx), allowMalformed: true);
          buf = Uint8List.sublistView(buf, hIdx + skip);
          final fname = _extractDispositionFilename(hdrStr);
          if (fname != null && fname.trim().isNotEmpty) {
            activeSink = await openFileSink(fname.trim());
          } else {
            activeSink = null;
          }
          state = 2;
          progressed = true;
        } else if (state == 2) {
          final dIdx = _indexOfBytes(buf, partDelim);
          if (dIdx >= 0) {
            final after = dIdx + partDelim.length;
            if (buf.length < after + 2) {
              // Wait for trailing '--' or '\r\n' bytes
              if (dIdx > 0) {
                if (activeSink != null) {
                  await activeSink.onChunk(Uint8List.sublistView(buf, 0, dIdx));
                }
                buf = Uint8List.sublistView(buf, dIdx);
              }
              break;
            }
            if (dIdx > 0 && activeSink != null) {
              await activeSink.onChunk(Uint8List.sublistView(buf, 0, dIdx));
            }
            if (activeSink != null) {
              savedResults.add(await activeSink.onFinish());
              activeSink = null;
            }
            if (buf[after] == 45 && buf[after + 1] == 45) {
              state = 3;
              buf = Uint8List(0);
              break;
            } else if (buf[after] == 13 && buf[after + 1] == 10) {
              buf = Uint8List.sublistView(buf, after + 2);
              state = 1;
              progressed = true;
            } else if (buf[after] == 10) {
              buf = Uint8List.sublistView(buf, after + 1);
              state = 1;
              progressed = true;
            } else {
              throw const FormatException('Malformed multipart part delimiter.');
            }
          } else {
            final keepTail = partDelim.length + 4;
            if (buf.length > keepTail) {
              final flushLen = buf.length - keepTail;
              if (activeSink != null) {
                await activeSink.onChunk(Uint8List.sublistView(buf, 0, flushLen));
              }
              buf = Uint8List.sublistView(buf, flushLen);
            }
          }
        }
      }
    }

    if (state != 3) {
      throw const FormatException(
        'Multipart upload stream ended before closing boundary.',
      );
    }
    return savedResults;
  } catch (_) {
    if (activeSink != null) {
      await activeSink.onAbort();
    }
    rethrow;
  }
}

final RegExp _cfTryUrlRe =
    RegExp(r'https://[a-z0-9-]+\.trycloudflare\.com', caseSensitive: false);

const Map<String, String> _mimeByExt = {
  '.html': 'text/html; charset=utf-8',
  '.htm': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.yaml': 'text/yaml; charset=utf-8',
  '.yml': 'text/yaml; charset=utf-8',
  '.txt': 'text/plain; charset=utf-8',
  '.md': 'text/markdown; charset=utf-8',
  '.csv': 'text/csv; charset=utf-8',
  '.xml': 'application/xml; charset=utf-8',
  '.py': 'text/plain; charset=utf-8',
  '.dart': 'text/plain; charset=utf-8',
  '.ts': 'text/plain; charset=utf-8',
  '.tsx': 'text/plain; charset=utf-8',
  '.jsx': 'text/plain; charset=utf-8',
  '.sh': 'text/plain; charset=utf-8',
  '.ps1': 'text/plain; charset=utf-8',
  '.log': 'text/plain; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg',
  '.gif': 'image/gif',
  '.webp': 'image/webp',
  '.ico': 'image/x-icon',
  '.mp4': 'video/mp4',
  '.webm': 'video/webm',
  '.mov': 'video/quicktime',
  '.mkv': 'video/x-matroska',
  '.mp3': 'audio/mpeg',
  '.wav': 'audio/wav',
  '.m4a': 'audio/mp4',
  '.ogg': 'audio/ogg',
  '.pdf': 'application/pdf',
  '.wasm': 'application/wasm',
  '.woff': 'font/woff',
  '.woff2': 'font/woff2',
  '.ttf': 'font/ttf',
  '.zip': 'application/zip',
  '.gz': 'application/gzip',
  '.apk': 'application/vnd.android.package-archive',
};

String _guessMimeType(String filePath) =>
    _mimeByExt[p.extension(filePath).toLowerCase()] ??
    'application/octet-stream';

bool _isVideoExt(String ext) =>
    const {'.mp4', '.webm', '.mov', '.mkv'}.contains(ext);
bool _isAudioExt(String ext) =>
    const {'.mp3', '.wav', '.m4a', '.ogg'}.contains(ext);
bool _isImageExt(String ext) =>
    const {'.png', '.jpg', '.jpeg', '.gif', '.webp', '.svg'}.contains(ext);
bool _isPdfExt(String ext) => ext == '.pdf';
bool _isTextPreviewExt(String ext) => const {
      '.txt',
      '.md',
      '.json',
      '.yaml',
      '.yml',
      '.csv',
      '.xml',
      '.py',
      '.dart',
      '.js',
      '.mjs',
      '.ts',
      '.tsx',
      '.jsx',
      '.sh',
      '.ps1',
      '.log',
      '.html',
      '.htm',
      '.css',
    }.contains(ext);

/// Unified sensitive file & directory check shared with `config.dart` (`isBlockedSecretPath`).
bool _isSensitiveShareFile(String filePath, {ServerConfig? config}) {
  return isBlockedSecretPath(filePath, config: config);
}

/// Resolves real physical paths (following filesystem symlinks) and verifies
/// that [relSegments] remains strictly inside [rootDir] with no symlink escape.
/// Returns `null` if traversal/symlink escape or secret path is detected.
Future<String?> _resolveSafeSharePath(
  String rootDir,
  List<String> relSegments, {
  ServerConfig? config,
  bool allowMissingLeaf = false,
}) async {
  for (final seg in relSegments) {
    if (seg == '..' || seg.contains('/') || seg.contains(r'\')) {
      return null;
    }
  }

  final useBridge = await PrivFs.useBridgeForPath(rootDir);
  String rootReal;
  if (!useBridge) {
    try {
      final d = Directory(rootDir);
      rootReal = d.existsSync()
          ? d.resolveSymbolicLinksSync()
          : p.canonicalize(rootDir);
    } catch (_) {
      rootReal = p.canonicalize(rootDir);
    }
  } else {
    rootReal = p.normalize(p.absolute(rootDir));
  }

  final candidateLexical = relSegments.isEmpty
      ? rootReal
      : p.normalize(p.joinAll([rootReal, ...relSegments]));

  if (!isWithin(candidateLexical, rootReal)) {
    return null;
  }
  if (_isSensitiveShareFile(candidateLexical, config: config)) {
    return null;
  }

  if (!useBridge) {
    // Check every ancestor segment for symlinks escaping rootReal
    var cur = rootReal;
    for (var i = 0; i < relSegments.length; i++) {
      cur = p.join(cur, relSegments[i]);
      final linkType = FileSystemEntity.typeSync(cur, followLinks: false);
      if (linkType == FileSystemEntityType.notFound) {
        if (allowMissingLeaf && i == relSegments.length - 1) {
          return candidateLexical;
        }
        return candidateLexical;
      }
      try {
        final resolvedStep = linkType == FileSystemEntityType.directory
            ? Directory(cur).resolveSymbolicLinksSync()
            : (linkType == FileSystemEntityType.file
                ? File(cur).resolveSymbolicLinksSync()
                : FileSystemEntity.typeSync(cur, followLinks: true) ==
                        FileSystemEntityType.directory
                    ? Directory(cur).resolveSymbolicLinksSync()
                    : File(cur).resolveSymbolicLinksSync());
        if (!isWithin(resolvedStep, rootReal)) {
          return null; // Symlink points outside shared root!
        }
        if (_isSensitiveShareFile(resolvedStep, config: config)) {
          return null;
        }
        if (i == relSegments.length - 1) {
          return resolvedStep;
        }
      } catch (_) {
        // Broken symlink or unreadable target -> block safely
        if (linkType == FileSystemEntityType.link) return null;
      }
    }
  }

  return candidateLexical;
}

final Uint32List _crc32Table = (() {
  final table = Uint32List(256);
  for (var i = 0; i < 256; i++) {
    var c = i;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    }
    table[i] = c;
  }
  return table;
})();

int _updateCrc32(int crc, List<int> chunk) {
  var c = crc;
  for (var i = 0; i < chunk.length; i++) {
    c = _crc32Table[(c ^ chunk[i]) & 0xFF] ^ (c >>> 8);
  }
  return c;
}

class _ZipCdEntry {
  final Uint8List nameBytes;
  final int dosTime;
  final int dosDate;
  final int crc32;
  final int compressedSize;
  final int uncompressedSize;
  final int localHeaderOffset;

  const _ZipCdEntry({
    required this.nameBytes,
    required this.dosTime,
    required this.dosDate,
    required this.crc32,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localHeaderOffset,
  });
}

/// Streams a PKZIP archive (DEFLATE + Data Descriptor + UTF-8 flags) in 64KB
/// chunks directly over HTTP with <2MB constant memory footprint.
Stream<List<int>> _streamPkZipEntries(
  List<({String fullPath, String relPath, DateTime modified})> files, {
  required void Function(int deltaBytes) onBytesEmitted,
}) async* {
  final cdEntries = <_ZipCdEntry>[];
  var offset = 0;

  Uint8List emitBytes(Uint8List b) {
    offset += b.length;
    onBytesEmitted(b.length);
    return b;
  }

  for (final f in files) {
    final nameBytes = Uint8List.fromList(utf8.encode(f.relPath));
    final dt = f.modified.toLocal();
    final dosTime = ((dt.hour & 0x1F) << 11) |
        ((dt.minute & 0x3F) << 5) |
        ((dt.second ~/ 2) & 0x1F);
    final year = dt.year < 1980 ? 1980 : (dt.year > 2107 ? 2107 : dt.year);
    final dosDate =
        (((year - 1980) & 0x7F) << 9) | ((dt.month & 0x0F) << 5) | (dt.day & 0x1F);

    final localHeaderOffset = offset;
    final lfh = ByteData(30 + nameBytes.length);
    lfh.setUint32(0, 0x04034b50, Endian.little);
    lfh.setUint16(4, 20, Endian.little); // version 2.0
    lfh.setUint16(6, 0x0808, Endian.little); // data descriptor + UTF-8
    lfh.setUint16(8, 8, Endian.little); // DEFLATE
    lfh.setUint16(10, dosTime, Endian.little);
    lfh.setUint16(12, dosDate, Endian.little);
    lfh.setUint32(14, 0, Endian.little);
    lfh.setUint32(18, 0, Endian.little);
    lfh.setUint32(22, 0, Endian.little);
    lfh.setUint16(26, nameBytes.length, Endian.little);
    lfh.setUint16(28, 0, Endian.little);
    final lfhBytes = lfh.buffer.asUint8List();
    lfhBytes.setRange(30, 30 + nameBytes.length, nameBytes);
    yield emitBytes(lfhBytes);

    var crc = 0xFFFFFFFF;
    var uncompSize = 0;
    var compSize = 0;

    final rawStream = await PrivFs.openRead(f.fullPath);
    final trackedRaw = rawStream.map((chunk) {
      crc = _updateCrc32(crc, chunk);
      uncompSize += chunk.length;
      return chunk;
    });

    final deflatedStream = ZLibCodec(raw: true, level: 6).encoder.bind(trackedRaw);
    await for (final compChunk in deflatedStream) {
      if (compChunk.isNotEmpty) {
        compSize += compChunk.length;
        offset += compChunk.length;
        onBytesEmitted(compChunk.length);
        yield compChunk;
      }
    }

    final finalCrc = (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
    final dd = ByteData(16);
    dd.setUint32(0, 0x08074b50, Endian.little);
    dd.setUint32(4, finalCrc, Endian.little);
    dd.setUint32(8, compSize, Endian.little);
    dd.setUint32(12, uncompSize, Endian.little);
    yield emitBytes(dd.buffer.asUint8List());

    cdEntries.add(
      _ZipCdEntry(
        nameBytes: nameBytes,
        dosTime: dosTime,
        dosDate: dosDate,
        crc32: finalCrc,
        compressedSize: compSize,
        uncompressedSize: uncompSize,
        localHeaderOffset: localHeaderOffset,
      ),
    );
  }

  final cdStartOffset = offset;
  for (final e in cdEntries) {
    final cdh = ByteData(46 + e.nameBytes.length);
    cdh.setUint32(0, 0x02014b50, Endian.little);
    cdh.setUint16(4, 20, Endian.little);
    cdh.setUint16(6, 20, Endian.little);
    cdh.setUint16(8, 0x0808, Endian.little);
    cdh.setUint16(10, 8, Endian.little);
    cdh.setUint16(12, e.dosTime, Endian.little);
    cdh.setUint16(14, e.dosDate, Endian.little);
    cdh.setUint32(16, e.crc32, Endian.little);
    cdh.setUint32(20, e.compressedSize, Endian.little);
    cdh.setUint32(24, e.uncompressedSize, Endian.little);
    cdh.setUint16(28, e.nameBytes.length, Endian.little);
    cdh.setUint16(30, 0, Endian.little);
    cdh.setUint16(32, 0, Endian.little);
    cdh.setUint16(34, 0, Endian.little);
    cdh.setUint16(36, 0, Endian.little);
    cdh.setUint32(38, 0, Endian.little);
    cdh.setUint32(42, e.localHeaderOffset, Endian.little);
    final cdhBytes = cdh.buffer.asUint8List();
    cdhBytes.setRange(46, 46 + e.nameBytes.length, e.nameBytes);
    yield emitBytes(cdhBytes);
  }

  final cdByteLen = offset - cdStartOffset;
  final eocd = ByteData(22);
  eocd.setUint32(0, 0x06054b50, Endian.little);
  eocd.setUint16(4, 0, Endian.little);
  eocd.setUint16(6, 0, Endian.little);
  eocd.setUint16(8, cdEntries.length, Endian.little);
  eocd.setUint16(10, cdEntries.length, Endian.little);
  eocd.setUint32(12, cdByteLen, Endian.little);
  eocd.setUint32(16, cdStartOffset, Endian.little);
  eocd.setUint16(20, 0, Endian.little);
  yield emitBytes(eocd.buffer.asUint8List());
}

String _htmlEscape(String s) => const HtmlEscape().convert(s);

String _formatHumanBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1048576) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1073741824) return '${(bytes / 1048576).toStringAsFixed(2)} MB';
  return '${(bytes / 1073741824).toStringAsFixed(2)} GB';
}

String _generateShareId() {
  const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789';
  final rng = Random.secure();
  final body = List.generate(12, (_) => chars[rng.nextInt(chars.length)]).join();
  return 'sh_$body';
}

final String _sharePinHmacSecret = randomHex(32);

String _computeSharePinToken(ExposureItem item) {
  final mac = Hmac(sha256, utf8.encode(_sharePinHmacSecret));
  return mac
      .convert(utf8.encode('${item.id}|${item.createdAtMs}|${item.pinCode ?? ''}'))
      .toString()
      .substring(0, 32);
}

String? _extractCookieValue(Request req, String name) {
  final raw = req.headers['cookie'] ?? '';
  if (raw.isEmpty) return null;
  for (final part in raw.split(';')) {
    final idx = part.indexOf('=');
    if (idx <= 0) continue;
    final k = part.substring(0, idx).trim();
    if (k == name) {
      return part.substring(idx + 1).trim();
    }
  }
  return null;
}

List<int> _cachedDevPorts = const [];
int _cachedDevPortsAtMs = 0;
int? _cachedDevPortsExclude;

/// Probes common local web/dev ports on loopback to power 1-click port chips,
/// with a 15-second cache so status polling never causes background socket churn.
Future<List<int>> scanActiveLocalDevPorts({
  int? excludePort,
  bool forceRefresh = false,
}) async {
  final now = DateTime.now().millisecondsSinceEpoch;
  if (!forceRefresh &&
      _cachedDevPortsAtMs > 0 &&
      _cachedDevPortsExclude == excludePort &&
      (now - _cachedDevPortsAtMs) < 15000) {
    return _cachedDevPorts;
  }
  const candidates = <int>[3000, 4173, 5000, 5173, 7860, 8000, 8080, 8888];
  final checks = candidates.where((pt) => pt != excludePort).map((pt) async {
    try {
      final sock = await Socket.connect(
        InternetAddress.loopbackIPv4,
        pt,
        timeout: const Duration(milliseconds: 110),
      );
      await sock.close();
      return pt;
    } catch (_) {
      return null;
    }
  });
  final resolved = (await Future.wait(checks)).whereType<int>().toList();
  _cachedDevPorts = resolved;
  _cachedDevPortsAtMs = now;
  _cachedDevPortsExclude = excludePort;
  return resolved;
}

/// Opens a native modern OS file or folder dialog on Desktop (Windows 11 IFileOpenDialog / macOS / Linux)
/// without requiring any third-party native Flutter plugin dependencies.
Future<String?> pickNativeLocalPath({
  required bool directory,
  String? title,
  String? initialDirectory,
}) async {
  if (Platform.isAndroid || Platform.isIOS) return null;
  try {
    if (Platform.isWindows) {
      final dlgTitle = (title ?? (directory ? '选择文件夹' : '选择要分享的文件或网页'))
          .replaceAll("'", "''");
      final initDir = (initialDirectory ?? '').trim().replaceAll("'", "''");
      final script = directory
          ? '''
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
namespace Win32ModernPicker {
  [ComImport, Guid("DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7")]
  internal class FileOpenDialogRCW {}
  [ComImport, Guid("42f85136-db7e-439c-85f1-e4075d135fc8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  internal interface IFileOpenDialog {
    [PreserveSig] int Show(IntPtr parent);
    void SetFileTypes(uint cFileTypes, IntPtr rgFilterSpec);
    void SetFileTypeIndex(uint iFileType);
    void GetFileTypeIndex(out uint piFileType);
    void Advise(IntPtr pfde, out uint pdwCookie);
    void Unadvise(uint dwCookie);
    void SetOptions(uint fos);
    void GetOptions(out uint pfos);
    void SetDefaultFolder(IShellItem psi);
    void SetFolder(IShellItem psi);
    void GetFolder(out IShellItem ppsi);
    void GetCurrentSelection(out IShellItem ppsi);
    void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string pszName);
    void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string pszName);
    void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string pszTitle);
    void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string pszText);
    void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string pszLabel);
    void GetResult(out IShellItem ppsi);
  }
  [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  internal interface IShellItem {
    void BindToHandler(IntPtr pbc, [MarshalAs(UnmanagedType.LPStruct)] Guid bhid, [MarshalAs(UnmanagedType.LPStruct)] Guid riid, out IntPtr ppv);
    void GetParent(out IShellItem ppsi);
    void GetDisplayName(uint sigdnName, [MarshalAs(UnmanagedType.LPWStr)] out string ppszName);
    void GetAttributes(uint sfgaoMask, out uint psfgaoAttribs);
    void Compare(IShellItem psi, uint hint, out int piOrder);
  }
  public static class FolderPicker {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern int SHCreateItemFromParsingName(string pszPath, IntPtr pbc, [MarshalAs(UnmanagedType.LPStruct)] Guid riid, out IShellItem ppv);
    public static string Pick(string title, string initDir) {
      var dlg = (IFileOpenDialog)(new FileOpenDialogRCW());
      uint opts;
      dlg.GetOptions(out opts);
      dlg.SetOptions(opts | 0x20u | 0x40u | 0x08u);
      if (!string.IsNullOrEmpty(title)) dlg.SetTitle(title);
      if (!string.IsNullOrEmpty(initDir) && System.IO.Directory.Exists(initDir)) {
        IShellItem folder;
        if (SHCreateItemFromParsingName(initDir, IntPtr.Zero, typeof(IShellItem).GUID, out folder) == 0 && folder != null) {
          dlg.SetFolder(folder);
        }
      }
      int hr = dlg.Show(IntPtr.Zero);
      if (hr != 0) return "";
      IShellItem item;
      dlg.GetResult(out item);
      string path;
      item.GetDisplayName(0x80058000u, out path);
      return path ?? "";
    }
  }
}
"@ -ErrorAction Stop
\$picked = [Win32ModernPicker.FolderPicker]::Pick('$dlgTitle', '$initDir')
if (\$picked) { [Console]::Out.Write(\$picked) }
'''
          : '''
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
Add-Type -AssemblyName System.Windows.Forms
\$f = New-Object System.Windows.Forms.OpenFileDialog
\$f.Title = '$dlgTitle'
if ('$initDir' -ne '' -and (Test-Path '$initDir')) { \$f.InitialDirectory = '$initDir' }
if (\$f.ShowDialog() -eq 'OK') { [Console]::Out.Write(\$f.FileName) }
''';
      final res = await Process.run(
        'powershell.exe',
        ['-NoProfile', '-STA', '-Command', script],
      ).timeout(const Duration(minutes: 3));
      final picked = res.stdout.toString().trim();
      return picked.isEmpty ? null : picked;
    } else if (Platform.isMacOS) {
      final label = (title ?? (directory ? '选择文件夹' : '选择文件')).replaceAll('"', '');
      final prompt = directory
          ? 'POSIX path of (choose folder with prompt "$label")'
          : 'POSIX path of (choose file with prompt "$label")';
      final res = await Process.run('osascript', ['-e', prompt])
          .timeout(const Duration(minutes: 3));
      final picked = res.stdout.toString().trim();
      return (res.exitCode == 0 && picked.isNotEmpty) ? picked : null;
    } else if (Platform.isLinux) {
      final label = title ?? (directory ? '选择文件夹' : '选择文件');
      final args = directory
          ? ['--file-selection', '--directory', '--title=$label']
          : ['--file-selection', '--title=$label'];
      final res = await Process.run('zenity', args)
          .timeout(const Duration(minutes: 3));
      final picked = res.stdout.toString().trim();
      return (res.exitCode == 0 && picked.isNotEmpty) ? picked : null;
    }
  } catch (_) {}
  return null;
}

File? findTailscaleCli() {
  if (Platform.isAndroid) return null;
  final exe = Platform.isWindows ? 'tailscale.exe' : 'tailscale';
  final pathEnv = Platform.environment['PATH'] ?? '';
  final sep = Platform.isWindows ? ';' : ':';
  for (final dir in pathEnv.split(sep)) {
    final d = dir.trim();
    if (d.isEmpty) continue;
    final cand = File(p.join(d, exe));
    if (cand.existsSync()) return cand;
  }
  if (Platform.isWindows) {
    for (final sp in const [
      r'C:\Program Files\Tailscale\tailscale.exe',
      r'C:\Program Files (x86)\Tailscale\tailscale.exe',
    ]) {
      final f = File(sp);
      if (f.existsSync()) return f;
    }
  } else if (Platform.isMacOS) {
    for (final sp in const [
      '/Applications/Tailscale.app/Contents/MacOS/Tailscale',
      '/opt/homebrew/bin/tailscale',
      '/usr/local/bin/tailscale',
    ]) {
      final f = File(sp);
      if (f.existsSync()) return f;
    }
  } else {
    for (final sp in const ['/usr/bin/tailscale', '/usr/local/bin/tailscale']) {
      final f = File(sp);
      if (f.existsSync()) return f;
    }
  }
  return null;
}

class TailscaleRuntimeStatus {
  final bool cliInstalled;
  final String cliPath;
  final bool daemonRunning;
  final String backendState;
  final String dnsName;
  final List<String> tailscaleIps;
  final String error;

  const TailscaleRuntimeStatus({
    required this.cliInstalled,
    required this.cliPath,
    required this.daemonRunning,
    required this.backendState,
    required this.dnsName,
    required this.tailscaleIps,
    this.error = '',
  });

  bool get hasAnyTailscaleReachability =>
      daemonRunning || tailscaleIps.isNotEmpty;

  Map<String, dynamic> toJson() => {
        'cli_installed': cliInstalled,
        'cli_path': cliPath,
        'daemon_running': daemonRunning,
        'backend_state': backendState,
        'dns_name': dnsName,
        'tailscale_ips': tailscaleIps,
        'reachable': hasAnyTailscaleReachability,
        if (error.isNotEmpty) 'error': error,
      };
}

class ExposureItem {
  final String id;

  /// One of the 4 user-facing share archetypes:
  /// - `'file'`   : Single File Share (opens rich single-file preview/download card)
  /// - `'folder'` : Folder Directory Explorer (breadcrumbs + subfolders + click file -> single-file preview)
  /// - `'site'`   : Static Website / HTML Share (renders single `.html` or static website folder directly)
  /// - `'port'`   : Local Port Forwarding (`127.0.0.1:<port>` reverse proxy + WebSocket HMR)
  final String kind;
  final String target;
  final bool targetIsDirectory;
  final int? targetPort;
  final String label;
  final String scope; // 'auto' | 'tailscale' | 'public' | 'lan'
  final bool spa;
  final bool allowUpload;
  final bool overwriteUpload;
  final String? pinCode;
  final int? maxDownloads;
  final int? maxUploads;
  final int createdAtMs;
  final int? expiresAtMs;

  int hitCount = 0;
  int downloadCount = 0;
  int uploadCount = 0;
  int bytesSent = 0;
  int bytesReceived = 0;
  int? lastAccessAtMs;

  String tailscaleHttpsUrl = '';
  List<String>? tailscaleCleanupArgs;

  ManagedBinaryProcess? cloudflaredProc;
  String cloudflaredUrl = '';
  String cloudflaredError = '';

  ExposureItem({
    required this.id,
    required this.kind,
    required this.target,
    this.targetIsDirectory = false,
    this.targetPort,
    required this.label,
    required this.scope,
    this.spa = false,
    this.allowUpload = false,
    this.overwriteUpload = false,
    this.pinCode,
    this.maxDownloads,
    this.maxUploads,
    required this.createdAtMs,
    this.expiresAtMs,
  });

  Map<String, dynamic> toPersistedJson() => {
        'id': id,
        'kind': kind,
        'target': target,
        'target_is_directory': targetIsDirectory,
        if (targetPort != null) 'target_port': targetPort,
        'label': label,
        'scope': scope,
        'spa': spa,
        'allow_upload': allowUpload,
        'overwrite_upload': overwriteUpload,
        if (pinCode != null && pinCode!.isNotEmpty) 'pin_code': pinCode,
        if (maxDownloads != null) 'max_downloads': maxDownloads,
        if (maxUploads != null) 'max_uploads': maxUploads,
        'created_at_ms': createdAtMs,
        if (expiresAtMs != null) 'expires_at_ms': expiresAtMs,
        'hit_count': hitCount,
        'download_count': downloadCount,
        'upload_count': uploadCount,
        'bytes_sent': bytesSent,
        'bytes_received': bytesReceived,
        if (lastAccessAtMs != null) 'last_access_at_ms': lastAccessAtMs,
      };

  factory ExposureItem.fromPersistedJson(Map<String, dynamic> m) {
    final item = ExposureItem(
      id: (m['id'] ?? '').toString(),
      kind: (m['kind'] ?? 'file').toString(),
      target: (m['target'] ?? '').toString(),
      targetIsDirectory: m['target_is_directory'] == true,
      targetPort: int.tryParse('${m['target_port'] ?? ''}'),
      label: (m['label'] ?? '分享项').toString(),
      scope: (m['scope'] ?? 'auto').toString(),
      spa: m['spa'] == true,
      allowUpload: m['allow_upload'] == true,
      overwriteUpload: m['overwrite_upload'] == true,
      pinCode: (m['pin_code'] ?? '').toString().isEmpty
          ? null
          : m['pin_code'].toString(),
      maxDownloads: int.tryParse('${m['max_downloads'] ?? ''}'),
      maxUploads: int.tryParse('${m['max_uploads'] ?? ''}'),
      createdAtMs: int.tryParse('${m['created_at_ms'] ?? 0}') ?? 0,
      expiresAtMs: int.tryParse('${m['expires_at_ms'] ?? ''}'),
    );
    item.hitCount = int.tryParse('${m['hit_count'] ?? 0}') ?? 0;
    item.downloadCount = int.tryParse('${m['download_count'] ?? 0}') ?? 0;
    item.uploadCount = int.tryParse('${m['upload_count'] ?? 0}') ?? 0;
    item.bytesSent = int.tryParse('${m['bytes_sent'] ?? 0}') ?? 0;
    item.bytesReceived = int.tryParse('${m['bytes_received'] ?? 0}') ?? 0;
    item.lastAccessAtMs = int.tryParse('${m['last_access_at_ms'] ?? ''}');
    return item;
  }

  bool get needsTrailingSlash => kind == 'folder' || kind == 'site';

  bool get hasPin => pinCode != null && pinCode!.isNotEmpty;

  bool get isDownloadExhausted =>
      maxDownloads != null && maxDownloads! > 0 && downloadCount >= maxDownloads!;

  bool get isUploadExhausted =>
      maxUploads != null && maxUploads! > 0 && uploadCount >= maxUploads!;

  int? get remainingDownloads {
    if (maxDownloads == null || maxDownloads! <= 0) return null;
    final rem = maxDownloads! - downloadCount;
    return rem < 0 ? 0 : rem;
  }

  int? get remainingUploads {
    if (maxUploads == null || maxUploads! <= 0) return null;
    final rem = maxUploads! - uploadCount;
    return rem < 0 ? 0 : rem;
  }

  bool get isExpired =>
      (expiresAtMs != null &&
          DateTime.now().millisecondsSinceEpoch >= expiresAtMs!) ||
      isDownloadExhausted ||
      isUploadExhausted;

  int? get remainingSeconds {
    if (expiresAtMs == null) return null;
    final diff = (expiresAtMs! - DateTime.now().millisecondsSinceEpoch) ~/ 1000;
    return diff < 0 ? 0 : diff;
  }
}

class ExposureManager {
  static final ExposureManager instance = ExposureManager._();
  ExposureManager._();

  final Map<String, ExposureItem> _items = {};
  Timer? _sweepTimer;
  String? _hydratedStatePath;
  UndoStore? _undoStore;

  void attachUndoStore(UndoStore? store) {
    _undoStore = store;
  }

  TailscaleRuntimeStatus? _cachedTsStatus;
  int _cachedTsAtMs = 0;

  void _ensureHydrated() {
    final stateFile = StoragePaths.instance.exposuresStateFile;
    if (_hydratedStatePath == stateFile.path) return;
    _hydratedStatePath = stateFile.path;
    _items.clear();
    if (!stateFile.existsSync()) return;
    try {
      final decoded = jsonDecode(stateFile.readAsStringSync());
      final list = decoded is Map
          ? ((decoded['items'] as List?) ?? const [])
          : (decoded is List ? decoded : const []);
      for (final raw in list) {
        if (raw is Map) {
          final item = ExposureItem.fromPersistedJson(
            Map<String, dynamic>.from(raw),
          );
          if (item.id.isNotEmpty && !item.isExpired) {
            _items[item.id] = item;
          }
        }
      }
    } catch (_) {}
  }

  void _persistState() {
    try {
      final stateFile = StoragePaths.instance.exposuresStateFile;
      stateFile.parent.createSync(recursive: true);
      final itemsJson = _items.values
          .where((e) => !e.isExpired)
          .map((e) => e.toPersistedJson())
          .toList();
      const enc = JsonEncoder.withIndent('  ');
      stateFile.writeAsStringSync(
        '${enc.convert({'version': 1, 'items': itemsJson})}\n',
        flush: true,
      );
    } catch (_) {}
  }

  int get activeCount {
    _ensureHydrated();
    _purgeExpiredSync();
    return _items.length;
  }

  void _ensureSweepTimer() {
    _sweepTimer ??= Timer.periodic(const Duration(seconds: 20), (_) {
      unawaited(purgeExpired());
    });
  }

  void _purgeExpiredSync() {
    final expiredIds =
        _items.values.where((e) => e.isExpired).map((e) => e.id).toList();
    for (final id in expiredIds) {
      unawaited(closeExposure(id, reason: 'expired'));
    }
  }

  Future<void> purgeExpired() async {
    final expiredIds =
        _items.values.where((e) => e.isExpired).map((e) => e.id).toList();
    for (final id in expiredIds) {
      await closeExposure(id, reason: 'expired');
    }
  }

  static bool isExposureEnabledInSaved(Map<String, dynamic> saved) =>
      saved['expose_enabled'] != false;

  static bool isTailscaleEnabledInSaved(Map<String, dynamic> saved) =>
      saved['expose_tailscale_enabled'] != false;

  static String tailscaleModeInSaved(Map<String, dynamic> saved) {
    final v = (saved['expose_tailscale_mode'] ?? 'funnel')
        .toString()
        .trim()
        .toLowerCase();
    return v == 'serve' || v == 'tailnet' ? 'tailnet' : 'funnel';
  }

  static bool isCloudflaredFallbackInSaved(Map<String, dynamic> saved) =>
      saved['expose_cloudflared_fallback'] != false;

  static int defaultTtlMinutesInSaved(Map<String, dynamic> saved) {
    final raw = saved['expose_default_ttl_minutes'];
    if (raw is int) return raw.clamp(0, 10080);
    final parsed = int.tryParse('${raw ?? ''}');
    return (parsed ?? 120).clamp(0, 10080);
  }

  bool _probingTsInBg = false;

  Future<TailscaleRuntimeStatus> probeTailscaleStatus({
    bool forceRefresh = false,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (!forceRefresh && _cachedTsStatus != null) {
      if ((now - _cachedTsAtMs) < 30000) {
        return _cachedTsStatus!;
      }
      if (!_probingTsInBg) {
        _probingTsInBg = true;
        unawaited(
          probeTailscaleStatus(forceRefresh: true).whenComplete(() {
            _probingTsInBg = false;
          }),
        );
      }
      return _cachedTsStatus!;
    }

    final netIfaces = await listHostNetworkInterfaces();
    final nicTsIps = <String>[];
    for (final iface in netIfaces) {
      final ip = (iface['ip'] ?? '').toString().trim();
      final kind = (iface['kind'] ?? '').toString();
      if (ip.startsWith('100.') && kind != 'tun_proxy') {
        if (!nicTsIps.contains(ip)) nicTsIps.add(ip);
      }
    }

    final cli = findTailscaleCli();
    if (cli == null) {
      final st = TailscaleRuntimeStatus(
        cliInstalled: false,
        cliPath: '',
        daemonRunning: nicTsIps.isNotEmpty,
        backendState: nicTsIps.isNotEmpty ? 'InterfaceActive' : 'NotInstalled',
        dnsName: '',
        tailscaleIps: nicTsIps,
      );
      _cachedTsStatus = st;
      _cachedTsAtMs = now;
      return st;
    }

    try {
      final res = await Process.run(
        cli.path,
        const ['status', '--json'],
      ).timeout(const Duration(seconds: 4));

      if (res.exitCode == 0) {
        final decoded = jsonDecode(res.stdout.toString());
        if (decoded is Map) {
          final backendState =
              (decoded['BackendState'] ?? '').toString().trim();
          final selfMap = decoded['Self'] is Map
              ? Map<String, dynamic>.from(decoded['Self'] as Map)
              : const <String, dynamic>{};
          var dns = (selfMap['DNSName'] ?? '').toString().trim();
          if (dns.endsWith('.')) dns = dns.substring(0, dns.length - 1);
          final ips = <String>[...nicTsIps];
          final rawTsIps = selfMap['TailscaleIPs'];
          if (rawTsIps is List) {
            for (final rawIp in rawTsIps) {
              final s = rawIp.toString().trim();
              if (s.isNotEmpty && !s.contains(':') && !ips.contains(s)) {
                ips.add(s);
              }
            }
          }
          final running = backendState.toLowerCase() == 'running';
          final st = TailscaleRuntimeStatus(
            cliInstalled: true,
            cliPath: cli.path,
            daemonRunning: running || ips.isNotEmpty,
            backendState: backendState.isEmpty ? 'Unknown' : backendState,
            dnsName: dns,
            tailscaleIps: ips,
          );
          _cachedTsStatus = st;
          _cachedTsAtMs = now;
          return st;
        }
      }

      final errOut = '${res.stderr}\n${res.stdout}'.trim();
      final st = TailscaleRuntimeStatus(
        cliInstalled: true,
        cliPath: cli.path,
        daemonRunning: nicTsIps.isNotEmpty,
        backendState: nicTsIps.isNotEmpty ? 'InterfaceOnly' : 'Stopped',
        dnsName: '',
        tailscaleIps: nicTsIps,
        error: errOut.split(RegExp(r'\r?\n')).first,
      );
      _cachedTsStatus = st;
      _cachedTsAtMs = now;
      return st;
    } catch (e) {
      final st = TailscaleRuntimeStatus(
        cliInstalled: true,
        cliPath: cli.path,
        daemonRunning: nicTsIps.isNotEmpty,
        backendState: nicTsIps.isNotEmpty ? 'InterfaceOnly' : 'Stopped',
        dnsName: '',
        tailscaleIps: nicTsIps,
        error: '$e',
      );
      _cachedTsStatus = st;
      _cachedTsAtMs = now;
      return st;
    }
  }

  Future<(String url, List<String>? cleanupArgs)> _tryMountTailscale({
    required TailscaleRuntimeStatus tsStatus,
    required String shareId,
    required int mcpPort,
    required bool allowPublicFunnel,
  }) async {
    if (!tsStatus.cliInstalled ||
        tsStatus.backendState.toLowerCase() != 'running' ||
        tsStatus.dnsName.isEmpty) {
      return ('', null);
    }

    final cliPath = tsStatus.cliPath;
    final mountPath = '/share/$shareId';
    final localTarget = 'http://127.0.0.1:$mcpPort$mountPath';

    if (allowPublicFunnel) {
      try {
        final r = await Process.run(cliPath, [
          'funnel',
          '--bg',
          '--yes',
          '--https=443',
          '--set-path=$mountPath',
          localTarget,
        ]).timeout(const Duration(seconds: 6));
        if (r.exitCode == 0) {
          return (
            'https://${tsStatus.dnsName}$mountPath',
            ['funnel', '--https=443', '--set-path=$mountPath', 'off'],
          );
        }
      } catch (_) {}
    }

    try {
      final r = await Process.run(cliPath, [
        'serve',
        '--bg',
        '--yes',
        '--https=443',
        '--set-path=$mountPath',
        localTarget,
      ]).timeout(const Duration(seconds: 6));
      if (r.exitCode == 0) {
        return (
          'https://${tsStatus.dnsName}$mountPath',
          ['serve', '--https=443', '--set-path=$mountPath', 'off'],
        );
      }
    } catch (_) {}

    return ('', null);
  }

  Future<(ManagedBinaryProcess? proc, String url, String error)>
      _startQuickCloudflared({
    required String targetLocalUrl,
  }) async {
    final cf = findCloudflared();
    if (cf == null) {
      return (null, '', '未安装 cloudflared，已跳过临时公网域名');
    }
    try {
      final preferHttp2 = await shouldPreferCloudflaredHttp2();
      final proc = await ManagedBinaryProcess.start(
        cf,
        buildCloudflaredTunnelArgs(
          mode: 'quick',
          preferHttp2: preferHttp2,
          quickUpstreamUrl: targetLocalUrl,
        ),
      );

      final completer = Completer<String>();
      void scanLine(String line) {
        final m = _cfTryUrlRe.firstMatch(line);
        if (m != null && !completer.isCompleted) {
          completer.complete(m.group(0)!);
        }
      }

      proc.listenLines(scanLine);
      unawaited(proc.exitCode.then((_) {
        if (!completer.isCompleted) completer.complete('');
      }));

      final url = await completer.future.timeout(
        const Duration(seconds: 12),
        onTimeout: () => '',
      );
      if (url.isEmpty) {
        try {
          await proc.kill();
        } catch (_) {}
        return (null, '', '申请临时公网隧道超时');
      }
      return (proc, url, '');
    } on StateError catch (e) {
      return (null, '', e.message);
    } catch (e) {
      return (null, '', '启动临时公网隧道失败: $e');
    }
  }

  List<String> _discoverActivePublicGatewayBases(Map<String, dynamic> saved) {
    final out = <String>[];
    final tunnelStatuses = TunnelManager.instance.getStatuses();
    final tMap = tunnelStatuses['tunnels'] is Map
        ? Map<String, dynamic>.from(tunnelStatuses['tunnels'] as Map)
        : tunnelStatuses;
    final profiles = ensureProfilesInConfig(saved);

    for (final p in profiles) {
      if (p['enabled'] == false) continue;
      final pid = (p['id'] ?? '').toString();
      final tmode = (p['tunnel_mode'] ?? 'none').toString().toLowerCase();
      final tst = tMap[pid];
      final tunnelRunning = tst is Map && tst['running'] == true;

      if ((tmode == 'quick' || tmode == 'playit' || tmode == 'ngrok') &&
          tunnelRunning) {
        final liveUrl = (tst['live_url'] ?? tst['url'] ?? '')
            .toString()
            .trim()
            .replaceAll(RegExp(r'/+$'), '');
        if ((liveUrl.startsWith('https://') || liveUrl.startsWith('http://')) &&
            !out.contains(liveUrl)) {
          out.add(liveUrl);
        } else if (tmode == 'ngrok') {
          final nd = normalizeDirectBaseUrl(
            (p['ngrok_domain'] ?? p['base_url'] ?? '').toString(),
          );
          if (nd.startsWith('https://') && !out.contains(nd)) {
            out.add(nd);
          }
        }
      } else if (tmode == 'token' && tunnelRunning) {
        final base = (p['base_url'] ?? '').toString().trim();
        if (base.startsWith('https://') && !out.contains(base)) {
          out.add(base.replaceAll(RegExp(r'/+$'), ''));
        }
      } else if (tmode == 'none') {
        final manuals = p['manual_urls'];
        if (manuals is List) {
          for (final raw in manuals) {
            final u = raw.toString().trim().replaceAll(RegExp(r'/+$'), '');
            if (u.startsWith('https://') && !out.contains(u)) {
              out.add(u);
            }
          }
        }
      }
    }
    return out;
  }

  Future<Map<String, dynamic>> serializeItem(
    ExposureItem item,
    ServerConfig config, {
    Map<String, dynamic>? savedOverride,
    TailscaleRuntimeStatus? tsOverride,
    List<Map<String, String>>? ifacesOverride,
  }) async {
    final saved = savedOverride ?? loadSavedConfig(config.configFile);
    final livePort =
        int.tryParse('${saved['port'] ?? config.port}') ?? config.port;
    final tsEnabled = isTailscaleEnabledInSaved(saved);
    final ts = tsOverride ?? await probeTailscaleStatus();
    final ifaces = ifacesOverride ?? await listHostNetworkInterfaces();
    final bindHosts = parseBindHosts(saved['hosts'], saved['host']);
    final bindsAll = bindHosts.contains('0.0.0.0') || bindHosts.contains('::');

    final shareSuffix =
        item.needsTrailingSlash ? '/share/${item.id}/' : '/share/${item.id}';
    final rawFileSuffix = item.kind == 'file'
        ? '/share/${item.id}/${Uri.encodeComponent(p.basename(item.target))}'
        : shareSuffix;

    final publicUrls = <String>[];
    final tailscaleUrls = <String>[];
    final lanUrls = <String>[];

    if (item.cloudflaredUrl.isNotEmpty) {
      final cfFull = item.kind == 'port'
          ? item.cloudflaredUrl
          : '${item.cloudflaredUrl}$shareSuffix';
      if (!publicUrls.contains(cfFull)) publicUrls.add(cfFull);
    }

    if (tsEnabled && item.tailscaleHttpsUrl.isNotEmpty) {
      final u =
          item.needsTrailingSlash && !item.tailscaleHttpsUrl.endsWith('/')
              ? '${item.tailscaleHttpsUrl}/'
              : item.tailscaleHttpsUrl;
      if (item.tailscaleCleanupArgs != null &&
          item.tailscaleCleanupArgs!.isNotEmpty &&
          item.tailscaleCleanupArgs!.first == 'funnel') {
        if (!publicUrls.contains(u)) publicUrls.add(u);
      }
      if (!tailscaleUrls.contains(u)) tailscaleUrls.add(u);
    }

    if (item.scope != 'tailscale' && item.scope != 'lan') {
      for (final base in _discoverActivePublicGatewayBases(saved)) {
        final u = '$base$shareSuffix';
        if (!publicUrls.contains(u)) publicUrls.add(u);
      }
    }

    if (tsEnabled) {
      for (final ip in ts.tailscaleIps) {
        if (bindsAll || bindHosts.contains(ip)) {
          final u = 'http://$ip:$livePort$shareSuffix';
          if (!tailscaleUrls.contains(u)) tailscaleUrls.add(u);
        }
        if (item.kind == 'port' && item.targetPort != null) {
          final directPortUrl = 'http://$ip:${item.targetPort}';
          if (!tailscaleUrls.contains(directPortUrl)) {
            tailscaleUrls.add(directPortUrl);
          }
        }
      }
    }

    for (final iface in ifaces) {
      final ip = (iface['ip'] ?? '').toString().trim();
      final kind = (iface['kind'] ?? '').toString();
      if (kind == 'lan' && ip.isNotEmpty) {
        if (bindsAll || bindHosts.contains(ip)) {
          final u = 'http://$ip:$livePort$shareSuffix';
          if (!lanUrls.contains(u)) lanUrls.add(u);
        }
      }
    }

    final loopbackUrl = 'http://127.0.0.1:$livePort$shareSuffix';

    String primaryUrl = loopbackUrl;
    if (item.scope == 'tailscale') {
      primaryUrl = tailscaleUrls.isNotEmpty
          ? tailscaleUrls.first
          : (lanUrls.isNotEmpty ? lanUrls.first : loopbackUrl);
    } else if (item.scope == 'lan') {
      primaryUrl = lanUrls.isNotEmpty
          ? lanUrls.first
          : (tailscaleUrls.isNotEmpty ? tailscaleUrls.first : loopbackUrl);
    } else {
      if (publicUrls.isNotEmpty) {
        primaryUrl = publicUrls.first;
      } else if (tailscaleUrls.isNotEmpty) {
        primaryUrl = tailscaleUrls.first;
      } else if (lanUrls.isNotEmpty) {
        primaryUrl = lanUrls.first;
      }
    }

    String? directMediaUrl;
    if (item.kind == 'file') {
      if (primaryUrl.endsWith('/share/${item.id}')) {
        final basePrefix = primaryUrl.substring(
          0,
          primaryUrl.length - '/share/${item.id}'.length,
        );
        directMediaUrl = '$basePrefix$rawFileSuffix';
      } else {
        directMediaUrl = 'http://127.0.0.1:$livePort$rawFileSuffix';
      }
    }

    final allUrls = <String>[
      ...publicUrls,
      ...tailscaleUrls.where((u) => !publicUrls.contains(u)),
      ...lanUrls,
      loopbackUrl,
    ];

    final transferGuide = _buildTransferGuide(
      item: item,
      primaryUrl: primaryUrl,
      directMediaUrl: directMediaUrl,
    );

    final targetExists = (item.kind == 'file' || item.kind == 'folder')
        ? (await PrivFs.stat(item.target)).exists
        : true;

    return {
      'id': item.id,
      'kind': item.kind,
      'target_is_dir': item.targetIsDirectory,
      'target_exists': targetExists,
      'label': item.label,
      'target': item.target,
      if (item.targetPort != null) 'port': item.targetPort,
      'scope': item.scope,
      'spa': item.spa,
      'allow_upload': item.allowUpload,
      'overwrite_upload': item.overwriteUpload,
      'has_pin': item.hasPin,
      if (item.hasPin) 'pin_code': item.pinCode,
      if (item.maxDownloads != null && item.maxDownloads! > 0) ...{
        'max_downloads': item.maxDownloads,
        'download_count': item.downloadCount,
        'remaining_downloads': item.remainingDownloads,
      },
      if (item.maxUploads != null && item.maxUploads! > 0) ...{
        'max_uploads': item.maxUploads,
        'remaining_uploads': item.remainingUploads,
      },
      'primary_url': primaryUrl,
      'qr_svg': generateQrSvg(primaryUrl),
      if (directMediaUrl != null) 'direct_file_url': directMediaUrl,
      if (transferGuide.isNotEmpty) 'transfer_guide': transferGuide,
      'public_urls': publicUrls,
      'tailscale_urls': tailscaleUrls,
      'lan_urls': lanUrls,
      'loopback_url': loopbackUrl,
      'all_urls': allUrls,
      'hit_count': item.hitCount,
      'upload_count': item.uploadCount,
      'bytes_sent': item.bytesSent,
      'bytes_sent_human': _formatHumanBytes(item.bytesSent),
      'bytes_received': item.bytesReceived,
      'bytes_received_human': _formatHumanBytes(item.bytesReceived),
      'created_at_ms': item.createdAtMs,
      'expires_at_ms': item.expiresAtMs,
      'remaining_seconds': item.remainingSeconds,
      if (item.cloudflaredError.isNotEmpty)
        'tunnel_note': item.cloudflaredError,
    };
  }

  Map<String, dynamic> _buildTransferGuide({
    required ExposureItem item,
    required String primaryUrl,
    required String? directMediaUrl,
  }) {
    if (item.kind != 'file' && item.kind != 'folder') {
      return const {};
    }
    final cleanShareBase = primaryUrl.endsWith('/')
        ? primaryUrl.substring(0, primaryUrl.length - 1)
        : primaryUrl;
    final pinQ =
        item.hasPin ? 'pin=${Uri.encodeQueryComponent(item.pinCode!)}' : '';
    String withPin(String url, {bool hasExistingQuery = false}) {
      if (pinQ.isEmpty) return url;
      return '$url${hasExistingQuery ? '&' : '?'}$pinQ';
    }

    final guide = <String, dynamic>{};
    if (item.kind == 'file') {
      final fileName = p.basename(item.target);
      final rawDl = directMediaUrl ??
          '$cleanShareBase/${Uri.encodeComponent(fileName)}?raw=1';
      final dlUrl = withPin(rawDl, hasExistingQuery: rawDl.contains('?'));
      guide['download_url'] = dlUrl;
      guide['curl_download'] = 'curl -fL "$dlUrl" -o "$fileName"';
      if (item.allowUpload) {
        final putUrl =
            withPin('$cleanShareBase/${Uri.encodeComponent(fileName)}');
        final postUrl = withPin(cleanShareBase);
        guide['upload_put_url'] = putUrl;
        guide['upload_post_url'] = postUrl;
        guide['curl_upload_put'] = 'curl -fL -T "./$fileName" "$putUrl"';
        guide['curl_upload_form'] =
            'curl -fL -F "file=@./$fileName" "$postUrl"';
        guide['chunked_upload_note'] =
            'For files >95MB over Cloudflare Tunnel, send <=80MB slices: '
            'first slice PUT "$putUrl${putUrl.contains("?") ? "&" : "?"}more=1", '
            'middle slices PUT with append=1&more=1, final slice PUT with append=1.';
      }
    } else if (item.kind == 'folder') {
      guide['download_url_template'] =
          withPin('$cleanShareBase/<relative_path>?raw=1', hasExistingQuery: true);
      guide['download_zip_url'] =
          withPin('$cleanShareBase/?zip=1', hasExistingQuery: true);
      guide['curl_download_example'] =
          'curl -fL "${withPin("$cleanShareBase/example.bin?raw=1", hasExistingQuery: true)}" -o "example.bin"';
      if (item.allowUpload) {
        final putTpl = withPin('$cleanShareBase/<filename_or_subpath>');
        final putEx = withPin('$cleanShareBase/example.bin');
        final postUrl = withPin('$cleanShareBase/');
        guide['upload_put_url_template'] = putTpl;
        guide['upload_post_url'] = postUrl;
        guide['curl_upload_put'] = 'curl -fL -T "./example.bin" "$putEx"';
        guide['curl_upload_form'] =
            'curl -fL -F "file=@./example.bin" "$postUrl"';
        guide['chunked_upload_note'] =
            'For files >95MB over Cloudflare Tunnel, send <=80MB slices: '
            'first slice PUT with overwrite=1&more=1, middle slices PUT with append=1&more=1, final slice PUT with append=1.';
      }
    }
    return guide;
  }

  Future<Map<String, dynamic>> openExposure({
    required ServerConfig config,
    required String rawTarget,
    String mode = 'auto',
    int? portOverride,
    String scope = 'auto',
    String? label,
    int? ttlMinutes,
    bool spa = false,
    bool allowUpload = false,
    bool overwriteUpload = false,
    String? pinCode,
    int? maxDownloads,
    int? maxUploads,
    bool validateWithPolicy = true,
  }) async {
    _ensureHydrated();
    _ensureSweepTimer();
    await purgeExpired();

    final saved = loadSavedConfig(config.configFile);
    if (!isExposureEnabledInSaved(saved)) {
      throw StateError('外链分享功能已在偏好设置中关闭，请先开启后再创建分享。');
    }

    final normScope = scope.trim().toLowerCase();
    final effectiveScope =
        const {'auto', 'tailscale', 'public', 'lan'}.contains(normScope)
            ? normScope
            : 'auto';

    final cleanPin = pinCode?.trim() ?? '';
    if (cleanPin.isNotEmpty && (cleanPin.length < 4 || cleanPin.length > 16)) {
      throw ArgumentError('提取码长度需在 4 到 16 位之间（留空则免密直接打开）。');
    }
    final effMaxDl =
        (maxDownloads != null && maxDownloads > 0) ? maxDownloads.clamp(1, 100000) : null;
    final effMaxUp =
        (maxUploads != null && maxUploads > 0) ? maxUploads.clamp(1, 100000) : null;

    final reqMode = mode.trim().toLowerCase();
    final effTtl = ttlMinutes ?? defaultTtlMinutesInSaved(saved);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final expMs = effTtl > 0 ? nowMs + effTtl * 60 * 1000 : null;

    String kind;
    String resolvedTarget;
    var targetIsDir = false;
    int? targetPort = portOverride;
    String defaultLabel;

    final trimmed = rawTarget.trim().replaceAll(RegExp(r'^:+'), '');
    final portOnly = targetPort ??
        ((reqMode == 'port' || reqMode == 'auto') ? int.tryParse(trimmed) : null);

    if (portOnly != null && portOnly >= 1 && portOnly <= 65535) {
      kind = 'port';
      targetPort = portOnly;
      resolvedTarget = 'http://127.0.0.1:$portOnly';
      defaultLabel = '本地端口 :$portOnly';
    } else if (trimmed.startsWith('http://127.0.0.1:') ||
        trimmed.startsWith('http://localhost:')) {
      final uri = Uri.parse(trimmed);
      kind = 'port';
      targetPort = uri.hasPort ? uri.port : 80;
      resolvedTarget = 'http://127.0.0.1:$targetPort';
      defaultLabel = '本地服务 :$targetPort';
    } else {
      final rawPath = rawTarget.trim();
      if (rawPath.isEmpty) {
        throw ArgumentError('请选择或拖入要分享的文件、文件夹、静态网页或本地端口号（如 5173）。');
      }
      final policy = getEffectivePolicy(config);
      final checkedPath = normalizePath(rawPath, policy.effectiveRoots);
      if (validateWithPolicy) {
        if (allowUpload && policy.readOnly) {
          throw FileSystemException('当前入口处于只读模式，禁止开启文件上传接收权限。', checkedPath);
        }
        final deny = checkAccess(checkedPath, config);
        if (deny != null) throw FileSystemException(deny, checkedPath);
      }
      if (_isSensitiveShareFile(checkedPath, config: config)) {
        throw FileSystemException('出于安全保护，禁止直接外链分享或上传覆盖敏感密钥与系统配置文件', checkedPath);
      }
      final st = await PrivFs.stat(checkedPath);
      if (!st.exists) {
        if (!allowUpload) {
          throw FileSystemException('找不到目标文件或文件夹', checkedPath);
        }
        final looksLikeDir = reqMode == 'folder' ||
            reqMode == 'dir' ||
            rawPath.endsWith('/') ||
            rawPath.endsWith(r'\') ||
            (reqMode == 'auto' && p.extension(checkedPath).isEmpty);
        if (looksLikeDir) {
          await _ensureShareDirectory(checkedPath);
          resolvedTarget = checkedPath;
          targetIsDir = true;
          kind = 'folder';
          defaultLabel = '文件夹 ${p.basename(checkedPath)}';
        } else {
          await _ensureShareDirectory(p.dirname(checkedPath));
          resolvedTarget = checkedPath;
          targetIsDir = false;
          kind = 'file';
          defaultLabel = p.basename(checkedPath);
        }
      } else {
        resolvedTarget = checkedPath;
        targetIsDir = st.isDirectory;

        if (st.isDirectory) {
          final hasIndex =
              (await PrivFs.stat(p.join(checkedPath, 'index.html'))).isFile;
          if (reqMode == 'folder') {
            kind = 'folder';
          } else if (reqMode == 'site' || (reqMode == 'dir' && (spa || hasIndex))) {
            kind = 'site';
          } else if (reqMode == 'dir') {
            kind = 'folder';
          } else {
            // auto: if allowUpload is requested without spa, prefer folder explorer so uploads work!
            kind = (!spa && allowUpload)
                ? 'folder'
                : ((spa || hasIndex) ? 'site' : 'folder');
          }
          defaultLabel = kind == 'site'
              ? '静态网站 ${p.basename(checkedPath)}'
              : '文件夹 ${p.basename(checkedPath)}';
        } else {
          final ext = p.extension(checkedPath).toLowerCase();
          final isHtmlFile = ext == '.html' || ext == '.htm';
          if (reqMode == 'site' || (reqMode == 'auto' && isHtmlFile && !allowUpload)) {
            kind = 'site';
            defaultLabel = '静态网页 ${p.basename(checkedPath)}';
          } else {
            kind = 'file';
            defaultLabel = p.basename(checkedPath);
          }
        }
      }
    }

    final id = _generateShareId();
    final effAllowUpload = (kind == 'folder' || kind == 'file') && allowUpload;
    final item = ExposureItem(
      id: id,
      kind: kind,
      target: resolvedTarget,
      targetIsDirectory: targetIsDir,
      targetPort: targetPort,
      label:
          (label != null && label.trim().isNotEmpty) ? label.trim() : defaultLabel,
      scope: effectiveScope,
      spa: spa,
      allowUpload: effAllowUpload,
      overwriteUpload: overwriteUpload || kind == 'file',
      pinCode: cleanPin.isEmpty ? null : cleanPin,
      maxDownloads: effMaxDl,
      maxUploads: effMaxUp,
      createdAtMs: nowMs,
      expiresAtMs: expMs,
    );

    final livePort =
        int.tryParse('${saved['port'] ?? config.port}') ?? config.port;
    final tsEnabled = isTailscaleEnabledInSaved(saved);
    final tsMode = tailscaleModeInSaved(saved);
    final tsStatus = await probeTailscaleStatus(forceRefresh: true);

    if (tsEnabled && effectiveScope != 'lan') {
      final allowFunnel = effectiveScope != 'tailscale' && tsMode == 'funnel';
      final (tsUrl, cleanupArgs) = await _tryMountTailscale(
        tsStatus: tsStatus,
        shareId: id,
        mcpPort: livePort,
        allowPublicFunnel: allowFunnel,
      );
      if (tsUrl.isNotEmpty) {
        item.tailscaleHttpsUrl = tsUrl;
        item.tailscaleCleanupArgs = cleanupArgs;
      }
    }

    final existingPubBases = _discoverActivePublicGatewayBases(saved);
    final hasFunnelPublic = item.tailscaleHttpsUrl.isNotEmpty &&
        item.tailscaleCleanupArgs != null &&
        item.tailscaleCleanupArgs!.isNotEmpty &&
        item.tailscaleCleanupArgs!.first == 'funnel';

    final cfAllowed = isCloudflaredFallbackInSaved(saved);
    final wantPublic =
        effectiveScope == 'public' || (effectiveScope == 'auto' && cfAllowed);
    final needCf = wantPublic &&
        ((kind == 'port' && !hasFunnelPublic) ||
            (existingPubBases.isEmpty && !hasFunnelPublic));

    if (needCf) {
      final localUrlForCf =
          kind == 'port' ? resolvedTarget : 'http://127.0.0.1:$livePort';
      final (proc, cfUrl, cfErr) = await _startQuickCloudflared(
        targetLocalUrl: localUrlForCf,
      );
      item.cloudflaredProc = proc;
      item.cloudflaredUrl = cfUrl;
      if (cfUrl.isEmpty && cfErr.isNotEmpty && existingPubBases.isEmpty) {
        item.cloudflaredError = cfErr;
      }
    }

    _items[id] = item;
    _persistState();

    final serialized = await serializeItem(
      item,
      config,
      savedOverride: saved,
      tsOverride: tsStatus,
    );

    StructuredEventBus.instance.emit({
      'kind': 'info',
      'badge': '随手分享',
      'level': 'INFO',
      'summary':
          '已开启分享 [${item.label}]${item.hasPin ? " (已设提取码)" : ""} -> ${serialized['primary_url']}',
    });

    return serialized;
  }

  Future<bool> closeExposure(String id, {String reason = 'manual'}) async {
    _ensureHydrated();
    final item = _items.remove(id.trim());
    if (item == null) return false;
    _persistState();

    if (item.cloudflaredProc != null) {
      try {
        await item.cloudflaredProc!.kill();
      } catch (_) {}
      item.cloudflaredProc = null;
    }

    if (item.tailscaleCleanupArgs != null &&
        item.tailscaleCleanupArgs!.isNotEmpty) {
      final cli = findTailscaleCli();
      if (cli != null) {
        try {
          await Process.run(cli.path, item.tailscaleCleanupArgs!)
              .timeout(const Duration(seconds: 4));
        } catch (_) {}
      }
    }

    final reasonText = switch (reason) {
      'expired' => '到期自动收起',
      'max_downloads' => '达到下载次数上限自动收起',
      _ => '手动收起',
    };

    StructuredEventBus.instance.emit({
      'kind': 'info',
      'badge': '随手分享',
      'level': 'INFO',
      'summary': '已收起分享 [${item.label}] ($reasonText)',
    });
    return true;
  }

  Future<int> closeAllExposures() async {
    final ids = _items.keys.toList();
    var count = 0;
    for (final id in ids) {
      if (await closeExposure(id)) count++;
    }
    return count;
  }

  Future<Map<String, dynamic>> getDashboardSummary(
    ServerConfig config, {
    bool forcePortScan = false,
  }) async {
    _ensureHydrated();
    await purgeExpired();
    final saved = loadSavedConfig(config.configFile);
    final livePort =
        int.tryParse('${saved['port'] ?? config.port}') ?? config.port;
    final ts = await probeTailscaleStatus();
    final ifaces = await listHostNetworkInterfaces();
    final pubBases = _discoverActivePublicGatewayBases(saved);
    final cfInstalled = findCloudflared() != null;
    final activePorts = await scanActiveLocalDevPorts(
      excludePort: livePort,
      forceRefresh: forcePortScan,
    );

    final list = <Map<String, dynamic>>[];
    final sorted = _items.values.toList()
      ..sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
    for (final item in sorted) {
      list.add(
        await serializeItem(
          item,
          config,
          savedOverride: saved,
          tsOverride: ts,
          ifacesOverride: ifaces,
        ),
      );
    }

    return {
      'enabled': isExposureEnabledInSaved(saved),
      'tailscale_enabled': isTailscaleEnabledInSaved(saved),
      'tailscale_mode': tailscaleModeInSaved(saved),
      'cloudflared_fallback': isCloudflaredFallbackInSaved(saved),
      'default_ttl_minutes': defaultTtlMinutesInSaved(saved),
      'tailscale_status': ts.toJson(),
      'public_gateway_bases': pubBases,
      'cloudflared_installed': cfInstalled,
      'playit_installed': findPlayitd() != null,
      'ngrok_installed': findNgrok() != null,
      'active_local_ports': activePorts,
      'active_count': list.length,
      'items': list,
    };
  }

  Future<Response?> tryHandleShareRequest(
    Request req, {
    required ServerConfig config,
  }) async {
    final path = req.url.path;
    if (path != 'share' && !path.startsWith('share/')) {
      return null;
    }
    _ensureHydrated();

    final saved = loadSavedConfig(config.configFile);
    if (!isExposureEnabledInSaved(saved)) {
      return Response.forbidden(
        '外链分享功能已在偏好设置中关闭。',
        headers: const {'content-type': 'text/plain; charset=utf-8'},
      );
    }

    final segments = req.url.pathSegments;
    if (segments.length < 2) {
      return Response.notFound('Share ID missing.');
    }

    if (req.method == 'OPTIONS') {
      return Response.ok('', headers: _shareCorsHeaders);
    }

    final id = segments[1];
    final item = _items[id];
    if (item == null || item.isExpired) {
      if (item != null && item.isExpired) {
        final reason = item.isDownloadExhausted
            ? 'max_downloads'
            : (item.isUploadExhausted ? 'max_uploads' : 'expired');
        unawaited(closeExposure(id, reason: reason));
      }
      return Response.notFound(
        _renderExpiredHtml(),
        headers: const {
          'content-type': 'text/html; charset=utf-8',
          'access-control-allow-origin': '*',
        },
      );
    }

    if (item.scope == 'tailscale' || item.scope == 'lan') {
      final cfIp = req.headers['cf-connecting-ip'] ?? '';
      final fwdHost = (req.headers['x-forwarded-host'] ??
              req.headers['host'] ??
              '')
          .toLowerCase();
      if (cfIp.isNotEmpty || fwdHost.endsWith('.trycloudflare.com')) {
        return Response.forbidden(
          '该链接仅限局域网或 Tailscale 组网内设备访问。',
          headers: const {'content-type': 'text/plain; charset=utf-8'},
        );
      }
    }

    // Optional PIN lock enforcement (supports HTML form POST, HttpOnly cookie,
    // ?pin=<code> query param, and X-Share-Pin header for CLI/SDK tools)
    String? setPinCookieHeader;
    if (item.hasPin) {
      final expectedToken = _computeSharePinToken(item);
      final cookieName = 'mcp_share_${item.id}';
      final cookieVal = _extractCookieValue(req, cookieName) ?? '';
      final headerPin = (req.headers['x-share-pin'] ?? '').trim();
      final queryPin = (req.url.queryParameters['pin'] ?? '').trim();

      if (req.method == 'POST' &&
          req.url.queryParameters['__pin_unlock'] == '1') {
        final formBody = await req.readAsString();
        var submittedPin = '';
        for (final pair in formBody.split('&')) {
          final kv = pair.split('=');
          if (kv.isNotEmpty && kv[0] == 'pin' && kv.length > 1) {
            submittedPin = Uri.decodeQueryComponent(kv[1]).trim();
          }
        }
        if (constantTimeEquals(submittedPin, item.pinCode!)) {
          final redirectTarget = req.requestedUri.path;
          return Response.seeOther(
            redirectTarget,
            headers: {
              'set-cookie':
                  '$cookieName=$expectedToken; Path=/share/${item.id}; HttpOnly; SameSite=Lax; Max-Age=86400',
            },
          );
        }
        return Response(
          401,
          body: _renderPinPromptHtml(item, req.requestedUri.path, error: '提取码不正确，请重新输入'),
          headers: const {
            'content-type': 'text/html; charset=utf-8',
            'cache-control': 'no-store',
          },
        );
      }

      var authorized = false;
      if (cookieVal.isNotEmpty &&
          constantTimeEquals(cookieVal, expectedToken)) {
        authorized = true;
      } else if (headerPin.isNotEmpty &&
          constantTimeEquals(headerPin, item.pinCode!)) {
        authorized = true;
      } else if (queryPin.isNotEmpty &&
          constantTimeEquals(queryPin, item.pinCode!)) {
        authorized = true;
        setPinCookieHeader =
            '$cookieName=$expectedToken; Path=/share/${item.id}; HttpOnly; SameSite=Lax; Max-Age=86400';
      }

      if (!authorized) {
        final acceptsHtml = (req.headers['accept'] ?? '').contains('text/html');
        if (acceptsHtml) {
          return Response(
            401,
            body: _renderPinPromptHtml(item, req.requestedUri.path),
            headers: const {
              'content-type': 'text/html; charset=utf-8',
              'cache-control': 'no-store',
            },
          );
        }
        return Response(
          401,
          body: 'Share PIN required. Pass ?pin=<code> or X-Share-Pin header.',
          headers: const {'content-type': 'text/plain; charset=utf-8'},
        );
      }
    }

    item.hitCount++;
    item.lastAccessAtMs = DateTime.now().millisecondsSinceEpoch;

    final subSegments = segments.sublist(2);

    Response attachPinCookie(Response res) {
      if (setPinCookieHeader == null) return res;
      return res.change(headers: {'set-cookie': setPinCookieHeader});
    }

    final isUploadRequest = req.method == 'PUT' ||
        (req.method == 'POST' && req.url.queryParameters['__pin_unlock'] != '1');
    if (isUploadRequest && (item.kind == 'file' || item.kind == 'folder')) {
      return attachPinCookie(
        await _handleShareUpload(req, item, subSegments, config: config),
      );
    }

    if (item.kind == 'file') {
      return attachPinCookie(
        await _serveSingleFile(req, item, subSegments, config: config),
      );
    }
    if (item.kind == 'folder') {
      final rawReqPath = req.requestedUri.path;
      if (subSegments.isEmpty && !rawReqPath.endsWith('/')) {
        final q = req.requestedUri.hasQuery ? '?${req.requestedUri.query}' : '';
        return attachPinCookie(Response.found('$rawReqPath/$q'));
      }
      return attachPinCookie(
        await _serveFolderExplorer(req, item, subSegments, config: config),
      );
    }
    if (item.kind == 'site') {
      final rawReqPath = req.requestedUri.path;
      if (subSegments.isEmpty && !rawReqPath.endsWith('/')) {
        final q = req.requestedUri.hasQuery ? '?${req.requestedUri.query}' : '';
        return attachPinCookie(Response.found('$rawReqPath/$q'));
      }
      return attachPinCookie(
        await _serveStaticWebsite(req, item, subSegments, config: config),
      );
    }
    if (item.kind == 'port' && item.targetPort != null) {
      return attachPinCookie(await _proxyLocalPort(req, item, subSegments));
    }

    return Response.notFound('Unsupported share item.');
  }

  bool _consumeDownloadQuotaOrReject(ExposureItem item, Request req) {
    if (item.maxDownloads == null || item.maxDownloads! <= 0) return true;
    if (req.method == 'HEAD') return !item.isDownloadExhausted;
    // Do not charge multiple downloads when an HTML5 <video>/<audio> player scrubs non-zero byte ranges
    final rangeHdr = req.headers['range'] ?? '';
    final isMidStreamSeek =
        rangeHdr.startsWith('bytes=') && !rangeHdr.startsWith('bytes=0-');
    if (isMidStreamSeek) {
      return item.downloadCount <= item.maxDownloads!;
    }
    if (item.downloadCount >= item.maxDownloads!) {
      unawaited(closeExposure(item.id, reason: 'max_downloads'));
      return false;
    }
    item.downloadCount++;
    if (item.downloadCount >= item.maxDownloads!) {
      // Schedule graceful cleanup once the final allowed download finishes starting
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (_items.containsKey(item.id) && item.isDownloadExhausted) {
          unawaited(closeExposure(item.id, reason: 'max_downloads'));
        }
      });
    }
    return true;
  }

  /// Mode 1: Single File Share -> Rich Unified Single-File Preview Card
  /// (or Pending Single-File Upload Dropzone when `allowUpload == true` and target file is not created yet)
  Future<Response> _serveSingleFile(
    Request req,
    ExposureItem item,
    List<String> subSegments, {
    ServerConfig? config,
  }) async {
    final fileName = p.basename(item.target);
    final forceDownload = req.url.queryParameters['download'] == '1';
    final wantRaw = req.url.queryParameters['raw'] == '1' ||
        forceDownload ||
        subSegments.isNotEmpty ||
        !(req.headers['accept'] ?? '').contains('text/html');

    final st = await PrivFs.stat(item.target);
    if (!st.isFile) {
      if (item.allowUpload && !wantRaw) {
        return _renderPendingSingleFileUploadPage(item, fileName, config: config);
      }
      return Response.notFound(
        item.allowUpload
            ? 'Target file "$fileName" has not been uploaded yet. Send HTTP PUT or POST to upload binary bytes.'
            : 'File not found.',
        headers: const {
          'content-type': 'text/plain; charset=utf-8',
          'access-control-allow-origin': '*',
        },
      );
    }

    if (!wantRaw) {
      final rawHref =
          '/share/${item.id}/${Uri.encodeComponent(fileName)}?raw=1';
      final dlHref =
          '/share/${item.id}/${Uri.encodeComponent(fileName)}?download=1';
      return _renderUnifiedSingleFilePage(
        item: item,
        filePath: item.target,
        displayTitle: item.label,
        rawHref: rawHref,
        dlHref: dlHref,
        backToFolderHref: null,
        config: config,
      );
    }

    if (!_consumeDownloadQuotaOrReject(item, req)) {
      return Response.notFound(
        _renderExpiredHtml(),
        headers: const {'content-type': 'text/html; charset=utf-8'},
      );
    }

    return _streamFileWithRange(
      req,
      item,
      item.target,
      forceDownload: forceDownload,
    );
  }

  Response _uploadJsonResponse(int statusCode, Map<String, dynamic> payload,
      {Map<String, String>? extraHeaders}) {
    return Response(
      statusCode,
      body: jsonEncode(payload),
      headers: {
        'content-type': 'application/json; charset=utf-8',
        'cache-control': 'no-store',
        ..._shareCorsHeaders,
        if (extraHeaders != null) ...extraHeaders,
      },
    );
  }

  /// Unified Out-of-Band Binary Upload Engine for `/share/<id>`:
  /// Supports `PUT` raw stream, `POST multipart/form-data` (streaming boundary parser),
  /// `POST` raw stream (`?filename=` / `X-Upload-Filename`), and `?append=1` / `X-Upload-Offset`
  /// chunked uploads for both `'folder'` and `'file'` share modes.
  Future<Response> _handleShareUpload(
    Request req,
    ExposureItem item,
    List<String> subSegments, {
    required ServerConfig config,
  }) async {
    if (!item.allowUpload) {
      return _uploadJsonResponse(403, {
        'ok': false,
        'error':
            '该分享链接未开启上传接收权限 (allow_upload=false)。请使用 allow_upload=true 打开分享。',
      });
    }
    if (getEffectivePolicy(config).readOnly) {
      return _uploadJsonResponse(403, {
        'ok': false,
        'error': '当前服务入口处于只读模式，拒绝文件写入。',
      });
    }
    if (item.isUploadExhausted) {
      unawaited(closeExposure(item.id, reason: 'max_uploads'));
      return _uploadJsonResponse(410, {
        'ok': false,
        'error': '该分享已达到最大上传次数上限并自动关闭。',
      });
    }

    final isAppend = req.url.queryParameters['append'] == '1' ||
        req.url.queryParameters['append'] == 'true' ||
        req.headers['x-upload-append'] == '1';
    final hasMoreChunks = req.url.queryParameters['more'] == '1' ||
        req.url.queryParameters['more'] == 'true' ||
        req.headers['x-upload-more'] == '1';
    final expectedOffset = int.tryParse(
      req.url.queryParameters['offset'] ??
          req.headers['x-upload-offset'] ??
          '',
    );
    final expectedSha256 = (req.url.queryParameters['sha256'] ??
            req.headers['x-expected-sha256'] ??
            '')
        .trim()
        .toLowerCase();

    bool resolveShouldOverwrite() {
      if (item.kind == 'file') return true;
      final qOw = (req.url.queryParameters['overwrite'] ??
              req.headers['x-upload-overwrite'] ??
              '')
          .trim()
          .toLowerCase();
      if (qOw == '0' || qOw == 'false') return false;
      if (qOw == '1' || qOw == 'true') return true;
      if (req.method == 'PUT' || item.overwriteUpload) return true;
      return false;
    }

    Future<String> resolveUploadDestination(String? explicitLeafName) async {
      if (item.kind == 'file') {
        if (_isSensitiveShareFile(item.target, config: config)) {
          throw const FileSystemException('禁止上传覆盖敏感配置文件或密钥路径');
        }
        return item.target;
      }

      final cleanSub = subSegments
          .map((s) => Uri.decodeComponent(s).trim())
          .where((s) => s.isNotEmpty)
          .toList();
      List<String> targetParts;
      if (explicitLeafName != null && explicitLeafName.trim().isNotEmpty) {
        final decodedName = (() {
          try {
            return Uri.decodeComponent(explicitLeafName.trim());
          } catch (_) {
            return explicitLeafName.trim();
          }
        })();
        if (decodedName == '..' ||
            decodedName.contains('../') ||
            decodedName.contains(r'..\') ||
            decodedName.endsWith('/..') ||
            decodedName.endsWith(r'\..')) {
          throw const FileSystemException('禁止上传包含 .. 的越界路径');
        }
        final leaf = p.basename(decodedName).trim();
        if (leaf.isEmpty || leaf == '.' || leaf == '..' || leaf.startsWith('.')) {
          throw const FormatException('无效的上传文件名（不能为空或以点号开头）');
        }
        targetParts = [...cleanSub, leaf];
      } else {
        if (cleanSub.isEmpty) {
          throw const FormatException(
            '缺少目标文件名：请使用 PUT /share/<id>/<filename>、?filename=<name> 或 multipart/form-data 上传。',
          );
        }
        final leaf = cleanSub.last;
        if (leaf.isEmpty || leaf == '.' || leaf == '..' || leaf.startsWith('.')) {
          throw const FormatException('无效的上传目标文件名');
        }
        targetParts = cleanSub;
      }

      final safeDest = await _resolveSafeSharePath(
        item.target,
        targetParts,
        config: config,
        allowMissingLeaf: true,
      );
      if (safeDest == null || _isSensitiveShareFile(safeDest, config: config)) {
        throw const FileSystemException('禁止上传至越界路径或敏感系统文件');
      }
      if ((await PrivFs.stat(safeDest)).isDirectory) {
        throw const FileSystemException('上传目标路径已存在同名文件夹，请指定具体文件名');
      }

      if (!isAppend && !resolveShouldOverwrite()) {
        if ((await PrivFs.stat(safeDest)).exists) {
          final leaf = p.basename(safeDest);
          final stem = p.basenameWithoutExtension(leaf);
          final ext = p.extension(leaf);
          final stamp = DateTime.now().millisecondsSinceEpoch % 100000;
          return p.join(p.dirname(safeDest), '${stem}_$stamp$ext');
        }
      }
      return safeDest;
    }

    Future<_MultipartFileSink> openUploadSink(
      String? explicitLeafName, {
      int? expectedLen,
    }) async {
      if (item.isUploadExhausted) {
        throw StateError('已达到最大上传次数上限');
      }
      final finalDest = await resolveUploadDestination(explicitLeafName);
      await _ensureShareDirectory(p.dirname(finalDest));
      final useBridge = await PrivFs.useBridgeForPath(finalDest);

      if (isAppend) {
        final curStat = await PrivFs.stat(finalDest);
        final curLen = curStat.isFile ? curStat.size : 0;
        if (expectedOffset != null && curLen != expectedOffset) {
          throw ArgumentError(
            'OFFSET_MISMATCH:$expectedOffset:$curLen',
          );
        }
        if (useBridge) {
          final chunkTmp = p.join(
            Directory.systemTemp.path,
            'mcp_app_${randomHex(8)}.part',
          );
          final sink = File(chunkTmp).openWrite();
          var chunkBytes = 0;
          return _MultipartFileSink(
            onChunk: (chunk) async {
              chunkBytes += chunk.length;
              sink.add(chunk);
            },
            onFinish: () async {
              await sink.flush();
              await sink.close();
              try {
                final existing = curStat.isFile
                    ? await PrivFs.readBytes(finalDest)
                    : Uint8List(0);
                final added = await File(chunkTmp).readAsBytes();
                final merged = Uint8List(existing.length + added.length);
                merged.setRange(0, existing.length, existing);
                merged.setRange(existing.length, merged.length, added);
                await PrivFs.writeBytes(finalDest, merged, createParents: true);
              } finally {
                try {
                  File(chunkTmp).deleteSync();
                } catch (_) {}
              }
              return _finalizeCompletedUpload(
                item: item,
                finalDest: finalDest,
                deltaBytes: chunkBytes,
                totalBytes: curLen + chunkBytes,
                computedSha256: null,
                expectedSha256: hasMoreChunks ? '' : expectedSha256,
                hasMoreChunks: hasMoreChunks,
                isAppend: true,
              );
            },
            onAbort: () async {
              try {
                await sink.close();
              } catch (_) {}
              try {
                File(chunkTmp).deleteSync();
              } catch (_) {}
            },
          );
        } else {
          final sink = File(finalDest).openWrite(mode: FileMode.append);
          var chunkBytes = 0;
          return _MultipartFileSink(
            onChunk: (chunk) async {
              chunkBytes += chunk.length;
              sink.add(chunk);
            },
            onFinish: () async {
              await sink.flush();
              await sink.close();
              if (expectedLen != null &&
                  expectedLen >= 0 &&
                  chunkBytes != expectedLen) {
                throw FormatException(
                  '分片流中断：预期 $expectedLen 字节，实际接收 $chunkBytes 字节',
                );
              }
              final totalLen = File(finalDest).lengthSync();
              return _finalizeCompletedUpload(
                item: item,
                finalDest: finalDest,
                deltaBytes: chunkBytes,
                totalBytes: totalLen,
                computedSha256: null,
                expectedSha256: hasMoreChunks ? '' : expectedSha256,
                hasMoreChunks: hasMoreChunks,
                isAppend: true,
              );
            },
            onAbort: () async {
              try {
                await sink.close();
              } catch (_) {}
            },
          );
        }
      }

      // Atomic `.part` upload with streaming SHA-256 verification
      final partPath = useBridge
          ? p.join(Directory.systemTemp.path, 'mcp_up_${randomHex(8)}.part')
          : p.join(p.dirname(finalDest), '.mcp_up_${randomHex(8)}.part');
      final outSink = File(partPath).openWrite();
      final digestOut = _SingleDigestSink();
      final hashSink = sha256.startChunkedConversion(digestOut);
      var writtenBytes = 0;

      Future<void> cleanupPart() async {
        try {
          await outSink.close();
        } catch (_) {}
        try {
          final pf = File(partPath);
          if (pf.existsSync()) pf.deleteSync();
        } catch (_) {}
      }

      return _MultipartFileSink(
        onChunk: (chunk) async {
          writtenBytes += chunk.length;
          hashSink.add(chunk);
          outSink.add(chunk);
        },
        onFinish: () async {
          await outSink.flush();
          await outSink.close();
          hashSink.close();
          final actualSha = digestOut.value?.toString() ?? '';

          if (expectedLen != null &&
              expectedLen >= 0 &&
              writtenBytes != expectedLen) {
            await cleanupPart();
            throw FormatException(
              '上传流未完整结束：预期 $expectedLen 字节，实际接收 $writtenBytes 字节',
            );
          }
          if (!hasMoreChunks &&
              expectedSha256.isNotEmpty &&
              !constantTimeEquals(actualSha.toLowerCase(), expectedSha256)) {
            await cleanupPart();
            throw StateError('SHA256_MISMATCH:$expectedSha256:$actualSha');
          }

          if (_undoStore != null && (await PrivFs.stat(finalDest)).isFile) {
            try {
              await _undoStore!.savePath(finalDest, 'share_upload(${item.id})');
            } catch (_) {}
          }

          await PrivFs.move(partPath, finalDest, overwrite: true);
          return _finalizeCompletedUpload(
            item: item,
            finalDest: finalDest,
            deltaBytes: writtenBytes,
            totalBytes: writtenBytes,
            computedSha256: actualSha,
            expectedSha256: '',
            hasMoreChunks: hasMoreChunks,
            isAppend: false,
          );
        },
        onAbort: cleanupPart,
      );
    }

    try {
      final contentType = (req.headers['content-type'] ?? '').trim();
      if (req.method == 'POST' &&
          contentType.toLowerCase().startsWith('multipart/form-data')) {
        final boundary = _extractMultipartBoundary(contentType);
        if (boundary == null) {
          return _uploadJsonResponse(400, {
            'ok': false,
            'error': 'multipart/form-data 缺少 boundary 参数',
          });
        }
        final uploadedFiles = await _streamMultipartUploads(
          bodyStream: req.read(),
          boundary: boundary,
          openFileSink: (partName) => openUploadSink(partName),
        );
        if (uploadedFiles.isEmpty) {
          return _uploadJsonResponse(400, {
            'ok': false,
            'error': '未在 multipart 表单中找到包含文件名的文件字段 (例如 -F "file=@demo.bin")',
          });
        }
        final first = uploadedFiles.first;
        return _uploadJsonResponse(
          200,
          {
            'ok': true,
            'filename': first['filename'],
            'saved_path': first['saved_path'],
            'relative_path': first['relative_path'],
            'bytes': first['bytes'],
            'sha256': first['sha256'],
            if (uploadedFiles.length > 1) 'files': uploadedFiles,
            if (item.remainingUploads != null)
              'remaining_uploads': item.remainingUploads,
          },
          extraHeaders: {
            'x-saved-filename': Uri.encodeComponent('${first['filename']}'),
            if ((first['sha256'] ?? '').toString().isNotEmpty)
              'x-sha256': '${first['sha256']}',
          },
        );
      }

      // Raw binary stream upload (PUT or raw POST)
      final rawName = req.url.queryParameters['filename'] ??
          req.headers['x-upload-filename'];
      final sink = await openUploadSink(
        rawName,
        expectedLen: req.contentLength,
      );
      try {
        await for (final chunk in req.read()) {
          if (chunk.isNotEmpty) {
            await sink.onChunk(
              chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
            );
          }
        }
        final res = await sink.onFinish();
        return _uploadJsonResponse(
          200,
          {
            'ok': true,
            ...res,
            if (item.remainingUploads != null)
              'remaining_uploads': item.remainingUploads,
          },
          extraHeaders: {
            'x-saved-filename': Uri.encodeComponent('${res['filename']}'),
            if ((res['sha256'] ?? '').toString().isNotEmpty)
              'x-sha256': '${res['sha256']}',
          },
        );
      } catch (_) {
        await sink.onAbort();
        rethrow;
      }
    } on ArgumentError catch (e) {
      final msg = e.message?.toString() ?? '$e';
      if (msg.startsWith('OFFSET_MISMATCH:')) {
        final parts = msg.split(':');
        return _uploadJsonResponse(409, {
          'ok': false,
          'error': '分片偏移量不匹配',
          'expected_offset': int.tryParse(parts[1]),
          'current_bytes': int.tryParse(parts[2]),
        });
      }
      return _uploadJsonResponse(400, {'ok': false, 'error': msg});
    } on FormatException catch (e) {
      return _uploadJsonResponse(400, {'ok': false, 'error': e.message});
    } on FileSystemException catch (e) {
      return _uploadJsonResponse(403, {'ok': false, 'error': e.message});
    } on StateError catch (e) {
      final msg = e.message;
      if (msg.startsWith('SHA256_MISMATCH:')) {
        final parts = msg.split(':');
        return _uploadJsonResponse(422, {
          'ok': false,
          'error': 'SHA-256 校验不一致，已丢弃损坏文件',
          'expected_sha256': parts[1],
          'actual_sha256': parts[2],
        });
      }
      return _uploadJsonResponse(410, {'ok': false, 'error': msg});
    } catch (e) {
      return _uploadJsonResponse(500, {'ok': false, 'error': '上传处理失败: $e'});
    }
  }

  Future<Map<String, dynamic>> _finalizeCompletedUpload({
    required ExposureItem item,
    required String finalDest,
    required int deltaBytes,
    required int totalBytes,
    required String? computedSha256,
    required String expectedSha256,
    required bool hasMoreChunks,
    required bool isAppend,
  }) async {
    var finalSha = computedSha256 ?? '';
    if (!hasMoreChunks && finalSha.isEmpty) {
      final digestOut = _SingleDigestSink();
      final hashSink = sha256.startChunkedConversion(digestOut);
      final readStream = await PrivFs.openRead(finalDest);
      await for (final blk in readStream) {
        hashSink.add(blk);
      }
      hashSink.close();
      finalSha = digestOut.value?.toString() ?? '';
      if (expectedSha256.isNotEmpty &&
          !constantTimeEquals(finalSha.toLowerCase(), expectedSha256)) {
        try {
          await PrivFs.delete(finalDest);
        } catch (_) {}
        throw StateError('SHA256_MISMATCH:$expectedSha256:$finalSha');
      }
    }

    item.bytesReceived += deltaBytes;
    if (!hasMoreChunks) {
      item.uploadCount++;
      if (item.isUploadExhausted) {
        Future<void>.delayed(const Duration(milliseconds: 600), () {
          if (_items.containsKey(item.id) && item.isUploadExhausted) {
            unawaited(closeExposure(item.id, reason: 'max_uploads'));
          }
        });
      }
      StructuredEventBus.instance.emit({
        'kind': 'ok',
        'badge': '快传收件',
        'level': 'INFO',
        'summary':
            '收到上传文件 ${p.basename(finalDest)} (${_formatHumanBytes(totalBytes)}) -> [${item.label}]',
      });
    }
    _persistState();

    final relPath = item.kind == 'folder'
        ? p.relative(finalDest, from: item.target).replaceAll(r'\', '/')
        : p.basename(finalDest);
    return {
      'filename': p.basename(finalDest),
      'saved_path': finalDest,
      'relative_path': relPath,
      'bytes': totalBytes,
      'chunk_bytes': deltaBytes,
      if (finalSha.isNotEmpty) 'sha256': finalSha,
      'partial': hasMoreChunks,
      'mode': isAppend ? 'append' : 'atomic',
    };
  }

  Response _renderPendingSingleFileUploadPage(
    ExposureItem item,
    String targetFileName, {
    ServerConfig? config,
  }) {
    final quotaNote = item.remainingUploads != null
        ? ' · 剩余可上传 ${item.remainingUploads} 次'
        : '';
    final html = '<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width,initial-scale=1">'
        '<title>${_htmlEscape(item.label)} · 文件上传槽</title>'
        '<style>${_buildShareCss(config)}</style></head><body class="page-body">'
        '<div class="shell preview-shell"><div class="head">'
        '<div class="head-titles">'
        '<div class="title">${_htmlEscape(item.label)}</div>'
        '<div class="meta-line">目标文件：${_htmlEscape(targetFileName)}$quotaNote · 支持大文件自动分片上传</div>'
        '</div><div class="btns">'
        '<button type="button" class="btn" onclick="navigator.clipboard&&navigator.clipboard.writeText(location.href)">复制链接</button>'
        '</div></div>'
        '<div class="dl-stage" id="dropStage">'
        '<input type="file" id="upIn" style="display:none" onchange="uploadSingle(this.files)">'
        '<div class="gate-ico"><svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="17 8 12 3 7 8"/><line x1="12" y1="3" x2="12" y2="15"/></svg></div>'
        '<div class="dl-name">等待上传 ${_htmlEscape(targetFileName)}</div>'
        '<div class="dl-sub" id="upSub">点击下方按钮选择文件，或直接将二进制文件拖拽到此页面</div>'
        '<button type="button" class="btn pri big" onclick="document.getElementById(\'upIn\').click()">'
        '<span class="btn-spin" id="upSpin" style="display:none"></span>'
        '<span id="upTxt">选择文件上传</span></button>'
        '</div></div>'
        '<script>'
        '$_browserChunkedUploadJsHelper'
        'async function uploadSingle(fl){if(!fl||!fl.length)return;var s=document.getElementById("upSpin"),t=document.getElementById("upTxt"),sub=document.getElementById("upSub");if(s)s.style.display="inline-block";try{var res=await sendFileWithAutoChunk(fl[0],function(pct){if(t)t.textContent="上传中 "+pct+"%...";});if(res&&res.remaining_uploads===0){if(s)s.style.display="none";if(t)t.textContent="✓ 上传已完成";if(sub)sub.textContent="文件已校验落盘（SHA-256: "+((res.sha256||"").slice(0,12))+"…），单次上传通道已自动收起。";return;}location.reload();}catch(e){if(s)s.style.display="none";if(t)t.textContent="选择文件上传";alert("上传失败: "+(e.message||e));}}'
        'document.body.addEventListener("dragover",function(e){e.preventDefault();});'
        'document.body.addEventListener("drop",function(e){e.preventDefault();if(e.dataTransfer&&e.dataTransfer.files)uploadSingle(e.dataTransfer.files);});'
        '</script></body></html>';
    final bytes = utf8.encode(html);
    item.bytesSent += bytes.length;
    return Response.ok(
      bytes,
      headers: const {
        'content-type': 'text/html; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  }

  /// Mode 2: Folder Directory Explorer -> Subfolder Navigation -> Click File = Unified Single-File Preview!
  Future<Response> _serveFolderExplorer(
    Request req,
    ExposureItem item,
    List<String> subSegments, {
    required ServerConfig config,
  }) async {
    final relParts = subSegments.where((s) => s.isNotEmpty).toList();
    final safePath = await _resolveSafeSharePath(
      item.target,
      relParts,
      config: config,
    );
    if (safePath == null) {
      return Response.forbidden('Forbidden path or symlink traversal.');
    }

    final candStat = await PrivFs.stat(safePath);
    if (candStat.isDirectory) {
      final rawReqPath = req.requestedUri.path;
      if (!rawReqPath.endsWith('/')) {
        final q = req.requestedUri.hasQuery ? '?${req.requestedUri.query}' : '';
        return Response.found('$rawReqPath/$q');
      }
      if (req.url.queryParameters['zip'] == '1') {
        if (!_consumeDownloadQuotaOrReject(item, req)) {
          return Response.notFound(
            _renderExpiredHtml(),
            headers: const {'content-type': 'text/html; charset=utf-8'},
          );
        }
        return _serveDirectoryAsZip(item, safePath, relParts, config: config);
      }
      return _renderDirectoryListing(item, safePath, relParts, config: config);
    }

    if (!candStat.isFile) {
      return Response.notFound('File not found.');
    }

    final forceDownload = req.url.queryParameters['download'] == '1';
    final wantRaw = req.url.queryParameters['raw'] == '1' ||
        forceDownload ||
        !(req.headers['accept'] ?? '').contains('text/html');

    if (!wantRaw) {
      final encodedRel = relParts.map(Uri.encodeComponent).join('/');
      final baseFileHref = '/share/${item.id}/$encodedRel';
      final parentParts =
          relParts.length <= 1 ? const <String>[] : relParts.sublist(0, relParts.length - 1);
      final parentHref = parentParts.isEmpty
          ? '/share/${item.id}/'
          : '/share/${item.id}/${parentParts.map(Uri.encodeComponent).join('/')}/';
      final parentLabel = parentParts.isEmpty ? '全部文件' : parentParts.last;

      // Build clickable breadcrumb bar & previous/next sibling file navigation
      final crumbs = StringBuffer('<a href="/share/${item.id}/">全部文件</a>');
      for (var i = 0; i < parentParts.length; i++) {
        final h =
            '/share/${item.id}/${parentParts.sublist(0, i + 1).map(Uri.encodeComponent).join('/')}/';
        crumbs.write(
          ' <span class="sep">/</span> <a href="$h">${_htmlEscape(parentParts[i])}</a>',
        );
      }
      crumbs.write(
        ' <span class="sep">/</span> <span>${_htmlEscape(p.basename(safePath))}</span>',
      );

      String? prevHref;
      String? prevName;
      String? nextHref;
      String? nextName;
      String? siblingPosLabel;
      try {
        final parentDir = p.dirname(safePath);
        final rawSiblings = await PrivFs.listDir(parentDir);
        final fileSiblings = rawSiblings
            .where((e) =>
                !e.isDirectory &&
                !e.name.startsWith('.') &&
                !_isSensitiveShareFile(p.join(parentDir, e.name), config: config))
            .toList()
          ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
        final curName = p.basename(safePath);
        final curIdx = fileSiblings.indexWhere((e) => e.name == curName);
        if (curIdx >= 0 && fileSiblings.length > 1) {
          siblingPosLabel = '${curIdx + 1} / ${fileSiblings.length}';
          final prefixHref = parentHref;
          if (curIdx > 0) {
            prevName = fileSiblings[curIdx - 1].name;
            prevHref = '$prefixHref${Uri.encodeComponent(prevName)}';
          }
          if (curIdx + 1 < fileSiblings.length) {
            nextName = fileSiblings[curIdx + 1].name;
            nextHref = '$prefixHref${Uri.encodeComponent(nextName)}';
          }
        }
      } catch (_) {}

      return _renderUnifiedSingleFilePage(
        item: item,
        filePath: safePath,
        displayTitle: p.basename(safePath),
        rawHref: '$baseFileHref?raw=1',
        dlHref: '$baseFileHref?download=1',
        backToFolderHref: parentHref,
        backToFolderLabel: parentLabel,
        breadcrumbHtml: crumbs.toString(),
        prevFileHref: prevHref,
        prevFileName: prevName,
        nextFileHref: nextHref,
        nextFileName: nextName,
        siblingPosLabel: siblingPosLabel,
      );
    }

    if (!_consumeDownloadQuotaOrReject(item, req)) {
      return Response.notFound(
        _renderExpiredHtml(),
        headers: const {'content-type': 'text/html; charset=utf-8'},
      );
    }

    return _streamFileWithRange(
      req,
      item,
      safePath,
      forceDownload: forceDownload,
    );
  }

  /// Mode 3: Static Website / Single-Page HTML Share (renders website directly, never exposes directory list)
  Future<Response> _serveStaticWebsite(
    Request req,
    ExposureItem item,
    List<String> subSegments, {
    required ServerConfig config,
  }) async {
    final relParts = subSegments.where((s) => s.isNotEmpty).toList();

    // Case 3A: Single `.html` file shared as a live webpage (+ safe sibling asset resolution)
    if (!item.targetIsDirectory) {
      if (relParts.isEmpty) {
        return _streamFileWithRange(req, item, item.target);
      }
      final parentRoot = p.dirname(item.target);
      final assetPath = await _resolveSafeSharePath(
        parentRoot,
        relParts,
        config: config,
      );
      if (assetPath == null || assetPath == p.canonicalize(parentRoot)) {
        return Response.forbidden('Forbidden asset path.');
      }
      final assetStat = await PrivFs.stat(assetPath);
      if (assetStat.isFile) {
        return _streamFileWithRange(req, item, assetPath);
      }
      return Response.notFound('Static asset not found.');
    }

    // Case 3B: Website Directory (`index.html` + static assets + optional SPA fallback)
    final safePath = await _resolveSafeSharePath(
      item.target,
      relParts,
      config: config,
      allowMissingLeaf: item.spa,
    );
    if (safePath == null) {
      return Response.forbidden('Forbidden path or symlink traversal.');
    }

    final candStat = await PrivFs.stat(safePath);
    if (candStat.isDirectory) {
      for (final idxName in const ['index.html', 'index.htm']) {
        final idxSafe = await _resolveSafeSharePath(
          safePath,
          [idxName],
          config: config,
        );
        if (idxSafe != null && (await PrivFs.stat(idxSafe)).isFile) {
          return _streamFileWithRange(req, item, idxSafe);
        }
      }
      if (item.spa) {
        final spaIndex = await _resolveSafeSharePath(
          item.target,
          const ['index.html'],
          config: config,
        );
        if (spaIndex != null && (await PrivFs.stat(spaIndex)).isFile) {
          return _streamFileWithRange(req, item, spaIndex);
        }
      }
      return Response.notFound(
        '<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width,initial-scale=1">'
        '<title>未找到网页入口 index.html</title>'
        '<style>$_shareArchitecturalCss</style></head>'
        '<body class="center-body"><div class="gate-card">'
        '<div class="gate-ico"><svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="12" cy="12" r="9"/><path d="M3.6 9h16.8M3.6 15h16.8M12 3a14.5 14.5 0 0 0 0 18M12 3a14.5 14.5 0 0 1 0 18"/></svg></div>'
        '<h2>未找到网页入口 index.html</h2>'
        '<p>当前为「静态网页」分享模式（不会直接暴露目录列表）。如需浏览与下载子目录文件，请在控制台切换为「文件夹」模式。</p>'
        '</div></body></html>',
        headers: const {'content-type': 'text/html; charset=utf-8'},
      );
    }

    if (!candStat.exists && item.spa) {
      final spaIndex = await _resolveSafeSharePath(
        item.target,
        const ['index.html'],
        config: config,
      );
      if (spaIndex != null && (await PrivFs.stat(spaIndex)).isFile) {
        return _streamFileWithRange(req, item, spaIndex);
      }
    }

    if (!candStat.isFile) {
      return Response.notFound('File not found.');
    }

    return _streamFileWithRange(req, item, safePath);
  }

  /// Streams a folder as a standard `.zip` archive in 64KB chunks without
  /// loading file contents into heap memory.
  Future<Response> _serveDirectoryAsZip(
    ExposureItem item,
    String dirPath,
    List<String> relParts, {
    required ServerConfig config,
  }) async {
    final filesToPack = <({String fullPath, String relPath, DateTime modified})>[];
    var accumulatedBytes = 0;
    const maxZipBytes = 512 * 1024 * 1024; // 512 MB streaming cap
    final useBridge = await PrivFs.useBridgeForPath(dirPath);
    final rootReal = !useBridge
        ? Directory(dirPath).resolveSymbolicLinksSync()
        : p.normalize(p.absolute(dirPath));

    Future<void> walk(String currentDir, String relPrefix) async {
      final entries = await PrivFs.listDir(currentDir);
      entries.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      for (final e in entries) {
        if (e.name.startsWith('.') || defaultIgnoreDirs.contains(e.name)) {
          continue;
        }
        final full = p.join(currentDir, e.name);
        if (!useBridge) {
          final linkType = FileSystemEntity.typeSync(full, followLinks: false);
          if (linkType == FileSystemEntityType.link) {
            try {
              final resolved = e.isDirectory
                  ? Directory(full).resolveSymbolicLinksSync()
                  : File(full).resolveSymbolicLinksSync();
              if (!isWithin(resolved, rootReal)) continue;
            } catch (_) {
              continue;
            }
          }
        }
        if (_isSensitiveShareFile(full, config: config)) continue;
        final nextRel = relPrefix.isEmpty ? e.name : '$relPrefix/${e.name}';
        if (e.isDirectory) {
          await walk(full, nextRel);
        } else {
          if (accumulatedBytes + e.size > maxZipBytes) continue;
          accumulatedBytes += e.size;
          final st = await PrivFs.stat(full);
          if (st.isFile) {
            filesToPack.add((
              fullPath: full,
              relPath: nextRel,
              modified: st.modified,
            ));
          }
        }
      }
    }

    await walk(dirPath, '');
    final zipName = relParts.isEmpty ? item.label : relParts.last;
    final encodedZip = Uri.encodeComponent('$zipName.zip');
    final bodyStream = _streamPkZipEntries(
      filesToPack,
      onBytesEmitted: (delta) {
        item.bytesSent += delta;
      },
    );

    return Response.ok(
      bodyStream,
      headers: {
        'content-type': 'application/zip',
        'content-disposition': "attachment; filename*=UTF-8''$encodedZip",
        'cache-control': 'no-store',
      },
      context: const {'shelf.io.buffer_output': false},
    );
  }

  Future<Response> _renderDirectoryListing(
    ExposureItem item,
    String dirPath,
    List<String> relParts, {
    required ServerConfig config,
  }) async {
    final rawEntries = await PrivFs.listDir(dirPath);
    final useBridge = await PrivFs.useBridgeForPath(item.target);
    final rootReal = !useBridge
        ? Directory(item.target).resolveSymbolicLinksSync()
        : p.normalize(p.absolute(item.target));

    final entries = rawEntries.where((e) {
      if (e.name.startsWith('.')) return false;
      final full = p.join(dirPath, e.name);
      if (_isSensitiveShareFile(full, config: config)) return false;
      if (!useBridge) {
        final t = FileSystemEntity.typeSync(full, followLinks: false);
        if (t == FileSystemEntityType.link) {
          try {
            final targetType = FileSystemEntity.typeSync(full, followLinks: true);
            if (targetType == FileSystemEntityType.notFound) return false;
            final resolved = targetType == FileSystemEntityType.directory
                ? Directory(full).resolveSymbolicLinksSync()
                : File(full).resolveSymbolicLinksSync();
            if (!isWithin(resolved, rootReal) ||
                _isSensitiveShareFile(resolved, config: config)) {
              return false;
            }
          } catch (_) {
            return false;
          }
        }
      }
      return true;
    }).toList()
      ..sort((a, b) {
        if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });

    final crumbs = StringBuffer(
      '<a href="/share/${item.id}/">全部文件</a>',
    );
    for (var i = 0; i < relParts.length; i++) {
      final href =
          '/share/${item.id}/${relParts.sublist(0, i + 1).map(Uri.encodeComponent).join('/')}/';
      crumbs.write(
        ' <span class="sep">/</span> <a href="$href">${_htmlEscape(relParts[i])}</a>',
      );
    }

    final rows = StringBuffer();
    if (relParts.isNotEmpty) {
      rows.writeln(
        '<a class="item" data-name=".." href="../">'
        '<span class="left"><span class="ico is-dir"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M9 14L4 9l5-5"/><path d="M20 20v-7a4 4 0 0 0-4-4H4"/></svg></span><span class="nm">返回上一级目录</span></span>'
        '<span class="meta">上级</span></a>',
      );
    }
    for (final e in entries) {
      final slash = e.isDirectory ? '/' : '';
      final href = '${Uri.encodeComponent(e.name)}$slash';
      final extLower = p.extension(e.name).toLowerCase();
      final isMedia = _isVideoExt(extLower) || _isAudioExt(extLower) || _isImageExt(extLower);
      final svgIco = e.isDirectory
          ? '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z"/></svg>'
          : (isMedia
              ? '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="4" width="18" height="16" rx="2.5"/><polygon points="10 9 15 12 10 15 10 9"/></svg>'
              : '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><polyline points="14 2 14 8 20 8"/></svg>');
      final meta = e.isDirectory
          ? '子目录 ›'
          : '${_formatHumanBytes(e.size)} · 预览 ›';
      rows.writeln(
        '<a class="item" data-name="${_htmlEscape(e.name.toLowerCase())}" href="$href">'
        '<span class="left"><span class="ico ${e.isDirectory ? 'is-dir' : ''}">$svgIco</span><span class="nm">${_htmlEscape(e.name)}$slash</span></span>'
        '<span class="meta">$meta</span></a>',
      );
    }

    final uploadControls = item.allowUpload
        ? '<input type="file" id="upIn" multiple style="display:none" onchange="uploadFiles(this.files)">'
            '<button type="button" class="btn" id="upBtn" onclick="document.getElementById(\'upIn\').click()">'
            '<span class="btn-spin" id="upSpin" style="display:none"></span>'
            '<span id="upTxt">上传文件</span></button>'
        : '';
    final uploadScript = item.allowUpload
        ? '$_browserChunkedUploadJsHelper'
            'async function uploadFiles(fl){if(!fl||!fl.length)return;var s=document.getElementById("upSpin"),t=document.getElementById("upTxt");if(s)s.style.display="inline-block";try{var last=null;for(var i=0;i<fl.length;i++){var f=fl[i];last=await sendFileWithAutoChunk(f,function(pct){if(t)t.textContent="上传中 ("+(i+1)+"/"+fl.length+" · "+pct+"%)...";});if(last&&last.remaining_uploads===0)break;}if(last&&last.remaining_uploads===0){if(s)s.style.display="none";if(t)t.textContent="✓ 上传已完成 (通道已收起)";return;}location.reload();}catch(e){if(s)s.style.display="none";if(t)t.textContent="上传文件";alert("上传失败: "+(e.message||e));}}'
            'document.body.addEventListener("dragover",function(e){e.preventDefault();});'
            'document.body.addEventListener("drop",function(e){e.preventDefault();if(e.dataTransfer&&e.dataTransfer.files)uploadFiles(e.dataTransfer.files);});'
        : '';

    final html = '<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width,initial-scale=1">'
        '<title>${_htmlEscape(item.label)} · 文件夹分享</title>'
        '<style>${_buildShareCss(config)}</style></head><body class="page-body">'
        '<div class="shell">'
        '<div class="head">'
        '<div class="head-titles">'
        '<div class="title-row"><h1>${_htmlEscape(item.label)}</h1><span class="badge">${entries.length} 项</span>${item.allowUpload ? '<span class="badge" style="color:var(--accent)">支持拖拽上传</span>' : ''}</div>'
        '<div class="crumbs">$crumbs</div>'
        '</div>'
        '<div class="tools">'
        '<input class="search-in" id="q" type="search" placeholder="筛选文件 (按 / 聚焦)..." oninput="flt(this.value)">'
        '$uploadControls'
        '<a class="btn pri" id="zipBtn" href="?zip=1" onclick="startZip(this)">'
        '<span class="btn-spin" id="zipSpin" style="display:none"></span>'
        '<span id="zipTxt">打包下载 (.zip)</span></a>'
        '</div></div>'
        '<div class="list-group" id="lst">${entries.isEmpty && relParts.isEmpty ? '<div class="empty">${item.allowUpload ? "文件夹为空，可直接点击右上角「上传文件」或拖入文件" : "这个文件夹目前是空的"}</div>' : rows.toString()}</div>'
        '</div>'
        '<script>'
        'function flt(v){v=v.toLowerCase().trim();document.querySelectorAll(".item").forEach(el=>{const n=el.getAttribute("data-name")||"";el.style.display=(!v||n===".."||n.includes(v))?"flex":"none";});}'
        'function startZip(el){var s=document.getElementById("zipSpin"),t=document.getElementById("zipTxt");if(s)s.style.display="inline-block";if(t)t.textContent="正在流式打包...";setTimeout(function(){if(s)s.style.display="none";if(t)t.textContent="打包下载 (.zip)";},5000);}'
        'document.addEventListener("keydown",function(e){if(e.key==="/"&&document.activeElement!==document.getElementById("q")){e.preventDefault();document.getElementById("q").focus();}});'
        '$uploadScript'
        '</script>'
        '</body></html>';
    final bytes = utf8.encode(html);
    item.bytesSent += bytes.length;
    return Response.ok(
      bytes,
      headers: const {
        'content-type': 'text/html; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  }

  /// Unified Single-File Preview Page shared by BOTH Mode 1 (Single File Share)
  /// AND clicking any file inside Mode 2 (Folder Explorer Share)!
  Future<Response> _renderUnifiedSingleFilePage({
    required ExposureItem item,
    required String filePath,
    required String displayTitle,
    required String rawHref,
    required String dlHref,
    required String? backToFolderHref,
    String? backToFolderLabel,
    String? breadcrumbHtml,
    String? prevFileHref,
    String? prevFileName,
    String? nextFileHref,
    String? nextFileName,
    String? siblingPosLabel,
    ServerConfig? config,
  }) async {
    final fileName = p.basename(filePath);
    final ext = p.extension(fileName).toLowerCase();
    final stat = await PrivFs.stat(filePath);
    final sizeHuman = _formatHumanBytes(stat.size);

    String stageHtml;
    String extraCodeJs = '';
    if (_isVideoExt(ext)) {
      stageHtml = '<div class="media-stage" id="mStage">'
          '<div class="stage-loader" id="sLoad"><span class="ring-spin"></span><span>正在缓冲流媒体预览...</span></div>'
          '<video controls playsinline preload="metadata" src="$rawHref" onloadeddata="hideLoad()" oncanplay="hideLoad()" onerror="hideLoad()"></video>'
          '</div>';
    } else if (_isAudioExt(ext)) {
      stageHtml =
          '<div class="pad-box"><audio controls preload="metadata" src="$rawHref"></audio></div>';
    } else if (_isImageExt(ext)) {
      stageHtml = '<div class="media-stage img-box" id="mStage">'
          '<div class="stage-loader" id="sLoad"><span class="ring-spin"></span><span>正在加载高清图像...</span></div>'
          '<img src="$rawHref" alt="${_htmlEscape(fileName)}" onload="hideLoad()" onerror="hideLoad()">'
          '</div>';
    } else if (_isPdfExt(ext)) {
      stageHtml = '<div class="media-stage" id="mStage">'
          '<div class="stage-loader" id="sLoad"><span class="ring-spin"></span><span>正在初始化文档视图...</span></div>'
          '<iframe class="pdf-frame" src="$rawHref" title="${_htmlEscape(fileName)}" onload="hideLoad()"></iframe>'
          '</div>';
    } else if (_isTextPreviewExt(ext) && stat.size <= 131072) {
      String snippet = '';
      try {
        final rawBytes = await PrivFs.readBytes(filePath);
        snippet = utf8.decode(rawBytes, allowMalformed: true);
      } catch (_) {}
      final normLines = snippet.replaceAll('\r\n', '\n').split('\n');
      final codeRows = StringBuffer();
      for (var i = 0; i < normLines.length; i++) {
        codeRows.write(
          '<div class="c-row"><span class="c-ln">${i + 1}</span><span class="c-tx">${_htmlEscape(normLines[i])}</span></div>',
        );
      }
      stageHtml = '<div class="code-sheet">'
          '<div class="code-head">'
          '<span>代码与文本预览 · ${normLines.length} 行</span>'
          '<div class="btns">'
          '<button type="button" class="chip-btn" id="wrapBtn" onclick="toggleWrap()">左右滑动</button>'
          '<button type="button" class="chip-btn" onclick="copyCode(this)">复制内容</button>'
          '</div></div>'
          '<div class="code-scroll"><div class="code-tbl" id="codeTbl">$codeRows</div></div>'
          '<textarea id="rawCodeBuf" style="display:none">${_htmlEscape(snippet)}</textarea>'
          '</div>';
      extraCodeJs =
          'function toggleWrap(){var t=document.getElementById("codeTbl"),b=document.getElementById("wrapBtn");if(!t)return;var w=t.classList.toggle("is-wrap");if(b)b.textContent=w?"自动换行：开":"左右滑动";}'
          'function copyCode(btn){var el=document.getElementById("rawCodeBuf");if(!el||!navigator.clipboard)return;navigator.clipboard.writeText(el.value).then(function(){var old=btn.textContent;btn.textContent="已复制";setTimeout(function(){btn.textContent=old;},1600);});}';
    } else {
      stageHtml = '<div class="dl-stage">'
          '<div class="gate-ico"><svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/></svg></div>'
          '<div class="dl-name">${_htmlEscape(fileName)}</div>'
          '<div class="dl-sub">文件大小 $sizeHuman · 支持多线程与断点续传直下</div>'
          '<a class="btn pri big" href="$dlHref">直接下载文件 ($sizeHuman)</a>'
          '</div>';
    }

    final backLabel = (backToFolderLabel != null &&
            backToFolderLabel.isNotEmpty &&
            backToFolderLabel != '全部文件')
        ? '← 返回所在文件夹 (${_htmlEscape(backToFolderLabel)})'
        : '← 返回所在文件夹';
    final backLink = backToFolderHref != null
        ? '<a class="btn ghost" href="$backToFolderHref">$backLabel</a>'
        : '';

    final crumbBar = breadcrumbHtml != null
        ? '<div class="crumbs">$breadcrumbHtml</div>'
        : '';

    final siblingNav = (prevFileHref != null || nextFileHref != null)
        ? '<div class="sib-bar">'
            '<div>${prevFileHref != null ? '<a class="sib-btn" id="prevLink" href="$prevFileHref" title="${_htmlEscape(prevFileName ?? '')}">← 上一文件: ${_htmlEscape(prevFileName ?? '')}</a>' : '<span class="sib-muted">已是第一个文件</span>'}</div>'
            '${siblingPosLabel != null ? '<div class="sib-pos">$siblingPosLabel</div>' : ''}'
            '<div>${nextFileHref != null ? '<a class="sib-btn" id="nextLink" href="$nextFileHref" title="${_htmlEscape(nextFileName ?? '')}">下一文件: ${_htmlEscape(nextFileName ?? '')} →</a>' : '<span class="sib-muted">已是最后一个文件</span>'}</div>'
            '</div>'
        : '';

    final keyNavScript = (prevFileHref != null || nextFileHref != null)
        ? '<script>document.addEventListener("keydown",function(e){if(e.target&&(e.target.tagName==="INPUT"||e.target.tagName==="VIDEO"||e.target.tagName==="AUDIO"))return;if(e.key==="ArrowLeft"){var p=document.getElementById("prevLink");if(p)p.click();}else if(e.key==="ArrowRight"){var n=document.getElementById("nextLink");if(n)n.click();}});</script>'
        : '';

    final quotaMeta = item.remainingDownloads != null
        ? ' · 剩余可下载 ${item.remainingDownloads} 次'
        : '';
    final allowSingleReplace =
        item.kind == 'file' && item.allowUpload && backToFolderHref == null;
    final replaceBtnHtml = allowSingleReplace
        ? '<input type="file" id="repIn" style="display:none" onchange="replaceSingle(this.files)">'
            '<button type="button" class="btn" onclick="document.getElementById(\'repIn\').click()">'
            '<span class="btn-spin" id="repSpin" style="display:none"></span>'
            '<span id="repTxt">上传替换</span></button>'
        : '';
    final replaceJs = allowSingleReplace
        ? '$_browserChunkedUploadJsHelper'
            'async function replaceSingle(fl){if(!fl||!fl.length)return;var s=document.getElementById("repSpin"),t=document.getElementById("repTxt");if(s)s.style.display="inline-block";try{var res=await sendFileWithAutoChunk(fl[0],function(pct){if(t)t.textContent="上传 "+pct+"%...";});if(res&&res.remaining_uploads===0){if(s)s.style.display="none";if(t)t.textContent="✓ 已替换 (通道已收起)";return;}location.reload();}catch(e){if(s)s.style.display="none";if(t)t.textContent="上传替换";alert("上传失败: "+(e.message||e));}}'
            'document.body.addEventListener("dragover",function(e){e.preventDefault();});'
            'document.body.addEventListener("drop",function(e){e.preventDefault();if(e.dataTransfer&&e.dataTransfer.files)replaceSingle(e.dataTransfer.files);});'
        : '';

    final html = '<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width,initial-scale=1">'
        '<title>${_htmlEscape(displayTitle)} · 在线预览</title>'
        '<style>${_buildShareCss(config)}</style></head><body class="page-body">'
        '<div class="shell preview-shell">$crumbBar<div class="head">'
        '<div class="head-titles">'
        '<div class="title">${_htmlEscape(displayTitle)}</div>'
        '<div class="meta-line">${_htmlEscape(fileName)} · $sizeHuman$quotaMeta${allowSingleReplace ? " · 支持拖拽上传替换" : ""}</div>'
        '</div><div class="btns">$backLink'
        '$replaceBtnHtml'
        '<button type="button" class="btn" onclick="copyShareUrl(this)">复制链接</button>'
        '<a class="btn" href="$rawHref" target="_blank">原始直链</a>'
        '<a class="btn pri" href="$dlHref">下载文件</a>'
        '</div></div>$stageHtml$siblingNav</div>'
        '<script>'
        'function hideLoad(){var l=document.getElementById("sLoad");if(l){l.style.opacity="0";setTimeout(function(){if(l.parentNode)l.remove();},220);}}'
        'setTimeout(hideLoad,3500);'
        'function copyShareUrl(b){if(!navigator.clipboard)return;navigator.clipboard.writeText(location.href).then(function(){var t=b.textContent;b.textContent="已复制链接";setTimeout(function(){b.textContent=t;},1600);});}'
        '$extraCodeJs'
        '$replaceJs'
        '</script>'
        '$keyNavScript</body></html>';

    final bytes = utf8.encode(html);
    item.bytesSent += bytes.length;
    return Response.ok(
      bytes,
      headers: const {
        'content-type': 'text/html; charset=utf-8',
        'cache-control': 'no-store',
      },
    );
  }

  Future<Response> _streamFileWithRange(
    Request req,
    ExposureItem item,
    String filePath, {
    bool forceDownload = false,
  }) async {
    final mime = _guessMimeType(filePath);
    final fileName = p.basename(filePath);
    final encodedName = Uri.encodeComponent(fileName);
    final dispType = forceDownload ? 'attachment' : 'inline';

    final stat = await PrivFs.stat(filePath);
    if (!stat.isFile) {
      return Response.notFound('File not found.');
    }
    final totalLen = stat.size;

    final baseHeaders = <String, String>{
      'content-type': mime,
      'accept-ranges': 'bytes',
      'content-disposition': "$dispType; filename*=UTF-8''$encodedName",
      'access-control-allow-origin': '*',
    };

    if (req.method == 'HEAD') {
      return Response.ok(
        const <int>[],
        headers: {...baseHeaders, 'content-length': '$totalLen'},
      );
    }

    final rangeHdr = req.headers['range'];
    if (rangeHdr != null && rangeHdr.startsWith('bytes=') && totalLen > 0) {
      final spec = rangeHdr.substring(6).split(',').first.trim();
      final dash = spec.indexOf('-');
      if (dash >= 0) {
        final startStr = spec.substring(0, dash).trim();
        final endStr = spec.substring(dash + 1).trim();
        int start;
        int end;
        if (startStr.isEmpty) {
          final suffixLen = int.tryParse(endStr) ?? 0;
          start = (totalLen - suffixLen).clamp(0, totalLen - 1);
          end = totalLen - 1;
        } else {
          start = int.tryParse(startStr) ?? 0;
          end = endStr.isEmpty
              ? totalLen - 1
              : (int.tryParse(endStr) ?? (totalLen - 1));
        }

        if (start < 0 || start >= totalLen || end < start) {
          return Response(
            416,
            headers: {...baseHeaders, 'content-range': 'bytes */$totalLen'},
          );
        }
        if (end >= totalLen) end = totalLen - 1;
        final chunkLen = end - start + 1;
        item.bytesSent += chunkLen;

        final rangeStream = await PrivFs.openRead(filePath, start, end + 1);
        return Response(
          206,
          body: rangeStream,
          headers: {
            ...baseHeaders,
            'content-range': 'bytes $start-$end/$totalLen',
            'content-length': '$chunkLen',
          },
          context: const {'shelf.io.buffer_output': false},
        );
      }
    }

    item.bytesSent += totalLen;
    final fullStream = await PrivFs.openRead(filePath);
    return Response.ok(
      fullStream,
      headers: {...baseHeaders, 'content-length': '$totalLen'},
      context: const {'shelf.io.buffer_output': false},
    );
  }

  /// Mode 4: Reverse proxy local port (`127.0.0.1:<port>`) with full-duplex
  /// WebSocket upgrade tunneling (supporting Vite/Next.js HMR, Gradio, Jupyter)
  /// and unbuffered SSE streaming.
  Future<Response> _proxyLocalPort(
    Request req,
    ExposureItem item,
    List<String> subSegments,
  ) async {
    final port = item.targetPort!;
    final subPath = '/${subSegments.join('/')}';
    final query = req.requestedUri.hasQuery ? '?${req.requestedUri.query}' : '';
    final targetPathAndQuery = '$subPath$query';

    // Full-duplex WebSocket / protocol Upgrade tunneling via raw TCP socket
    final upgradeHeader = (req.headers['upgrade'] ?? '').trim();
    final connHeader = (req.headers['connection'] ?? '').toLowerCase();
    final isWsUpgrade = upgradeHeader.toLowerCase() == 'websocket' ||
        (upgradeHeader.isNotEmpty && connHeader.contains('upgrade'));

    if (isWsUpgrade && req.canHijack) {
      // Connect upstream BEFORE hijacking so we can still return a friendly 502 if closed
      Socket upstream;
      try {
        upstream = await Socket.connect(
          InternetAddress.loopbackIPv4,
          port,
          timeout: const Duration(seconds: 5),
        );
        upstream.setOption(SocketOption.tcpNoDelay, true);
      } catch (e) {
        return Response(
          502,
          body: '无法建立本地端口 WebSocket 连接 127.0.0.1:$port ($e)',
          headers: const {'content-type': 'text/plain; charset=utf-8'},
        );
      }

      // NOTE: req.hijack throws HijackException intentionally for shelf_io!
      req.hijack((StreamChannel<List<int>> clientChannel) {
        final reqBuf = StringBuffer()
          ..write('${req.method} $targetPathAndQuery HTTP/1.1\r\n')
          ..write('Host: 127.0.0.1:$port\r\n');
        req.headers.forEach((k, v) {
          final lower = k.toLowerCase();
          if (lower == 'host') return;
          reqBuf.write('$k: $v\r\n');
        });
        reqBuf.write('X-Forwarded-Prefix: /share/${item.id}\r\n\r\n');
        upstream.add(utf8.encode(reqBuf.toString()));

        var closedBoth = false;
        void tearDown() {
          if (closedBoth) return;
          closedBoth = true;
          try {
            upstream.destroy();
          } catch (_) {}
          try {
            clientChannel.sink.close();
          } catch (_) {}
        }

        clientChannel.stream.listen(
          (chunk) {
            try {
              upstream.add(chunk);
            } catch (_) {
              tearDown();
            }
          },
          onDone: tearDown,
          onError: (_) => tearDown(),
          cancelOnError: true,
        );

        upstream.listen(
          (chunk) {
            item.bytesSent += chunk.length;
            try {
              clientChannel.sink.add(chunk);
            } catch (_) {
              tearDown();
            }
          },
          onDone: tearDown,
          onError: (_) => tearDown(),
          cancelOnError: true,
        );
      });
    }

    final upstreamUri = Uri.parse('http://127.0.0.1:$port$targetPathAndQuery');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..findProxy = (_) => 'DIRECT';
    try {
      final upReq = await client.openUrl(req.method, upstreamUri);
      upReq.followRedirects = false;
      req.headers.forEach((k, v) {
        final lower = k.toLowerCase();
        if (lower == 'host' ||
            lower == 'connection' ||
            lower == 'content-length' ||
            lower == 'transfer-encoding') {
          return;
        }
        upReq.headers.set(k, v);
      });
      final origHost = req.headers['host'] ?? '';
      if (origHost.isNotEmpty) {
        upReq.headers.set('x-forwarded-host', origHost);
      }
      upReq.headers.set(
        'x-forwarded-proto',
        req.requestedUri.scheme.isNotEmpty ? req.requestedUri.scheme : 'http',
      );
      upReq.headers.set('x-forwarded-prefix', '/share/${item.id}');

      if (req.method != 'GET' && req.method != 'HEAD') {
        await upReq.addStream(req.read());
      }
      final upRes = await upReq.close();

      final outHeaders = <String, String>{};
      upRes.headers.forEach((name, values) {
        final lower = name.toLowerCase();
        if (lower == 'transfer-encoding' || lower == 'connection') return;
        outHeaders[name] = values.join(', ');
      });

      final controller = StreamController<List<int>>();
      upRes.listen(
        (chunk) {
          item.bytesSent += chunk.length;
          controller.add(chunk);
        },
        onDone: () {
          controller.close();
          client.close(force: false);
        },
        onError: (Object e) {
          controller.addError(e);
          controller.close();
          client.close(force: true);
        },
        cancelOnError: true,
      );

      return Response(
        upRes.statusCode,
        body: controller.stream,
        headers: outHeaders,
        context: const {'shelf.io.buffer_output': false},
      );
    } catch (e) {
      client.close(force: true);
      if ((req.headers['accept'] ?? '').contains('text/html')) {
        return Response(
          502,
          body: '<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">'
              '<meta name="viewport" content="width=device-width,initial-scale=1">'
              '<meta http-equiv="refresh" content="6">'
              '<title>等待端口 :$port 就绪</title>'
              '<style>$_shareArchitecturalCss</style></head>'
              '<body class="center-body"><div class="gate-card">'
              '<div class="radar-wrap"><span class="radar-ping"></span><div class="gate-ico"><span class="ring-spin"></span></div></div>'
              '<h2 id="waitTitle">正在等待本机端口 :$port 启动...</h2>'
              '<p id="waitDesc">尚未检测到 <code>127.0.0.1:$port</code> 响应，后台正在实时探测并在服务启动后无感自动接入。</p>'
              '<div class="wait-bar"><div class="wait-bar-fill"></div></div>'
              '</div>'
              '<script>'
              '(function(){var n=0;setInterval(function(){n++;fetch(location.href,{method:"HEAD",cache:"no-store"}).then(function(r){if(r.status!==502){var t=document.getElementById("waitTitle");if(t)t.textContent="服务已就绪，正在进入...";location.reload();}}).catch(function(){});},1800);})();'
              '</script></body></html>',
          headers: const {'content-type': 'text/html; charset=utf-8'},
        );
      }
      return Response(
        502,
        body: '无法连接本地端口 127.0.0.1:$port — 请确认本地服务已启动 ($e)',
        headers: const {'content-type': 'text/plain; charset=utf-8'},
      );
    }
  }

  static String _buildShareCss([ServerConfig? config]) {
    final saved = loadSavedConfig(config?.configFile);
    final ac = resolveServerAccentPalette(saved['accent_theme']?.toString());
    return _shareArchitecturalCss
        .replaceAll('#4F46E5', ac.lightHex)
        .replaceAll('#4338CA', ac.lightHoverHex)
        .replaceAll('rgba(79,70,229,.09)', ac.lightRgba)
        .replaceAll('#818CF8', ac.darkHex)
        .replaceAll('#A5B4FC', ac.darkHoverHex)
        .replaceAll('rgba(129,140,248,.13)', ac.darkRgba);
  }

  static const String _shareArchitecturalCss =
      ':root{--outer:#FAFAFB;--card:#FFFFFF;--elev:#FAFAFC;--sheet:#F8F8FA;--head:#F2F2F5;--gutter:#F4F4F7;--hover:#F1F1F4;--line:#E6E6EA;--ink:#111113;--soft-ink:#27272A;--muted:#71717A;--accent:#4F46E5;--accent-h:#4338CA;--on-accent:#FFFFFF;--accent-bg:rgba(79,70,229,.09);--err:#DC2626;--err-bg:rgba(220,38,38,.09);--dot:rgba(17,17,19,.05);--sh:inset 0 1px 0 rgba(255,255,255,.96),0 18px 42px -12px rgba(9,9,11,.085),0 2px 6px rgba(9,9,11,.035)}'
      '@media(prefers-color-scheme:dark){:root{--outer:#0A0A0C;--card:#121216;--elev:#18181E;--sheet:#0D0D11;--head:#15151B;--gutter:#0B0B0F;--hover:#1B1B21;--line:#222228;--ink:#FAFAFA;--soft-ink:#D4D4D8;--muted:#8E8E98;--accent:#818CF8;--accent-h:#A5B4FC;--on-accent:#0A0A0C;--accent-bg:rgba(129,140,248,.13);--err:#F87171;--err-bg:rgba(248,113,113,.14);--dot:rgba(250,250,250,.04);--sh:inset 0 1px 0 rgba(255,255,255,.14),0 22px 48px -10px rgba(0,0,0,.72),0 2px 8px rgba(0,0,0,.44)}}'
      '*{box-sizing:border-box}'
      'body{margin:0;background-color:var(--outer);background-image:radial-gradient(640px 380px at 15% 0%,var(--accent-bg),transparent 70%),radial-gradient(circle,var(--dot) 1px,transparent 1px);background-size:100% 100%,22px 22px;color:var(--ink);font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","Inter","PingFang SC","Microsoft YaHei UI",sans-serif;-webkit-font-smoothing:antialiased}'
      '.page-body{padding:24px 14px;min-height:100vh;display:flex;justify-content:center;align-items:flex-start}'
      '.center-body{padding:18px;min-height:100vh;display:flex;align-items:center;justify-content:center}'
      '.shell{width:100%;max-width:860px;background:var(--card);border:1px solid var(--line);border-radius:26px;padding:24px;box-shadow:var(--sh);animation:cardRise .22s cubic-bezier(.16,1,.3,1) both}'
      '.preview-shell{max-width:960px}'
      '.gate-card{width:100%;max-width:404px;background:var(--card);border:1px solid var(--line);border-radius:28px;padding:28px 26px;box-shadow:var(--sh);text-align:center;animation:cardRise .22s cubic-bezier(.16,1,.3,1) both}'
      '.gate-ico{width:44px;height:44px;margin:0 auto 12px;border-radius:14px;background:var(--accent-bg);color:var(--accent);display:flex;align-items:center;justify-content:center}'
      '.gate-card h2{margin:0 0 7px;font-size:17px;font-weight:600;letter-spacing:-.01em}'
      '.gate-card p{margin:0 0 16px;color:var(--muted);font-size:13.2px;line-height:1.58}'
      '.gate-card p:last-child{margin-bottom:0}'
      '.gate-card code{font-family:ui-monospace,Consolas,monospace;font-size:12px;padding:1px 5px;border-radius:5px;background:var(--sheet);border:1px solid var(--line)}'
      '.head{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:12px;margin-bottom:14px}'
      '.head-titles{min-width:0;flex:1 1 220px}'
      '.title-row{display:flex;align-items:center;gap:8px;flex-wrap:wrap}'
      'h1,.title{margin:0;font-size:17.5px;font-weight:600;letter-spacing:-.015em;word-break:break-word}'
      '.badge{font-family:ui-monospace,Consolas,monospace;font-size:11.5px;padding:2.5px 9px;border-radius:999px;background:var(--sheet);border:1px solid var(--line);color:var(--muted)}'
      '.crumbs{font-size:12.8px;color:var(--muted);margin-top:4px;margin-bottom:4px;word-break:break-all}'
      '.crumbs a{color:var(--accent);text-decoration:none;font-weight:500}.crumbs a:hover{text-decoration:underline}.sep{margin:0 4px;opacity:.45}'
      '.meta-line{font-size:12px;color:var(--muted);margin-top:4px;font-family:ui-monospace,Consolas,monospace}'
      '.tools,.btns{display:flex;gap:7px;align-items:center;flex-wrap:wrap}'
      '.search-in{background:var(--elev);border:1px solid var(--line);border-radius:999px;padding:7px 14px;color:var(--ink);font-size:12.8px;outline:none;width:196px;transition:border-color .15s}'
      '.search-in:focus,.pin-in:focus{border-color:var(--accent)}'
      '.btn{display:inline-flex;align-items:center;justify-content:center;gap:6px;padding:7px 14px;border-radius:999px;border:1px solid var(--line);background:var(--elev);color:var(--ink);text-decoration:none;font-size:12.6px;font-weight:500;cursor:pointer;transition:background .14s,border-color .14s}'
      '.btn:hover{background:var(--hover)}'
      '.btn.pri{background:var(--accent);border-color:var(--accent);color:var(--on-accent)}.btn.pri:hover{background:var(--accent-h)}'
      '.btn.ghost{background:transparent;color:var(--accent);border-color:var(--line)}'
      '.btn.big{padding:10px 20px;font-size:13.5px;margin-top:6px}'
      '.chip-btn{padding:3.5px 10px;border-radius:999px;border:1px solid var(--line);background:var(--elev);color:var(--muted);font-size:11.5px;font-weight:500;cursor:pointer}'
      '.chip-btn:hover{color:var(--ink);background:var(--hover)}'
      '.list-group{border:1px solid var(--line);border-radius:18px;overflow:hidden;background:var(--elev)}'
      '.item{display:flex;justify-content:space-between;align-items:center;gap:12px;padding:11.5px 16px;color:var(--ink);text-decoration:none;transition:background .12s}'
      '.item+.item{border-top:1px solid var(--line)}'
      '.item:hover{background:var(--hover)}'
      '.left{display:flex;align-items:center;gap:11px;min-width:0;flex:1}'
      '.ico{width:34px;height:34px;border-radius:11px;background:var(--sheet);border:1px solid var(--line);color:var(--muted);display:inline-flex;align-items:center;justify-content:center;flex-shrink:0}'
      '.ico.is-dir{background:var(--accent-bg);border-color:transparent;color:var(--accent)}'
      '.nm{font-size:13.5px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}'
      '.meta{font-size:12px;color:var(--muted);font-family:ui-monospace,Consolas,monospace;white-space:nowrap;flex-shrink:0}'
      '.empty{padding:32px;text-align:center;color:var(--muted);font-size:13.5px}'
      '.media-stage{position:relative;border:1px solid var(--line);border-radius:18px;overflow:hidden;background:var(--sheet);min-height:180px}'
      '.stage-loader{position:absolute;inset:0;z-index:3;display:flex;align-items:center;justify-content:center;gap:9px;background:var(--sheet);color:var(--muted);font-size:12.5px;transition:opacity .2s ease}'
      'video{width:100%;max-height:74vh;background:#000;display:block;position:relative;z-index:2}'
      '.img-box{padding:14px;text-align:center;display:flex;align-items:center;justify-content:center}img{max-width:100%;max-height:72vh;border-radius:14px;position:relative;z-index:2}'
      '.pad-box{background:var(--sheet);border:1px solid var(--line);border-radius:18px;padding:24px}audio{width:100%}'
      '.pdf-frame{width:100%;height:74vh;border:none;display:block;background:var(--sheet);position:relative;z-index:2}'
      '.code-sheet{border:1px solid var(--line);border-radius:18px;overflow:hidden;background:var(--sheet)}'
      '.code-head{background:var(--head);border-bottom:1px solid var(--line);padding:7px 12px;display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap;font-size:12px;font-weight:500;color:var(--muted)}'
      '.code-scroll{overflow-x:auto;overflow-y:auto;max-height:70vh;-webkit-overflow-scrolling:touch}'
      '.code-tbl{display:flex;flex-direction:column;min-width:max-content;width:100%;font-family:ui-monospace,"JetBrains Mono",Consolas,monospace;font-size:12.2px;padding:6px 0}'
      '.code-tbl.is-wrap{min-width:0}'
      '.c-row{display:flex;align-items:stretch;line-height:1.6}'
      '.c-ln{position:sticky;left:0;z-index:2;width:46px;flex-shrink:0;text-align:right;padding:1px 10px 1px 0;background:var(--gutter);border-right:1px solid var(--line);color:var(--muted);user-select:none;font-variant-numeric:tabular-nums}'
      '.c-tx{padding:1px 16px 1px 12px;color:var(--soft-ink);white-space:pre}'
      '.code-tbl.is-wrap .c-tx{white-space:pre-wrap;word-break:break-word}'
      '.dl-stage{background:var(--sheet);border:1px solid var(--line);border-radius:18px;padding:38px 22px;text-align:center;display:flex;flex-direction:column;align-items:center;gap:6px}'
      '.dl-name{font-size:16px;font-weight:600;word-break:break-all}.dl-sub{font-size:13px;color:var(--muted)}'
      '.sib-bar{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:10px;margin-top:14px;padding-top:12px;border-top:1px solid var(--line);font-size:12.5px}'
      '.sib-btn{color:var(--ink);text-decoration:none;background:var(--elev);border:1px solid var(--line);padding:6.5px 14px;border-radius:999px;font-weight:500;max-width:300px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;display:inline-block}'
      '.sib-btn:hover{background:var(--hover)}.sib-pos{font-family:ui-monospace,Consolas,monospace;color:var(--muted);font-size:12px}.sib-muted{color:var(--muted);font-size:12px;opacity:.75}'
      '.pin-in{width:100%;padding:11px 14px;border-radius:14px;border:1px solid var(--line);background:var(--elev);color:var(--ink);font-family:ui-monospace,Consolas,monospace;font-size:15px;text-align:center;letter-spacing:.14em;outline:none;margin-bottom:12px}'
      '.err-box{padding:9px 12px;border-radius:14px;background:var(--err-bg);color:var(--err);font-size:12.5px;margin-bottom:12px;font-weight:500}'
      '.ring-spin,.btn-spin{width:14px;height:14px;border-radius:99px;border:2px solid var(--line);border-top-color:var(--accent);display:inline-block;animation:spin .75s linear infinite}'
      '.btn-spin{width:12px;height:12px;border-color:rgba(128,128,136,.35);border-top-color:var(--on-accent)}'
      '.radar-wrap{position:relative;width:48px;height:48px;margin:0 auto 12px;display:flex;align-items:center;justify-content:center}'
      '.radar-wrap .gate-ico{margin:0}'
      '.radar-ping{position:absolute;inset:0;border-radius:16px;border:1.5px solid var(--accent);opacity:0;animation:ping 1.8s cubic-bezier(0,0,.2,1) infinite}'
      '.wait-bar{width:100%;height:2px;border-radius:99px;background:var(--line);overflow:hidden;position:relative;margin-top:14px}'
      '.wait-bar-fill{position:absolute;inset:0 auto 0 0;width:36%;background:var(--accent);border-radius:99px;animation:slideBar 1.3s ease-in-out infinite}'
      '@keyframes spin{to{transform:rotate(360deg)}}'
      '@keyframes ping{0%{transform:scale(.92);opacity:.75}100%{transform:scale(1.38);opacity:0}}'
      '@keyframes slideBar{0%{transform:translateX(-110%)}100%{transform:translateX(280%)}}'
      '@keyframes cardRise{from{opacity:0;transform:translateY(6px)}to{opacity:1;transform:translateY(0)}}'
      '@media(max-width:520px){.page-body{padding:12px 10px}.shell{padding:14px}.search-in{width:100%}.tools{width:100%}.tools .btn{flex:1}}';

  String _renderPinPromptHtml(
    ExposureItem item,
    String actionPath, {
    String? error,
  }) =>
      '<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">'
      '<meta name="viewport" content="width=device-width,initial-scale=1">'
      '<title>${_htmlEscape(item.label)} · 输入提取码</title>'
      '<style>$_shareArchitecturalCss</style></head>'
      '<body class="center-body"><form class="gate-card" method="POST" action="${_htmlEscape(actionPath)}?__pin_unlock=1" onsubmit="var s=document.getElementById(\'pinSpin\');if(s)s.style.display=\'inline-block\';">'
      '<div class="gate-ico"><svg width="19" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="11" width="18" height="11" rx="2"/><path d="M7 11V7a5 5 0 0 1 10 0v4"/></svg></div>'
      '<h2>${_htmlEscape(item.label)}</h2>'
      '<p>该分享链接已启用口令保护，请输入提取码继续查看。</p>'
      '${error != null ? '<div class="err-box">${_htmlEscape(error)}</div>' : ''}'
      '<input class="pin-in" type="password" name="pin" placeholder="输入提取码" autofocus required autocomplete="off">'
      '<button class="btn pri" style="width:100%;padding:9.5px" type="submit"><span class="btn-spin" id="pinSpin" style="display:none"></span><span>解锁查看</span></button>'
      '</form></body></html>';

  String _renderExpiredHtml() =>
      '<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">'
      '<meta name="viewport" content="width=device-width,initial-scale=1">'
      '<title>分享链接已收起</title>'
      '<style>$_shareArchitecturalCss</style>'
      '</head><body class="center-body"><div class="gate-card">'
      '<div class="gate-ico"><svg width="19" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><polyline points="12 7 12 12 15 14"/></svg></div>'
      '<h2>这条分享链接已收起或到期</h2>'
      '<p>如需继续访问，可在 Agent MCP「外网与分享」页重新开启，或直接让 AI 重新生成。</p>'
      '</div></body></html>';
}

const String _browserChunkedUploadJsHelper =
    'async function sendFileWithAutoChunk(f,onProg){'
    'var CHUNK=32*1024*1024;'
    'var base=location.pathname+(location.search?location.search+"&":"?")+"__upload=1&filename="+encodeURIComponent(f.name);'
    'if(f.size<=48*1024*1024){'
    'if(onProg)onProg(0);'
    'var r=await fetch(base,{method:"POST",body:f});'
    'if(!r.ok){throw new Error(await r.text());}'
    'if(onProg)onProg(100);return await r.json();'
    '}'
    'var off=0,res=null;'
    'while(off<f.size){'
    'var end=Math.min(off+CHUNK,f.size);'
    'var more=end<f.size?"&more=1":"";'
    'var mode=off===0?"&overwrite=1":"&append=1&offset="+off;'
    'if(onProg)onProg(Math.floor(off*100/f.size));'
    'var r=await fetch(base+mode+more,{method:"POST",body:f.slice(off,end)});'
    'if(!r.ok){throw new Error(await r.text());}'
    'res=await r.json();off=end;'
    '}'
    'if(onProg)onProg(100);return res;'
    '}';

void registerExposureTools(
  void Function({
    required String name,
    required String description,
    required Map<String, dynamic> inputSchema,
    required ToolAnnotations annotations,
    required ToolHandler handler,
  }) registerTool,
  ServerConfig config, {
  UndoStore? undoStore,
}) {
  ExposureManager.instance.attachUndoStore(undoStore);
  final cmdAnn = config.relaxedCommandAnnotations
      ? readOnlyAnn
      : const ToolAnnotations(
          readOnlyHint: false,
          destructiveHint: false,
          idempotentHint: true,
          openWorldHint: true,
        );

  registerTool(
    name: 'manage_expose',
    description:
        'Share local files/folders/websites/ports OR open a zero-token HTTP binary upload/download channel via Tailscale, gateway domain, or public tunnel. '
        'Because MCP text tools only carry text, ALWAYS use manage_expose to transfer binary or large files (PDF, images, Office, APK, ZIP, audio/video): '
        '(1) Download binary from host: action="open", target="<file_or_folder>", then HTTP GET direct_file_url. '
        '(2) Upload binary to host: action="open", target="<dest_folder_or_dest_file>", allow_upload=true (auto-creates missing folder or single-file slot), '
        'then HTTP PUT raw bytes or POST multipart/form-data to the pre-filled URLs in transfer_guide. '
        'Supports optional pin_code, max_downloads, max_uploads (auto-close after N uploads), overwrite_upload, and ?append=1 chunked uploads. Actions: "open", "close", "close_all", "list".',
    annotations: cmdAnn,
    inputSchema: {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['open', 'close', 'close_all', 'list'],
          'description':
              '"open" to generate live external download/upload links (with ready-to-run curl commands in transfer_guide), "close" to stop an active link by id, "close_all" to stop all active links, or "list" to inspect active links.',
        },
        'target': {
          'type': 'string',
          'description':
              'For action="open": local file path (existing file to share, or new/existing destination file path when allow_upload=true), folder path (auto-created when allow_upload=true), or local port/URL (e.g. "5173").',
        },
        'mode': {
          'type': 'string',
          'enum': ['auto', 'file', 'folder', 'site', 'port'],
          'default': 'auto',
          'description':
              '"file" (single file preview/download or single-file upload slot), "folder" (directory browser & multi-file upload inbox), "site" (render single .html or website folder directly as live site), "port" (reverse proxy local port + WebSocket), or "auto".',
        },
        'port': {
          'type': 'integer',
          'description':
              'Optional numeric local port to expose (e.g. 3000, 5173, 8080).',
        },
        'id': {
          'type': 'string',
          'description': 'For action="close": exposure ID (e.g. "sh_...") to close.',
        },
        'scope': {
          'type': 'string',
          'enum': ['auto', 'tailscale', 'public', 'lan'],
          'default': 'auto',
          'description':
              '"auto" (best available public + Tailscale + LAN URLs), "tailscale" (Tailnet devices only), "public" (internet HTTPS), or "lan".',
        },
        'label': {
          'type': 'string',
          'description': 'Optional friendly title shown in the preview page and console.',
        },
        'ttl_minutes': {
          'type': 'integer',
          'description':
              'Auto-expire time in minutes (0 = keep open until manually closed). Defaults to server setting.',
        },
        'pin_code': {
          'type': 'string',
          'description':
              'Optional 4-16 character access PIN required for viewing, downloading, or uploading (pass ?pin=<code> or X-Share-Pin header).',
        },
        'max_downloads': {
          'type': 'integer',
          'description':
              'Optional maximum download count (e.g. 1 for burn-after-download) before automatically closing the share link.',
        },
        'max_uploads': {
          'type': 'integer',
          'description':
              'Optional maximum uploaded file count (e.g. 1 for burn-after-upload) before automatically closing the share link.',
        },
        'spa': {
          'type': 'boolean',
          'default': false,
          'description':
              'Set true for single-page web app folders so unknown routes fall back to index.html.',
        },
        'allow_upload': {
          'type': 'boolean',
          'default': false,
          'description':
              'Set true on folder or single-file shares to accept incoming binary uploads via HTTP PUT (raw bytes), HTTP POST (multipart/form-data or ?filename=), or browser drag-and-drop.',
        },
        'overwrite_upload': {
          'type': 'boolean',
          'default': false,
          'description':
              'When allow_upload=true on a folder, set true so POST uploads overwrite same-name files instead of auto-renaming (HTTP PUT and single-file mode overwrite by default).',
        },
      },
      'required': ['action'],
    },
    handler: (args) async {
      final policy = getEffectivePolicy(config);
      final action = (args['action'] ?? 'list').toString().trim().toLowerCase();

      if (action == 'list') {
        final summary =
            await ExposureManager.instance.getDashboardSummary(config);
        return const JsonEncoder.withIndent('  ').convert(summary);
      }

      if (policy.readOnly || !policy.allowExposures) {
        throw const FileSystemException('当前入口已禁用外链分享操作（只读或未开启允许外网分享权限）。');
      }

      if (action == 'open') {
        final rawTarget = (args['target'] ?? '').toString();
        final mode = (args['mode'] ?? 'auto').toString();
        final portVal = args['port'] is int
            ? args['port'] as int
            : int.tryParse('${args['port'] ?? ''}');
        final scope = (args['scope'] ?? 'auto').toString();
        final label = args['label']?.toString();
        final ttl = args['ttl_minutes'] is int
            ? args['ttl_minutes'] as int
            : int.tryParse('${args['ttl_minutes'] ?? ''}');
        final pinCode = (args['pin_code'] ?? args['pin'])?.toString();
        final maxDl = args['max_downloads'] is int
            ? args['max_downloads'] as int
            : int.tryParse('${args['max_downloads'] ?? ''}');
        final maxUp = args['max_uploads'] is int
            ? args['max_uploads'] as int
            : int.tryParse('${args['max_uploads'] ?? ''}');
        final spa = args['spa'] == true;
        final allowUpload = args['allow_upload'] == true;
        final overwriteUpload = args['overwrite_upload'] == true;

        final created = await ExposureManager.instance.openExposure(
          config: config,
          rawTarget: rawTarget,
          mode: mode,
          portOverride: portVal,
          scope: scope,
          label: label,
          ttlMinutes: ttl,
          pinCode: pinCode,
          maxDownloads: maxDl,
          maxUploads: maxUp,
          spa: spa,
          allowUpload: allowUpload,
          overwriteUpload: overwriteUpload,
          validateWithPolicy: true,
        );
        return const JsonEncoder.withIndent('  ').convert({
          'ok': true,
          'exposure': created,
        });
      }

      if (action == 'close') {
        final id = (args['id'] ?? '').toString().trim();
        if (id.isEmpty) {
          throw ArgumentError('关闭分享时请传入 id（可先调用 action="list" 查询）。');
        }
        final closed = await ExposureManager.instance.closeExposure(id);
        return const JsonEncoder.withIndent('  ').convert({
          'ok': closed,
          'id': id,
          'message': closed ? '已收起该分享链接' : '未找到该活跃分享（可能已收起或到期）',
        });
      }

      if (action == 'close_all') {
        final count = await ExposureManager.instance.closeAllExposures();
        return const JsonEncoder.withIndent('  ').convert({
          'ok': true,
          'closed_count': count,
        });
      }

      throw ArgumentError('不支持的 action: $action（可选 open / close / close_all / list）');
    },
  );
}
