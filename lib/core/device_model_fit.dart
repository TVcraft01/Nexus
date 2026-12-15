// What this device can really run, and which model it can therefore offer.
//
// The model list used to treat "installed" as "runnable": a phone could pick a
// 1.6 GB model that would be killed by Android while loading it. This file
// asks the device first — free memory and processor on a phone, memory and GPU
// on a PC — and decides every model's fit before the list is drawn. A model
// that cannot run is greyed with the reason under its name, and the chat can
// offer a bigger one only when the device has room for it.
library;

import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugPrint, visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:shared_preferences/shared_preferences.dart';

import 'device_capabilities.dart' show DeviceCapabilities, kOnDeviceAiPlatforms;
import 'device_memory.dart' show DeviceMemory, kComfortableRamBytes;
import 'llm.dart' as llm show kLlmRamFloorBytes, totalRamBytes;
import 'on_device_ai_service.dart' show OnDeviceAiService, kModelMemoryHeadroom;
import 'on_device_model.dart' show OnDeviceModelChoice;

/// The small reason shown under a greyed model's name, and repeated in one
/// short line when it is tapped.
const String kModelNeedsMoreMemoryReason = 'needs more memory';
const String kModelNotSupportedReason = 'not supported on this device';

/// A model's answer on one device.
class ModelFit {
  const ModelFit.runnable() : runnable = true, reason = null;
  const ModelFit.blocked(this.reason) : runnable = false;

  final bool runnable;

  /// One of [kModelNeedsMoreMemoryReason], [kModelNotSupportedReason], or null
  /// when this model can run.
  final String? reason;

  /// The one-line answer a tap on a greyed row shows.
  String tapMessage(String label) => switch (reason) {
    kModelNeedsMoreMemoryReason => '$label: needs more memory on this device.',
    kModelNotSupportedReason => '$label: not supported on this device.',
    _ => '$label cannot run on this device.',
  };
}

/// The facts about this device that decide which models fit.
///
/// A plain value so every test can state a phone or a PC without touching the
/// machine running the suite. The real probe lives in [probe].
class DeviceResources {
  const DeviceResources({
    required this.platform,
    this.totalRamBytes,
    this.freeRamBytes,
    this.cpuAbi,
    this.cpuCores,
    this.hasGpu = false,
    this.gpuName,
    this.gpuMemoryBytes,
  });

  /// The platform the app is running on.
  final TargetPlatform platform;

  /// Physical memory, in bytes, when the device reports it.
  final int? totalRamBytes;

  /// Memory available to a new process right now, in bytes. On a phone this is
  /// the number that matters: a 1.5 GB model does not fit when Android has
  /// only 800 MB free, whatever the sticker on the box says.
  final int? freeRamBytes;

  /// The processor ABI, e.g. `arm64-v8a`, `armeabi-v7a`, `x86_64`.
  final String? cpuAbi;

  /// Logical processor cores, when reported.
  final int? cpuCores;

  /// Whether a PC has a GPU Nexus can see.
  final bool hasGpu;

  /// The GPU name when the probe could read it.
  final String? gpuName;

  /// Video memory in bytes, when the probe could read it.
  final int? gpuMemoryBytes;

  bool get isPhone =>
      platform == TargetPlatform.android || platform == TargetPlatform.iOS;

  bool get isDesktop =>
      platform == TargetPlatform.linux ||
      platform == TargetPlatform.windows ||
      platform == TargetPlatform.macOS;

  /// A test seam: states the device instead of probing the machine.
  @visibleForTesting
  static Future<DeviceResources> Function()? debugProbeOverride;

  static const MethodChannel _channel = MethodChannel('dev.nexus.nexus/device');

