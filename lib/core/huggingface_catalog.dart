// The model catalog, read from Hugging Face.
//
// Every row in the gallery is a real GGUF file from a real Hugging Face
// repository. On open the gallery asks Hugging Face for each repository's file
// list, so the size, SHA-256 and pinned download link come from Hugging Face
// itself. If the API cannot be reached (no internet or a rate limit), the
// gallery falls back to the same verified files and numbers saved in this
// build, and says so on screen.
//
// Only models this app can really use are listed as rows:
//   * Main chat models: loaded by the on-device llama.cpp brain.
//   * Vision models: loaded by the on-device vision service (weights +
//     projector).
//   * Voice and decision/planning have no downloadable model yet; the gallery
//     shows a plain sentence in those sections instead of an unusable download.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'device_memory.dart';
import 'model_gallery_state.dart';
import 'on_device_model.dart';
import 'vision_ai_service.dart';

const String kHfLiveNotice = 'Models from Hugging Face';
const String kHfOfflineNotice =
    'Could not reach Hugging Face. Showing the saved list.';
const String kHfPartialNotice =
    'Some details did not load from Hugging Face. Showing saved details for '
    'those.';

/// The four sections the gallery shows, in this order.
enum GallerySection {
  main('Main chat models'),
  vision('Vision models'),
  voice('Voice models'),
  decision('Decision and planning');

  const GallerySection(this.title);

  /// The clear heading the gallery shows for this section.
  final String title;
}

/// One real model in the gallery.
class GalleryModel {
  const GalleryModel({
    required this.id,
    required this.section,
    required this.label,
    required this.blurb,
    required this.repoId,
    required this.fileName,
    required this.sizeBytes,
    required this.sha256,
    required this.downloadUrl,
    required this.workingSetBytes,
    required this.maker,
    required this.logoAsset,
    required this.qualityRank,
    this.uncensored = false,
    this.choice,
    this.visionPair,
    this.projectorFileName,
    this.projectorSizeBytes,
    this.projectorSha256,
    this.projectorUrl,
    this.fromHuggingFace = false,
  });

  /// Stable row key, also used in logs.
  final String id;

  final GallerySection section;
  final String label;
  final String blurb;

  /// Hugging Face repository, for example `Qwen/Qwen2.5-0.5B-Instruct-GGUF`.
  final String repoId;

  /// The file inside the repository (the weights file for a vision pair).
  final String fileName;

  /// Total download size: the weights for a chat model, weights + projector for
  /// a vision model.
  final int sizeBytes;

  /// SHA-256 of the weights file.
  final String sha256;

  /// Download link for the weights file (pinned to the API's commit).
  final String downloadUrl;

  /// Memory the model wants while loaded, used to check if this phone can hold
  /// it.
  final int workingSetBytes;

  /// The maker whose logo sits next to this row.
  final String maker;

  /// Bundled maker logo asset path.
  final String logoAsset;

  /// Expected answer quality on this phone; higher is better. Used for the
  /// best-first order inside each section.
  final int qualityRank;

  /// True only for models that really are uncensored (Dolphin 3.0).
  final bool uncensored;

  /// Set for a main chat model.
  final OnDeviceModelChoice? choice;

  /// Set for a vision model.
  final VisionModelPair? visionPair;

  final String? projectorFileName;
  final int? projectorSizeBytes;
  final String? projectorSha256;
  final String? projectorUrl;

  /// True when the row's size, hash and link came from the live Hugging Face
  /// API in this session.
  final bool fromHuggingFace;

  bool get isVision => visionPair != null;

  /// The weights file's bytes (all of [sizeBytes] for a chat model).
  int get weightsSizeBytes => sizeBytes - (projectorSizeBytes ?? 0);

  /// Size in megabytes, rounded up, the way every row says it.
  int get megabytes => (sizeBytes + 1024 * 1024 - 1) ~/ (1024 * 1024);

  /// True when this phone has the engine and the memory for the model.
  bool fits({required int? ramBytes, required bool supported}) =>
      supported && modelFitsBudget(workingSetBytes, ramBytes);

  /// The short reason the row is greyed out, or an empty string.
  String reason({required int? ramBytes, required bool supported}) {
    if (!supported) return kModelUnsupportedReason;
    if (!modelFitsBudget(workingSetBytes, ramBytes)) return kModelTooBigReason;
    return '';
  }
}

/// What one catalog load found.
class HuggingFaceCatalogResult {
  const HuggingFaceCatalogResult({
    required this.models,
    required this.live,
    required this.notice,
  });

  /// Every model, in section order.
  final List<GalleryModel> models;

  /// True when at least one row came from the live Hugging Face API.
  final bool live;

  /// A plain sentence when the live list was not complete, else null.
  final String? notice;

