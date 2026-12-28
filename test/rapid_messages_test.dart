import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexus/core/ollama_service.dart';
import 'package:nexus/core/serial_queue.dart';

void main() {
  group('rapid messages', () {
    for (final int count in <int>[3, 5, 10]) {
      test('$count quick messages with a slow model all run in order', () async {
        final SerialQueue queue = SerialQueue();
        final List<int> started = <int>[];
        final List<Future<int>> answers = <Future<int>>[];
        for (int i = 0; i < count; i++) {
          answers.add(
            queue.run(() async {
              started.add(i);
              await Future<void>.delayed(const Duration(milliseconds: 5));
              return i;
            }),
          );
        }
        expect(
          await Future.wait(answers),
          List<int>.generate(count, (int i) => i),
        );
        expect(started, List<int>.generate(count, (int i) => i));
      });
    }

    test('a serial queue runs quick messages in order, each gets its answer', () async {
      final SerialQueue queue = SerialQueue();
      final List<String> order = <String>[];
      final Completer<void> first = Completer<void>();

      final Future<String> a = queue.run(() async {
        order.add('start a');
        await first.future;
        order.add('end a');
        return 'answer a';
      });
      final Future<String> b = queue.run(() async {
        order.add('start b');
        order.add('end b');
        return 'answer b';
      });
      final Future<String> c = queue.run(() async {
        order.add('start c');
        order.add('end c');
        return 'answer c';
      });

      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(order, <String>['start a'], reason: 'b waits for a');
      first.complete();
      expect(await a, 'answer a');
      expect(await b, 'answer b');
      expect(await c, 'answer c');
      expect(order, <String>[
        'start a',
        'end a',
        'start b',
        'end b',
        'start c',
        'end c',
      ]);
    });

    test('a failed task does not block the next answer', () async {
      final SerialQueue queue = SerialQueue();
      final Future<int> bad = queue.run<int>(() async => throw StateError('x'));
      final Future<String> good = queue.run(() async => 'ok');
      await expectLater(bad, throwsStateError);
      expect(await good, 'ok');
    });

    OllamaService serviceFor(
      Future<http.Response> Function(http.Request request) handler,
    ) => OllamaService(
      baseUrl: 'http://192.168.1.100:11434',
      client: MockClient(handler),
      retryBase: Duration.zero,
    );

    test('a real rate limit is retried with backoff and its reason is logged', () async {
      int calls = 0;
      final OllamaService ollama = serviceFor((http.Request request) async {
        calls++;
        if (calls == 1) {
          return http.Response('rate limited', 429);
        }
        if (calls == 2) {
          return http.Response('{"error":"busy"}', 503);
        }
        return http.Response(
          jsonEncode(<String, Object?>{'response': 'Fine.'}),
          200,
        );
      });

      expect(await ollama.generateResponse('hello'), 'Fine.');
      expect(calls, 3, reason: 'two short retries, then the answer');
    });

    test('a model endpoint answering Banned. is retried, not shown', () async {
      int calls = 0;
      final OllamaService ollama = serviceFor((http.Request request) async {
        calls++;
        if (calls == 1) {
          return http.Response(
            jsonEncode(<String, Object?>{'response': 'Banned.'}),
            200,
          );
        }
        return http.Response(
          jsonEncode(<String, Object?>{'response': 'Here is your answer.'}),
          200,
        );
      });

      expect(await ollama.generateResponse('hi'), 'Here is your answer.');
      expect(calls, 2);
    });

    test('persistent quick-repeat refusal becomes a busy sentence, not Banned.', () async {
      final OllamaService ollama = serviceFor((http.Request request) async {
        return http.Response(
          jsonEncode(<String, Object?>{'response': 'Banned.'}),
          200,
        );
      });

      await expectLater(
        ollama.generateResponse('hi'),
        throwsA(
          isA<OllamaException>()
              .having((OllamaException e) => e.message, 'message',
                  contains('busy'))
              .having((OllamaException e) => e.message, 'not banned',
                  isNot(contains('Banned'))),
        ),
      );
    });
  });
}
