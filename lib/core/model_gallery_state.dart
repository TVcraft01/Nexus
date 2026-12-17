// One true answer to "which model is installed on this phone?".
//
// The gallery, the Settings status row, the model picker and the chat header
// all read this file. A model counts as installed only when its file is really
// on the disk, and a model counts as runnable only when this phone has enough
// memory for it. Nothing here caches: every check looks at the files again, so
// a cancelled or failed download can never leave a stale "downloaded" state.
library;

import 'package:flutter/foundation.dart'
    show debugPrint, visibleForTesting;

import 'device_capabilities.dart';
import 'device_memory.dart';
import 'llm.dart' show kLlmRamFloorBytes, totalRamBytes;
import 'on_device_model.dart';

/// The one sentence every screen uses when no model file is on this phone.
const String kNoModelInstalledLabel = 'No model installed';

/// Share of physical memory a model's working set may use on this phone.
///
/// A quarter leaves room for Android and the rest of the app. On the 5.5 GB
/// test phone this lets SmolLM2, Qwen 0.5B, the two Dolphin 3.0 models and
/// Llama 1B run, and greys out the 1.5B and 3B chat models and Moondream2.
const int kModelRamBudgetPercent = 25;

/// The memory budget for a model on a phone with [ramBytes], or a cautious
/// 1.4 GB when the phone cannot say how much memory it has.
int modelRamBudgetBytes(int? ramBytes) =>
    ramBytes == null ? 1400 * 1024 * 1024 : (ramBytes * kModelRamBudgetPercent) ~/ 100;

/// True when a model with [workingSetBytes] fits this phone's budget.
bool modelFitsBudget(int workingSetBytes, int? ramBytes) =>
    workingSetBytes <= modelRamBudgetBytes(ramBytes);

/// The short, plain reason a model is greyed out.
const String kModelTooBigReason = 'Too big for this phone';
const String kModelUnsupportedReason = 'This phone cannot run AI models';

/// The title of the model gallery, on the page and on every row that opens it.
const String kModelGalleryTitle = 'Model gallery';

/// What one row of the gallery says about a model.
class ModelGalleryEntry {
  const ModelGalleryEntry({
    required this.choice,
    required this.downloaded,
    required this.canRun,
    this.reason = '',
  });

  final OnDeviceModelChoice choice;

  /// True only when the model's file exists and is not empty.
  final bool downloaded;

  /// True when this phone has the platform engines and the memory to load it.
  final bool canRun;

  /// A short, plain reason when [canRun] is false.
  final String reason;

  /// The size in megabytes, shown before a download starts.
  int get megabytes => choice.megabytes;

  /// One of the three states the gallery promises:
  /// Downloaded / Download / Cannot run on this phone.
  String get stateLabel {
    if (!canRun) return 'Cannot run on this phone';
    return downloaded ? 'Downloaded' : 'Download';
  }
}

/// The whole truth about the models on this device, at one moment.
class ModelGalleryState {
  const ModelGalleryState({
    required this.selected,
    required this.entries,
    required this.ramBytes,
    required this.supported,
  });

  /// The model the app is set to run.
  final OnDeviceModelChoice selected;

  final List<ModelGalleryEntry> entries;

  /// This device's physical memory, or null when it could not be read.
  final int? ramBytes;

  /// Whether this platform and this device can run an on-device model at all.
  final bool supported;

  ModelGalleryEntry entryFor(OnDeviceModelChoice choice) =>
      entries.firstWhere((ModelGalleryEntry entry) => entry.choice == choice);

  /// The model that can really answer right now: the selected model when its
  /// file is present and it can run here, otherwise another installed model
  /// that can run. Null means no runnable model is installed.
  OnDeviceModelChoice? get readyChoice {
    ModelGalleryEntry? selectedEntry;
    for (final ModelGalleryEntry entry in entries) {
      if (entry.choice == selected && entry.downloaded && entry.canRun) {
        selectedEntry = entry;
        break;
      }
    }
    if (selectedEntry != null) return selectedEntry.choice;
    // No saved choice that works: fall back to the best installed model that
    // can run here, matching the gallery's best-first order.
    ModelGalleryEntry? best;
    for (final ModelGalleryEntry entry in entries) {
      if (!entry.downloaded || !entry.canRun) continue;
      if (best == null ||
          entry.choice.qualityRank > best.choice.qualityRank) {
        best = entry;
      }
    }
    return best?.choice;
  }