  List<GalleryModel> inSection(GallerySection section) => models
      .where((GalleryModel model) => model.section == section)
      .toList(growable: false);

  GalleryModel? byId(String id) {
    for (final GalleryModel model in models) {
      if (model.id == id) return model;
    }
    return null;
  }
}

/// The one row the gallery tags "Best for this phone".
///
/// It is the model [recommendedModel] picks for this phone's memory, when that
/// model can run here. If it cannot, the first runnable row in the sorted list
/// stands in, and a phone that can run nothing gets no tag. The welcome screen
/// and the gallery both read this rule, so they cannot name two different
/// models as the best one for the same phone.
GalleryModel? bestModelForPhone(
  List<GalleryModel> sorted, {
  required int? ramBytes,
  required bool supported,
}) {
  final OnDeviceModelChoice want = recommendedModel(ramBytes);
  GalleryModel? fallback;
  for (final GalleryModel model in sorted) {
    if (!model.fits(ramBytes: ramBytes, supported: supported)) continue;
    if (model.choice == want) return model;
    fallback ??= model;
  }
  return fallback;
}

/// The Hugging Face catalog loader.
class HuggingFaceCatalog {
  HuggingFaceCatalog._();

  /// Sorts one section best first for this phone: runnable models first, the
  /// best expected answers first on this phone (a stronger model that still
  /// fits and runs at usable speed before a weaker tiny one), then the greyed
  /// too-big models at the end.
  static List<GalleryModel> sortedForPhone(
    Iterable<GalleryModel> models, {
    required int? ramBytes,
    required bool supported,
  }) {
    final List<GalleryModel> list = models.toList();
    list.sort((GalleryModel a, GalleryModel b) {
      final bool aFits = a.fits(ramBytes: ramBytes, supported: supported);
      final bool bFits = b.fits(ramBytes: ramBytes, supported: supported);
      if (aFits != bFits) return aFits ? -1 : 1;
      final int byQuality = b.qualityRank.compareTo(a.qualityRank);
      if (byQuality != 0) return byQuality;
      final int byMemory = a.workingSetBytes.compareTo(b.workingSetBytes);
      if (byMemory != 0) return byMemory;
      return a.label.compareTo(b.label);
    });
    return list;
  }

  /// Asks Hugging Face for the real file list for every model in the catalog.
  ///
  /// Never throws: a failed request falls back to the saved verified details
  /// and returns a result with [HuggingFaceCatalogResult.notice] set.
  static Future<HuggingFaceCatalogResult> load({
    http.Client? client,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final http.Client httpClient = client ?? http.Client();
    final bool ownsClient = client == null;
    try {
      final List<_FetchResult> results = await Future.wait(
        _specs.map(
          (_HfSpec spec) => _fetchOne(httpClient, spec, timeout),
        ),
      );
      final bool anyLive = results.any((_FetchResult r) => r.live);
      final bool allLive = results.every((_FetchResult r) => r.live);
      final List<GalleryModel> models = results
          .map(
            (_FetchResult r) => r.live ? r.model : r.fallback,
          )
          .toList(growable: false);
      String? notice;
      if (!anyLive) {
        notice = kHfOfflineNotice;
      } else if (!allLive) {
        notice = kHfPartialNotice;
      }
      return HuggingFaceCatalogResult(
        models: models,
        live: anyLive,
        notice: notice,
      );
    } on Object {
      return saved();
    } finally {
      if (ownsClient) httpClient.close();
    }
  }

  /// The saved verified list, used when Hugging Face cannot be reached.
  static HuggingFaceCatalogResult saved() => HuggingFaceCatalogResult(
    models: _specs.map(_fallback).toList(growable: false),
    live: false,
    notice: kHfOfflineNotice,
  );

  static Future<_FetchResult> _fetchOne(
    http.Client client,
    _HfSpec spec,
    Duration timeout,
  ) async {
    final GalleryModel fallback = _fallback(spec);
    try {
      final Uri uri = Uri.https(
        'huggingface.co',
        '/api/models/${spec.repoId}',
        <String, String>{'blobs': 'true'},
      );
      final http.Response response = await client
          .get(
            uri,
            headers: const <String, String>{
              'Accept': 'application/json',
              'User-Agent': 'Nexus/1.0.9',
            },
          )
          .timeout(timeout);
      if (response.statusCode != 200) {
        return _FetchResult(live: false, model: fallback, fallback: fallback);
      }
      final dynamic decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        return _FetchResult(live: false, model: fallback, fallback: fallback);
      }
      final String commit = (decoded['sha'] as String?)?.trim().isNotEmpty == true
          ? (decoded['sha'] as String).trim()
          : 'main';
      final List<dynamic> siblings =
          decoded['siblings'] as List<dynamic>? ?? const <dynamic>[];
      final _HfFile? weights = _findFile(siblings, spec.fileName);
      if (weights == null) {
        return _FetchResult(live: false, model: fallback, fallback: fallback);
      }
      _HfFile? projector;
      if (spec.projectorFileName != null) {
        projector = _findFile(siblings, spec.projectorFileName!);
        if (projector == null) {
          return _FetchResult(live: false, model: fallback, fallback: fallback);
        }
      }
      final String weightsUrl =
          'https://huggingface.co/${spec.repoId}/resolve/$commit/${spec.fileName}';
      final String? projectorUrl = projector == null
          ? null
          : 'https://huggingface.co/${spec.repoId}/resolve/$commit/'
                '${spec.projectorFileName}';
      final int totalBytes = weights.bytes + (projector?.bytes ?? 0);
      final GalleryModel live = GalleryModel(
        id: spec.id,
        section: spec.section,
        choice: spec.choice,
        visionPair: spec.visionPair,
        label: spec.label,
        blurb: spec.blurb,
        repoId: spec.repoId,
        fileName: spec.fileName,
        sizeBytes: totalBytes,
        sha256: weights.sha256,
        downloadUrl: weightsUrl,
        workingSetBytes: spec.visionPair != null
            ? spec.visionPair!.workingSetBytes
            : (totalBytes * 3) ~/ 2,
        maker: spec.maker,
        logoAsset: spec.logoAsset,
        qualityRank: spec.qualityRank,
        uncensored: spec.uncensored,
        projectorFileName: spec.projectorFileName,
        projectorSizeBytes: projector?.bytes,
        projectorSha256: projector?.sha256,
        projectorUrl: projectorUrl,
        fromHuggingFace: true,
      );
      return _FetchResult(live: true, model: live, fallback: fallback);
    } on Object {
      return _FetchResult(live: false, model: fallback, fallback: fallback);
    }
  }

