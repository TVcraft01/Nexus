// Round 53 Job 2: static checks on the Android manifest and native surface.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _read(String path) => File(path).readAsStringSync();

String _applicationBlock(String manifest) {
  final Match? start = RegExp(r'<application\b').firstMatch(manifest);
  if (start == null) throw StateError('manifest has no application');
  final int begin = start.start;
  final int end = manifest.lastIndexOf('</application>');
  if (end <= begin) throw StateError('manifest application is not closed');
  return manifest.substring(begin, end);
}

String _componentBlock(String xml, String tag, String name) {
  final RegExp re = RegExp(
    '<' +
        tag +
        r'(?=\s|>)[^>]*android:name="' +
        name +
        r'"(?:[^>]*?/>|[^>]*>.*?</' +
        tag +
        '>)',
    dotAll: true,
  );
  final Match? m = re.firstMatch(xml);
  if (m == null) throw StateError('missing $tag $name');
  return m.group(0)!;
}

void main() {
  final String manifest = _read('android/app/src/main/AndroidManifest.xml');
  final String app = _applicationBlock(manifest);
  final String mainKt =
      _read('android/app/src/main/kotlin/dev/nexus/nexus/MainActivity.kt');
  final String wakeKt =
      _read('android/app/src/main/kotlin/dev/nexus/nexus/WakeWordService.kt');
  final String reminderKt =
      _read('android/app/src/main/kotlin/dev/nexus/nexus/ReminderAlarms.kt');
  final String locationKt =
      _read('android/app/src/main/kotlin/dev/nexus/nexus/LocationReminders.kt');
  final String wakeAudioKt =
      _read('android/app/src/main/kotlin/dev/nexus/nexus/WakeWordAudio.kt');
  final String captureKt =
      _read('android/app/src/main/kotlin/dev/nexus/nexus/ScreenCaptureService.kt');
  final String usbKt =
      _read('android/app/src/main/kotlin/dev/nexus/nexus/UsbAttachPolicy.kt');

  test('only documented app components are exported and each is guarded', () {
    // Every component in the app manifest is either exported=false or one of
    // the four documented exported surfaces.
    final Iterable<Match> components = RegExp(
      r'<(activity|activity-alias|service|receiver|provider)(?=\s|>)[^>]*>',
      dotAll: true,
    ).allMatches(app);
    final Set<String> exported = <String>{};
    for (final Match m in components) {
      final String tag = m.group(1)!;
      final String block = m.group(0)!;
      final Match? name = RegExp(r'android:name="([^"]+)"').firstMatch(block);
      expect(name, isNotNull);
      if (block.contains('android:exported="true"')) {
        exported.add('$tag:${name!.group(1)}');
      } else {
        // Android 12+ requires an explicit exported flag on filtered
        // components. Unfiltered ones still must say false, not omit it.
        expect(block, contains('android:exported="false"'),
            reason: '${name!.group(1)} must be explicit exported=false');
      }
    }
    expect(
      exported,
      <String>{
        'activity:.MainActivity',
        'activity-alias:.IconLight',
        'activity-alias:.IconDark',
        'service:.NexusAccessibilityService',
        'receiver:.WakeWordBootReceiver',
      },
    );

    // MainActivity: exported only for launcher/USB attach; checks USB identity.
    final String activity =
        _componentBlock(app, 'activity', '.MainActivity');
    expect(activity, contains('android.hardware.usb.action.USB_DEVICE_ATTACHED'));
    expect(activity, isNot(contains('android.intent.action.VIEW')));
    expect(activity, isNot(contains('android.intent.action.SEND')));
    expect(usbKt, contains('allowedDevices'));
    expect(usbKt, contains('0xFF'));
    expect(usbKt, contains('vendorId to productId'));
    expect(mainKt, contains('isAllowedUsbAttach(intent)'));
    expect(mainKt, contains('UsbAttachPolicy.isAllowed'));

    // Launcher aliases: MAIN + LAUNCHER only.
    for (final String alias in <String>['.IconLight', '.IconDark']) {
      final String block = _componentBlock(app, 'activity-alias', alias);
      expect(block, contains('android.intent.action.MAIN'));
      expect(block, contains('android.intent.category.LAUNCHER'));
      expect(block, isNot(contains('android.intent.action.VIEW')));
      expect(block, isNot(contains('android.intent.category.BROWSABLE')));
    }

    // Boot receiver: exact system broadcasts only; wake only if user enabled.
    final String boot =
        _componentBlock(app, 'receiver', '.WakeWordBootReceiver');
    expect(boot, contains('android.intent.action.BOOT_COMPLETED'));
    expect(boot, contains('android.intent.action.MY_PACKAGE_REPLACED'));
    expect(wakeKt, contains('action != Intent.ACTION_BOOT_COMPLETED'));
    expect(wakeKt, contains('action != Intent.ACTION_MY_PACKAGE_REPLACED'));
    expect(wakeKt, contains('WakeWordPrefs.shouldStartOnBoot(context)'));

    // Accessibility service is bound by the system only, gestures only.
    final String a11y =
        _componentBlock(app, 'service', '.NexusAccessibilityService');
    expect(a11y, contains('android.permission.BIND_ACCESSIBILITY_SERVICE'));
    final String a11yConfig =
        _read('android/app/src/main/res/xml/accessibility_service_config.xml');
    expect(a11yConfig, contains('android:canRetrieveWindowContent="false"'));
    expect(a11yConfig, contains('android:canPerformGestures="true"'));

    // Internal services/receivers/provider are all closed.
    for (final String tag in <String>[
      'service:.NexusSyncService',
      'service:.ScreenCaptureService',
      'service:.WakeWordService',
      'receiver:.WakeWordSilenceReceiver',
      'receiver:.ReminderReceiver',
      'receiver:.LocationFenceReceiver',
    ]) {
      final List<String> parts = tag.split(':');
      final String block = _componentBlock(app, parts[0], parts[1]);
      expect(block, contains('android:exported="false"'), reason: tag);
      expect(block, isNot(contains('android:exported="true"')), reason: tag);
    }
  });

  test('no deep link or share filter reaches privileged code', () {
    expect(app, isNot(contains('android:scheme=')));
    expect(app, isNot(contains('android.intent.category.BROWSABLE')));
    expect(app, isNot(contains('android.intent.action.SEND')));
    expect(app, isNot(contains('android.intent.action.INSTALL_PACKAGE')));
    expect(app, isNot(contains('application/vnd.android.package-archive')));
    expect(mainKt, contains('nexus://pair is no longer handled'));
    expect(mainKt, isNot(contains('getIntent()')));
    expect(mainKt, isNot(contains('intent.data')));
    expect(mainKt, isNot(contains('intent?.data')));

    // Reminder and fence receivers validate action, id and data URI, and fail
    // closed unless a saved reminder/fence exists in app storage.
    expect(reminderKt, contains('intent.action != ReminderAlarms.ACTION_REMIND'));
    expect(reminderKt, contains('ReminderAlarms.dataMatches'));
    expect(reminderKt, contains('ReminderAlarms.loadReminder'));
    expect(locationKt, contains('intent.action != LocationReminders.ACTION_FENCE'));
    expect(locationKt, contains('LocationReminders.fenceDataMatches'));
    expect(locationKt, contains('LocationReminders.loadFence'));
    expect(wakeAudioKt,
        contains('intent.action != WakeWordAudio.ACTION_SILENCE'));

    // Screen capture is not exported and refuses without the user's consent
    // result from the platform MediaProjection dialog.
    final String capture =
        _componentBlock(app, 'service', '.ScreenCaptureService');
    expect(capture, contains('android:exported="false"'));
    expect(captureKt, contains('Activity.RESULT_OK'));
    expect(captureKt, contains('MediaProjectionManager'));

    // MainActivity ignores launch extras; the wake handoff is process state,
    // not an intent extra, and the exported aliases are launcher only.
    expect(mainKt, contains('extras are never trusted here'));
  });

  test('FileProvider and share targets refuse path escape', () {
    final String provider = _componentBlock(app, 'provider',
        r'androidx\.core\.content\.FileProvider');
    expect(provider, contains('android:exported="false"'));
    expect(provider, contains('android:authorities="\${applicationId}.updater"'));
    expect(provider, contains('android:grantUriPermissions="true"'));
    expect(provider, contains('@xml/updater_paths'));

    final String paths =
        _read('android/app/src/main/res/xml/updater_paths.xml');
    expect(paths, isNot(contains('..')));
    expect(paths, isNot(contains('path="/')));
    expect(paths, contains('<cache-path'));
    expect(paths, contains('<files-path'));
    // File URIs are only built through getUriForFile, never raw file:// on N+.
    expect(mainKt, contains('FileProvider.getUriForFile'));
    expect(mainKt, contains('FLAG_GRANT_READ_URI_PERMISSION'));
    expect(mainKt, contains('Intent.ACTION_SEND'));
    expect(mainKt, contains('Intent.ACTION_VIEW'));
    // Installer only copies a checked app file into the cache and lets the
    // system installer confirm; it never installs silently.
    expect(mainKt, contains('File(cacheDir, "nexus-update.apk")'));
    expect(mainKt, contains('canRequestPackageInstalls'));
  });

  test('backup, cleartext and debug flags are closed', () {
    expect(manifest, contains('android:allowBackup="true"'));
    expect(manifest, contains('android:fullBackupContent="@xml/backup_rules"'));
    expect(manifest,
        contains('android:dataExtractionRules="@xml/data_extraction_rules"'));
    expect(manifest, contains('android:usesCleartextTraffic="false"'));
    expect(manifest,
        contains('android:networkSecurityConfig="@xml/network_security_config"'));
    expect(manifest, isNot(contains('android:debuggable="true"')));

    for (final String file in <String>[
      'android/app/src/main/res/xml/backup_rules.xml',
      'android/app/src/main/res/xml/data_extraction_rules.xml',
    ]) {
      final String rules = _read(file);
      for (final String path in <String>[
        'nexus/state.json',
        'nexus',
        'app_flutter',
        'FlutterSharedPreferences.xml',
        'nexus.xml',
        'nexus_reminders.xml',
        'nexus_location_reminders.xml',
        'nexus_reminders_shown.xml',
        'nexus_wake.xml',
        'nexus.log',
      ]) {
        expect(rules, contains('path="$path"'), reason: '$file misses $path');
      }
    }

    final String net =
        _read('android/app/src/main/res/xml/network_security_config.xml');
    expect(net, contains('cleartextTrafficPermitted="false"'));
    expect(net, contains('cleartextTrafficPermitted="true"'));
    final RegExp domains = RegExp(
      r'<domain[^>]*>([^<]+)</domain>',
    );
    final Set<String> allowed = domains
        .allMatches(net)
        .map((Match m) => m.group(1)!.trim())
        .toSet();
    expect(allowed, <String>{'localhost', '127.0.0.1'});
    expect(net, isNot(contains('0.0.0.0')));

    final String debug = _read('android/app/src/debug/AndroidManifest.xml');
    final String profile = _read('android/app/src/profile/AndroidManifest.xml');
    expect(debug, isNot(contains('android:debuggable="true"')));
    expect(profile, isNot(contains('android:debuggable="true"')));
    // Release signing material never sits in the Gradle file.
    final String gradle = _read('android/app/build.gradle.kts');
    expect(gradle, isNot(contains('storePassword = "')));
    expect(gradle, isNot(contains('keyPassword = "')));
    expect(gradle, contains('key.properties'));
  });

  test('merged release manifest exports only guarded components', () {
    final String mergedPath =
        'build/app/intermediates/merged_manifests/release/processReleaseManifest/AndroidManifest.xml';
    if (!File(mergedPath).existsSync()) {
      return; // Clean tree before an Android build.
    }
    final String merged = _read(mergedPath);
    expect(merged, contains('android:allowBackup="true"'));
    expect(merged, contains('android:usesCleartextTraffic="false"'));
    expect(merged, contains('android:networkSecurityConfig="@xml/network_security_config"'));
    expect(merged, isNot(contains('android:debuggable="true"')));

    final String mergedApp = _applicationBlock(merged);
    final List<String> allowedExported = <String>[
      'dev.nexus.nexus.MainActivity',
      'dev.nexus.nexus.IconLight',
      'dev.nexus.nexus.IconDark',
      'dev.nexus.nexus.NexusAccessibilityService',
      'dev.nexus.nexus.WakeWordBootReceiver',
      // AndroidX profile installer, guarded by the system DUMP permission.
      'androidx.profileinstaller.ProfileInstallReceiver',
    ];
    final Iterable<Match> blocks = RegExp(
      r'<(activity|activity-alias|service|receiver|provider)(?=\s|>)[^>]*>',
      dotAll: true,
    ).allMatches(mergedApp);
    for (final Match m in blocks) {
      final String block = m.group(0)!;
      if (!block.contains('android:exported="true"')) continue;
      final String? name =
          RegExp(r'android:name="([^"]+)"').firstMatch(block)?.group(1);
      expect(allowedExported, contains(name),
          reason: 'unexpected exported merged component $name');
      if (name == 'androidx.profileinstaller.ProfileInstallReceiver') {
        expect(block, contains('android.permission.DUMP'));
      }
      if (name == 'dev.nexus.nexus.NexusAccessibilityService') {
        expect(block, contains('android.permission.BIND_ACCESSIBILITY_SERVICE'));
      }
    }
    for (final String closed in <String>[
      'dev.nexus.nexus.NexusSyncService',
      'dev.nexus.nexus.ScreenCaptureService',
      'dev.nexus.nexus.WakeWordService',
      'dev.nexus.nexus.WakeWordSilenceReceiver',
      'dev.nexus.nexus.ReminderReceiver',
      'dev.nexus.nexus.LocationFenceReceiver',
      'androidx.core.content.FileProvider',
    ]) {
      final Match? m = RegExp(
        '<(?:service|receiver|provider)\\b[^>]*android:name="$closed"[^>]*>',
      ).firstMatch(mergedApp);
      expect(m, isNotNull, reason: 'missing merged $closed');
      expect(m!.group(0), contains('android:exported="false"'), reason: closed);
    }
  });
}
