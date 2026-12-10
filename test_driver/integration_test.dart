// The host half of the phone tests: it receives each screenshot the app takes
// and writes it to disk, so the picture is on the PC and not only on the phone.
//
//     flutter drive \
//       --driver=test_driver/integration_test.dart \
//       --target=integration_test/phone_home_cards_test.dart \
//       -d <iphone-udid>
//
// Every file lands in `screenshots/` next to this project, named after the test
// that took it. `tool/iphone_ui_tests.sh` runs all five tests and then checks
// that each expected file is really there.
import 'dart:io';

import 'package:integration_test/integration_test_driver_extended.dart';

Future<void> main() async {
  final Directory out = Directory('screenshots')
    ..createSync(recursive: true);
  final List<String> written = <String>[];

  await integrationDriver(
    onScreenshot: (
      String name,
      List<int> bytes, [
      Map<String, Object?>? args,
    ]) async {
      final File file = File('${out.path}/$name.png');
      await file.writeAsBytes(bytes, flush: true);
      written.add(file.path);
      // Printed, not just written: the log of the run says which pictures it
      // got, so a screenshot that arrived is a fact in the output.
      stdout.writeln('SCREENSHOT ${file.path} (${bytes.length} bytes)');
      return true;
    },
  );

  stdout.writeln('SCREENSHOTS ${written.length} written to ${out.path}/');
}
