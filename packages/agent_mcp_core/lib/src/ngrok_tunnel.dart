import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

import 'config.dart';
import 'privileged_exec.dart';

const String kNgrokDownloadBase = 'https://bin.equinox.io/c/bNyj1mQVY4c';
const String kNgrokDownloadsPage = 'https://ngrok.com/download';
const String kNgrokDashboardTokensUrl =
    'https://dashboard.ngrok.com/get-started/your-authtoken';
const String kNgrokDashboardDomainsUrl = 'https://dashboard.ngrok.com/domains';

final RegExp _ngrokPublicUrlRe = RegExp(
  r'https://[a-z0-9.-]+\.(?:ngrok-free\.(?:app|dev)|ngrok\.(?:io|app|dev)|[a-z]{2,})',
  caseSensitive: false,
);

Map<String, dynamic> getNgrokDownloadInfo() {
  final binDir = StoragePaths.instance.binDir;
  final arch = Platform.version.toLowerCase();
  final isArm64 = arch.contains('arm64') || arch.contains('aarch64');
  final isArm32 = !isArm64 && arch.contains('arm');

  String asset;
  File target;
  if (Platform.isWindows) {
    asset = 'ngrok-v3-stable-windows-amd64.zip';
    target = File(p.join(binDir.path, 'ngrok.exe'));
  } else if (Platform.isMacOS) {
    asset = isArm64
        ? 'ngrok-v3-stable-darwin-arm64.zip'
        : 'ngrok-v3-stable-darwin-amd64.zip';
    target = File(p.join(binDir.path, 'ngrok'));
  } else {
    asset = isArm64
        ? 'ngrok-v3-stable-linux-arm64.tgz'
        : (isArm32
            ? 'ngrok-v3-stable-linux-arm.tgz'
            : 'ngrok-v3-stable-linux-amd64.tgz');
    target = File(p.join(binDir.path, 'ngrok'));
  }

  return {
    'asset': asset,
    'target': target,
    'download_url': '$kNgrokDownloadBase/$asset',
    'releases_url': kNgrokDownloadsPage,
  };
}

File? findNgrok() {
  if (Platform.isAndroid) {
    final nativeDir = PrivilegedExecutor.instance.appNativeLibDir.trim();
    if (nativeDir.isNotEmpty) {
      final bundled = File(p.join(nativeDir, 'libngrok.so'));
      if (binaryFileExists(bundled)) return bundled;
    }
  }
  final exe = Platform.isWindows ? 'ngrok.exe' : 'ngrok';
  final localBin = File(p.join(StoragePaths.instance.binDir.path, exe));
  if (binaryFileExists(localBin)) return localBin;

  final pathEnv = Platform.environment['PATH'] ?? '';
  final sep = Platform.isWindows ? ';' : ':';
  for (final dir in pathEnv.split(sep)) {
    final d = dir.trim();
    if (d.isEmpty) continue;
    final candidate = File(p.join(d, exe));
    if (binaryFileExists(candidate)) return candidate;
  }

  if (Platform.isWindows) {
    final localAppData = Platform.environment['LOCALAPPDATA'] ?? '';
    final userProfile = Platform.environment['USERPROFILE'] ?? '';
    final stdPaths = <String>[
      r'C:\Program Files\ngrok\ngrok.exe',
      r'C:\Program Files (x86)\ngrok\ngrok.exe',
      r'C:\ProgramData\chocolatey\bin\ngrok.exe',
      if (localAppData.isNotEmpty)
        p.join(localAppData, 'Microsoft', 'WindowsApps', 'ngrok.exe'),
      if (localAppData.isNotEmpty)
        p.join(localAppData, 'Microsoft', 'WinGet', 'Links', 'ngrok.exe'),
      if (localAppData.isNotEmpty) p.join(localAppData, 'ngrok', 'ngrok.exe'),
      if (userProfile.isNotEmpty)
        p.join(userProfile, 'scoop', 'shims', 'ngrok.exe'),
    ];
    for (final sp in stdPaths) {
      final f = File(sp);
      if (binaryFileExists(f)) return f;
    }
  } else {
    for (final sp in const [
      '/opt/homebrew/bin/ngrok',
      '/usr/local/bin/ngrok',
      '/usr/bin/ngrok',
      '/snap/bin/ngrok',
    ]) {
      final f = File(sp);
      if (binaryFileExists(f)) return f;
    }
  }
  return null;
}

String _cachedNgrokPath = '';
String _cachedNgrokVer = '';
bool _probingNgrokVer = false;