  bool get hasModel => readyChoice != null;

  /// The one status line: a model name and "ready", or no model installed.
  String get statusText {
    final OnDeviceModelChoice? ready = readyChoice;
    return ready == null ? kNoModelInstalledLabel : '${ready.label} — ready';
  }

  /// The Settings AI status line: no model installed, or the model name and
  /// its size on disk.
  String get statusWithSize {
    final OnDeviceModelChoice? ready = readyChoice;
    return ready == null
        ? kNoModelInstalledLabel
        : '${ready.label} — ${ready.megabytes} MB';
  }

  /// The current chat model's short name, or null when none is ready.
  String? get readyLabel => readyChoice?.label;
}

/// Reads this device's RAM without a plugin when the kernel already knows it.
///
/// `/proc/meminfo` answers on Android and Linux, so the gallery and Settings
/// never block on a platform channel that a widget test does not have.
Future<int?> readDeviceRamBytes() async {
  final DeviceCapabilities caps = DeviceCapabilities.current;
  if (caps.ramBytes != null) return caps.ramBytes;
  final int? proc = totalRamBytes();
  if (proc != null) return proc;
  return DeviceMemory.totalBytes();
}

/// Reads the real state of every model from disk and from this device's memory.
Future<ModelGalleryState> readModelGalleryState({
  OnDeviceModel model = const OnDeviceModel(),
  int? ramBytes,
  bool? supportedOverride,
  @visibleForTesting OnDeviceModelChoice? selectedOverride,
}) async {
  final DeviceCapabilities caps = DeviceCapabilities.current;
  final int? ram = ramBytes ?? await readDeviceRamBytes();
  final bool supported =
      supportedOverride ??
      (kOnDeviceAiPlatforms.contains(caps.platform) &&
          (ram == null || ram >= kLlmRamFloorBytes));

  if (selectedOverride == null) {
    try {
      await ModelChoice.instance.ensureLoaded();
    } on Object catch (error) {
      debugPrint('MODEL: could not read the selected model ($error)');
    }
  }
  final OnDeviceModelChoice selected =
      selectedOverride ?? ModelChoice.instance.choice;

  final List<ModelGalleryEntry> entries = <ModelGalleryEntry>[];
  for (final OnDeviceModelChoice choice in OnDeviceModelChoice.values) {
    final bool downloaded = await model.withChoice(choice).isPresent();
    bool canRun = supported;
    String reason = '';
    if (!supported) {
      reason = kModelUnsupportedReason;
    } else if (!modelFitsBudget(choice.workingSetBytes, ram)) {
      canRun = false;
      reason = kModelTooBigReason;
    }
    entries.add(
      ModelGalleryEntry(
        choice: choice,
        downloaded: downloaded,
        canRun: canRun,
        reason: reason,
      ),
    );
  }

  return ModelGalleryState(
    selected: selected,
    entries: entries,
    ramBytes: ram,
    supported: supported,
  );
}

/// Reads the state for screens that also refresh the brain. The preference is
/// left alone: a user who picked a model to download next keeps that choice,
/// while [ModelGalleryState.readyChoice] still reports the installed file that
/// can actually answer.
Future<ModelGalleryState> readAndSyncModelGalleryState({
  OnDeviceModel model = const OnDeviceModel(),
  int? ramBytes,
  bool? supportedOverride,
}) =>
    readModelGalleryState(
      model: model,
      ramBytes: ramBytes,
      supportedOverride: supportedOverride,
    );

/// True when a sentence is the "no model here" failure, whichever surface
/// wrote it. Those notices are links to the gallery in chat.
bool isNoModelMessage(String text) {
  final String lower = text.toLowerCase();
  return lower.contains('no on-device model') ||
      lower.contains('no model installed') ||
      lower.contains('no model on this phone') ||
      lower.contains('no model is on this phone') ||
      lower.contains('no ai available') ||
      lower.contains('download a model') ||
      lower.contains('download one');
}