  static _HfFile? _findFile(List<dynamic> siblings, String fileName) {
    for (final dynamic raw in siblings) {
      if (raw is! Map) continue;
      if (raw['rfilename']?.toString() != fileName) continue;
      final dynamic lfsRaw = raw['lfs'];
      final Map<dynamic, dynamic>? lfs = lfsRaw is Map ? lfsRaw : null;
      final dynamic sizeRaw = lfs?['size'] ?? raw['size'];
      final int? size = sizeRaw is num ? sizeRaw.toInt() : null;
      final String? sha = lfs?['sha256']?.toString();
      if (size == null || size <= 0 || sha == null || sha.isEmpty) return null;
      return _HfFile(fileName: fileName, bytes: size, sha256: sha);
    }
    return null;
  }

  static GalleryModel _fallback(_HfSpec spec) {
    final OnDeviceModelChoice? choice = spec.choice;
    final VisionModelPair? pair = spec.visionPair;
    if (choice != null) {
      return GalleryModel(
        id: spec.id,
        section: spec.section,
        choice: choice,
        label: spec.label,
        blurb: spec.blurb,
        repoId: spec.repoId,
        fileName: spec.fileName,
        sizeBytes: choice.bytes,
        sha256: choice.weights.sha256,
        downloadUrl: choice.weights.url,
        workingSetBytes: choice.workingSetBytes,
        maker: spec.maker,
        logoAsset: spec.logoAsset,
        qualityRank: spec.qualityRank,
        uncensored: spec.uncensored,
      );
    }
    return GalleryModel(
      id: spec.id,
      section: spec.section,
      visionPair: pair,
      label: spec.label,
      blurb: spec.blurb,
      repoId: spec.repoId,
      fileName: spec.fileName,
      sizeBytes: pair!.bytes,
      sha256: pair.weights.sha256,
      downloadUrl: pair.weights.url,
      workingSetBytes: pair.workingSetBytes,
      maker: spec.maker,
      logoAsset: spec.logoAsset,
      qualityRank: spec.qualityRank,
      uncensored: spec.uncensored,
      projectorFileName: spec.projectorFileName,
      projectorSizeBytes: pair.projector.bytes,
      projectorSha256: pair.projector.sha256,
      projectorUrl: pair.projector.url,
    );
  }
}

class _HfSpec {
  const _HfSpec({
    required this.id,
    required this.section,
    required this.repoId,
    required this.fileName,
    required this.label,
    required this.blurb,
    required this.maker,
    required this.logoAsset,
    required this.qualityRank,
    this.uncensored = false,
    this.choice,
    this.visionPair,
    this.projectorFileName,
  });

