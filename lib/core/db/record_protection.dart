import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// Small OS-protected key, authenticated ciphertext in the existing SQLite
/// record. A missing or locked key must never silently create plaintext data.
class RecordProtection {
  final Future<String?> Function(String) read;
  final Future<void> Function(String, String) write;
  RecordProtection(this.read, this.write);
  static const keyName = 'omnimusic.local.v1';
  static const prefix = 'omni-sealed-v1.';
  final _random = Random.secure();
  Future<Uint8List?>? _unlocking;
  Uint8List? _key;
  Uint8List _randomBytes(int length) =>
      Uint8List.fromList(List.generate(length, (_) => _random.nextInt(256)));

  Future<Uint8List?> _load(bool create) async {
    final raw = await read(keyName);
    if (raw != null) {
      final data = base64Decode(raw);
      if (data.length != 32) throw StateError('Invalid secure key');
      return data;
    }
    if (!create) return null;
    final key = _randomBytes(32);
    await write(keyName, base64Encode(key));
    if (await read(keyName) != base64Encode(key)) {
      throw StateError('Secure key unavailable');
    }
    return key;
  }

  Future<Uint8List> _unlock(bool create) async {
    if (_key != null) return _key!;
    final task = _unlocking ??= _load(create);
    try {
      final key = await task;
      if (key == null) throw StateError('Secure key unavailable');
      _key = key;
      return key;
    } finally {
      if (identical(task, _unlocking)) _unlocking = null;
    }
  }

  static bool sensitive(String bucket, Map value) => switch (bucket) {
    'private' || 'peers' || 'storage' => value.isNotEmpty,
    'plugins' =>
      value['rollback'] != null ||
          (value['settingsValues'] as Map?)?.isNotEmpty == true,
    _ => false,
  };

  Future<GCMBlockCipher> _cipher(
    String bucket,
    String id,
    Uint8List nonce,
    bool encrypt,
  ) async {
    final key = await _unlock(encrypt);
    final aad = utf8.encode(jsonEncode(['OmniMusic', 1, bucket, id]));
    return GCMBlockCipher(AESEngine())
      ..init(encrypt, AEADParameters(KeyParameter(key), 128, nonce, aad));
  }

  Future<String> seal(String bucket, String id, String value) async {
    final nonce = _randomBytes(12);
    final cipher = await _cipher(bucket, id, nonce, true);
    final bytes =
        (BytesBuilder(copy: false)
              ..add(nonce)
              ..add(cipher.process(utf8.encode(value))))
            .takeBytes();
    return '$prefix${base64Encode(bytes)}';
  }

  Future<String> open(String bucket, String id, String value) async {
    if (!value.startsWith(prefix)) {
      throw const FormatException('Unknown record version');
    }
    final raw = base64Decode(value.substring(prefix.length));
    if (raw.length < 28) {
      throw const FormatException('Incomplete protected record');
    }
    final cipher = await _cipher(
      bucket,
      id,
      Uint8List.sublistView(raw, 0, 12),
      false,
    );
    return utf8.decode(cipher.process(Uint8List.sublistView(raw, 12)));
  }
}