Future<String> warmNgrokVersionAsync([File? binary]) async {
  final bin = binary ?? findNgrok();
  if (bin == null || !binaryFileExists(bin)) return '';
  if (_cachedNgrokPath == bin.path && _cachedNgrokVer.isNotEmpty) {
    return _cachedNgrokVer;
  }
  if (_probingNgrokVer) return _cachedNgrokVer;
  _probingNgrokVer = true;
  try {
    final out = await runBinaryVersionProbe(
      bin,
      const ['--version'],
      timeout: const Duration(seconds: 4),
    );
    if (out == null) return _cachedNgrokVer;
    final m = RegExp(r'([0-9]+\.[0-9]+\.[0-9]+)').firstMatch(out);
    final ver = m != null
        ? m.group(1)!
        : (out.isNotEmpty ? out.split(RegExp(r'\r?\n')).first.trim() : '');
    _cachedNgrokPath = bin.path;
    _cachedNgrokVer = ver;
    return ver;
  } catch (_) {
    return _cachedNgrokVer;
  } finally {
    _probingNgrokVer = false;
  }
}

String getNgrokVersion(File? binary) {
  if (binary == null || !binaryFileExists(binary)) return '';
  if (_cachedNgrokPath == binary.path && _cachedNgrokVer.isNotEmpty) {
    return _cachedNgrokVer;
  }
  unawaited(warmNgrokVersionAsync(binary));
  return _cachedNgrokVer;
}

/// Extracts a clean ngrok authtoken even if the user pastes the full CLI snippet
/// such as `ngrok config add-authtoken 2abc...` or wraps it in quotes.
String sanitizeNgrokAuthtoken(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return '';
  final parts = s.split(RegExp(r'\s+'));
  if (parts.length > 1) {
    s = parts.last.trim();
  }
  s = s.replaceAll(RegExp(r'''^["']|["']$'''), '').trim();
  return s;
}

/// Normalizes a user-supplied ngrok static or custom domain into a bare lowercase
/// hostname (e.g. `https://foo.ngrok-free.app/mcp` -> `foo.ngrok-free.app`).
String normalizeNgrokDomain(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return '';
  s = s.replaceAll(RegExp(r'''^["']|["']$'''), '').trim();
  if (!s.contains('://')) {
    s = 'https://$s';
  }
  try {
    final uri = Uri.parse(s);
    final host = uri.host.trim().toLowerCase();
    if (host.isNotEmpty) {
      return host.replaceAll(RegExp(r'\.+$'), '');
    }
  } catch (_) {}
  return raw
      .trim()
      .replaceFirst(RegExp(r'^https?://', caseSensitive: false), '')
      .split('/')
      .first
      .split(':')
      .first
      .trim()
      .toLowerCase();
}

String sanitizeNgrokProfileKey(String profileId) {
  final cleaned =
      profileId.trim().replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
  return cleaned.isEmpty ? 'default' : cleaned;
}

File resolveNgrokConfigFile(String profileId) {
  final dir = Directory(p.join(StoragePaths.instance.dataDir.path, 'ngrok'));
  final key = sanitizeNgrokProfileKey(profileId);
  return File(p.join(dir.path, 'ngrok_$key.yml'));
}