  final String id;
  final GallerySection section;
  final OnDeviceModelChoice? choice;
  final VisionModelPair? visionPair;
  final String repoId;
  final String fileName;
  final String label;
  final String blurb;
  final String maker;
  final String logoAsset;
  final int qualityRank;
  final bool uncensored;
  final String? projectorFileName;
}

class _HfFile {
  const _HfFile({
    required this.fileName,
    required this.bytes,
    required this.sha256,
  });

  final String fileName;
  final int bytes;
  final String sha256;
}

class _FetchResult {
  const _FetchResult({
    required this.live,
    required this.model,
    required this.fallback,
  });

  final bool live;
  final GalleryModel model;
  final GalleryModel fallback;
}

_HfSpec _chatSpec(
  OnDeviceModelChoice choice,
  String repoId,
  String fileName, {
  required String maker,
  required String logoAsset,
  bool uncensored = false,
}) => _HfSpec(
  id: choice.id,
  section: GallerySection.main,
  choice: choice,
  repoId: repoId,
  fileName: fileName,
  label: choice.label,
  blurb: choice.blurb,
  maker: maker,
  logoAsset: logoAsset,
  qualityRank: choice.qualityRank,
  uncensored: uncensored,
);

_HfSpec _visionSpec(
  VisionModelPair pair,
  String repoId,
  String fileName,
  String projectorFileName, {
  required String maker,
  required String logoAsset,
  required int qualityRank,
}) => _HfSpec(
  id: pair.id,
  section: GallerySection.vision,
  visionPair: pair,
  repoId: repoId,
  fileName: fileName,
  projectorFileName: projectorFileName,
  label: pair.label,
  blurb: pair.blurb,
  maker: maker,
  logoAsset: logoAsset,
  qualityRank: qualityRank,
);

final List<_HfSpec> _specs = <_HfSpec>[
  _chatSpec(
    OnDeviceModelChoice.smollm,
    'HuggingFaceTB/SmolLM2-360M-Instruct-GGUF',
    'smollm2-360m-instruct-q8_0.gguf',
    maker: 'Hugging Face',
    logoAsset: 'assets/makers/huggingface.png',
  ),
  _chatSpec(
    OnDeviceModelChoice.qwen,
    'Qwen/Qwen2.5-0.5B-Instruct-GGUF',
    'qwen2.5-0.5b-instruct-q4_k_m.gguf',
    maker: 'Qwen',
    logoAsset: 'assets/makers/qwen.png',
  ),
  _chatSpec(
    OnDeviceModelChoice.llama,
    'unsloth/Llama-3.2-1B-Instruct-GGUF',
    'Llama-3.2-1B-Instruct-Q4_K_M.gguf',
    maker: 'Meta',
    logoAsset: 'assets/makers/meta.png',
  ),
  _chatSpec(
    OnDeviceModelChoice.qwen15,
    'Qwen/Qwen2.5-1.5B-Instruct-GGUF',
    'qwen2.5-1.5b-instruct-q4_k_m.gguf',
    maker: 'Qwen',
    logoAsset: 'assets/makers/qwen.png',
  ),
  _chatSpec(
    OnDeviceModelChoice.llama3b,
    'bartowski/Llama-3.2-3B-Instruct-GGUF',
    'Llama-3.2-3B-Instruct-Q4_K_M.gguf',
    maker: 'Meta',
    logoAsset: 'assets/makers/meta.png',
  ),
  _chatSpec(
    OnDeviceModelChoice.dolphinLlama,
    'bartowski/Dolphin3.0-Llama3.2-1B-GGUF',
    'Dolphin3.0-Llama3.2-1B-Q4_K_M.gguf',
    maker: 'Dolphin',
    logoAsset: 'assets/makers/dolphin.png',
    uncensored: true,
  ),
  _chatSpec(
    OnDeviceModelChoice.dolphinQwen,
    'bartowski/Dolphin3.0-Qwen2.5-0.5B-GGUF',
    'Dolphin3.0-Qwen2.5-0.5B-Q4_K_M.gguf',
    maker: 'Dolphin',
    logoAsset: 'assets/makers/dolphin.png',
    uncensored: true,
  ),
  _visionSpec(
    kVisionSmall,
    'ggml-org/SmolVLM-500M-Instruct-GGUF',
    'SmolVLM-500M-Instruct-Q8_0.gguf',
    'mmproj-SmolVLM-500M-Instruct-Q8_0.gguf',
    maker: 'Hugging Face',
    logoAsset: 'assets/makers/huggingface.png',
    qualityRank: 60,
  ),
  _visionSpec(
    kVisionLarge,
    'salivosa/moondream2-gguf',
    'moondream2-q4_k.gguf',
    'moondream2-mmproj-f16.gguf',
    maker: 'Moondream',
    logoAsset: 'assets/makers/moondream.png',
    qualityRank: 100,
  ),
];
