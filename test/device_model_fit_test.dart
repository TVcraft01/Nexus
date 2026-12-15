// What this device can run: phone memory/processor, PC memory/GPU, and the
// reason a model is greyed out. The numbers are injected, so a 6 GB phone and
// a 16 GB PC are two constants rather than the machine running the suite.
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart' show MethodCall, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/device_capabilities.dart';
import 'package:nexus/core/device_model_fit.dart';
import 'package:nexus/core/on_device_ai_service.dart' show kModelMemoryHeadroom;
import 'package:nexus/core/on_device_model.dart';

const int _gb = 1024 * 1024 * 1024;
const int _mb = 1024 * 1024;

/// The phone TV uses: 6 GB RAM, an ARM64 processor, about 2 GB free.
const DeviceResources _phone = DeviceResources(
  platform: TargetPlatform.android,
  totalRamBytes: 6 * _gb,
  freeRamBytes: 2 * _gb,
  cpuAbi: 'arm64-v8a',
  cpuCores: 8,
);

/// A PC with memory and a GPU to spare.
const DeviceResources _bigPc = DeviceResources(
  platform: TargetPlatform.linux,
  totalRamBytes: 16 * _gb,
  freeRamBytes: 8 * _gb,
  cpuAbi: 'x86_64',
  cpuCores: 16,
  hasGpu: true,
  gpuName: 'Test GPU',
  gpuMemoryBytes: 8 * _gb,
);

/// A smaller PC: 4 GB total, 2 GB free, no GPU.
const DeviceResources _smallPc = DeviceResources(
  platform: TargetPlatform.linux,
  totalRamBytes: 4 * _gb,
  freeRamBytes: 2 * _gb,
  cpuAbi: 'x86_64',
  cpuCores: 4,
);

