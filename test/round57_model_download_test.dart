// Round 57 Job 2: model downloads are big blobs from the network.
// Real loopback HTTP server and real files; no native runtime, no phone.
import 'dart:async';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/brain.dart';
import 'package:nexus/core/llm.dart';

String _sha256Hex(List<int> bytes) => Sha256()
    .toSync()
    .hashSync(bytes)
    .bytes
    .map((int b) => b.toRadixString(16).padLeft(2, '0'))
    .join();

/// A tiny but structurally valid GGUF file: magic, version 3, one tensor,
/// one metadata entry, then deterministic filler bytes.
List<int> _gguf(int length, {int seed = 0}) {
  if (length < 32) throw ArgumentError('need at least 32 bytes');
  final List<int> out = List<int>.generate(
    length,
    (int i) => (i * 7 + seed) % 251,
  );
  out[0] = 0x47;
  out[1] = 0x47;
  out[2] = 0x55;
  out[3] = 0x46;
  out[4] = 3;
  out[5] = 0;
  out[6] = 0;
  out[7] = 0;
  for (int i = 8; i < 24; i++) {
    out[i] = (i == 8 || i == 16) ? 1 : 0;
  }
  return out;
}

String _tempDir(String prefix) =>
    Directory.systemTemp.createTempSync(prefix).path;

/// A runtime that only records what was asked to load.
class _FakeRuntime implements LlmRuntime {
  int loads = 0;
  String? loadedPath;
  List<int>? loadedBytes;

  @override
  Future<void> load(
    String modelPath, {
    required int contextSize,
    required int threads,
  }) async {
    loads++;
    loadedPath = modelPath;
    loadedBytes = File(modelPath).readAsBytesSync();
  }

  @override
  Future<String> generate(
    List<ChatTurn> messages, {
    required int maxTokens,
    required double temperature,
  }) async => 'answer';

  @override
  Stream<String> generateStream(
    List<ChatTurn> messages, {
    required int maxTokens,
    required double temperature,
  }) async* {
    yield 'answer';
  }

  @override
  Future<void> unload() async {}

  @override
  Future<void> dispose() async {}
}

LlmModel _model(
  String name,
  String url,
  List<int> expected, {
  String? sha,
  int? bytes,
}) => LlmModel(
  name: name,
  url: url,
  sha256: sha ?? _sha256Hex(expected),
  bytes: bytes ?? expected.length,
);

Future<HttpServer> _serve(
  Future<void> Function(HttpRequest request) handler,
) async {
  final HttpServer server = await HttpServer.bind(
    InternetAddress.loopbackIPv4,
    0,
  );
  server.listen((HttpRequest request) async {
    try {
      await handler(request);
    } catch (_) {
      try {
        await request.response.close();
      } catch (_) {}
    }
  });
  addTearDown(() => server.close(force: true));
  return server;
}