  /// Reads this device's memory, processor and GPU.
  ///
  /// Never throws: a device that will not answer becomes an unknown field, not
  /// a broken Settings screen. A PC's GPU is read from Linux's DRM/NVIDIA
  /// files, and its NVIDIA memory from `nvidia-smi` only when the driver is
  /// present, so a machine without a GPU pays nothing.
  static Future<DeviceResources> probe() async {
    final Future<DeviceResources> Function()? override = debugProbeOverride;
    if (override != null) return override();

    final DeviceCapabilities caps = DeviceCapabilities.current;
    final TargetPlatform platform = caps.platform;
    final String? abi = _currentAbi();

    if (platform == TargetPlatform.android) {
      Map<Object?, Object?>? raw;
      try {
        raw = await _channel.invokeMethod<Map<Object?, Object?>>(
          'deviceResources',
        );
      } on Object catch (error) {
        debugPrint('DEVICE: Android resource probe unavailable ($error)');
      }
      int? total = _intOf(raw?['totalMemBytes']);
      int? free = _intOf(raw?['availableMemBytes']);
      String? cpuAbi = raw?['cpuAbi'] is String
          ? (raw!['cpuAbi'] as String).trim()
          : null;
      final int? cores = _intOf(raw?['cpuCores']);
      try {
        final AndroidDeviceInfo info = await DeviceInfoPlugin().androidInfo;
        if (total == null && info.physicalRamSize > 0) {
          total = info.physicalRamSize * 1024 * 1024;
        }
        if (cpuAbi == null || cpuAbi.isEmpty) {
          if (info.supportedAbis.isNotEmpty) cpuAbi = info.supportedAbis.first;
        }
      } on Object catch (error) {
        debugPrint('DEVICE: Android info unavailable ($error)');
      }
      total ??= caps.ramBytes ?? await DeviceMemory.totalBytes();
      free ??= await OnDeviceAiService.availableMemory();
      return DeviceResources(
        platform: platform,
        totalRamBytes: total,
        freeRamBytes: free,
        cpuAbi: (cpuAbi == null || cpuAbi.isEmpty) ? abi : cpuAbi,
        cpuCores: cores,
      );
    }

    if (platform == TargetPlatform.linux) {
      final ({int? total, int? free}) memory = _readLinuxMemory();
      final ({bool hasGpu, String? name, int? bytes}) gpu =
          await _probeLinuxGpu();
      return DeviceResources(
        platform: platform,
        totalRamBytes: memory.total ?? caps.ramBytes ?? llm.totalRamBytes(),
        freeRamBytes: memory.free,
        cpuAbi: abi,
        hasGpu: gpu.hasGpu,
        gpuName: gpu.name,
        gpuMemoryBytes: gpu.bytes,
      );
    }

    // Windows/macOS do not carry the on-device engine in this checkout, so
    // their memory does not change the answer: every model is blocked as not
    // supported. Reading what we can still keeps the profile honest.
    return DeviceResources(
      platform: platform,
      totalRamBytes: caps.ramBytes ?? llm.totalRamBytes(),
      cpuAbi: abi,
    );
  }

  static int? _intOf(Object? value) {
    if (value is int) return value > 0 ? value : null;
    if (value is num) return value > 0 ? value.toInt() : null;
    if (value is String) {
      final int? parsed = int.tryParse(value);
      return parsed != null && parsed > 0 ? parsed : null;
    }
    return null;
  }

  /// The ABI of the process that is running, named the way Android names it.
  static String? _currentAbi() {
    try {
      final String raw = Abi.current().toString().toLowerCase();
      if (raw.contains('arm64') || raw.contains('aarch64')) {
        return 'arm64-v8a';
      }
      if (raw.contains('arm')) return 'armeabi-v7a';
      if (raw.contains('x64')) return 'x86_64';
      if (raw.contains('x86') || raw.contains('ia32')) return 'x86';
      return raw.split('.').last;
    } on Object {
      return null;
    }
  }

  static ({int? total, int? free}) _readLinuxMemory() {
    try {
      final String info = File('/proc/meminfo').readAsStringSync();
      int? parse(String key) {
        final RegExpMatch? match = RegExp(
          '^$key:\\s+(\\d+)\\s+kB',
          multiLine: true,
        ).firstMatch(info);
        if (match == null) return null;
        return int.parse(match.group(1)!) * 1024;
      }

      return (total: parse('MemTotal'), free: parse('MemAvailable'));
    } on Object {
      return (total: null, free: null);
    }
  }

