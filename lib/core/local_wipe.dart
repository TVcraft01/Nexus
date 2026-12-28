// Full local erase: what an uninstall (or a factory reset of the app) must
// leave behind — nothing. Every key, token, chat, voiceprint, profile,
// preference and log owned by Nexus lives in one of the app-private places
// this helper clears.
import 'dart:io';

import 'package:path_provider/path_provider.dart'
    show getApplicationDocumentsDirectory, getApplicationSupportDirectory;
import 'package:shared_preferences/shared_preferences.dart';

import 'on_device_model.dart';
import 'pair_token.dart';
import 'query_log.dart';
import 'secret_store.dart';

/// Erases every local trace owned by Nexus.
///
/// [supportDir] and [documentsDir] are test seams; the app uses the private
/// platform folders. Only Nexus-owned names inside the documents folder are
/// removed, never unrelated user files.
class LocalWipe {
  LocalWipe._();

  static Future<void> eraseAll({
    Directory? supportDir,
    Directory? documentsDir,
    bool clearSharedPrefs = true,
  }) async {
    // 1. Platform-backed secrets (Keystore / Keychain / libsecret) and the
    // in-memory copies of pair tokens and peer secrets.
    await SecureSecrets.eraseAll();
    PairToken.debugReset();

    // 2. Shared preferences: profile, onboarding flags, model selection,
    // app defaults, legacy chat/log copies.
    if (clearSharedPrefs) {
      try {
        final SharedPreferences prefs = await SharedPreferences.getInstance();
        await prefs.clear();
      } catch (_) {}
    }

    // 3. App support: state.json, identity seed, TLS keys, agents, logs,
    // downloaded models and updates live only under this app's own folder.
    Directory? support = supportDir;
    if (support == null) {
      try {
        support = await getApplicationSupportDirectory();
      } catch (_) {}
    }
    if (support != null && support.existsSync()) {
      for (final String name in const <String>[
        'nexus',
        'models',
        'updates',
        'shared_preferences.json',
        'agents.json',
        'agent-runs.jsonl',
        'agent-runs.jsonl.1',
      ]) {
        _removeAny('${support.path}/$name');
      }
    }

    // 4. Documents: Nexus-owned chat, memory, attachments, received files,
    // assistant query logs and diagnostic log. Never other user files.
    Directory? documents = documentsDir;
    if (documents == null) {
      try {
        documents = await getApplicationDocumentsDirectory();
      } catch (_) {}
    }
    if (documents != null && documents.existsSync()) {
      final List<String> owned = <String>[
        'nexus',
        'attachments',
        'received',
        'outbox',
        QueryLog.fileName,
        '${QueryLog.fileName}.1',
        'nexus.log',
        'nexus.log.tmp',
      ];
      // Model files live in the app documents folder under these fixed names.
      // Remove their part files and any verified snapshot left by a crash too.
      for (final OnDeviceModelChoice choice in OnDeviceModelChoice.values) {
        final String name = choice.fileName;
        owned.add(name);
        owned.add('$name.part');
        try {
          for (final FileSystemEntity entity
              in Directory(documents.path).listSync(followLinks: false)) {
            final String base = entity.path.substring(
              entity.path.lastIndexOf(Platform.pathSeparator) + 1,
            );
            if (base.startsWith('$name.verified.') ||
                base.startsWith('$name.part.')) {
              owned.add(base);
            }
          }
        } catch (_) {}
      }
      for (final String name in owned) {
        _removeAny('${documents.path}/$name');
      }
    }
  }

  static void _removeAny(String path) {
    final FileSystemEntityType type =
        FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    try {
      if (type == FileSystemEntityType.directory) {
        Directory(path).deleteSync(recursive: true);
      } else {
        File(path).deleteSync();
      }
    } catch (_) {}
  }
}