/// Returns true when the environment or OS already provides an ngrok authtoken
/// (via `NGROK_AUTHTOKEN` or a standard system `ngrok.yml` file).
bool hasSystemNgrokConfig() {
  final envTok = (Platform.environment['NGROK_AUTHTOKEN'] ?? '').trim();
  if (envTok.isNotEmpty) return true;

  final candidates = <String>[];
  final home = Platform.environment['HOME'] ?? '';
  final userProfile = Platform.environment['USERPROFILE'] ?? '';
  final localAppData = Platform.environment['LOCALAPPDATA'] ?? '';
  final xdgConfig = Platform.environment['XDG_CONFIG_HOME'] ?? '';

  if (Platform.isWindows) {
    if (localAppData.isNotEmpty) {
      candidates.add(p.join(localAppData, 'ngrok', 'ngrok.yml'));
      // Microsoft Store / MSIX ngrok virtualizes %LOCALAPPDATA%\ngrok\ngrok.yml
      // into %LOCALAPPDATA%\Packages\ngrok.ngrok_*\LocalCache\Local\ngrok\ngrok.yml.
      try {
        final pkgsDir = Directory(p.join(localAppData, 'Packages'));
        if (pkgsDir.existsSync()) {
          for (final entry in pkgsDir.listSync(followLinks: false)) {
            if (entry is! Directory) continue;
            final name = p.basename(entry.path).toLowerCase();
            if (name.startsWith('ngrok.')) {
              candidates.add(
                p.join(
                  entry.path,
                  'LocalCache',
                  'Local',
                  'ngrok',
                  'ngrok.yml',
                ),
              );
            }
          }
        }
      } catch (_) {}
    }
    if (userProfile.isNotEmpty) {
      candidates.add(p.join(userProfile, '.config', 'ngrok', 'ngrok.yml'));
      candidates.add(p.join(userProfile, '.ngrok2', 'ngrok.yml'));
    }
  } else if (Platform.isMacOS) {
    if (home.isNotEmpty) {
      candidates.add(
        p.join(home, 'Library', 'Application Support', 'ngrok', 'ngrok.yml'),
      );
      candidates.add(p.join(home, '.config', 'ngrok', 'ngrok.yml'));
      candidates.add(p.join(home, '.ngrok2', 'ngrok.yml'));
    }
  } else {
    if (xdgConfig.isNotEmpty) {
      candidates.add(p.join(xdgConfig, 'ngrok', 'ngrok.yml'));
    }
    if (home.isNotEmpty) {
      candidates.add(p.join(home, '.config', 'ngrok', 'ngrok.yml'));
      candidates.add(p.join(home, '.ngrok2', 'ngrok.yml'));
    }
  }

  for (final path in candidates) {
    try {
      final f = File(path);
      if (f.existsSync() &&
          f.readAsStringSync().toLowerCase().contains('authtoken')) {
        return true;
      }
    } catch (_) {}
  }
  return false;
}

bool _isNgrokVersionBefore316(String version) {
  final m = RegExp(r'^(\d+)\.(\d+)').firstMatch(version.trim());
  if (m == null) return false;
  final major = int.tryParse(m.group(1)!) ?? 3;
  final minor = int.tryParse(m.group(2)!) ?? 16;
  return major < 3 || (major == 3 && minor < 16);
}

List<String> buildNgrokHttpArgs({
  required int localPort,
  String? domain,
  String? configPath,
  bool useLegacyDomainFlag = false,
}) {
  final args = <String>[
    'http',
    'http://${InternetAddress.loopbackIPv4.address}:$localPort',
    '--log',
    'stdout',
    '--log-format',
    'json',
  ];
  final cleanCfg = (configPath ?? '').trim();
  if (cleanCfg.isNotEmpty) {
    args.addAll(['--config', cleanCfg]);
  }
  final cleanDomain = normalizeNgrokDomain(domain ?? '');
  if (cleanDomain.isNotEmpty) {
    if (useLegacyDomainFlag) {
      args.add('--domain=$cleanDomain');
    } else {
      args.add('--url=https://$cleanDomain');
    }
  }
  return args;
}

