import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ilonatv/companion/tls.dart';
import 'package:ilonatv_protocol/ilonatv_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
    'the certificate is made once, kept, and is what the TV serves',
    () async {
      SharedPreferences.setMockInitialValues({});
      final first = await companionTls();
      final again = await companionTls();
      expect(again.pin, first.pin);
      expect((first.made, again.made), (true, false));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('companionPin'), first.pin);

      final server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        first.context,
      );
      server.listen((r) => r.response.close());
      String? met;
      final client =
          HttpClient(context: SecurityContext(withTrustedRoots: false))
            ..badCertificateCallback = (c, _, _) {
              met = certPin(c.der);
              return true;
            };
      final res = await (await client.getUrl(
        Uri.parse('https://127.0.0.1:${server.port}/'),
      )).close();
      await res.drain<void>();
      expect(met, first.pin);
      client.close(force: true);
      await server.close(force: true);
    },
  );

  test('a certificate that no longer loads is made again', () async {
    SharedPreferences.setMockInitialValues({
      'companionCert': 'broken',
      'companionKey': 'broken',
    });
    final tls = await companionTls();
    expect(tls.made, isTrue);
    expect(tls.pin, hasLength(64));
  });

  test('a made certificate loads into a server context', () {
    final (cert, key) = makeCert();
    expect(
      () => SecurityContext()
        ..useCertificateChainBytes(utf8.encode(cert))
        ..usePrivateKeyBytes(utf8.encode(key)),
      returnsNormally,
    );
  });
}
