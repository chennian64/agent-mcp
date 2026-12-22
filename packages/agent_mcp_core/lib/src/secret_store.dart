import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:win32/win32.dart';

/// At-rest protection for small secrets stored in `mcp_config.json`
/// (currently `ngrok_authtoken`).
///
/// Windows uses user-scoped DPAPI (`CryptProtectData`), so the ciphertext is
/// bound to the current Windows account and machine without keeping a key on
/// disk. Other platforms fall back to HMAC-SHA256 CTR + HMAC tag with a random
/// per-install key stored under `data/secret.key` (chmod 600).
const String kSecretEncPrefix = 'enc:v1:';
const int _kCryptProtectUiForbidden = 0x1;

bool isProtectedSecret(String value) => value.startsWith(kSecretEncPrefix);

String protectSecret(String plaintext, {required String keyDir}) {
  if (plaintext.isEmpty || isProtectedSecret(plaintext)) return plaintext;
  if (Platform.isWindows) {
    return '$kSecretEncPrefix' 'dpapi:${_dpapiProtect(plaintext)}';
  }
  return '$kSecretEncPrefix' 'local:${_localProtect(plaintext, keyDir)}';
}

/// Returns the original plaintext for legacy unencrypted values; returns an
/// empty string when a protected value cannot be decrypted on this machine.
String revealSecret(String stored, {required String keyDir}) {
  if (stored.isEmpty || !isProtectedSecret(stored)) return stored;
  final body = stored.substring(kSecretEncPrefix.length);
  try {
    if (body.startsWith('dpapi:')) {
      if (!Platform.isWindows) return '';
      return _dpapiUnprotect(body.substring(6));
    }
    if (body.startsWith('local:')) {
      return _localUnprotect(body.substring(6), keyDir);
    }
  } catch (_) {}
  return '';
}

String _dpapiProtect(String plaintext) {
  final bytes = utf8.encode(plaintext);
  final inBuf = calloc<Uint8>(bytes.length);
  final inBlob = calloc<CRYPT_INTEGER_BLOB>();
  final outBlob = calloc<CRYPT_INTEGER_BLOB>();
  try {
    inBuf.asTypedList(bytes.length).setAll(0, bytes);
    inBlob.ref.cbData = bytes.length;
    inBlob.ref.pbData = inBuf;
    final ok = CryptProtectData(
      inBlob,
      nullptr,
      nullptr,
      nullptr,
      nullptr,
      _kCryptProtectUiForbidden,
      outBlob,
    );
    if (ok == 0) {
      throw StateError('CryptProtectData failed');
    }
    final out = outBlob.ref.pbData.asTypedList(outBlob.ref.cbData);
    return base64Encode(out);
  } finally {
    if (outBlob.ref.pbData != nullptr) {
      LocalFree(outBlob.ref.pbData.cast());
    }
    free(inBlob);
    free(outBlob);
    free(inBuf);
  }
}

String _dpapiUnprotect(String encoded) {
  final bytes = base64Decode(encoded);
  final inBuf = calloc<Uint8>(bytes.length);
  final inBlob = calloc<CRYPT_INTEGER_BLOB>();
  final outBlob = calloc<CRYPT_INTEGER_BLOB>();
  try {
    inBuf.asTypedList(bytes.length).setAll(0, bytes);
    inBlob.ref.cbData = bytes.length;
    inBlob.ref.pbData = inBuf;
    final ok = CryptUnprotectData(
      inBlob,
      nullptr,
      nullptr,
      nullptr,
      nullptr,
      _kCryptProtectUiForbidden,
      outBlob,
    );
    if (ok == 0) {
      throw StateError('CryptUnprotectData failed');
    }
    final out = Uint8List.fromList(
      outBlob.ref.pbData.asTypedList(outBlob.ref.cbData),
    );
    return utf8.decode(out);
  } finally {
    if (outBlob.ref.pbData != nullptr) {
      LocalFree(outBlob.ref.pbData.cast());
    }
    free(inBlob);
    free(outBlob);
    free(inBuf);
  }
}

Uint8List _localKey(String keyDir) {
  final dir = Directory(keyDir);
  dir.createSync(recursive: true);
  final f = File(p.join(keyDir, 'secret.key'));
  if (f.existsSync()) {
    final raw = f.readAsBytesSync();
    if (raw.length >= 32) return Uint8List.sublistView(raw, 0, 32);
  }
  final rng = Random.secure();
  final key = Uint8List.fromList(List.generate(32, (_) => rng.nextInt(256)));
  f.writeAsBytesSync(key, flush: true);
  if (!Platform.isWindows) {
    try {
      Process.runSync('chmod', ['600', f.path]);
    } catch (_) {}
  }
  return key;
}

Uint8List _streamXor(Uint8List data, Uint8List encKey, Uint8List iv) {
  final out = Uint8List(data.length);
  var counter = 0;
  var offset = 0;
  final hmac = Hmac(sha256, encKey);
  while (offset < data.length) {
    final ctrBlock = <int>[
      ...iv,
      (counter >> 24) & 0xFF,
      (counter >> 16) & 0xFF,
      (counter >> 8) & 0xFF,
      counter & 0xFF,
    ];
    final keystream = hmac.convert(ctrBlock).bytes;
    final n = min(32, data.length - offset);
    for (var i = 0; i < n; i++) {
      out[offset + i] = data[offset + i] ^ keystream[i];
    }
    offset += n;
    counter++;
  }
  return out;
}

String _localProtect(String plaintext, String keyDir) {
  final key = _localKey(keyDir);
  final encKey = Uint8List.fromList(
    Hmac(sha256, key).convert(utf8.encode('enc')).bytes,
  );
  final macKey = Uint8List.fromList(
    Hmac(sha256, key).convert(utf8.encode('mac')).bytes,
  );
  final rng = Random.secure();
  final iv = Uint8List.fromList(List.generate(16, (_) => rng.nextInt(256)));
  final plain = Uint8List.fromList(utf8.encode(plaintext));
  final cipher = _streamXor(plain, encKey, iv);
  final tag = Hmac(sha256, macKey).convert([...iv, ...cipher]).bytes;
  return base64Encode([...iv, ...tag, ...cipher]);
}

String _localUnprotect(String encoded, String keyDir) {
  final raw = base64Decode(encoded);
  if (raw.length < 48) throw StateError('Malformed secret payload');
  final key = _localKey(keyDir);
  final encKey = Uint8List.fromList(
    Hmac(sha256, key).convert(utf8.encode('enc')).bytes,
  );
  final macKey = Uint8List.fromList(
    Hmac(sha256, key).convert(utf8.encode('mac')).bytes,
  );
  final iv = Uint8List.fromList(raw.sublist(0, 16));
  final tag = raw.sublist(16, 48);
  final cipher = Uint8List.fromList(raw.sublist(48));
  final expected = Hmac(sha256, macKey).convert([...iv, ...cipher]).bytes;
  var diff = 0;
  for (var i = 0; i < 32; i++) {
    diff |= tag[i] ^ expected[i];
  }
  if (diff != 0) throw StateError('Secret integrity check failed');
  return utf8.decode(_streamXor(cipher, encKey, iv));
}