  static Future<({bool hasGpu, String? name, int? bytes})>
  _probeLinuxGpu() async {
    try {
      final bool hasNvidiaDriver = File('/proc/driver/nvidia/version')
          .existsSync();
      if (hasNvidiaDriver) {
        try {
          final ProcessResult result = await Process.run('nvidia-smi', <String>[
            '--query-gpu=name,memory.total',
            '--format=csv,noheader,nounits',
          ]).timeout(const Duration(seconds: 2));
          if (result.exitCode == 0) {
            final List<String> lines = result.stdout
                .toString()
                .split('\n')
                .map((String line) => line.trim())
                .where((String line) => line.isNotEmpty)
                .toList();
            if (lines.isNotEmpty) {
              final List<String> parts = lines.first.split(',');
              final String name = parts.first.trim();
              final int? megabytes = parts.length > 1
                  ? int.tryParse(parts.last.trim())
                  : null;
              return (
                hasGpu: true,
                name: name.isEmpty ? 'NVIDIA GPU' : name,
                bytes: megabytes != null && megabytes > 0
                    ? megabytes * 1024 * 1024
                    : null,
              );
            }
          }
        } on Object catch (error) {
          debugPrint('DEVICE: nvidia-smi unavailable ($error)');
        }
        return (hasGpu: true, name: 'NVIDIA GPU', bytes: null);
      }

      final Directory dri = Directory('/dev/dri');
      if (dri.existsSync()) {
        final List<FileSystemEntity> entries = dri.listSync();
        final bool hasNode = entries.any((FileSystemEntity entry) {
          final String name = entry.path.split(Platform.pathSeparator).last;
          return name.startsWith('renderD') || name.startsWith('card');
        });
        if (hasNode) return (hasGpu: true, name: 'GPU', bytes: null);
      }

      final Directory drm = Directory('/sys/class/drm');
      if (drm.existsSync()) {
        final bool hasCard = drm.listSync().any((FileSystemEntity entry) {
          final String name = entry.path.split(Platform.pathSeparator).last;
          return RegExp(r'^card\d+$').hasMatch(name);
        });
        if (hasCard) return (hasGpu: true, name: 'GPU', bytes: null);
      }
    } on Object catch (error) {
      debugPrint('DEVICE: GPU probe unavailable ($error)');
    }
    return (hasGpu: false, name: null, bytes: null);
  }
}

/// True when [abi] is a 32-bit processor. The bundled engine only ships 64-bit
/// builds, so a 32-bit phone or PC cannot run any model here.
bool is32BitAbi(String? abi) {
  if (abi == null || abi.trim().isEmpty) return false;
  final String value = abi.toLowerCase();
  if (value.contains('64')) return false;
  return value.contains('arm') ||
      value.contains('x86') ||
      value.contains('i386') ||
      value.contains('i686') ||
      value.contains('ia32');
}

/// Decides whether [choice] can run on [resources].
ModelFit fitModelFor(OnDeviceModelChoice choice, DeviceResources resources) {
  if (!kOnDeviceAiPlatforms.contains(resources.platform)) {
    return const ModelFit.blocked(kModelNotSupportedReason);
  }
  if (is32BitAbi(resources.cpuAbi)) {
    return const ModelFit.blocked(kModelNotSupportedReason);
  }

  final int neededBytes = (choice.bytes * kModelMemoryHeadroom).ceil();
  // Today's smallest model is the phone-sized one; anything larger needs a
  // device that was not sold as a 6 GB phone.
  const OnDeviceModelChoice smallest = OnDeviceModelChoice.qwen;
  final bool biggerThanPhoneModel = choice.bytes > smallest.bytes;

  if (resources.isPhone) {
    final int? total = resources.totalRamBytes;
    if (total != null && total < llm.kLlmRamFloorBytes) {
      return const ModelFit.blocked(kModelNeedsMoreMemoryReason);
    }
    if (biggerThanPhoneModel &&
        total != null &&
        total <= kComfortableRamBytes) {
      return const ModelFit.blocked(kModelNeedsMoreMemoryReason);
    }
    final int? free = resources.freeRamBytes;
    if (free != null) {
      return free >= neededBytes
          ? const ModelFit.runnable()
          : const ModelFit.blocked(kModelNeedsMoreMemoryReason);
    }
    if (total != null && total < neededBytes + 1536 * 1024 * 1024) {
      return const ModelFit.blocked(kModelNeedsMoreMemoryReason);
    }
    return const ModelFit.runnable();
  }

  // A PC. Its GPU memory can hold a model when system memory is committed to
  // something else; otherwise available memory (or total memory when the
  // probe cannot read what is free) decides.
  final int? total = resources.totalRamBytes;
  if (total != null && total < llm.kLlmRamFloorBytes) {
    return const ModelFit.blocked(kModelNeedsMoreMemoryReason);
  }
  if (resources.hasGpu &&
      resources.gpuMemoryBytes != null &&
      resources.gpuMemoryBytes! >= neededBytes) {
    return const ModelFit.runnable();
  }
  final int? free = resources.freeRamBytes;
  if (free != null) {
    return free >= neededBytes
        ? const ModelFit.runnable()
        : const ModelFit.blocked(kModelNeedsMoreMemoryReason);
  }
  if (total != null && total < neededBytes + 2 * 1024 * 1024 * 1024) {
    return const ModelFit.blocked(kModelNeedsMoreMemoryReason);
  }
  return const ModelFit.runnable();
}

