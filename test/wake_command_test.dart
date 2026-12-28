// The post-wake desktop command: what the phone hears after "Nexus" is parsed
// against the PC router's small grammar, and a matched command goes to the PC
// over the signed control path (/nexus/action). Anything else is not a
// command and stays a normal Nexus chat message.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/paired_devices.dart';
import 'package:nexus/core/pair_invite.dart' show PairIdentity;
import 'package:nexus/core/wake_command.dart';
import 'package:nexus/mesh/file_transfer_service.dart';
import 'package:nexus/core/link_tls.dart';

Future<String> _signRaw(String key, String canonical) async {
  final Hmac mac = Hmac(sha256, utf8.encode(key));
  return base64Encode(mac.convert(utf8.encode(canonical)).bytes);
}

void main() {
  // Legacy round-trip fixtures use plain HTTP + raw HttpClient helpers.
  // Production TLS/pinning is tested in round6_attack_test.dart.
  LinkTls.debugUsePlainHttp = true;
  group('wake command grammar', () {
    test('parses the small desktop command set', () {
      expect(parseWakeCommand('scroll up')?.text, 'scroll up');
      expect(parseWakeCommand('scroll down')?.text, 'scroll down');
      expect(parseWakeCommand('Scroll Down.')?.text, 'scroll down');
      expect(parseWakeCommand('open calculator')?.text, 'open calculator');
      expect(parseWakeCommand('open Text Editor')?.text, 'open Text Editor');
      expect(parseWakeCommand('click Save')?.text, 'click Save');
      expect(parseWakeCommand('find Send message')?.text, 'find Send message');
      expect(parseWakeCommand('stop')?.text, 'stop');
      expect(parseWakeCommand('stop now')?.text, 'stop');
      expect(parseWakeCommand('cancel')?.text, 'stop');
    });

    test('tidies the wake word a recognizer caught again', () {
      expect(parseWakeCommand('Nexus scroll down')?.text, 'scroll down');
      expect(parseWakeCommand('Nexus! scroll down')?.text, 'scroll down');
      expect(parseWakeCommand('Nexus? scroll down')?.text, 'scroll down');
      expect(isBareWakePhrase('Nexus!'), isTrue);
      expect(isBareWakePhrase('Nexus?'), isTrue);
      expect(parseWakeCommand('hey nexus open files')?.text, 'open files');
      expect(parseWakeCommand('Hey, Nexus. Scroll down.')?.text, 'scroll down');
      expect(parseWakeCommand('scroll down please')?.text, 'scroll down');
      expect(parseWakeCommand('please stop')?.text, 'stop');
    });

    test('anything else is not a command (and stays chat)', () {
      expect(parseWakeCommand(''), isNull);
      expect(parseWakeCommand('   '), isNull);
      expect(parseWakeCommand('what is the weather'), isNull);
      expect(parseWakeCommand('scroll sideways'), isNull);
      expect(parseWakeCommand('open'), isNull);
      expect(parseWakeCommand('click'), isNull);
      expect(parseWakeCommand('find'), isNull);
      expect(parseWakeCommand('stop the music'), isNull);
      expect(parseWakeCommand('tell me a joke'), isNull);
    });
  });

  group('sending a spoken command to the PC', () {
    late HttpServer server;
    late List<Map<String, String>> headersSeen;
    late List<String> pathsSeen;
    late List<String> bodiesSeen;
    int status = HttpStatus.ok;
    String responseBody = '{"ok": true}';

    setUp(() async {
      headersSeen = <Map<String, String>>[];
      pathsSeen = <String>[];
      bodiesSeen = <String>[];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((HttpRequest request) async {
        if (request.method == 'GET' && request.uri.path == kNexusHelloPath) {
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode(<String, Object>{
              'ok': true,
              'id': 'pc-id',
              'name': 'Study PC',
              'nonce': 'n-hello',
            }),
          );
          await request.response.close();
          return;
        }
        pathsSeen.add(request.uri.path);
        headersSeen.add(<String, String>{
          for (final String name in <String>[
            kHeaderDevice,
            kHeaderName,
            kHeaderNonce,
            kHeaderTimestamp,
            kHeaderSignature,
          ])
            if (request.headers.value(name) != null)
              name: request.headers.value(name)!,
        });
        bodiesSeen.add(await utf8.decodeStream(request));
        request.response.statusCode = status;
        request.response.headers.contentType = ContentType.json;
        request.response.write(responseBody);
        await request.response.close();
      });
      status = HttpStatus.ok;
      responseBody = '{"ok": true}';
    });

    tearDown(() async {
      await server.close(force: true);
    });

    PairedDevice pc({int? port, String code = 'control-key'}) => PairedDevice(
      id: 'pc-000000000000000000000000000001',
      name: 'Study PC',
      publicKey: 'pc-key',
      addresses: const <String>['127.0.0.1'],
      port: port ?? server.port,
      code: code,
      platform: 'linux',
    );

    test('POSTs the command to /nexus/action, signed and intact', () async {
      final FileTransferService service = FileTransferService(
        port: 0,
        token: 'unused',
        bindLadder: const <int>[0],
      );
      final NexusRequestResult result = await service.sendAction(
        pc(),
        'scroll down',
      );

      expect(result.ok, isTrue);
      expect(result.message, contains('Study PC'));
      expect(pathsSeen, <String>[kNexusActionPath]);
      expect(jsonDecode(bodiesSeen.single), <String, Object>{
        'command': 'scroll down',
      });
      final Map<String, String> headers = headersSeen.single;
      expect(headers[kHeaderDevice], PairIdentity.current.id);
      expect(headers[kHeaderName], PairIdentity.current.name);
      expect(headers[kHeaderNonce], isNotEmpty);
      final int ts = int.parse(headers[kHeaderTimestamp]!);
      final String expected = await _signRaw(
        'control-key',
        actionSignaturePayload(
          senderId: PairIdentity.current.id,
          nonce: headers[kHeaderNonce]!,
          ts: ts,
          command: 'scroll down',
        ),
      );
      expect(headers[kHeaderSignature], expected);
    });

    test('the signature covers the command text', () async {
      final String a = actionSignaturePayload(
        senderId: 'p',
        nonce: 'n',
        ts: 1,
        command: 'scroll down',
      );
      final String b = actionSignaturePayload(
        senderId: 'p',
        nonce: 'n',
        ts: 1,
        command: 'scroll up',
      );
      expect(a, isNot(b));
      expect(
        a,
        'nexus/control/v1|p|n|1|action|scroll down',
      );
    });

    test('a PC refusal is reported with its own sentence', () async {
      status = HttpStatus.forbidden;
      responseBody = jsonEncode(<String, Object>{
        'ok': false,
        'error': 'not allowed yet',
        'permission': 'controlActions',
        'message':
            'Not allowed yet — TV-PC has not allowed Nexus to control the PC. '
            'Ask TV-PC in Settings > Permissions, then try again.',
      });
      final FileTransferService service = FileTransferService(
        port: 0,
        token: 'unused',
        bindLadder: const <int>[0],
      );
      final NexusRequestResult result = await service.sendAction(
        pc(),
        'open files',
      );
      expect(result.ok, isFalse);
      expect(result.message, contains('Not allowed yet'));
      expect(result.message, contains('TV-PC'));
    });

    test('an unreachable PC says so plainly', () async {
      // A port nothing listens on: bind one, close it, dial that.
      final ServerSocket probe = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final int closedPort = probe.port;
      await probe.close();
      final FileTransferService service = FileTransferService(
        port: 0,
        token: 'unused',
        bindLadder: const <int>[0],
      );
      final NexusRequestResult result = await service.sendAction(
        pc(port: closedPort),
        'stop',
      );
      expect(result.ok, isFalse);
      expect(result.message, contains("isn't reachable"));
    });

    test('unsigned when the pairing has no code of its own', () async {
      final FileTransferService service = FileTransferService(
        port: 0,
        token: 'unused',
        bindLadder: const <int>[0],
      );
      final PairedDevice device = PairedDevice(
        id: 'pc-000000000000000000000000000002',
        name: 'Old PC',
        publicKey: 'pc-key',
        addresses: const <String>['127.0.0.1'],
        port: server.port,
      );
      final NexusRequestResult result = await service.sendAction(
        device,
        'scroll up',
      );
      expect(result.ok, isTrue);
      expect(headersSeen.single.containsKey(kHeaderSignature), isFalse);
    });
  });
}
