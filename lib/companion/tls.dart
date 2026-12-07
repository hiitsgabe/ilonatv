import 'dart:convert';
import 'dart:io';

import 'package:basic_utils/basic_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:ilonatv_protocol/ilonatv_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The companion server's certificate, made on the first start and kept, so
/// its pin stays what every paired phone holds. PairingProvider.kt reads
/// companionPin for the installer. [made] is true when it is new: tokens given
/// before it were never pinned, so they go.
Future<({SecurityContext context, String pin, bool made})>
companionTls() async {
  final prefs = await SharedPreferences.getInstance();
  final savedCert = prefs.getString('companionCert');
  final savedKey = prefs.getString('companionKey');
  if (savedCert != null && savedKey != null) {
    try {
      return (
        context: _context(savedCert, savedKey),
        pin: await _pin(prefs, savedCert),
        made: false,
      );
    } catch (e) {
      // A certificate that no longer loads would keep the Companion off for good.
      debugPrint('companion certificate unusable, making a new one: $e');
    }
  }
  final (cert, key) = await compute((_) => makeCert(), null);
  await prefs.setString('companionKey', key);
  await prefs.setString('companionCert', cert);
  return (
    context: _context(cert, key),
    pin: await _pin(prefs, cert),
    made: true,
  );
}

SecurityContext _context(String cert, String key) => SecurityContext()
  ..useCertificateChainBytes(utf8.encode(cert))
  ..usePrivateKeyBytes(utf8.encode(key));

Future<String> _pin(SharedPreferences prefs, String cert) async {
  final pin = certPin(CryptoUtils.getBytesFromPEMString(cert));
  if (prefs.getString('companionPin') != pin) {
    await prefs.setString('companionPin', pin);
  }
  return pin;
}

(String cert, String key) makeCert() {
  final pair = CryptoUtils.generateEcKeyPair();
  final private = pair.privateKey as ECPrivateKey;
  final csr = X509Utils.generateEccCsrPem(
    {'CN': 'Ilona TV'},
    private,
    pair.publicKey as ECPublicKey,
  );
  return (
    X509Utils.generateSelfSignedCertificate(private, csr, 36500),
    CryptoUtils.encodeEcPrivateKeyToPem(private),
  );
}