({String? liveUrl, String? error, bool unknownUrlFlag}) parseNgrokLogLine(
  String rawLine,
) {
  final line = rawLine.trim();
  if (line.isEmpty) {
    return (liveUrl: null, error: null, unknownUrlFlag: false);
  }

  final low = line.toLowerCase();
  if (low.contains('unknown flag') && low.contains('--url')) {
    return (liveUrl: null, error: null, unknownUrlFlag: true);
  }

  String? mapFriendlyError(String rawErr) {
    final e = rawErr.trim();
    if (e.isEmpty) return null;
    final el = e.toLowerCase();
    if (el.contains('err_ngrok_4018') ||
        el.contains('authentication failed: usage of ngrok requires a verified account')) {
      return '需要填写 ngrok Authtoken（前往 dashboard.ngrok.com 获取）或先在本机执行 ngrok config add-authtoken';
    }
    if (el.contains('err_ngrok_105') ||
        el.contains('invalid authtoken') ||
        el.contains('authentication failed')) {
      return 'ngrok Authtoken 无效或已失效，请检查后重新粘贴';
    }
    if (el.contains('err_ngrok_3200') ||
        el.contains('err_ngrok_334') ||
        el.contains('endpoint is already online')) {
      return '该 ngrok 固定域名已被另一个进程占用，请先停止重复实例';
    }
    if (el.contains('err_ngrok_320') ||
        el.contains('err_ngrok_313') ||
        el.contains('domain is not reserved') ||
        el.contains('not bound to your account')) {
      return '该域名尚未绑定到当前 ngrok 账号，请先在 dashboard.ngrok.com/domains 领取免费固定域名';
    }
    if (el.contains('err_ngrok_108') ||
        el.contains('limited to 1 simultaneous ngrok agent')) {
      return 'ngrok 免费版仅允许同时运行 1 个 Agent 会话，请先停止其他 ngrok 进程';
    }
    return e.length > 240 ? e.substring(e.length - 240) : e;
  }

  if (line.startsWith('{') && line.endsWith('}')) {
    try {
      final decoded = jsonDecode(line);
      if (decoded is Map) {
        final msg = (decoded['msg'] ?? '').toString().trim();
        final lvl = (decoded['lvl'] ?? '').toString().trim().toLowerCase();
        final urlVal = (decoded['url'] ?? '').toString().trim();
        final errVal = (decoded['err'] ?? decoded['error'] ?? '').toString().trim();

        if (urlVal.startsWith('https://') || urlVal.startsWith('http://')) {
          return (
            liveUrl: urlVal.replaceAll(RegExp(r'/+$'), ''),
            error: null,
            unknownUrlFlag: false,
          );
        }
        if (errVal.isNotEmpty && errVal.toLowerCase() != '<nil>') {
          return (
            liveUrl: null,
            error: mapFriendlyError(errVal),
            unknownUrlFlag: false,
          );
        }
        if (lvl == 'eror' || lvl == 'error' || lvl == 'crit') {
          return (
            liveUrl: null,
            error: mapFriendlyError(msg.isNotEmpty ? msg : line),
            unknownUrlFlag: false,
          );
        }
        return (liveUrl: null, error: null, unknownUrlFlag: false);
      }
    } catch (_) {}
  }

  final urlAttr = RegExp(
    r'\burl=(https?://[^\s"]+)',
    caseSensitive: false,
  ).firstMatch(line);
  if (urlAttr != null) {
    return (
      liveUrl: urlAttr.group(1)!.replaceAll(RegExp(r'/+$'), ''),
      error: null,
      unknownUrlFlag: false,
    );
  }

  if (low.contains('started tunnel')) {
    final m = _ngrokPublicUrlRe.firstMatch(line);
    if (m != null) {
      return (
        liveUrl: m.group(0)!.replaceAll(RegExp(r'/+$'), ''),
        error: null,
        unknownUrlFlag: false,
      );
    }
  }

  if (low.contains('err_ngrok_') ||
      low.contains('authentication failed') ||
      low.contains('failed to start tunnel') ||
      low.contains('lvl=eror') ||
      low.contains('lvl=crit')) {
    return (
      liveUrl: null,
      error: mapFriendlyError(line),
      unknownUrlFlag: false,
    );
  }

  return (liveUrl: null, error: null, unknownUrlFlag: false);
}

class _NgrokProc {
  final String profileId;
  final ManagedBinaryProcess proc;
  final String configuredDomain;
  String liveUrl = '';
  bool connected = false;
  bool retryingLegacyFlag = false;
  String error = '';
  bool stopped = false;
  bool exited = false;
  final List<String> lastLines = [];

  _NgrokProc({
    required this.profileId,
    required this.proc,
    required this.configuredDomain,
  });
}

class NgrokManager {
  static final NgrokManager instance = NgrokManager._();
  NgrokManager._();

  static bool _legacyYmlScrubbed = false;

