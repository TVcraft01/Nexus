// Makes a private local file or folder owner-only on desktop test/Linux runs.
// Android app storage is already isolated by the app sandbox; chmod is a no-op
// where the OS does not allow it.
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef _ChmodNative = Int32 Function(Pointer<Utf8> path, Uint32 mode);
typedef _ChmodDart = int Function(Pointer<Utf8> path, int mode);

bool _chmodLookupTried = false;
_ChmodDart? _chmodDart;

_ChmodDart? _lookupChmod() {
  if (_chmodLookupTried) return _chmodDart;
  _chmodLookupTried = true;
  try {
    _chmodDart = DynamicLibrary.process()
        .lookupFunction<_ChmodNative, _ChmodDart>('chmod');
  } catch (_) {
    _chmodDart = null;
  }
  return _chmodDart;
}

void makePrivatePath(String path, {String mode = '600'}) {
  if (!Platform.isLinux && !Platform.isMacOS) return;
  try {
    final _ChmodDart? chmod = _lookupChmod();
    final int? value = int.tryParse(mode, radix: 8);
    if (chmod != null && value != null) {
      final Pointer<Utf8> p = path.toNativeUtf8();
      try {
        chmod(p, value);
      } finally {
        malloc.free(p);
      }
      return;
    }
  } catch (_) {}
  try {
    Process.runSync('chmod', <String>[mode, path]);
  } catch (_) {}
}
