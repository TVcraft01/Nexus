// Incognito: a switch that stops this phone writing a conversation down.
//
// The app keeps three records of talking: the chat log, the phrases the Learn
// pass taught, and the failure log. Each of those is useful, and each of them is
// the thing a person wants off when the phone is being used for something
// private. So one switch reaches all three, and the code that writes each one
// asks this object first — not the screen that draws the switch.
//
// What it cannot do is keep the words from leaving the phone: the model on this
// device reads the message, and a paired device receives one that is sent to it.
// Saying that plainly is part of the feature, not a footnote, so the sentence
// lives here beside the flag and every screen shows the same words.
import 'dart:async';

import 'package:flutter/foundation.dart'
    show ChangeNotifier, visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import 'frame_safe_notify.dart';

/// The one sentence every screen shows while the switch is on.
///
/// It names the three records that stop, the log that closes, and — in the same
/// breath — the two things that still receive the text. A privacy switch that
/// only lists what it stops is a switch that lies by omission.
const String kIncognitoOnSentence =
    'Incognito is on. Nothing from this chat is saved on this phone: no chat '
    'log, no taught phrases, and no words in the failure log. The old failure '
    'log stays closed while this is on. What you type still goes to the model '
    'on this phone, and to a paired device if you send it one.';

/// The line under the switch while it is off — what turning it on would do.
const String kIncognitoOffLine =
    'Off: this chat is saved on this phone, and the fault log stays readable.';

/// Where the switch lives between launches.
abstract class IncognitoStore {
  Future<bool?> read();

  Future<void> write(bool value);
}

/// The device's own preferences file, under one key.
class SharedPrefsIncognitoStore implements IncognitoStore {
  const SharedPrefsIncognitoStore();

  static const String key = 'nexus.incognito';

  @override
  Future<bool?> read() async {
    try {
      return (await SharedPreferences.getInstance()).getBool(key);
    } catch (_) {
      // No plugin (a widget test, a desktop run): off, which is the same as a
      // fresh install and never silently hides the log.
      return null;
    }
  }

  @override
  Future<void> write(bool value) async {
    try {
      await (await SharedPreferences.getInstance()).setBool(key, value);
    } catch (_) {
      // Best effort, like every other write in the app.
    }
  }
}

/// A store that keeps the value in memory: a test, or a page with no plugin.
class MemoryIncognitoStore implements IncognitoStore {
  MemoryIncognitoStore([this._value]);

  bool? _value;

  @override
  Future<bool?> read() async => _value;

  @override
  Future<void> write(bool value) async => _value = value;
}

/// Whether this phone is recording the conversation, and the sentence to show.
class Incognito extends ChangeNotifier {
  Incognito({IncognitoStore? store})
    : _store = store ?? const SharedPrefsIncognitoStore();

  static Incognito? _instance;

  /// The app's one switch. Lazily made, like every other singleton here.
  static Incognito get instance => _instance ??= Incognito();

  /// A test seam in the same shape as the other singletons: state the switch
  /// instead of reading the device's.
  @visibleForTesting
  static set instance(Incognito? value) => _instance = value;

  final IncognitoStore _store;

  bool _on = false;
  bool _loaded = false;

  /// True while the phone keeps nothing from the conversation.
  bool get isOn => _on;

  /// The sentence to show, whichever way the switch is set.
  String get sentence => _on ? kIncognitoOnSentence : kIncognitoOffLine;

  /// Reads what the device kept. Safe to call more than once.
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final bool? stored = await _store.read();
    if (stored == null || stored == _on) return;
    _on = stored;
    notifySafely(notifyListeners);
  }

  /// Turns it on or off, and writes the answer before it returns, so a switch
  /// that is on screen is on disk.
  Future<void> set(bool value) async {
    if (_on == value) return;
    _on = value;
    notifySafely(notifyListeners);
    await _store.write(value);
  }

  Future<void> toggle() => set(!_on);
}
