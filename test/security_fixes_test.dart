import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/app_services.dart'
    show maskBridgeToken, maskDashboardUrl;

void main() {
  test('bridge token is masked in logs', () {
    const String secret = 'super-secret-bridge-token-1234567890';
    final String masked = maskBridgeToken(secret);
    expect(masked, isNot(contains(secret)));
    expect(masked, startsWith('supe...'));
    expect(maskBridgeToken(''), '(empty)');
    expect(maskBridgeToken('abc'), '****');
  });

  test('agent dashboard URL token is masked in logs', () {
    const String secret = 'dashboard-secret-1234567890';
    final String masked = maskDashboardUrl(
      'http://127.0.0.1:8765/$secret/index.html',
    );
    expect(masked, isNot(contains(secret)));
    expect(masked, contains('/index.html'));
    expect(masked, startsWith('http://127.0.0.1:8765/dash...'));
  });

  test('MainActivity does not log heard speech or forward nexus://pair', () async {
    final String activity = await File(
      'android/app/src/main/kotlin/dev/nexus/nexus/MainActivity.kt',
    ).readAsString();
    expect(activity, isNot(contains('speech: heard \"\${text')));
    expect(activity, isNot(contains('speech: …\$partial')));
    expect(activity, isNot(contains('invokeMethod(\"pairPayload\"')));
    expect(activity, isNot(contains('startsWith(\"nexus://pair\")')));
  });

  test('startup migrates a legacy plain voiceprint', () async {
    final String services = await File('lib/core/app_services.dart').readAsString();
    expect(services, contains('await Voiceprint.load();'));
  });

  test('MainActivity checks USB attach IDs and vendor-specific interfaces', () async {
    final String activity = await File(
      'android/app/src/main/kotlin/dev/nexus/nexus/MainActivity.kt',
    ).readAsString();
    expect(activity, contains('isAllowedUsbAttach'));
    expect(activity, contains('UsbAttachPolicy.isAllowed'));
    expect(activity, contains('finish()'));
    final String policy = await File(
      'android/app/src/main/kotlin/dev/nexus/nexus/UsbAttachPolicy.kt',
    ).readAsString();
    expect(policy, contains('interfaceClasses.any { it == 0xFF }'));
    expect(policy, contains('1027 to 24577'));
    final String filter = await File(
      'android/app/src/main/res/xml/device_filter.xml',
    ).readAsString();
    expect(filter, isNot(contains('class="2"')));
    expect(filter, contains('vendor-id="6790" product-id="29987"'));
  });

  test('MainActivity no longer exposes the nexus://pair deep-link filter', () async {
    final String manifest = await File(
      'android/app/src/main/AndroidManifest.xml',
    ).readAsString();
    expect(
      manifest,
      isNot(contains('android:scheme="nexus" android:host="pair"')),
    );
    // The launcher aliases still start MainActivity normally.
    expect(manifest, contains('android:name=".IconLight"'));
    expect(manifest, contains('android:name=".IconDark"'));
    expect(manifest, contains('android:targetActivity=".MainActivity"'));
  });
}