void main() {
  tearDown(() {
    Llm.debugResetForTesting();
  });

  group('expected hash and size', () {
    test('a different valid model fails its pinned hash and is discarded',
        () async {
      final List<int> promised = _gguf(4096, seed: 1);
      final List<int> served = _gguf(4096, seed: 2);
      final HttpServer server = await _serve((HttpRequest request) async {
        request.response.add(served);
        await request.response.close();
      });
      final Directory dir = Directory(_tempDir('nexus_r57_hash_'));
      addTearDown(() => dir.deleteSync(recursive: true));
      final _FakeRuntime runtime = _FakeRuntime();
      final Llm llm = Llm(
        model: _model(
          'r57-hash',
          'http://127.0.0.1:${server.port}/model.gguf',
          promised,
        ),
        runtime: runtime,
        modelsDir: () async => dir,
      );
      expect(await llm.download(), isFalse);
      expect(llm.status, LlmStatus.unavailable);
      expect(File('${dir.path}/r57-hash.gguf').existsSync(), isFalse);
      expect(File('${dir.path}/r57-hash.gguf.part').existsSync(), isFalse);
      expect(await llm.complete('hello'), '');
      expect(runtime.loads, 0, reason: 'a bad hash is never loaded');
      Llm.debugResetForTesting();
    });

    test('declared wrong length, truncated body and oversized body are refused',
        () async {
      final List<int> payload = _gguf(2048, seed: 3);
      final List<int> oversized = <int>[...payload, 1, 2, 3, 4];
      final List<({String label, List<int> body, int? declared})> cases =
          <({String label, List<int> body, int? declared})>[
            (label: 'wrong declared length', body: payload, declared: payload.length + 7),
            (label: 'truncated body', body: payload.sublist(0, payload.length ~/ 2), declared: -1),
            (label: 'oversized body', body: oversized, declared: -1),
          ];
      for (final ({String label, List<int> body, int? declared}) c in cases) {
        final HttpServer server = await _serve((HttpRequest request) async {
          if (c.declared != null && c.declared! >= 0) {
            request.response.contentLength = c.declared!;
          }
          request.response.add(c.body);
          await request.response.close();
        });
        final Directory dir = Directory(_tempDir('nexus_r57_size_'));
        addTearDown(() => dir.deleteSync(recursive: true));
        final _FakeRuntime runtime = _FakeRuntime();
        final Llm llm = Llm(
          model: _model(
            'r57-size',
            'http://127.0.0.1:${server.port}/model.gguf',
            payload,
          ),
          runtime: runtime,
          modelsDir: () async => dir,
        );
        expect(await llm.download(), isFalse, reason: c.label);
        expect(llm.status, LlmStatus.unavailable, reason: c.label);
        expect(dir.listSync(), isEmpty, reason: c.label);
        expect(runtime.loads, 0, reason: c.label);
        await server.close(force: true);
      }
    });
  });

  group('resume and splicing', () {
    test('an old part is discarded and no Range is sent', () async {
      final List<int> payload = _gguf(4096, seed: 4);
      final List<String?> ranges = <String?>[];
      final List<int> statuses = <int>[];
      final HttpServer server = await _serve((HttpRequest request) async {
        ranges.add(request.headers.value(HttpHeaders.rangeHeader));
        statuses.add(request.response.statusCode);
        request.response.add(payload);
        await request.response.close();
      });
      final Directory dir = Directory(_tempDir('nexus_r57_resume_'));
      addTearDown(() => dir.deleteSync(recursive: true));
      final File part = File('${dir.path}/r57-resume.gguf.part');
      // Bytes that would corrupt the result if anything appended to them.
      part.writeAsBytesSync(List<int>.filled(1024, 0xAA));
      final _FakeRuntime runtime = _FakeRuntime();
      final Llm llm = Llm(
        model: _model(
          'r57-resume',
          'http://127.0.0.1:${server.port}/model.gguf',
          payload,
        ),
        runtime: runtime,
        modelsDir: () async => dir,
      );
      expect(await llm.download(), isTrue);
      expect(ranges, everyElement(isNull),
          reason: 'a download must ask for the whole file, never a range');
      expect(statuses, <int>[200]);
      expect(File('${dir.path}/r57-resume.gguf').readAsBytesSync(), payload);
      expect(part.existsSync(), isFalse);
      Llm.debugResetForTesting();
    });

    test('a partial (206) or Content-Range response is refused', () async {
      final List<int> payload = _gguf(1024, seed: 5);
      final HttpServer server = await _serve((HttpRequest request) async {
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 0-${payload.length - 1}/${payload.length}',
        );
        request.response.add(payload);
        await request.response.close();
      });
      final Directory dir = Directory(_tempDir('nexus_r57_206_'));
      addTearDown(() => dir.deleteSync(recursive: true));
      final Llm llm = Llm(
        model: _model(
          'r57-206',
          'http://127.0.0.1:${server.port}/model.gguf',
          payload,
        ),
        runtime: _FakeRuntime(),
        modelsDir: () async => dir,
      );
      expect(await llm.download(), isFalse);
      expect(dir.listSync(), isEmpty);
      Llm.debugResetForTesting();
    });
  });

  group('not a model at all', () {
    test('matching hash and size on arbitrary bytes is refused before load',
        () async {
      final List<int> notModel = List<int>.generate(512, (int i) => i % 251);
      final LlmModel model = _model(
        'r57-not-model',
        'http://127.0.0.1:1/model.gguf',
        notModel,
      );
      final Directory dir = Directory(_tempDir('nexus_r57_notmodel_'));
      addTearDown(() => dir.deleteSync(recursive: true));
      final File cached = File('${dir.path}/r57-not-model.gguf');
      cached.writeAsBytesSync(notModel);
      expect(await verifyLlmModelFile(cached, model), isFalse);
      expect(isValidGgufHeaderSync(cached.path), isFalse);

      final _FakeRuntime runtime = _FakeRuntime();
      final Llm llm = Llm(
        model: model,
        runtime: runtime,
        modelsDir: () async => dir,
      );
      expect(await llm.complete('hello'), '');
      expect(runtime.loads, 0, reason: 'arbitrary bytes must never load');
      expect(llm.status, LlmStatus.unavailable);
      expect(cached.existsSync(), isFalse,
          reason: 'an invalid cached file is removed');
      Llm.debugResetForTesting();
    });

    test('GGUF header checks reject bad magic, bad version and zero tensors',
        () {
      final Directory dir = Directory(_tempDir('nexus_r57_header_'));
      addTearDown(() => dir.deleteSync(recursive: true));
      final File good = File('${dir.path}/good.gguf');
      good.writeAsBytesSync(_gguf(64, seed: 6));
      expect(isValidGgufHeaderSync(good.path), isTrue);

      final List<int> badMagic = _gguf(64, seed: 7);
      badMagic[0] = 0x42;
      final File magicFile = File('${dir.path}/badmagic.gguf');
      magicFile.writeAsBytesSync(badMagic);
      expect(isValidGgufHeaderSync(magicFile.path), isFalse);

      final List<int> badVersion = _gguf(64, seed: 8);
      badVersion[4] = 99;
      final File versionFile = File('${dir.path}/badversion.gguf');
      versionFile.writeAsBytesSync(badVersion);
      expect(isValidGgufHeaderSync(versionFile.path), isFalse);

      final List<int> noTensors = _gguf(64, seed: 9);
      noTensors[8] = 0;
      final File noTensorFile = File('${dir.path}/notensors.gguf');
      noTensorFile.writeAsBytesSync(noTensors);
      expect(isValidGgufHeaderSync(noTensorFile.path), isFalse);
    });
  });

  group('paths and links', () {
    test('traversal name, traversal directory and symlinked directory are refused',
        () async {
      final Directory root = Directory(_tempDir('nexus_r57_paths_'));
      addTearDown(() => root.deleteSync(recursive: true));
      final Directory real = Directory('${root.path}/models')..createSync();
      final Link linkDir = Link('${root.path}/linked');
      await linkDir.create(real.path);
      final List<int> payload = _gguf(128, seed: 10);
      final _FakeRuntime runtime = _FakeRuntime();

      final Llm traversalName = Llm(
        model: _model('..', 'http://127.0.0.1:1/x', payload),
        runtime: runtime,
        modelsDir: () async => real,
      );
      expect(await traversalName.download(), isFalse);
      Llm.debugResetForTesting();

      final Llm traversalDir = Llm(
        model: _model('r57-trav', 'http://127.0.0.1:1/x', payload),
        runtime: runtime,
        modelsDir: () async => Directory('${real.path}/../models'),
      );
      expect(await traversalDir.download(), isFalse);
      Llm.debugResetForTesting();

      final Llm symlinkDir = Llm(
        model: _model('r57-linkdir', 'http://127.0.0.1:1/x', payload),
        runtime: runtime,
        modelsDir: () async => Directory(linkDir.path),
      );
      expect(await symlinkDir.download(), isFalse);
      Llm.debugResetForTesting();

      expect(real.listSync(), isEmpty);
      expect(root.listSync().map((e) => e.path.split('/').last).toSet(),
          <String>{'models', 'linked'});
    });

    test('a symlink target, .part and model name with .. never redirects',
        () async {
      final Directory root = Directory(_tempDir('nexus_r57_links_'));
      addTearDown(() => root.deleteSync(recursive: true));
      final Directory models = Directory('${root.path}/models')..createSync();
      final File outside = File('${root.path}/outside.txt')
        ..writeAsStringSync('UNCHANGED');
      final List<int> payload = _gguf(128, seed: 11);
      final HttpServer server = await _serve((HttpRequest request) async {
        request.response.add(payload);
        await request.response.close();
      });
      final String url = 'http://127.0.0.1:${server.port}/model.gguf';

      final File targetLink = File('${models.path}/r57-link.gguf');
      await Link(targetLink.path).create(outside.path);
      final Llm llm1 = Llm(
        model: _model('r57-link', url, payload),
        runtime: _FakeRuntime(),
        modelsDir: () async => models,
      );
      expect(await llm1.download(), isFalse);
      expect(outside.readAsStringSync(), 'UNCHANGED');
      expect(FileSystemEntity.typeSync(targetLink.path, followLinks: false),
          FileSystemEntityType.link);
      Llm.debugResetForTesting();
      await Link(targetLink.path).delete();

      final File partLink = File('${models.path}/r57-link.gguf.part');
      await Link(partLink.path).create(outside.path);
      final Llm llm2 = Llm(
        model: _model('r57-link', url, payload),
        runtime: _FakeRuntime(),
        modelsDir: () async => models,
      );
      expect(await llm2.download(), isFalse);
      expect(outside.readAsStringSync(), 'UNCHANGED');
      expect(FileSystemEntity.typeSync(partLink.path, followLinks: false),
          FileSystemEntityType.link);
      Llm.debugResetForTesting();
      await Link(partLink.path).delete();

      final LlmModel bad = _model('../escape', url, payload);
      expect(isSafeModelFileName(bad.name), isFalse);
      final Llm llm3 = Llm(
        model: bad,
        runtime: _FakeRuntime(),
        modelsDir: () async => models,
      );
      expect(await llm3.download(), isFalse);
      expect(File('${root.path}/escape.gguf').existsSync(), isFalse);
      expect(models.listSync(), isEmpty);
      Llm.debugResetForTesting();
    });
  });

  group('disk space', () {
    test('space is checked before the request and too little refuses cleanly',
        () async {
      final List<int> payload = _gguf(512, seed: 12);
      final List<String> events = <String>[];
      final HttpServer server = await _serve((HttpRequest request) async {
        events.add('request');
        request.response.add(payload);
        await request.response.close();
      });
      final Directory dir = Directory(_tempDir('nexus_r57_space_'));
      addTearDown(() => dir.deleteSync(recursive: true));
      final File stale = File('${dir.path}/r57-space.gguf.part')
        ..writeAsBytesSync(<int>[1, 2, 3, 4]);
      String? probedPath;
      Llm.debugFreeSpaceProbe = (String path) async {
        probedPath = path;
        events.add('space');
        return payload.length + kModelDownloadHeadroomBytes - 1;
      };
      final _FakeRuntime runtime = _FakeRuntime();
      final Llm llm = Llm(
        model: _model(
          'r57-space',
          'http://127.0.0.1:${server.port}/model.gguf',
          payload,
        ),
        runtime: runtime,
        modelsDir: () async => dir,
      );
      expect(await llm.download(), isFalse);
      expect(events, <String>['space'],
          reason: 'no request is made when the disk cannot hold the model');
      expect(probedPath, dir.path);
      expect(stale.existsSync(), isFalse,
          reason: 'a full disk leaves no usable part behind');
      expect(dir.listSync(), isEmpty);
      expect(runtime.loads, 0);
      Llm.debugResetForTesting();
    });

    test('a write failure leaves no part, no model and never loads', () async {
      final List<int> payload = _gguf(512, seed: 13);
      final HttpServer server = await _serve((HttpRequest request) async {
        request.response.add(payload);
        await request.response.close();
      });
      final Directory dir = Directory(_tempDir('nexus_r57_writefail_'));
      addTearDown(() {
        try {
          Process.runSync('chmod', <String>['755', dir.path]);
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      Llm.debugFreeSpaceProbe = (String path) async =>
          payload.length + kModelDownloadHeadroomBytes + 1024;
      Process.runSync('chmod', <String>['555', dir.path]);
      final _FakeRuntime runtime = _FakeRuntime();
      final Llm llm = Llm(
        model: _model(
          'r57-writefail',
          'http://127.0.0.1:${server.port}/model.gguf',
          payload,
        ),
        runtime: runtime,
        modelsDir: () async => dir,
      );
      expect(await llm.download(), isFalse);
      expect(llm.status, LlmStatus.unavailable);
      expect(dir.listSync(), isEmpty);
      expect(runtime.loads, 0);
      Llm.debugResetForTesting();
    });
  });

  group('verified load path', () {
    test('runtime loads a read-only private snapshot, never the writable cache',
        () async {
      final List<int> good = _gguf(1024, seed: 14);
      final List<int> evil = _gguf(1024, seed: 15);
      final HttpServer server = await _serve((HttpRequest request) async {
        request.response.add(good);
        await request.response.close();
      });
      final Directory dir = Directory(_tempDir('nexus_r57_snapshot_'));
      addTearDown(() => dir.deleteSync(recursive: true));
      final _FakeRuntime runtime = _FakeRuntime();
      final Llm llm = Llm(
        model: _model(
          'r57-snapshot',
          'http://127.0.0.1:${server.port}/model.gguf',
          good,
        ),
        runtime: runtime,
        modelsDir: () async => dir,
      );
      expect(await llm.download(), isTrue);
      final File cached = File('${dir.path}/r57-snapshot.gguf');
      expect(FileStat.statSync(cached.path).mode & 0x1ff, 0x180,
          reason: 'the cached model is private to this app');
      expect(await llm.complete('hi'), 'answer');
      expect(runtime.loads, 1);
      final File snap = File(runtime.loadedPath!);
      expect(snap.path, isNot(cached.path));
      expect(runtime.loadedBytes, good);
      expect(FileStat.statSync(snap.path).mode & 0x1ff, 0x100,
          reason: 'the loaded snapshot is read-only');
      expect((FileStat.statSync(dir.path).mode & 0x012), 0,
          reason: 'the models directory is not group/other writable');

      // Swapping the writable cached file cannot change the loaded snapshot.
      cached.writeAsBytesSync(evil);
      expect(snap.readAsBytesSync(), good);
      expect(runtime.loadedBytes, good);
      await llm.dispose();
      expect(snap.existsSync(), isFalse,
          reason: 'the private snapshot is cleaned up after use');
    });

    test('a cached swap before load is refused, never loaded', () async {
      final List<int> good = _gguf(1024, seed: 16);
      final List<int> evil = _gguf(1024, seed: 17);
      final Directory dir = Directory(_tempDir('nexus_r57_swap_'));
      addTearDown(() => dir.deleteSync(recursive: true));
      final File cached = File('${dir.path}/r57-swap.gguf');
      cached.writeAsBytesSync(good);
      final DateTime old = DateTime.utc(2025, 1, 1);
      await cached.setLastModified(old);
      final _FakeRuntime runtime = _FakeRuntime();
      final Llm llm = Llm(
        model: _model('r57-swap', 'http://127.0.0.1:1/x', good),
        runtime: runtime,
        modelsDir: () async => dir,
      );
      // Prime the verification cache with a good read.
      expect(await verifyLlmModelFile(cached, llm.model), isTrue);
      cached.writeAsBytesSync(evil);
      await cached.setLastModified(old);
      expect(await llm.complete('hi'), '');
      expect(runtime.loads, 0);
      expect(cached.existsSync(), isFalse);
      expect(llm.status, LlmStatus.unavailable);
      Llm.debugResetForTesting();
    });
  });
  test('a captive portal redirect or HTML page is refused and leaves nothing',
      () async {
    final List<int> payload = _gguf(2048, seed: 12);
    final HttpServer portal = await _serve((HttpRequest request) async {
      request.response.headers.contentType = ContentType.html;
      request.response.write('<html><body>Sign in to Wi-Fi</body></html>');
      await request.response.close();
    });
    final HttpServer server = await _serve((HttpRequest request) async {
      request.response.statusCode = HttpStatus.found;
      request.response.headers.set(
        HttpHeaders.locationHeader,
        'http://127.0.0.1:${portal.port}/portal',
      );
      await request.response.close();
    });
    final Directory dir = Directory(_tempDir('nexus_r57_portal_'));
    addTearDown(() => dir.deleteSync(recursive: true));
    final _FakeRuntime runtime = _FakeRuntime();
    final Llm llm = Llm(
      model: _model(
        'r57-portal',
        'http://127.0.0.1:${server.port}/model.gguf',
        payload,
      ),
      runtime: runtime,
      modelsDir: () async => dir,
    );
    expect(await llm.download(), isFalse);
    expect(runtime.loads, 0);
    expect(dir.listSync(), isEmpty);
    expect(File('${dir.path}/r57-portal.gguf').existsSync(), isFalse);
    expect(File('${dir.path}/r57-portal.gguf.part').existsSync(), isFalse);
    Llm.debugResetForTesting();
  });

}
