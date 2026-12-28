// Round 66 helper process for failpoint, ownership and /proc tests.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexus/core/pair_scope.dart';
import 'package:nexus/core/secret_store.dart';
import 'package:nexus/core/store.dart';

void main() {
  SecureSecrets.setStoreForTesting(MemorySecretStore());
  test('round66 child helper', () async {
    final String mode = Platform.environment['NEXUS_R66_CHILD_MODE'] ?? 'append';
    final String out = Platform.environment['NEXUS_R66_OUT'] ?? '';
    String result;
    if (mode == 'proc') {
      final int pid =
          int.tryParse(Platform.environment['NEXUS_R66_PID'] ?? '') ??
              999999;
      result = NexusStore.processAliveForTesting(pid) ? 'alive' : 'dead';
    } else {
      final String statePath = Platform.environment['NEXUS_R66_STATE'] ?? '';
      if (statePath.isEmpty) return;
      final NexusStore s = NexusStore(explicitPath: statePath);
      await s.load();
      await s.applyScopeChange('p1', <PairScope>[PairScope.chat],
          source: 'child');
      final String? w = s.scopeAuditWarning;
      result = w == null ? 'ok' : 'warn:$w';
    }
    if (out.isNotEmpty) File(out).writeAsStringSync(result);
  });
}
