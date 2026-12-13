import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';

import '../db/store.dart';

String fingerprint(List<int> der) =>
    sha256.convert(der).toString().toUpperCase();

class Identity {
  final SecurityContext context;
  final String fingerprintHex;
  Identity(this.context, this.fingerprintHex);
  // This domain separator prevents using a pairing proof for any other
  // signature. Both TLS identities and this one-time invitation are bound.
  static Uint8List _payload(
    String from,
    String to,
    String nonce,
    String alias,
    String digits,
  ) => utf8.encode(
    jsonEncode(['OmniMusic pairing v1', from, to, nonce, alias, digits]),
  );

  Future<Json> provePairing(
    Store db,
    String remotePin,
    String nonce,
    String alias,
    String digits,
  ) async {
    if (!RegExp(r'^[0-9a-f-]{36}$').hasMatch(nonce)) {
      throw const FormatException('Pairing challenge');
    }
    final keys = await db.read('private', 'identity');
    final payload = _payload(fingerprintHex, remotePin, nonce, alias, digits);
    final signature = await _sign(keys['key'] as String, payload);
    return {
      'alias': alias,
      'code': digits,
      'certificate': keys['cert'],
      'signature': signature,
    };
  }

  static Future<String> _sign(String pem, Uint8List payload) => Isolate.run(() {
    final key = CryptoUtils.rsaPrivateKeyFromPem(pem);
    return base64Encode(CryptoUtils.rsaSign(key, payload));
  });

  bool verifyPairing(String id, String nonce, Json data) {
    final pem = data['certificate'], signature = data['signature'];
    final alias = data['alias'], digits = data['code'];
    if (nonce.isEmpty ||
        id == fingerprintHex ||
        alias is! String ||
        alias.trim().isEmpty ||
        alias.length > 128 ||
        digits is! String ||
        !RegExp(r'^\d{6}$').hasMatch(digits) ||
        pem is! String ||
        pem.length > 8192 ||
        signature is! String ||
        signature.length > 700) {
      return false;
    }
    try {
      if (fingerprint(CryptoUtils.getBytesFromPEMString(pem)) != id) {
        return false;
      }
      final info = X509Utils.x509CertificateFromPem(pem)
          .tbsCertificate!
          .subjectPublicKeyInfo;
      final hex = info.bytes!;
      if (hex.length.isOdd || hex.length > 1200) return false;
      final bytes = Uint8List.fromList([
        for (int i = 0; i < hex.length; i += 2)
          int.parse(hex.substring(i, i + 2), radix: 16),
      ]);
      final key = CryptoUtils.rsaPublicKeyFromDERBytes(bytes);
      if (key.modulus!.bitLength < 2048 ||
          key.modulus!.bitLength > 4096 ||
          key.exponent != BigInt.from(65537)) {
        return false;
      }
      return CryptoUtils.rsaVerify(
        key,
        _payload(id, fingerprintHex, nonce, alias, digits),
        base64Decode(signature),
      );
    } on Object {
      return false;
    }
  }

  static Future<Identity> open(Store db) async {
    var keys = await db.read('private', 'identity');
    if (keys.isEmpty) {
      keys = await Isolate.run(() {
        final pair = CryptoUtils.generateRSAKeyPair();
        final priv = pair.privateKey as RSAPrivateKey,
            pub = pair.publicKey as RSAPublicKey;
        final csr = X509Utils.generateRsaCsrPem({'CN': 'OmniMusic'}, priv, pub);
        return <String, dynamic>{
          'cert': X509Utils.generateSelfSignedCertificate(priv, csr, 3650),
          'key': CryptoUtils.encodeRSAPrivateKeyToPem(priv),
        };
      });
      await db.put('private', 'identity', keys);
    }
    final context = SecurityContext()
      ..useCertificateChainBytes(utf8.encode(keys['cert']))
      ..usePrivateKeyBytes(utf8.encode(keys['key']));
    return Identity(
      context,
      fingerprint(CryptoUtils.getBytesFromPEMString(keys['cert'])),
    );
  }
}
