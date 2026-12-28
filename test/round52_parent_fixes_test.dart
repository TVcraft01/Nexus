// Round 52 parent fixes: zero-length frames and phone file-link HTTP parity.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/link_tls.dart';
import 'package:nexus/core/protocol.dart';
import 'package:nexus/mesh/file_transfer_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('FrameDecoder refuses a zero-length frame like the PC reader', () {
    final FrameDecoder d = FrameDecoder();
    d.add(<int>[0, 0, 0, 0]);
    expect(d.takeFrames(), isNull);
    expect(d.failed, isTrue);
  });

  test('phone file link bounds hello and rejects bad headers/methods',
      () async {
    HttpOverrides.global = null;
    LinkTls.debugUsePlainHttp = true;
    final Directory dir =
        Directory.systemTemp.createTempSync('nexus_r52_filelink_');
    final FileTransferService rx = FileTransferService(
      port: 0,
      directory: () async => dir,
      token: 'r52-token-0123456789',
    );
    await rx.start();
    addTearDown(() async {
      await rx.stop();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
      LinkTls.debugUsePlainHttp = false;
    });
    expect(rx.running, isTrue, reason: rx.problem ?? 'no problem said');

    final HttpClient client = HttpClient();
    addTearDown(() => client.close(force: true));

    // 30 hello calls allowed, the 31st from the same address is limited.
    for (int i = 0; i < kMaxHelloPerIp; i++) {
      final HttpClientRequest req = await client.getUrl(
        Uri(
          scheme: 'http',
          host: '127.0.0.1',
          port: rx.boundPort,
          path: kNexusHelloPath,
        ),
      );
      final HttpClientResponse res = await req.close();
      expect(res.statusCode, 200, reason: 'hello $i');
      await res.drain<void>();
    }
    final HttpClientRequest over = await client.getUrl(
      Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: rx.boundPort,
        path: kNexusHelloPath,
      ),
    );
    final HttpClientResponse overRes = await over.close();
    expect(overRes.statusCode, 429);
    await overRes.drain<void>();

    // Known path with wrong method is 405.
    final HttpClientRequest wrong = await client.postUrl(
      Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: rx.boundPort,
        path: kNexusHelloPath,
      ),
    );
    wrong.contentLength = 0;
    final HttpClientResponse wrongRes = await wrong.close();
    expect(wrongRes.statusCode, 405);
    await wrongRes.drain<void>();

    // Transfer-Encoding: chunked is refused before any route.
    final Socket raw = await Socket.connect('127.0.0.1', rx.boundPort);
    raw.write(
      'GET $kNexusHelloPath HTTP/1.1\r\n'
      'Host: 127.0.0.1\r\n'
      'Transfer-Encoding: chunked\r\n'
      '\r\n'
      '2\r\n{}\r\n0\r\n\r\n',
    );
    await raw.flush();
    final String reply = await () async {
      final List<int> buf = <int>[];
      await for (final List<int> chunk
          in raw.timeout(const Duration(seconds: 2))) {
        buf.addAll(chunk);
        if (buf.length > 16) break;
      }
      return utf8.decode(buf, allowMalformed: true);
    }();
    raw.destroy();
    expect(reply, contains(' 400 '));
  });
}
