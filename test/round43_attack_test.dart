// Round 43: the Android platform surface. These checks pin the manifest,
// network policy, boot receiver, WebView and storage facts that the emulator
// run verified on Android 16.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('cleartext is off except loopback and no library CA list survives', () async {
    final String manifest = await File(
      'android/app/src/main/AndroidManifest.xml',
    ).readAsString();
    expect(manifest, contains('android:usesCleartextTraffic="false"'));
    expect(
      manifest,
      contains('android:networkSecurityConfig="@xml/network_security_config"'),
    );
    expect(manifest, isNot(contains('android:usesCleartextTraffic="true"')));

    final String config = await File(
      'android/app/src/main/res/xml/network_security_config.xml',
    ).readAsString();
    expect(config, contains('<base-config cleartextTrafficPermitted="false" />'));
    expect(config, contains('<domain includeSubdomains="false">localhost</domain>'));
    expect(config, contains('<domain includeSubdomains="false">127.0.0.1</domain>'));
    for (final String forbidden in <String>[
      'crl.',
      'sectigo',
      'certum',
      'godaddy',
      'digicert',
      'letsencrypt',
    ]) {
      expect(config.toLowerCase(), isNot(contains(forbidden)));
    }
  });

  test('Android 16 boot skip happens before microphone start; service catches IllegalStateException', () async {
    final String service = await File(
      'android/app/src/main/kotlin/dev/nexus/nexus/WakeWordService.kt',
    ).readAsString();
    final int skip = service.indexOf(
      'wake: boot start skipped (Android 14+ platform rule)',
    );
    final int start = service.indexOf('WakeWordService.start(context)');
    expect(skip, greaterThan(0));
    expect(start, greaterThan(skip));
    expect(service, contains('UPSIDE_DOWN_CAKE'));
    expect(service, contains('catch (e: IllegalStateException)'));
    // Reminders still re-arm before the Android 14+ wake skip.
    expect(
      service.indexOf('ReminderAlarms.rescheduleAll(context)'),
      lessThan(skip),
    );
  });

  test('accessibility stays gesture-only and the app never opens an in-app WebView', () async {
    final String accessibility = await File(
      'android/app/src/main/res/xml/accessibility_service_config.xml',
    ).readAsString();
    expect(accessibility, contains('android:canRetrieveWindowContent="false"'));
    expect(accessibility, contains('android:canPerformGestures="true"'));
    final String service = await File(
      'android/app/src/main/kotlin/dev/nexus/nexus/NexusAccessibilityService.kt',
    ).readAsString();
    expect(service, contains('override fun onAccessibilityEvent(event: AccessibilityEvent?) {}'));
    expect(service, isNot(contains('getRootInActiveWindow')));

    for (final FileSystemEntity entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final String source = entity.readAsStringSync();
      expect(source, isNot(contains('LaunchMode.inAppWebView')), reason: entity.path);
      expect(source, isNot(contains('WebViewController')), reason: entity.path);
      expect(source, isNot(contains('WebViewWidget')), reason: entity.path);
    }
  });

  test('exported surface remains only launcher, USB attach, boot and bound accessibility', () async {
    final String manifest = await File(
      'android/app/src/main/AndroidManifest.xml',
    ).readAsString();
    expect(manifest, isNot(contains('android:scheme="nexus"')));
    expect(manifest, isNot(contains('android.intent.action.SEND')));
    final String activityBlock = RegExp(
      r'<activity\s+android:name="\.MainActivity".*?</activity>',
      dotAll: true,
    ).firstMatch(manifest)!.group(0)!;
    expect(activityBlock, isNot(contains('android.intent.action.VIEW')));
    expect(manifest, contains('USB_DEVICE_ATTACHED'));
    expect(manifest, contains('BIND_ACCESSIBILITY_SERVICE'));
    expect(manifest, contains('BOOT_COMPLETED'));
  });
}