  /// Old builds wrote `authtoken:` into data/ngrok/*.yml in plaintext. Those
  /// files are regenerated on every tunnel start, so drop legacy copies that
  /// still contain a token.
  static void _scrubLegacyYmlFiles() {
    if (_legacyYmlScrubbed) return;
    _legacyYmlScrubbed = true;
    try {
      final dir = Directory(p.join(StoragePaths.instance.dataDir.path, 'ngrok'));
      if (!dir.existsSync()) return;
      for (final entity in dir.listSync()) {
        if (entity is! File) continue;
        final name = p.basename(entity.path).toLowerCase();
        if (!name.endsWith('.yml') && !name.endsWith('.yaml')) continue;
        try {
          if (entity.readAsStringSync().contains('authtoken:')) {
            entity.deleteSync();
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  final Map<String, _NgrokProc> _procs = {};
  void Function()? onStateChanged;

  bool _dlActive = false;
  bool _dlPaused = false;
  bool _dlPauseReq = false;
  bool _dlCancelReq = false;
  int _dlDownloaded = 0;
  int _dlTotal = 0;
  int _dlPercent = 0;
  String _dlStatus = '';
  String _dlError = '';

  Map<String, dynamic> getInstallStatus() => {
        'active': _dlActive,
        'paused': _dlPaused,
        'downloaded': _dlDownloaded,
        'total': _dlTotal,
        'percent': _dlPercent,
        'status': _dlStatus,
        'error': _dlError,
      };

  Map<String, dynamic> getComponentStatus([
    List<Map<String, dynamic>>? profiles,
  ]) {
    _scrubLegacyYmlFiles();
    final binary = findNgrok();
    final exe = Platform.isWindows ? 'ngrok.exe' : 'ngrok';
    final expectedLocal =
        p.normalize(p.absolute(p.join(StoragePaths.instance.binDir.path, exe)));
    final localManaged = binary != null &&
        (Platform.isWindows
            ? p.normalize(binary.absolute.path).toLowerCase() ==
                expectedLocal.toLowerCase()
            : p.normalize(binary.absolute.path) == expectedLocal);
    final dlInfo = getNgrokDownloadInfo();

    return {
      'installed': binary != null,
      'binary': binary?.path,
      'version': getNgrokVersion(binary),
      'local_managed': localManaged,
      'has_system_config': hasSystemNgrokConfig(),
      'download_url': dlInfo['download_url'],
      'releases_url': dlInfo['releases_url'],
      'asset': dlInfo['asset'],
      'install': getInstallStatus(),
    };
  }

  Map<String, Map<String, dynamic>> getActiveTunnelEntries() {
    final out = <String, Map<String, dynamic>>{};
    for (final e in _procs.entries) {
      final tp = e.value;
      final running = !tp.exited;
      out[e.key] = {
        'running': running,
        'mode': 'ngrok',
        'live_url': tp.liveUrl,
        'domain': tp.configuredDomain,
        'connected': tp.connected && running,
        'error': tp.error,
        'pid': running ? tp.proc.pid : null,
      };
    }
    return out;
  }

  Map<String, Map<String, dynamic>> getPersistedEntries() {
    final out = <String, Map<String, dynamic>>{};
    for (final e in _procs.entries) {
      final tp = e.value;
      if (!tp.exited) {
        out[e.key] = {
          'mode': 'ngrok',
          'live_url': tp.liveUrl,
          'connected': tp.connected,
          'pid': tp.proc.pid,
        };
      }
    }
    return out;
  }

  Future<Map<String, dynamic>> startNgrokDownload({
    bool forceUpdate = false,
    bool resume = false,
  }) async {
    final existing = findNgrok();
    if (existing != null && !forceUpdate && !resume) {
      _dlActive = false;
      _dlPaused = false;
      _dlPercent = 100;
      _dlStatus = '已安装';
      _dlError = '';
      return {
        'ok': true,
        'path': existing.path,
        'message': '已检测到 ngrok: ${existing.path}',
      };
    }
    if (forceUpdate && !resume) {
      await stopAll();
    }
    if (_dlActive) {
      return {'ok': true, 'in_progress': true, 'message': '正在下载 ngrok...'};
    }

    _dlPauseReq = false;
    _dlCancelReq = false;
    final shouldResume = resume && _dlPaused;
    _dlActive = true;
    _dlPaused = false;
    _dlError = '';
    if (!shouldResume) {
      _dlDownloaded = 0;
      _dlTotal = 0;
      _dlPercent = 0;
      _dlStatus = '正在连接 ngrok 官方下载源...';
    } else {
      _dlStatus = '正在恢复下载...';
    }

    unawaited(_downloadWorker(shouldResume));
    return {
      'ok': true,
      'started': true,
      'message': shouldResume ? '已继续下载 ngrok' : '已开始下载 ngrok 官方组件',
    };
  }

  Map<String, dynamic> pauseDownload() {
    if (!_dlActive) {
      return {'ok': false, 'error': '当前没有进行中的下载'};
    }
    _dlPauseReq = true;
    return {'ok': true, 'message': '正在暂停下载...'};
  }

  Map<String, dynamic> cancelDownload() {
    _dlCancelReq = true;
    _dlPauseReq = false;
    final info = getNgrokDownloadInfo();
    final target = info['target'] as File;
    final tmp = File('${target.path}.downloading');
    if (!_dlActive) {
      if (tmp.existsSync()) {
        try {
          tmp.deleteSync();
        } catch (_) {}
      }
      _dlActive = false;
      _dlPaused = false;
      _dlDownloaded = 0;
      _dlTotal = 0;
      _dlPercent = 0;
      _dlStatus = '';
      _dlError = '';
    }
    return {'ok': true, 'message': '已取消下载'};
  }

  Future<void> _downloadWorker(bool resume) async {
    final info = getNgrokDownloadInfo();
    final asset = info['asset'] as String;
    final target = info['target'] as File;
    final url = info['download_url'] as String;
    target.parent.createSync(recursive: true);
    final tmp = File('${target.path}.downloading');
    var existingBytes = (resume && tmp.existsSync()) ? tmp.lengthSync() : 0;
    if (!resume && tmp.existsSync()) {
      try {
        tmp.deleteSync();
      } catch (_) {}
      existingBytes = 0;
    }

    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(
        'User-Agent',
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AgentMCP/3.6',
      );
      if (existingBytes > 0) {
        req.headers.set('Range', 'bytes=$existingBytes-');
      }
      final resp = await req.close();
      if (resp.statusCode >= 400) {
        throw HttpException('HTTP ${resp.statusCode}');
      }

      RandomAccessFile raf;
      if (existingBytes > 0 && resp.statusCode == 206) {
        raf = tmp.openSync(mode: FileMode.append);
        _dlDownloaded = existingBytes;
        _dlTotal =
            resp.contentLength > 0 ? existingBytes + resp.contentLength : 0;
      } else {
        raf = tmp.openSync(mode: FileMode.write);
        _dlDownloaded = 0;
        _dlTotal = resp.contentLength > 0 ? resp.contentLength : 0;
      }

      try {
        await for (final chunk in resp) {
          if (_dlCancelReq || _dlPauseReq) break;
          raf.writeFromSync(chunk);
          _dlDownloaded += chunk.length;
          _dlPercent = _dlTotal > 0
              ? min(99, ((_dlDownloaded * 100) / _dlTotal).round())
              : 0;
          final mbDone = (_dlDownloaded / 1048576).toStringAsFixed(1);
          if (_dlTotal > 0) {
            final mbTot = (_dlTotal / 1048576).toStringAsFixed(1);
            _dlStatus = '下载中 $mbDone / $mbTot MB ($_dlPercent%)';
          } else {
            _dlStatus = '下载中 $mbDone MB...';
          }
        }
      } finally {
        raf.closeSync();
      }

      if (_dlCancelReq) {
        if (tmp.existsSync()) tmp.deleteSync();
        _dlActive = false;
        _dlPaused = false;
        _dlDownloaded = 0;
        _dlTotal = 0;
        _dlPercent = 0;
        _dlStatus = '';
        _dlError = '';
        return;
      }

      if (_dlPauseReq) {
        final mbDone = (_dlDownloaded / 1048576).toStringAsFixed(1);
        _dlActive = false;
        _dlPaused = true;
        _dlStatus = '已暂停 $mbDone MB ($_dlPercent%)';
        return;
      }

      if (asset.endsWith('.zip')) {
        _dlStatus = '正在解压 ngrok...';
        _dlPercent = 99;
        _extractNgrokZip(tmp.readAsBytesSync(), target);
        if (tmp.existsSync()) tmp.deleteSync();
      } else if (asset.endsWith('.tgz') || asset.endsWith('.tar.gz')) {
        _dlStatus = '正在解压 ngrok...';
        _dlPercent = 99;
        _extractNgrokTgz(tmp.readAsBytesSync(), target);
        if (tmp.existsSync()) tmp.deleteSync();
      } else {
        if (target.existsSync()) target.deleteSync();
        tmp.renameSync(target.path);
      }

      if (!Platform.isWindows) {
        Process.runSync('chmod', ['755', target.path]);
      }
      _cachedNgrokPath = '';
      _cachedNgrokVer = '';
      unawaited(warmNgrokVersionAsync(target));
      _dlActive = false;
      _dlPaused = false;
      _dlPercent = 100;
      _dlStatus = '安装完成';
      _dlError = '';
    } catch (e) {
      _dlActive = false;
      _dlPaused = false;
      _dlError = '下载失败: $e';
      _dlStatus = '';
    } finally {
      client.close(force: true);
    }
  }

  void _extractNgrokZip(Uint8List bytes, File target) {
    final archive = ZipDecoder().decodeBytes(bytes);
    for (final file in archive) {
      if (!file.isFile) continue;
      final base = p.basename(file.name).toLowerCase();
      if (base == 'ngrok' || base == 'ngrok.exe') {
        target.writeAsBytesSync(file.content as List<int>, flush: true);
        return;
      }
    }
    throw StateError('压缩包中未找到 ngrok 可执行文件');
  }

  void _extractNgrokTgz(Uint8List bytes, File target) {
    final gz = const GZipDecoder().decodeBytes(bytes);
    final archive = TarDecoder().decodeBytes(gz);
    for (final file in archive) {
      if (!file.isFile) continue;
      final base = p.basename(file.name).toLowerCase();
      if (base == 'ngrok' || base == 'ngrok.exe') {
        target.writeAsBytesSync(file.content as List<int>, flush: true);
        return;
      }
    }
    throw StateError('压缩包中未找到 ngrok 可执行文件');
  }

  Future<Map<String, dynamic>> importNgrokBytes(
    String filename,
    Uint8List data,
  ) async {
    if (data.length < 100000) {
      return {
        'ok': false,
        'error': '文件过小，不像有效的 ngrok 可执行文件或压缩包。',
      };
    }
    final nameL = filename.toLowerCase();
    final isZip = nameL.endsWith('.zip') ||
        (data[0] == 0x50 && data[1] == 0x4B && data[2] == 0x03 && data[3] == 0x04);
    final isTgz = !isZip &&
        (nameL.endsWith('.tgz') ||
            nameL.endsWith('.tar.gz') ||
            (data[0] == 0x1F && data[1] == 0x8B));
    if (!isZip && !isTgz) {
      final isPe = data[0] == 0x4D && data[1] == 0x5A;
      final isElf = data[0] == 0x7F &&
          data[1] == 0x45 &&
          data[2] == 0x4C &&
          data[3] == 0x46;
      final isMachO = (data[0] == 0xCF && data[1] == 0xFA) ||
          (data[0] == 0xFE && data[1] == 0xED) ||
          (data[0] == 0xCA && data[1] == 0xFE);
      if (!isPe && !isElf && !isMachO) {
        return {
          'ok': false,
          'error': '文件格式不受支持，请选择官方下载的 ngrok 可执行文件、.zip 或 .tgz 压缩包。',
        };
      }
    }

    cancelDownload();
    await stopAll();
    final info = getNgrokDownloadInfo();
    final target = info['target'] as File;
    target.parent.createSync(recursive: true);

    try {
      if (isZip) {
        _extractNgrokZip(data, target);
      } else if (isTgz) {
        _extractNgrokTgz(data, target);
      } else {
        target.writeAsBytesSync(data, flush: true);
      }
      if (!Platform.isWindows) {
        Process.runSync('chmod', ['755', target.path]);
      }
      _cachedNgrokPath = '';
      _cachedNgrokVer = '';
      final ver = getNgrokVersion(target);
      _dlActive = false;
      _dlPaused = false;
      _dlPercent = 100;
      _dlStatus = '导入完成';
      _dlError = '';
      return {
        'ok': true,
        'path': target.path,
        'version': ver,
        'message': '已导入 ngrok${ver.isNotEmpty ? " v$ver" : ""}',
      };
    } catch (e) {
      return {'ok': false, 'error': '导入失败: $e'};
    }
  }

  Future<Map<String, dynamic>> uninstallNgrok() async {
    await stopAll();
    final exe = Platform.isWindows ? 'ngrok.exe' : 'ngrok';
    final localBin = File(p.join(StoragePaths.instance.binDir.path, exe));
    if (!localBin.existsSync()) {
      return {
        'ok': false,
        'error': '仅支持移除项目 bin/ 目录内由本应用管理的 ngrok。',
      };
    }
    try {
      localBin.deleteSync();
      if (Platform.isAndroid && PrivilegedExecutor.instance.isActive) {
        try {
          await PrivilegedExecutor.instance.fsOp(
            action: 'delete',
            src: '$kAndroidExecBinDir/$exe',
          );
        } catch (_) {}
      }
      _cachedNgrokPath = '';
      _cachedNgrokVer = '';
      return {'ok': true, 'message': '已移除本地 ngrok 副本'};
    } catch (e) {
      return {'ok': false, 'error': '移除失败: $e'};
    }
  }

  Future<Map<String, dynamic>> startTunnel(
    Map<String, dynamic> profile,
    int localPort, {
    bool forceLegacyDomainFlag = false,
  }) async {
    _scrubLegacyYmlFiles();
    final pid = (profile['id'] ?? 'default').toString();
    final binary = findNgrok();
    if (binary == null) {
      return {'ok': false, 'error': '未检测到 ngrok，请先在「外网与隧道」或向导中下载安装。'};
    }

    final token =
        sanitizeNgrokAuthtoken((profile['ngrok_authtoken'] ?? '').toString());
    final domain =
        normalizeNgrokDomain((profile['ngrok_domain'] ?? '').toString());

    if (token.isEmpty && !hasSystemNgrokConfig()) {
      return {
        'ok': false,
        'error':
            '请先填写 ngrok Authtoken（可从 dashboard.ngrok.com 获取），或在本机执行 ngrok config add-authtoken。',
      };
    }

    await stopTunnel(pid);

    final ver = getNgrokVersion(binary);
    final useLegacyDomain =
        forceLegacyDomainFlag || (ver.isNotEmpty && _isNgrokVersionBefore316(ver));

    String? configPathArg;
    String? preRunShell;
    Map<String, String>? env;

    if (token.isNotEmpty) {
      env = {'NGROK_AUTHTOKEN': token};
      // Never persist the authtoken to disk: ngrok reads NGROK_AUTHTOKEN from
      // the process environment; the staged config only disables the web UI.
      const yamlContent = 'version: "2"\nweb_addr: false\n';
      if (Platform.isAndroid && !isAndroidDirectExecutablePath(binary.path)) {
        final key = sanitizeNgrokProfileKey(pid);
        final runDir = '/data/local/tmp/agent_mcp_run/ngrok_$key';
        final stagedCfg = '$runDir/ngrok.yml';
        final b64 = base64Encode(utf8.encode(yamlContent));
        preRunShell =
            'mkdir -p ${posixShellQuote(runDir)} && printf %s ${posixShellQuote(b64)} | base64 -d > ${posixShellQuote(stagedCfg)} && chmod 600 ${posixShellQuote(stagedCfg)}';
        configPathArg = stagedCfg;
      } else {
        final cfgFile = resolveNgrokConfigFile(pid);
        cfgFile.parent.createSync(recursive: true);
        cfgFile.writeAsStringSync(yamlContent, flush: true);
        if (!Platform.isWindows) {
          try {
            Process.runSync('chmod', ['600', cfgFile.path]);
          } catch (_) {}
        }
        configPathArg = cfgFile.path;
      }
    }

    final args = buildNgrokHttpArgs(
      localPort: localPort,
      domain: domain,
      configPath: configPathArg,
      useLegacyDomainFlag: useLegacyDomain,
    );

    try {
      final proc = await ManagedBinaryProcess.start(
        binary,
        args,
        environment: env,
        preRunShellSnippet: preRunShell,
      );
      final tp = _NgrokProc(
        profileId: pid,
        proc: proc,
        configuredDomain: domain,
      );
      _procs[pid] = tp;
      onStateChanged?.call();

      void handleLine(String rawLine) {
        final line = rawLine.trim();
        if (line.isEmpty) return;
        tp.lastLines.add(line);
        if (tp.lastLines.length > 16) tp.lastLines.removeAt(0);

        final parsed = parseNgrokLogLine(line);
        if (parsed.unknownUrlFlag &&
            !useLegacyDomain &&
            domain.isNotEmpty &&
            !tp.stopped &&
            !tp.retryingLegacyFlag) {
          tp.retryingLegacyFlag = true;
          tp.stopped = true;
          tp.error = '';
          unawaited(
            startTunnel(profile, localPort, forceLegacyDomainFlag: true),
          );
          return;
        }

        var changed = false;
        if (parsed.liveUrl != null && parsed.liveUrl!.isNotEmpty) {
          if (tp.liveUrl != parsed.liveUrl || !tp.connected) {
            tp.liveUrl = parsed.liveUrl!;
            tp.connected = true;
            tp.error = '';
            changed = true;
          }
        }
        if (parsed.error != null && parsed.error!.isNotEmpty) {
          tp.error = parsed.error!;
          changed = true;
        }
        if (changed) {
          onStateChanged?.call();
        }
      }

      proc.listenLines(handleLine);

      unawaited(
        proc.exitCode.then((rc) {
          tp.exited = true;
          tp.connected = false;
          if (!tp.stopped && rc != 0 && tp.error.isEmpty) {
            final hint = tp.lastLines.isNotEmpty ? tp.lastLines.last : '';
            final parsedHint = parseNgrokLogLine(hint);
            tp.error = parsedHint.error ??
                (hint.isNotEmpty
                    ? '$hint (code=$rc)'
                    : 'ngrok 已退出 (code=$rc)');
          }
          onStateChanged?.call();
        }),
      );

      return {
        'ok': true,
        'pid': proc.pid,
        'mode': 'ngrok',
        if (domain.isNotEmpty) 'domain': domain,
      };
    } on StateError catch (e) {
      return {'ok': false, 'error': e.message};
    } catch (e) {
      return {'ok': false, 'error': '启动 ngrok 失败: $e'};
    }
  }

  Future<Map<String, dynamic>> stopTunnel(String profileId) async {
    final tp = _procs.remove(profileId);
    if (tp != null) {
      tp.stopped = true;
      if (!tp.exited) {
        await tp.proc.kill();
      }
    }
    onStateChanged?.call();
    return {'ok': true};
  }

  Future<void> stopAll() async {
    for (final pid in _procs.keys.toList()) {
      await stopTunnel(pid);
    }
  }
}