/// A PC with too little free memory for anything larger than the small model.
const DeviceResources _busyPc = DeviceResources(
  platform: TargetPlatform.linux,
  totalRamBytes: 16 * _gb,
  freeRamBytes: 800 * _mb,
  cpuAbi: 'x86_64',
  cpuCores: 8,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    DeviceResources.debugProbeOverride = null;
    DeviceCapabilities.override = null;
    debugDefaultTargetPlatformOverride = null;
  });

  group('device probe', () {
    test(
      'reads free memory and processor from the Android device channel',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        const MethodChannel device = MethodChannel('dev.nexus.nexus/device');
        final List<MethodCall> calls = <MethodCall>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(device, (MethodCall call) async {
              calls.add(call);
              if (call.method == 'deviceResources') {
                return <String, Object?>{
                  'totalMemBytes': 6 * _gb,
                  'availableMemBytes': 2 * _gb,
                  'cpuAbi': 'arm64-v8a',
                  'cpuCores': 8,
                };
              }
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(device, null),
        );

        final DeviceResources resources = await DeviceResources.probe();

        expect(
          calls.map((MethodCall c) => c.method),
          contains('deviceResources'),
        );
        expect(resources.platform, TargetPlatform.android);
        expect(resources.totalRamBytes, 6 * _gb);
        expect(resources.freeRamBytes, 2 * _gb);
        expect(resources.cpuAbi, 'arm64-v8a');
        expect(resources.cpuCores, 8);
      },
    );

    test(
      'a probe override states the device without touching the machine',
      () async {
        DeviceResources.debugProbeOverride = () async => _bigPc;
        final DeviceResources resources = await DeviceResources.probe();
        expect(resources, same(_bigPc));
      },
    );
  });

  group('the device check', () {
    test('a 6 GB phone can run the 0.6B model and nothing bigger', () {
      final Map<OnDeviceModelChoice, ModelFit> fits = modelFitsFor(_phone);

      expect(fits[OnDeviceModelChoice.qwen]!.runnable, isTrue);
      for (final OnDeviceModelChoice bigger in <OnDeviceModelChoice>[
        OnDeviceModelChoice.llama,
        OnDeviceModelChoice.qwen15,
        OnDeviceModelChoice.gemma,
      ]) {
        expect(
          fits[bigger]!.runnable,
          isFalse,
          reason: '${bigger.label} is too large for this 6 GB phone',
        );
        expect(fits[bigger]!.reason, kModelNeedsMoreMemoryReason);
      }
      expect(
        bestBiggerRunnableModel(selected: OnDeviceModelChoice.qwen, fits: fits),
        isNull,
        reason: 'the phone has nothing better it can really run',
      );
    });

    test('free memory blocks even the small model when the phone is full', () {
      const DeviceResources full = DeviceResources(
        platform: TargetPlatform.android,
        totalRamBytes: 8 * _gb,
        freeRamBytes: 500 * _mb,
        cpuAbi: 'arm64-v8a',
      );
      final ModelFit fit = fitModelFor(OnDeviceModelChoice.qwen, full);
      expect(fit.runnable, isFalse);
      expect(fit.reason, kModelNeedsMoreMemoryReason);
    });

    test('a 32-bit processor is not supported, whatever memory it has', () {
      const DeviceResources oldPhone = DeviceResources(
        platform: TargetPlatform.android,
        totalRamBytes: 8 * _gb,
        freeRamBytes: 4 * _gb,
        cpuAbi: 'armeabi-v7a',
      );
      final Map<OnDeviceModelChoice, ModelFit> fits = modelFitsFor(oldPhone);
      for (final ModelFit fit in fits.values) {
        expect(fit.runnable, isFalse);
        expect(fit.reason, kModelNotSupportedReason);
      }
    });

    test('a platform without the engine is not supported', () {
      const DeviceResources iphone = DeviceResources(
        platform: TargetPlatform.iOS,
        totalRamBytes: 8 * _gb,
        freeRamBytes: 4 * _gb,
        cpuAbi: 'arm64-v8a',
      );
      expect(
        fitModelFor(OnDeviceModelChoice.qwen, iphone).reason,
        kModelNotSupportedReason,
      );
    });

    test('a 16 GB PC with a GPU can run every model, including Gemma 2B', () {
      final Map<OnDeviceModelChoice, ModelFit> fits = modelFitsFor(_bigPc);
      for (final ModelFit fit in fits.values) {
        expect(fit.runnable, isTrue);
      }
      expect(
        bestBiggerRunnableModel(selected: OnDeviceModelChoice.qwen, fits: fits),
        OnDeviceModelChoice.gemma,
      );
      expect(modelsBestFirst(fits), <OnDeviceModelChoice>[
        OnDeviceModelChoice.gemma,
        OnDeviceModelChoice.qwen15,
        OnDeviceModelChoice.llama,
        OnDeviceModelChoice.qwen,
      ]);
    });

    test('a smaller PC runs the bigger Qwen but not Gemma', () {
      final Map<OnDeviceModelChoice, ModelFit> fits = modelFitsFor(_smallPc);
      expect(fits[OnDeviceModelChoice.qwen]!.runnable, isTrue);
      expect(fits[OnDeviceModelChoice.llama]!.runnable, isTrue);
      expect(fits[OnDeviceModelChoice.qwen15]!.runnable, isTrue);
      expect(fits[OnDeviceModelChoice.gemma]!.runnable, isFalse);
      expect(
        fits[OnDeviceModelChoice.gemma]!.reason,
        kModelNeedsMoreMemoryReason,
      );
      expect(
        bestBiggerRunnableModel(selected: OnDeviceModelChoice.qwen, fits: fits),
        OnDeviceModelChoice.qwen15,
      );
    });

    test('a busy PC cannot be offered a bigger model it cannot hold', () {
      final Map<OnDeviceModelChoice, ModelFit> fits = modelFitsFor(_busyPc);
      expect(fits[OnDeviceModelChoice.qwen]!.runnable, isTrue);
      expect(
        fits[OnDeviceModelChoice.qwen]!.runnable &&
            (OnDeviceModelChoice.qwen.bytes * kModelMemoryHeadroom <=
                800 * _mb),
        isTrue,
      );
      for (final OnDeviceModelChoice bigger in <OnDeviceModelChoice>[
        OnDeviceModelChoice.llama,
        OnDeviceModelChoice.qwen15,
        OnDeviceModelChoice.gemma,
      ]) {
        expect(fits[bigger]!.runnable, isFalse);
      }
      expect(
        bestBiggerRunnableModel(selected: OnDeviceModelChoice.qwen, fits: fits),
        isNull,
        reason: 'no offer when the device cannot really run a bigger model',
      );
    });

    test('GPU memory can hold a model when system memory is busy', () {
      const DeviceResources gpuPc = DeviceResources(
        platform: TargetPlatform.linux,
        totalRamBytes: 16 * _gb,
        freeRamBytes: 800 * _mb,
        cpuAbi: 'x86_64',
        hasGpu: true,
        gpuName: 'Test GPU',
        gpuMemoryBytes: 4 * _gb,
      );
      final Map<OnDeviceModelChoice, ModelFit> fits = modelFitsFor(gpuPc);
      expect(fits[OnDeviceModelChoice.gemma]!.runnable, isTrue);
      expect(
        bestBiggerRunnableModel(selected: OnDeviceModelChoice.qwen, fits: fits),
        OnDeviceModelChoice.gemma,
      );
    });

    test('the best-first order keeps blocked models after runnable ones', () {
      final List<OnDeviceModelChoice> ordered = modelsBestFirst(
        modelFitsFor(_phone),
      );
      expect(ordered.first, OnDeviceModelChoice.qwen);
      expect(ordered.skip(1).toList(), <OnDeviceModelChoice>[
        OnDeviceModelChoice.gemma,
        OnDeviceModelChoice.qwen15,
        OnDeviceModelChoice.llama,
      ]);
    });
  });

  group('the cannot-run reason', () {
    test('a blocked model says the reason in one short line', () {
      final ModelFit memory = fitModelFor(OnDeviceModelChoice.gemma, _phone);
      final String memoryLine = memory.tapMessage(
        OnDeviceModelChoice.gemma.label,
      );
      expect(memoryLine, contains(kModelNeedsMoreMemoryReason));
      expect(memoryLine, contains('Gemma 2 2B'));
      expect(memoryLine, isNot(contains('\n')));

      const DeviceResources oldPhone = DeviceResources(
        platform: TargetPlatform.android,
        totalRamBytes: 8 * _gb,
        freeRamBytes: 4 * _gb,
        cpuAbi: 'armeabi-v7a',
      );
      final ModelFit unsupported = fitModelFor(
        OnDeviceModelChoice.qwen,
        oldPhone,
      );
      final String unsupportedLine = unsupported.tapMessage(
        OnDeviceModelChoice.qwen.label,
      );
      expect(unsupportedLine, contains(kModelNotSupportedReason));
      expect(unsupportedLine, isNot(contains('\n')));
    });
  });
}
