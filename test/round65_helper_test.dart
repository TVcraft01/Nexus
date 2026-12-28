// Round 65 helper process for cross-process and failpoint lock tests.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';

void main() {
  SecureSecrets.setStoreForTesting(MemorySecretStore());
  test('round65 child helper', () async {
    final String statePath = Platform.environment['NEXUS_R65_STATE'] ?? '';
    final String mode = Platform.environment['NEXUS_R65_CHILD_MODE'] ?? '';
    if (statePath.isEmpty || mode.isEmpty) return;
    final int count =
        int.tryParse(Platform.environment['NEXUS_R65_APPEND_COUNT'] ?? '1') ?? 1;
    final NexusStore s = NexusStore(explicitPath: statePath);
    await s.load();
    String? warning;
    int done = 0;
    for (int i = 0; i < count; i++) {
      await s.applyScopeChange('p1', <PairScope>[PairScope.chat], source: 'child');
      warning = s.scopeAuditWarning;
      if (warning != null) break;
      done++;
    }
    final String out = Platform.environment['NEXUS_R65_OUT'] ?? '';
    if (out.isNotEmpty) {
      File(out).writeAsStringSync(warning == null ? 'ok' : 'ok:$done $warning');
    }
  });
}
