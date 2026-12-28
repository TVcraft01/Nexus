/// The open_wake_word library for Flutter.
library open_wake_word;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'src/open_wake_word_bindings_generated.dart';
import 'package:ffi/ffi.dart';

const String _libName = 'open_wake_word';

final DynamicLibrary _dylib = () {
  if (Platform.isMacOS || Platform.isIOS) {
    return DynamicLibrary.process();
  }
  if (Platform.isAndroid || Platform.isLinux) {
    try {
      return DynamicLibrary.open('lib$_libName.so');
    } catch (e) {
      // Fallback for some android environments
      return DynamicLibrary.process();
    }
  }
  if (Platform.isWindows) {
    return DynamicLibrary.open('$_libName.dll');
  }
  throw UnsupportedError('Unknown platform: ${Platform.operatingSystem}');
}();

final OpenWakeWordBindings _bindings = OpenWakeWordBindings(_dylib);

/// Main class to interact with the underlying C++ openWakeWord engine.
class OpenWakeWord {
  OpenWakeWord._(); // Private constructor to prevent instantiation

  /// Initialize the OpenWakeWord engine with the given models.
  /// Ensure the models correctly exist in your flutter asset bundle.
  static Future<bool> init({
    required String melModelAssetPath,
    required String embModelAssetPath,
    required List<String> wwModelAssetPaths,
  }) async {
    try {
      final melPath = await _extractAsset(melModelAssetPath);
      final embPath = await _extractAsset(embModelAssetPath);
      
      final List<String> extractedWwPaths = [];
      for (final wwAssetPath in wwModelAssetPaths) {
        extractedWwPaths.add(await _extractAsset(wwAssetPath));
      }
      
      final wwPathsCsv = extractedWwPaths.join(',');

      final melPtr = melPath.toNativeUtf8();
      final embPtr = embPath.toNativeUtf8();
      final wwPtr = wwPathsCsv.toNativeUtf8();

      final result = _bindings.oww_init(
        melPtr.cast<Char>(),
        embPtr.cast<Char>(),
        wwPtr.cast<Char>(),
      );

      calloc.free(melPtr);
      calloc.free(embPtr);
      calloc.free(wwPtr);

      return result == 0;
    } catch (e) {
      debugPrint('Failed to init OpenWakeWord: ${e.runtimeType}');
      return false;
    }
  }

  /// Process a chunk of audio (should be 16kHz PCM, optimally 1280 samples / 80ms)
  static void processAudio(Int16List audioData) {
    final ptr = calloc<Int16>(audioData.length);
    final nativeList = ptr.asTypedList(audioData.length);
    nativeList.setAll(0, audioData);
    
    _bindings.oww_process_audio(ptr, audioData.length);
    calloc.free(ptr);
  }

  /// Get the latest wake word probability.
  static double getProbability() {
    return _bindings.oww_get_probability();
  }

  /// Returns true if the wake word threshold has been crossed (activation state).
  static bool isActivated() {
    return _bindings.oww_is_activated();
  }

  /// Set the probability threshold that triggers a detection. Used for the
  /// threshold learned from the user's voice samples.
  static void setThreshold(double threshold) {
    _bindings.oww_set_threshold(threshold);
  }

  /// Free all resources consumed by the engine.
  static void destroy() {
    _bindings.oww_destroy();
  }

  /// Loads the on-device speaker model used for the voice check. Returns 0 on
  /// success, a negative error code on failure. The asset is copied to the
  /// app's documents folder once, like the wake word models.
  static Future<int> initSpeaker(String modelAssetPath) async {
    try {
      final String path = await _extractAsset(modelAssetPath);
      final ptr = path.toNativeUtf8();
      final int result = _bindings.oww_spk_init(ptr.cast<Char>());
      calloc.free(ptr);
      return result;
    } catch (e) {
      debugPrint('Failed to init speaker model: ${e.runtimeType}');
      return -1;
    }
  }

  /// Size of the speaker embedding, or 0 when no speaker model is loaded.
  static int get speakerDimension => _bindings.oww_spk_dim();

  /// One speaker embedding for mono 16 kHz float32 samples in [-1, 1].
  /// Returns null when the model is not loaded or the call fails. The vector
  /// is not normalized.
  static Float32List? speakerEmbedding(Float32List samples) {
    final int dim = _bindings.oww_spk_dim();
    if (dim <= 0 || samples.isEmpty) return null;
    final ptr = calloc<Float>(samples.length);
    final out = calloc<Float>(dim);
    try {
      ptr.asTypedList(samples.length).setAll(0, samples);
      final int result = _bindings.oww_spk_embed(
        ptr,
        samples.length,
        out,
        dim,
      );
      if (result != 0) return null;
      return Float32List.fromList(out.asTypedList(dim));
    } catch (e) {
      debugPrint('Speaker embedding failed: ${e.runtimeType}');
      return null;
    } finally {
      calloc.free(ptr);
      calloc.free(out);
    }
  }

  /// Releases the speaker model.
  static void releaseSpeaker() {
    _bindings.oww_spk_release();
  }

  static Future<String> _extractAsset(String assetPath) async {
    final ByteData data = await rootBundle.load(assetPath);
    final List<int> bytes =
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);

    final Directory dir = await getApplicationDocumentsDirectory();
    final String filename = assetPath.split('/').last;
    final File file = File('${dir.path}/$filename');

    if (!await file.exists()) {
      await file.writeAsBytes(bytes, flush: true);
    }
    return file.path;
  }
}