/// Every model's fit on one device, decided in one pass before the list draws.
Map<OnDeviceModelChoice, ModelFit> modelFitsFor(DeviceResources resources) =>
    <OnDeviceModelChoice, ModelFit>{
      for (final OnDeviceModelChoice choice in OnDeviceModelChoice.values)
        choice: fitModelFor(choice, resources),
    };

/// The largest model that can run here and is bigger than [selected], or null
/// when this device cannot run anything better than the current pick.
OnDeviceModelChoice? bestBiggerRunnableModel({
  required OnDeviceModelChoice selected,
  required Map<OnDeviceModelChoice, ModelFit> fits,
}) {
  OnDeviceModelChoice? best;
  for (final OnDeviceModelChoice choice in OnDeviceModelChoice.values) {
    if (choice.bytes <= selected.bytes) continue;
    if (!(fits[choice]?.runnable ?? false)) continue;
    if (best == null || choice.bytes > best.bytes) best = choice;
  }
  return best;
}

/// The model list with the better runnable models first, for the chat's
/// "switch" offer. Blocked models stay visible at the end in their own
/// biggest-first order so the list is still complete.
List<OnDeviceModelChoice> modelsBestFirst(
  Map<OnDeviceModelChoice, ModelFit> fits,
) {
  final List<OnDeviceModelChoice> ordered = List<OnDeviceModelChoice>.of(
    OnDeviceModelChoice.values,
  );
  ordered.sort((OnDeviceModelChoice a, OnDeviceModelChoice b) {
    final bool aRuns = fits[a]?.runnable ?? false;
    final bool bRuns = fits[b]?.runnable ?? false;
    if (aRuns != bRuns) return aRuns ? -1 : 1;
    return b.bytes.compareTo(a.bytes);
  });
  return ordered;
}

/// Remembers that the upgrade offer has been shown on this device.
///
/// Once per device, not once per session: the flag lives in SharedPreferences,
/// and the in-memory fallback only exists for platforms/tests without a prefs
/// store. A user who ignores the line is not asked again on the next launch.
class ModelUpgradeOfferStore {
  static const String key = 'model_upgrade_offer_seen';

  static bool _sessionSeen = false;

  /// Resets only the in-memory fallback. Tests use this; the stored preference
  /// is cleared by `SharedPreferences.setMockInitialValues`.
  @visibleForTesting
  static void debugReset() => _sessionSeen = false;

  static Future<bool> hasSeen() async {
    if (_sessionSeen) return true;
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      return prefs.getBool(key) ?? false;
    } on Object catch (error) {
      debugPrint('MODEL: no upgrade-offer store ($error)');
      return false;
    }
  }

  static Future<void> markSeen() async {
    _sessionSeen = true;
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setBool(key, true);
    } on Object catch (error) {
      debugPrint('MODEL: no upgrade-offer store ($error)');
    }
  }
}
