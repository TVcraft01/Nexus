part of 'mesh_service.dart';

/// Test seam: called before each file chunk is written to disk. A test can
/// throw a disk-full error to prove a failed write leaves no partial file.
@visibleForTesting
void Function(String path, int bytes)? debugMeshFileChunkWriteHook;

/// Largest file a mesh push or pull will store on this device.
const int _kMaxMeshFileBytes = 512 * 1024 * 1024;

enum _MeshPathKind { missing, regular, directory, link, hardlink, special }

Future<int> _meshLinkCount(String path) async {
  if (!Platform.isLinux && !Platform.isMacOS) return 1;
  try {
    final result = Platform.isMacOS
        ? await Process.run('stat', <String>['-f', '%l', path])
        : await Process.run('stat', <String>['-c', '%h', path]);
    if (result.exitCode == 0) {
      return int.tryParse((result.stdout as String).trim()) ?? 1;
    }
  } catch (_) {}
  return 1;
}

/// Classifies [path] without following a symlink. A hardlink to another name
/// is not a plain file: writing through or replacing it could touch a file the
/// peer never named.
Future<_MeshPathKind> _meshPathKind(
  String path, {
  bool rejectHardlinks = true,
}) async {
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return _MeshPathKind.missing;
  if (type == FileSystemEntityType.link) return _MeshPathKind.link;
  if (type == FileSystemEntityType.directory) return _MeshPathKind.directory;
  if (type == FileSystemEntityType.file) {
    final stat = FileStat.statSync(path);
    if ((stat.mode & 0xF000) != 0x8000) return _MeshPathKind.special;
    if (rejectHardlinks && await _meshLinkCount(path) > 1) {
      return _MeshPathKind.hardlink;
    }
    return _MeshPathKind.regular;
  }
  return _MeshPathKind.special;
}

/// True when any existing path component below [root] is a symlink.
Future<bool> _meshPathHasLinkComponent(String root, String path) async {
  final sep = Platform.pathSeparator;
  if (path == root) return false;
  final prefix = root.endsWith(sep) ? root : '$root$sep';
  if (!path.startsWith(prefix)) return true;
  var current = root;
  for (final segment in path.substring(prefix.length).split(sep)) {
    if (segment.isEmpty) continue;
    current = '$current$sep$segment';
    final type = FileSystemEntity.typeSync(current, followLinks: false);
    if (type == FileSystemEntityType.link) return true;
    if (type == FileSystemEntityType.notFound) return false;
  }
  return false;
}

/// True when any component of an absolute path (including its parent folders)
/// is a symlink. Used for a local save path chosen by a peer-supplied name.
Future<bool> _meshAnySymlinkInPath(String path) async {
  var current = File(path).parent.path;
  while (true) {
    final type = FileSystemEntity.typeSync(current, followLinks: false);
    if (type == FileSystemEntityType.link) return true;
    final parent = Directory(current).parent.path;
    if (parent == current) return false;
    current = parent;
  }
}

Future<String> _meshConflictPath(String path) async {
  final sep = Platform.pathSeparator;
  final parent = File(path).parent.path;
  final base = path.split(sep).last;
  final dot = base.lastIndexOf('.');
  final stem = dot > 0 ? base.substring(0, dot) : base;
  final ext = dot > 0 ? base.substring(dot) : '';
  for (var n = 1; n < 10000; n++) {
    final candidate = '$parent$sep$stem ($n)$ext';
    if (FileSystemEntity.typeSync(candidate, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return candidate;
    }
  }
  throw StateError('No free conflict name.');
}

Future<RandomAccessFile> _meshCreateExclusivePrivate(String path) async {
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type != FileSystemEntityType.notFound) {
    throw StateError('A file with that name already exists.');
  }
  final file = File(path);
  await file.create(exclusive: true);
  makePrivatePath(path);
  return file.open(mode: FileMode.writeOnly);
}

/// Remote file access: listing, reading, writing, moving and deleting files
/// on this device for a paired peer, plus the requesting half the Files tab
/// and the assistant's `file.fetch` both go through.
///
/// Split out of `mesh_service.dart` without touching the code. Everything a
/// transfer needs while it is in flight lives here; the peer, the socket and
/// the session key it rides on stay shared on [_MeshBase].

class _FilePull {
  String savePath;
  final String peerName;
  final void Function(int received, int total)? onProgress;
  final Completer<File?> done = Completer<File?>();
  RandomAccessFile? sink;
  String tmpPath = '';
  int received = 0;
  int total = 0;
  Timer? watchdog;

  /// Chunks arrive as separately-dispatched frames and can overlap; all disk
  /// writes go through this chain so a second write never starts mid-write.
  Future<void> chain = Future.value();

  _FilePull({required this.savePath, required this.peerName, this.onProgress});
}

/// State of one in-flight file transfer arriving on this device. Mirrors
/// [_FilePull] on the receiving side: chunks overlap, so all writes go
/// through [chain]; on the final chunk the file is closed and an ack is sent
/// back so the sender knows it landed.
class _FilePush {
  final String name; // sanitized basename, safe to write under [dir]
  final String dir; // the "Nexus Incoming" folder under the served root
  final String root;
  String destPath; // final visible path, only created on done
  final String peerName;
  final bool overwrite;
  final bool allowConflict;
  final String compKey;
  RandomAccessFile? sink;
  String tmpPath = '';
  String savedPath = '';
  int received = 0;
  int total = 0;
  Timer? watchdog;
  Future<void> chain = Future.value();

  _FilePush({
    required this.name,
    required this.dir,
    required this.root,
    required this.destPath,
    required this.peerName,
    required this.compKey,
    this.overwrite = false,
    this.allowConflict = false,
  });
}

/// Small abstraction over the platform clipboard so the mesh logic can be
/// unit-tested without a device.

mixin _MeshFiles on _MeshBase {
  /// Why the last file request failed ("could not reach", "access denied",
  /// timeouts). Read by the Files UI to show an honest error, and by the
  /// file-fetch seam ([FileFetchMesh]) to tell a local save failure apart
  /// from a transfer one.
  @override
  String? lastFileError;

  final Map<String, Completer<List<FileEntry>?>> _pendingLists =
      {}; // req -> list
  final Map<String, _FilePull> _pendingPulls = {}; // req -> download state
  final Map<String, _FilePush> _incomingPushes = {}; // peer+req -> upload state
  final Map<String, String> _completedPushes = {}; // dest+req -> peer id
  final Set<String> _receiptsLoaded = {};
  final Set<String> _corruptReceiptDirs = {};
  Future<void> _filePushChain = Future.value();
  Future<void> _fileDiskOpChain = Future.value();
  static const int _maxIncomingPushes = 8;
  static const int _maxIncomingPushesPerPeer = 4;
  static const int _maxCompletedPushesPerPeer = 4096;
  static const int _maxCompletedPushesGlobal = 16384;
  static const int _maxPushBytes = 512 * 1024 * 1024;
  static const String _pushTmpDir = '.nexus-tmp';
  static const String _pushTmpMarker = '.nexus-owner-marker';
  static const Duration _pushStale = Duration(seconds: 30);

  static String _pushKey(String peerId, String req) => '$peerId\u0000$req';
  static String _completedKey(String dest, String req) => '$dest\u0000$req';

  static bool _isHexId(String s) =>
      s.length == 24 && RegExp(r'^[0-9a-f]{24}$').hasMatch(s);

  String _receiptsPath(String dir) =>
      '$dir${Platform.pathSeparator}$_pushTmpDir${Platform.pathSeparator}.nexus-receipts.json';

  Future<void> _loadReceipts(String dir) async {
    if (_receiptsLoaded.contains(dir)) return;
    _receiptsLoaded.add(dir);
    try {
      final path = _receiptsPath(dir);
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return;
      if (type != FileSystemEntityType.file) {
        _corruptReceiptDirs.add(dir);
        return;
      }
      final file = File(path);
      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map<String, dynamic>) {
        _corruptReceiptDirs.add(dir);
        return;
      }
      final loaded = <String, String>{};
      for (final entry in raw.entries) {
        final value = entry.value;
        if (value is! String || value.isEmpty || value.length > 128) {
          _corruptReceiptDirs.add(dir);
          return;
        }
        final key = entry.key;
        final split = key.lastIndexOf('\u0000');
        if (key.isEmpty || split <= 0) {
          _corruptReceiptDirs.add(dir);
          return;
        }
        final req = key.substring(split + 1);
        if (req.isEmpty || req.length > 128) {
          _corruptReceiptDirs.add(dir);
          return;
        }
        if (loaded.length < _maxCompletedPushesGlobal) {
          loaded.putIfAbsent(key, () => value);
        }
      }
      for (final entry in loaded.entries) {
        if (_completedPushes.length >= _maxCompletedPushesGlobal) break;
        _completedPushes.putIfAbsent(entry.key, () => entry.value);
      }
    } catch (_) {
      _corruptReceiptDirs.add(dir);
    }
  }

  Future<void> _saveReceipts(String dir) async {
    final tmpDirPath = '$dir${Platform.pathSeparator}$_pushTmpDir';
    final tmpType = FileSystemEntity.typeSync(tmpDirPath, followLinks: false);
    if (tmpType == FileSystemEntityType.link ||
        tmpType == FileSystemEntityType.file) {
      throw StateError('The temporary folder is not safe.');
    }
    if (tmpType == FileSystemEntityType.notFound) {
      await Directory(tmpDirPath).create(recursive: true);
    }
    final path = _receiptsPath(dir);
    File? tmp;
    for (var i = 0; i < 8 && tmp == null; i++) {
      final candidate = File('$path.${_newId()}.tmp');
      if (FileSystemEntity.typeSync(candidate.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        continue;
      }
      try {
        await candidate.create(exclusive: true);
        tmp = candidate;
      } catch (_) {}
    }
    if (tmp == null) {
      throw StateError('Could not create the receipt temp file.');
    }
    try {
      final handle = await tmp.open(mode: FileMode.writeOnly);
      makePrivatePath(tmp.path);
      try {
        await handle.writeString(jsonEncode(_completedPushes));
        await handle.flush();
      } finally {
        await handle.close();
      }
      await tmp.rename(path);
      makePrivatePath(path);
    } catch (_) {
      try {
        await tmp.delete();
      } catch (_) {}
      rethrow;
    }
  }

  final Map<String, Completer<String?>> _outgoingPushes =
      {}; // req -> saved path on peer
  final Map<String, Completer<Uint8List?>> _pendingRanges =
      {}; // req -> byte range read
  final Map<String, Completer<bool>> _pendingDeletes = {}; // req -> deleted ok?
  final Map<String, Completer<String?>> _pendingOperations =
      {}; // req -> result path

  // ---------------------------------------------------------------------
  // Remote file access (encrypted, served from this device's home folder)
  // ---------------------------------------------------------------------

  /// The folder this device serves. Desktop: the home directory. Android:
  /// the real shared storage when the user granted "All files access" (so the
  /// PC file manager sees every photo, download and music file), otherwise
  /// the app's own external dir. Tests inject their own root; a non-empty
  /// `NEXUS_SERVED_ROOT` env var overrides the default too, so an unattended
  /// harness can serve a scratch directory instead of the real home.
  Future<String> _servedRoot() async =>
      (await storage.serveRoot(override: fileRoot)).path;

  /// Maps a peer-supplied path onto the served root, collapsing `.`/`..` and
  /// refusing anything that escapes the root. Returns null = access denied.
  String? _resolveServedPath(String path, String root) =>
      resolveInsideRoot(path, root);

  /// Lexical containment is not enough when a user-created symlink points
  /// outside the shared root. Existing path segments must resolve inside it;
  /// a missing leaf is checked through its nearest existing parent.
  Future<bool> _isInsideServedRoot(String path, String root) async {
    try {
      final realRoot = await Directory(root).resolveSymbolicLinks();
      var candidate = path;
      while (FileSystemEntity.typeSync(candidate) ==
          FileSystemEntityType.notFound) {
        final parent = Directory(candidate).parent.path;
        if (parent == candidate) return false;
        candidate = parent;
      }
      final realCandidate =
          FileSystemEntity.typeSync(candidate) == FileSystemEntityType.directory
          ? await Directory(candidate).resolveSymbolicLinks()
          : await File(candidate).resolveSymbolicLinks();
      return realCandidate == realRoot ||
          realCandidate.startsWith('$realRoot${Platform.pathSeparator}');
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> _handleFileListRequest(NexusMessage msg) async {
    final req = msg.payload['req'];
    final peer = _paired[msg.from];
    if (peer == null || req is! String || req.isEmpty || req.length > 128) {
      return;
    }
    if (!store.fileShare) {
      await _sendFileError(peer, req, 'File sharing is off on this device.');
      return;
    }
    if (!deviceAllowsPermission(msg.from, NexusPermission.readFiles)) {
      await _queuePermissionRequest(
        msg.from,
        NexusPermission.readFiles,
        reason: 'to read files on this device',
      );
      await _sendFileError(
        peer,
        req,
        scopeRefusalFor(NexusPermission.readFiles, msg.from),
      );
      return;
    }
    final path = msg.payload['path'] as String? ?? '';
    final root = await _servedRoot();
    final resolved = _resolveServedPath(path, root);
    if (resolved == null ||
        !await _isInsideServedRoot(resolved, root) ||
        await _meshPathHasLinkComponent(root, resolved)) {
      await _sendFileError(
        peer,
        req,
        'Access denied — that folder is outside your home directory.',
      );
      return;
    }
    final entries = await _listDir(resolved);
    if (entries == null) {
      await _sendFileError(
        peer,
        req,
        lastFileError ?? 'Could not read that folder.',
      );
      return;
    }
    await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.fileListResult,
        from: identity.id,
        to: peer.id,
        payload: {
          'req': req,
          'entries': entries
              .map(
                (e) => {
                  'name': e.name,
                  'path': e.path,
                  'size': e.size,
                  'dir': e.isDir,
                  'modified': e.modified.toIso8601String(),
                },
              )
              .toList(),
        },
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  /// Lists [resolved] (a path already validated against the served root),
  /// skipping unreadable entries. Returns null on failure — [lastFileError]
  /// says why.
  Future<List<FileEntry>?> _listDir(String resolved) async {
    try {
      final dir = Directory(resolved);
      if (!await dir.exists()) {
        lastFileError = 'That folder does not exist on this device.';
        return null;
      }
      final listed = <FileEntry>[];
      const int maxListed = 500;
      await for (final child in dir.list(followLinks: false)) {
        if (listed.length >= maxListed) break;
        try {
          final childType = FileSystemEntity.typeSync(
            child.path,
            followLinks: false,
          );
          if (childType != FileSystemEntityType.file &&
              childType != FileSystemEntityType.directory) {
            continue;
          }
          if (childType == FileSystemEntityType.file &&
              await _meshPathKind(child.path) != _MeshPathKind.regular) {
            continue;
          }
          final isDir = childType == FileSystemEntityType.directory;
          final stat = await child.stat();
          final segments = child.path
              .split(Platform.pathSeparator)
              .where((s) => s.isNotEmpty)
              .toList();
          listed.add(
            FileEntry(
              name: segments.isEmpty ? child.path : segments.last,
              path: child.path,
              size: isDir ? 0 : stat.size,
              isDir: isDir,
              modified: stat.modified,
            ),
          );
        } catch (_) {
          // Unreadable entry (permission, vanished mid-listing) — skip it.
        }
      }
      listed.sort((a, b) {
        if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      return listed;
    } catch (_) {
      lastFileError = 'Could not read that folder.';
      return null;
    }
  }

  @override
  Future<void> _handleFileGetRequest(NexusMessage msg) async {
    final req = msg.payload['req'];
    final peer = _paired[msg.from];
    if (peer == null || req is! String || req.isEmpty || req.length > 128) {
      return;
    }
    if (!store.fileShare) {
      await _sendFileError(peer, req, 'File sharing is off on this device.');
      return;
    }
    if (!deviceAllowsPermission(msg.from, NexusPermission.readFiles)) {
      await _queuePermissionRequest(
        msg.from,
        NexusPermission.readFiles,
        reason: 'to read files on this device',
      );
      await _sendFileError(
        peer,
        req,
        scopeRefusalFor(NexusPermission.readFiles, msg.from),
      );
      return;
    }
    final path = msg.payload['path'] as String? ?? '';
    final root = await _servedRoot();
    final resolved = _resolveServedPath(path, root);
    if (resolved == null ||
        !await _isInsideServedRoot(resolved, root) ||
        await _meshPathHasLinkComponent(root, resolved)) {
      await _sendFileError(
        peer,
        req,
        'Access denied — that file is outside your home directory.',
      );
      return;
    }
    if (await _meshPathKind(resolved) != _MeshPathKind.regular) {
      await _sendFileError(peer, req, 'Could not open that file.');
      return;
    }
    RandomAccessFile raf;
    try {
      raf = await File(resolved).open();
    } catch (_) {
      await _sendFileError(peer, req, 'Could not open that file.');
      return;
    }
    try {
      final total = await raf.length();
      if (total > _kMaxMeshFileBytes) {
        await _sendFileError(peer, req, 'That file is too large to send.');
        return;
      }
      final offset = (msg.payload['offset'] as num?)?.toInt() ?? 0;
      final length = (msg.payload['length'] as num?)?.toInt() ?? 0;
      if (offset < 0 || length < 0) {
        await _sendFileError(peer, req, 'That byte range is not valid.');
        return;
      }
      if (length > 0) {
        // Range read (the FUSE gateway asks for exact byte ranges when the
        // file manager reads a file): one seeked chunk, done — no stream.
        try {
          if (offset > 0) await raf.setPosition(offset);
          final data = await raf.read(length);
          await _sendEnc(
            peer,
            NexusMessage(
              type: NexusMessage.fileChunk,
              from: identity.id,
              to: peer.id,
              payload: {
                'req': req,
                'offset': offset,
                'data': base64Encode(data),
                'total': length,
                'done': true,
              },
              id: _newId(),
              ts: DateTime.now().millisecondsSinceEpoch,
            ),
          );
        } catch (_) {
          await _sendFileError(peer, req, 'Could not read that range.');
        }
        return;
      }
      // Whole-file stream in 256 KiB chunks — small enough to stay well under
      // the 1 MiB frame guard, large enough that big files don't become a
      // message zoo.
      const chunkSize = 256 * 1024;
      var sent = 0;
      while (true) {
        final data = await raf.read(chunkSize);
        final done = sent + data.length >= total;
        final ok = await _sendEnc(
          peer,
          NexusMessage(
            type: NexusMessage.fileChunk,
            from: identity.id,
            to: peer.id,
            payload: {
              'req': req,
              'offset': sent,
              'data': base64Encode(data),
              'total': total,
              'done': done,
            },
            id: _newId(),
            ts: DateTime.now().millisecondsSinceEpoch,
          ),
        );
        if (!ok) break; // peer went away mid-transfer
        sent += data.length;
        if (done) break;
      }
    } catch (_) {
      await _sendFileError(peer, req, 'The file changed while reading it.');
    } finally {
      await raf.close();
    }
  }

  Future<void> _sendFileError(
    PairedDevice peer,
    String req,
    String message,
  ) async {
    lastFileError = message;
    await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.fileError,
        from: identity.id,
        to: peer.id,
        payload: {'req': req, 'message': message},
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  @override
  Future<void> _handleFileListResult(NexusMessage msg) async {
    final req = msg.payload['req'];
    final completer = req is String ? _pendingLists.remove(req) : null;
    if (completer == null) return;
    final raw = (msg.payload['entries'] as List?) ?? const [];
    final entries = raw
        .whereType<Map<String, dynamic>>()
        .map(
          (e) => FileEntry(
            name: e['name'] as String? ?? '?',
            path: e['path'] as String? ?? '',
            size: (e['size'] as num?)?.toInt() ?? 0,
            isDir: e['dir'] == true,
            modified:
                DateTime.tryParse(e['modified'] as String? ?? '') ??
                DateTime.fromMillisecondsSinceEpoch(0),
          ),
        )
        .toList();
    if (!completer.isCompleted) completer.complete(entries);
  }

  @override
  Future<void> _handleFileChunk(NexusMessage msg) async {
    final req = msg.payload['req'];
    if (req is! String) return;
    // A range request gets exactly one chunk — hand it straight to the
    // caller (the FUSE gateway) instead of a pull state machine.
    final range = _pendingRanges.remove(req);
    if (range != null) {
      final data = base64Decode(msg.payload['data'] as String? ?? '');
      if (!range.isCompleted) range.complete(data);
      return;
    }
    final pull = _pendingPulls[req];
    if (pull == null) return;
    pull.chain = pull.chain.then((_) => _applyChunk(pull, req, msg));
    await pull.chain.catchError((_) {});
  }

  Future<RandomAccessFile> _openPullTemp(_FilePull pull) async {
    if (Platform.isLinux && await _meshAnySymlinkInPath(pull.savePath)) {
      throw StateError('Refused a symlinked save path.');
    }
    pull.tmpPath = '${pull.savePath}.nexus-${_newId()}.part';
    return _meshCreateExclusivePrivate(pull.tmpPath);
  }

  Future<void> _applyChunk(_FilePull pull, String req, NexusMessage msg) async {
    final data = base64Decode(msg.payload['data'] as String? ?? '');
    final total = (msg.payload['total'] as num?)?.toInt() ?? 0;
    final done = msg.payload['done'] == true;
    try {
      if (total < 0 || total > _kMaxMeshFileBytes) {
        throw StateError('That file is too large to save.');
      }
      if (pull.received + data.length > _kMaxMeshFileBytes) {
        throw StateError('That file is too large to save.');
      }
      pull.sink ??= await _openPullTemp(pull);
      if (data.isNotEmpty) {
        debugMeshFileChunkWriteHook?.call(pull.tmpPath, data.length);
        await pull.sink!.writeFrom(data);
        pull.received += data.length;
      }
      if (pull.total == 0) pull.total = total;
      if (pull.total > 0 && pull.received > pull.total) {
        throw StateError('The file changed size during the transfer.');
      }
      pull.onProgress?.call(pull.received, pull.total);
      // Any chunk proves the peer is alive — reset the watchdog.
      pull.watchdog?.cancel();
      pull.watchdog = Timer(const Duration(seconds: 15), () {
        _failPull(
          req,
          'The transfer stalled — the connection to ${pull.peerName} was lost.',
        );
      });
      if (done) {
        if (pull.total > 0 && pull.received != pull.total) {
          throw StateError('The transfer ended early.');
        }
        await pull.sink!.flush();
        await pull.sink!.close();
        pull.sink = null;
        pull.watchdog?.cancel();
        final kind = await _meshPathKind(pull.savePath);
        if (kind == _MeshPathKind.link ||
            kind == _MeshPathKind.hardlink ||
            kind == _MeshPathKind.special ||
            kind == _MeshPathKind.directory) {
          throw StateError('Refused an unsafe save path.');
        }
        if (kind == _MeshPathKind.regular) {
          pull.savePath = await _meshConflictPath(pull.savePath);
        }
        final tempKind = await _meshPathKind(pull.tmpPath);
        if (tempKind != _MeshPathKind.regular) {
          throw StateError('Refused an unsafe temporary file.');
        }
        await File(pull.tmpPath).rename(pull.savePath);
        makePrivatePath(pull.savePath);
        pull.tmpPath = '';
        _pendingPulls.remove(req);
        if (!pull.done.isCompleted) pull.done.complete(File(pull.savePath));
      }
    } catch (e) {
      final message = e is StateError ? e.message : '$e';
      _failPull(req, 'Could not save the file: $message');
    }
  }

  /// First frame of an incoming push carries the file name; every frame
  /// carries data. Frames are dispatched concurrently, so all disk writes
  /// chain onto the push's [chain] — the same serialization that fixed the
  /// pull-side overlap bug.
  @override
  Future<void> _handleFilePush(NexusMessage msg) async {
    _filePushChain = _filePushChain.then((_) => _handleFilePushNow(msg));
    await _filePushChain.catchError((_) {});
  }

  Future<void> _handleFilePushNow(NexusMessage msg) async {
    final req = msg.payload['req'];
    final peer = _paired[msg.from];
    if (peer == null || req is! String || req.isEmpty || req.length > 128) {
      return;
    }
    if (!store.fileShare) {
      await _sendFileError(peer, req, 'File sharing is off on this device.');
      return;
    }
    if (!deviceAllowsPermission(msg.from, NexusPermission.readFiles)) {
      await _queuePermissionRequest(
        msg.from,
        NexusPermission.readFiles,
        reason: 'to read files on this device',
      );
      await _sendFileError(
        peer,
        req,
        scopeRefusalFor(NexusPermission.readFiles, msg.from),
      );
      return;
    }
    final key = _pushKey(peer.id, req);
    var push = _incomingPushes[key];
    if (push == null) {
      if (_incomingPushes.keys.any((k) => k.endsWith('\u0000$req'))) {
        await _sendFileError(
          peer,
          req,
          'Another transfer with that request is already in progress.',
        );
        return;
      }
      if (_incomingPushes.length >= _maxIncomingPushes ||
          _incomingPushes.keys
                  .where((k) => k.startsWith('${peer.id}\u0000'))
                  .length >=
              _maxIncomingPushesPerPeer) {
        await _sendFileError(
          peer,
          req,
          'Too many file transfers are open. Try again shortly.',
        );
        return;
      }
      final name = (msg.payload['name'] as String?) ?? '';
      final root = await _servedRoot();
      final requestedDestination = msg.payload['destination'] as String?;
      final overwrite = msg.payload['overwrite'] == true;
      final requested = requestedDestination == null
          ? '$root${Platform.pathSeparator}Nexus Incoming${Platform.pathSeparator}$name'
          : _resolveServedPath(requestedDestination, root);
      if (requested == null ||
          requested == root ||
          (requestedDestination == null && !_safeIncomingName(name))) {
        await _sendFileError(
          peer,
          req,
          'Access denied — invalid destination path.',
        );
        return;
      }
      if (!await _isInsideServedRoot(requested, root) ||
          await _meshPathHasLinkComponent(root, requested) ||
          await _meshPathHasLinkComponent(
            root,
            Directory(requested).parent.path,
          )) {
        await _sendFileError(
          peer,
          req,
          'Access denied — invalid destination path.',
        );
        return;
      }
      final destinationName = requested.split(Platform.pathSeparator).last;
      if (!_safeIncomingName(destinationName)) {
        await _sendFileError(peer, req, 'Refused file with an invalid name.');
        return;
      }
      final dir = Directory(requested).parent.path;
      await _loadReceipts(dir);
      if (_corruptReceiptDirs.contains(dir)) {
        await _sendFileError(
          peer,
          req,
          'This device\'s completed-transfer record is damaged. Repair or remove it before sending.',
        );
        return;
      }
      final compKey = _completedKey(requested, req);
      if (_completedPushes.containsKey(compKey)) {
        await _sendFileError(peer, req, 'This transfer already finished.');
        return;
      }
      final completedFromPeer = _completedPushes.values
          .where((p) => p == peer.id)
          .length;
      if (completedFromPeer >= _maxCompletedPushesPerPeer ||
          _completedPushes.length >= _maxCompletedPushesGlobal) {
        await _sendFileError(
          peer,
          req,
          'This device has finished too many transfers. Restart the app to clear the list.',
        );
        return;
      }
      var destination = requested;
      final requestedKind = await _meshPathKind(destination);
      if (requestedKind == _MeshPathKind.link ||
          requestedKind == _MeshPathKind.hardlink ||
          requestedKind == _MeshPathKind.special ||
          requestedKind == _MeshPathKind.directory) {
        if (requestedDestination == null &&
            !overwrite &&
            requestedKind == _MeshPathKind.directory) {
          destination = await _meshConflictPath(destination);
        } else {
          await _sendFileError(
            peer,
            req,
            'Refused an unsafe destination path.',
          );
          return;
        }
      }
      final allowConflict = requestedDestination == null && !overwrite;
      if (allowConflict &&
          (_incomingPushes.values.any((p) => p.destPath == destination) ||
              await _meshPathKind(destination) != _MeshPathKind.missing)) {
        destination = await _meshConflictPath(destination);
      } else if (_incomingPushes.values.any((p) => p.destPath == destination)) {
        await _sendFileError(
          peer,
          req,
          'Another transfer with that name is already in progress.',
        );
        return;
      }
      push = _FilePush(
        name: destinationName,
        dir: Directory(destination).parent.path,
        root: root,
        destPath: destination,
        peerName: peer.name,
        compKey: compKey,
        overwrite: overwrite,
        allowConflict: allowConflict,
      );
      _incomingPushes[key] = push;
    }
    final active = push;
    active.chain = active.chain.then(
      (_) => _applyPushChunk(active, peer, req, msg),
    );
    await active.chain.catchError((_) {});
  }

  Future<void> _applyPushChunk(
    _FilePush push,
    PairedDevice peer,
    String req,
    NexusMessage msg,
  ) async {
    final key = _pushKey(peer.id, req);
    try {
      final data = base64Decode(msg.payload['data'] as String? ?? '');
      final rawTotal = msg.payload['total'];
      final int total;
      if (rawTotal == null) {
        total = 0;
      } else if (rawTotal is num &&
          rawTotal.isFinite &&
          rawTotal >= 0 &&
          rawTotal == rawTotal.truncate()) {
        if (rawTotal > _maxPushBytes) {
          throw StateError('That file is too large to send.');
        }
        total = rawTotal.toInt();
      } else {
        throw StateError('That file is too large to send.');
      }
      final done = msg.payload['done'] == true;
      final rawOffset = msg.payload['offset'];
      final int offset;
      if (rawOffset == null) {
        offset = 0;
      } else if (rawOffset is num &&
          rawOffset.isFinite &&
          rawOffset >= 0 &&
          rawOffset == rawOffset.truncate()) {
        offset = rawOffset.toInt();
      } else {
        throw StateError('The transfer chunks arrived out of order.');
      }
      if (offset != push.received) {
        throw StateError('The transfer chunks arrived out of order.');
      }
      if (push.total != 0 && total != 0 && total != push.total) {
        throw StateError('The file changed size during the transfer.');
      }
      if (push.received == 0 && push.total == 0) push.total = total;
      if (push.total == 0 && (data.isNotEmpty || push.received > 0)) {
        throw StateError('The file changed size during the transfer.');
      }
      if (push.received + data.length > _maxPushBytes) {
        throw StateError('That file is too large to send.');
      }
      if (push.total != 0 && push.received + data.length > push.total) {
        throw StateError('That file is too large to send.');
      }
      push.sink ??= await _openIncoming(push);
      if (data.isNotEmpty) {
        debugMeshFileChunkWriteHook?.call(push.tmpPath, data.length);
        await push.sink!.writeFrom(data);
        push.received += data.length;
      }
      // Any chunk proves the sender is alive — reset the watchdog.
      push.watchdog?.cancel();
      push.watchdog = Timer(const Duration(seconds: 15), () {
        unawaited(
          _failPush(
            peer,
            req,
            'The transfer stalled — the connection to ${push.peerName} was lost.',
          ),
        );
      });
      if (done) {
        if (push.total > 0 && push.received != push.total) {
          throw StateError('The transfer ended early.');
        }
        await push.sink!.flush();
        await push.sink!.close();
        push.sink = null;
        push.watchdog?.cancel();
        if (!await _isInsideServedRoot(push.dir, push.root) ||
            await _meshPathHasLinkComponent(push.root, push.destPath)) {
          throw StateError('Unsafe destination path.');
        }
        var kind = await _meshPathKind(push.destPath);
        if (kind == _MeshPathKind.directory) {
          throw StateError('A folder with that name already exists.');
        }
        if (kind == _MeshPathKind.link ||
            kind == _MeshPathKind.hardlink ||
            kind == _MeshPathKind.special) {
          throw StateError('Refused an unsafe destination.');
        }
        if (kind == _MeshPathKind.regular && !push.overwrite) {
          if (push.allowConflict) {
            push.destPath = await _meshConflictPath(push.destPath);
            kind = await _meshPathKind(push.destPath);
          } else {
            throw StateError('A file with that name already exists.');
          }
        }
        if (kind != _MeshPathKind.missing && kind != _MeshPathKind.regular) {
          throw StateError('Refused an unsafe destination.');
        }
        final tempKind = await _meshPathKind(push.tmpPath);
        if (tempKind != _MeshPathKind.regular) {
          throw StateError('Refused an unsafe temporary file.');
        }
        final compKey = push.compKey;
        _completedPushes[compKey] = peer.id;
        try {
          await _saveReceipts(push.dir);
          await File(push.tmpPath).rename(push.destPath);
          makePrivatePath(push.destPath);
        } catch (e) {
          _completedPushes.remove(compKey);
          try {
            await _saveReceipts(push.dir);
          } catch (_) {}
          rethrow;
        }
        push.savedPath = push.destPath;
        _incomingPushes.remove(key);
        await _removePushTemp(push.tmpPath);
        await _sendEnc(
          peer,
          NexusMessage(
            type: NexusMessage.filePushAck,
            from: identity.id,
            to: peer.id,
            payload: {'req': req, 'path': push.savedPath},
            id: _newId(),
            ts: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      }
    } catch (e) {
      final message = e is StateError ? e.message : '$e';
      await _failPush(peer, req, 'Could not save the file: $message');
    }
  }

  /// A file name may only be a plain basename — anything with path separators
  /// or dot-dots is refused so a push can never escape the incoming folder.
  static bool _safeIncomingName(String name) => isSafeEntryName(name);

  /// Opens the destination file under the incoming folder, creating the
  /// folder if needed and giving collisions a `(n)` suffix (like downloads).
  Future<void> _removePushTemp(String tmpPath) async {
    if (tmpPath.isEmpty) return;
    try {
      await File(tmpPath).delete();
    } catch (_) {}
    final parent = Directory(tmpPath).parent;
    if (parent.path
        .split(Platform.pathSeparator)
        .last
        .startsWith('.nexus-tmp-')) {
      final marker = File(
        '${parent.path}${Platform.pathSeparator}$_pushTmpMarker',
      );
      try {
        await marker.delete();
      } catch (_) {}
      try {
        await parent.delete();
      } catch (_) {
        // If the parent folder is read-only, leave the marker so a later
        // sweep can still recognize the empty app-owned folder.
        try {
          await marker.writeAsString('nexus-push-temp', flush: true);
          makePrivatePath(marker.path);
        } catch (_) {}
      }
    }
  }

  Future<RandomAccessFile> _openIncoming(_FilePush push) async {
    if (!await _isInsideServedRoot(push.dir, push.root) ||
        await _meshPathHasLinkComponent(push.root, push.dir)) {
      throw StateError('Unsafe destination path.');
    }
    await Directory(push.dir).create(recursive: true);
    final tmpDirPath = '${push.dir}${Platform.pathSeparator}$_pushTmpDir';
    final tmpDirType = FileSystemEntity.typeSync(
      tmpDirPath,
      followLinks: false,
    );
    if (tmpDirType == FileSystemEntityType.link ||
        tmpDirType == FileSystemEntityType.file) {
      throw StateError('The temporary folder is not safe.');
    }
    final tmpDir = Directory(tmpDirPath);
    if (tmpDirType == FileSystemEntityType.notFound) {
      await tmpDir.create();
    }
    final activeDirs = _incomingPushes.values
        .where((p) => p.tmpPath.isNotEmpty)
        .map((p) => Directory(p.tmpPath).parent.path)
        .toSet();
    try {
      for (final entity in await tmpDir.list(followLinks: false).toList()) {
        if (entity is! Directory) continue;
        final name = entity.path.split(Platform.pathSeparator).last;
        if (!name.startsWith('.nexus-tmp-')) continue;
        if (!_isHexId(name.substring('.nexus-tmp-'.length))) continue;
        if (activeDirs.contains(entity.path)) continue;
        final children = await entity.list(followLinks: false).toList();
        if (children.isEmpty || children.length > 2) continue;
        String? partName;
        var hasMarker = false;
        var badChild = false;
        for (final child in children) {
          if (child is! File) {
            badChild = true;
            break;
          }
          final childName = child.path.split(Platform.pathSeparator).last;
          if (childName == 'part.nexus-part') {
            partName = childName;
          } else if (childName == _pushTmpMarker) {
            hasMarker = true;
          } else {
            badChild = true;
            break;
          }
        }
        if (badChild || !hasMarker) continue;
        final stat = await entity.stat();
        if (DateTime.now().difference(stat.modified) >= _pushStale) {
          if (partName == null) {
            try {
              await File(
                '${entity.path}${Platform.pathSeparator}$_pushTmpMarker',
              ).delete();
              await entity.delete();
            } catch (_) {}
          } else {
            await _removePushTemp(
              '${entity.path}${Platform.pathSeparator}part.nexus-part',
            );
          }
        }
      }
    } catch (_) {}
    final sub = Directory(
      '${tmpDir.path}${Platform.pathSeparator}.nexus-tmp-${_newId()}',
    );
    await sub.create();
    final marker = File('${sub.path}${Platform.pathSeparator}$_pushTmpMarker');
    try {
      await marker.create(exclusive: true);
      await marker.writeAsString('nexus-push-temp', flush: true);
      makePrivatePath(marker.path);
      push.tmpPath = '${sub.path}${Platform.pathSeparator}part.nexus-part';
      return await _meshCreateExclusivePrivate(push.tmpPath);
    } catch (_) {
      push.tmpPath = '';
      try {
        await marker.delete();
      } catch (_) {}
      try {
        await sub.delete();
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> _failPush(PairedDevice peer, String req, String message) async {
    final push = _incomingPushes.remove(_pushKey(peer.id, req));
    if (push == null) return;
    push.watchdog?.cancel();
    try {
      await push.sink?.close();
    } catch (_) {}
    push.sink = null;
    if (push.tmpPath.isNotEmpty) {
      await _removePushTemp(push.tmpPath);
    }
    await _sendFileError(peer, req, message);
  }

  @override
  Future<void> _handleFileError(NexusMessage msg) async {
    final req = msg.payload['req'];
    final message =
        (msg.payload['message'] as String?) ??
        'The device refused the request.';
    final pull = req is String ? _pendingPulls.remove(req) : null;
    if (pull != null) {
      pull.watchdog?.cancel();
      pull.sink?.close().catchError((_) {});
      pull.sink = null;
      unawaited(_cleanupPullTemp(pull));
      lastFileError = message;
      if (!pull.done.isCompleted) pull.done.complete(null);
      return;
    }
    final push = req is String ? _outgoingPushes.remove(req) : null;
    if (push != null) {
      lastFileError = message;
      if (!push.isCompleted) push.complete(null);
      return;
    }
    final completer = req is String ? _pendingLists.remove(req) : null;
    if (completer != null) {
      lastFileError = message;
      if (!completer.isCompleted) completer.complete(null);
    }
    final del = req is String ? _pendingDeletes.remove(req) : null;
    if (del != null) {
      lastFileError = message;
      if (!del.isCompleted) del.complete(false);
      return;
    }
    final operation = req is String ? _pendingOperations.remove(req) : null;
    if (operation != null) {
      lastFileError = message;
      if (!operation.isCompleted) operation.complete(null);
    }
  }

  @override
  Future<void> _handleFilePushAck(NexusMessage msg) async {
    final req = msg.payload['req'];
    final completer = req is String ? _outgoingPushes.remove(req) : null;
    if (completer == null) return;
    final saved = msg.payload['path'] as String?;
    if (!completer.isCompleted) completer.complete(saved);
  }

  /// Runs one peer file operation at a time so a rename and a delete that
  /// arrive together cannot interleave on disk.
  @override
  Future<void> _handleFileOperation(NexusMessage msg) async {
    _fileDiskOpChain = _fileDiskOpChain
        .then((_) => _handleFileOperationNow(msg))
        .catchError((_) {});
    await _fileDiskOpChain;
  }

  Future<void> _copyFileAtomic(String source, String destination) async {
    if (await _meshPathKind(source) != _MeshPathKind.regular) {
      throw StateError('Refused an unsafe source file.');
    }
    final tmp = '$destination.nexus-copy-${_newId()}';
    final sink = await _meshCreateExclusivePrivate(tmp);
    RandomAccessFile? input;
    try {
      input = await File(source).open();
      const chunk = 256 * 1024;
      while (true) {
        final data = await input.read(chunk);
        if (data.isEmpty) break;
        debugMeshFileChunkWriteHook?.call(tmp, data.length);
        await sink.writeFrom(data);
      }
      await sink.flush();
      await sink.close();
      input.close().catchError((_) {});
      input = null;
      if (await _meshPathKind(source) != _MeshPathKind.regular ||
          FileSystemEntity.typeSync(destination, followLinks: false) !=
              FileSystemEntityType.notFound) {
        throw StateError('The file changed during the copy.');
      }
      await File(tmp).rename(destination);
      makePrivatePath(destination);
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      try {
        await input?.close();
      } catch (_) {}
      try {
        if (FileSystemEntity.typeSync(tmp, followLinks: false) ==
            FileSystemEntityType.file) {
          await File(tmp).delete();
        }
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> _handleFileOperationNow(NexusMessage msg) async {
    final req = msg.payload['req'];
    final peer = _paired[msg.from];
    if (peer == null || req is! String || req.isEmpty || req.length > 128) {
      return;
    }
    if (!store.fileShare) {
      await _sendFileError(peer, req, 'File sharing is off on this device.');
      return;
    }
    if (!deviceAllowsPermission(msg.from, NexusPermission.readFiles)) {
      await _queuePermissionRequest(
        msg.from,
        NexusPermission.readFiles,
        reason: 'to read files on this device',
      );
      await _sendFileError(
        peer,
        req,
        scopeRefusalFor(NexusPermission.readFiles, msg.from),
      );
      return;
    }
    final operation = msg.payload['operation'] as String?;
    final source = msg.payload['source'] as String? ?? '';
    final destination = msg.payload['destination'] as String? ?? '';
    final root = await _servedRoot();
    final sourcePath = _resolveServedPath(source, root);
    final destinationPath = _resolveServedPath(destination, root);
    final destinationName =
        destinationPath?.split(Platform.pathSeparator).last ?? '';
    if (destinationPath == null ||
        destinationPath == root ||
        !_safeIncomingName(destinationName) ||
        (operation != 'mkdir' && (sourcePath == null || sourcePath == root))) {
      await _sendFileError(
        peer,
        req,
        'Access denied — the path is outside the shared folder.',
      );
      return;
    }
    if (!await _isInsideServedRoot(destinationPath, root) ||
        await _meshPathHasLinkComponent(root, destinationPath) ||
        await _meshPathHasLinkComponent(
          root,
          Directory(destinationPath).parent.path,
        ) ||
        (operation != 'mkdir' &&
            (!await _isInsideServedRoot(sourcePath!, root) ||
                await _meshPathHasLinkComponent(root, sourcePath)))) {
      await _sendFileError(
        peer,
        req,
        'Access denied — the path is outside the shared folder.',
      );
      return;
    }
    try {
      final destinationKind = await _meshPathKind(destinationPath);
      if (destinationKind != _MeshPathKind.missing) {
        await _sendFileError(
          peer,
          req,
          'A file with that name already exists.',
        );
        return;
      }
      if (operation == 'mkdir') {
        await Directory(destinationPath).create(recursive: true);
      } else {
        final sourcePathValue = sourcePath!;
        final sourceKind = await _meshPathKind(sourcePathValue);
        if (sourceKind == _MeshPathKind.missing) {
          await _sendFileError(peer, req, 'That file no longer exists.');
          return;
        }
        if (sourceKind != _MeshPathKind.regular &&
            sourceKind != _MeshPathKind.directory) {
          await _sendFileError(
            peer,
            req,
            'Could not complete that file operation.',
          );
          return;
        }
        if (operation == 'rename' || operation == 'move') {
          if (sourceKind == _MeshPathKind.directory &&
              (destinationPath == sourcePathValue ||
                  destinationPath.startsWith(
                    '$sourcePathValue${Platform.pathSeparator}',
                  ))) {
            await _sendFileError(
              peer,
              req,
              'A folder cannot be moved inside itself.',
            );
            return;
          }
          await Directory(destinationPath).parent.create(recursive: true);
          if (sourceKind == _MeshPathKind.directory) {
            await Directory(sourcePathValue).rename(destinationPath);
          } else {
            await File(sourcePathValue).rename(destinationPath);
          }
        } else if (operation == 'copy') {
          await Directory(destinationPath).parent.create(recursive: true);
          if (sourceKind == _MeshPathKind.directory) {
            final tempDest = '$destinationPath.nexus-copy-${_newId()}';
            try {
              await _copyDirectory(
                Directory(sourcePathValue),
                Directory(tempDest),
              );
              if (FileSystemEntity.typeSync(
                    destinationPath,
                    followLinks: false,
                  ) !=
                  FileSystemEntityType.notFound) {
                throw StateError('A file with that name already exists.');
              }
              await Directory(tempDest).rename(destinationPath);
            } catch (_) {
              try {
                if (Directory(tempDest).existsSync()) {
                  await Directory(tempDest).delete(recursive: true);
                }
              } catch (_) {}
              rethrow;
            }
          } else {
            await _copyFileAtomic(sourcePathValue, destinationPath);
          }
        } else {
          await _sendFileError(peer, req, 'Unsupported file operation.');
          return;
        }
      }
    } catch (_) {
      await _sendFileError(
        peer,
        req,
        'Could not complete that file operation.',
      );
      return;
    }
    await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.fileOperationAck,
        from: identity.id,
        to: peer.id,
        payload: {'req': req, 'path': destinationPath},
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  Future<void> _copyDirectory(
    Directory source,
    Directory destination, {
    int depth = 0,
    List<int>? budget,
  }) async {
    if (depth > kMaxServedPathDepth) {
      throw StateError('folder tree is too deep');
    }
    final List<int> entries = budget ?? <int>[2000];
    await destination.create(recursive: true);
    await for (final child in source.list(followLinks: false)) {
      if (entries[0]-- <= 0) {
        throw StateError('folder tree is too large');
      }
      final name = child.path.split(Platform.pathSeparator).last;
      final target = '${destination.path}${Platform.pathSeparator}$name';
      final kind = await _meshPathKind(child.path);
      if (kind == _MeshPathKind.directory) {
        await _copyDirectory(
          Directory(child.path),
          Directory(target),
          depth: depth + 1,
          budget: entries,
        );
      } else if (kind == _MeshPathKind.regular) {
        await _copyFileAtomic(child.path, target);
      } else {
        throw StateError('Refused an unsafe entry in the folder.');
      }
    }
  }

  @override
  Future<void> _handleFileDelete(NexusMessage msg) async {
    _fileDiskOpChain = _fileDiskOpChain
        .then((_) => _handleFileDeleteNow(msg))
        .catchError((_) {});
    await _fileDiskOpChain;
  }

  Future<void> _handleFileDeleteNow(NexusMessage msg) async {
    final req = msg.payload['req'];
    final peer = _paired[msg.from];
    if (peer == null || req is! String || req.isEmpty || req.length > 128) {
      return;
    }
    if (!store.fileShare) {
      await _sendFileError(peer, req, 'File sharing is off on this device.');
      return;
    }
    if (!deviceAllowsPermission(msg.from, NexusPermission.readFiles)) {
      await _queuePermissionRequest(
        msg.from,
        NexusPermission.readFiles,
        reason: 'to read files on this device',
      );
      await _sendFileError(
        peer,
        req,
        scopeRefusalFor(NexusPermission.readFiles, msg.from),
      );
      return;
    }
    final path = msg.payload['path'] as String? ?? '';
    final root = await _servedRoot();
    final resolved = _resolveServedPath(path, root);
    if (resolved == null ||
        resolved == root ||
        !await _isInsideServedRoot(resolved, root) ||
        await _meshPathHasLinkComponent(root, resolved)) {
      await _sendFileError(
        peer,
        req,
        'Access denied — that is outside the shared folder.',
      );
      return;
    }
    try {
      final kind = await _meshPathKind(resolved);
      if (kind == _MeshPathKind.missing) {
        await _sendFileError(peer, req, 'That file no longer exists.');
        return;
      }
      if (kind == _MeshPathKind.directory) {
        if (Directory(resolved).listSync(followLinks: false).isNotEmpty) {
          await _sendFileError(peer, req, 'The folder is not empty.');
          return;
        }
        await Directory(resolved).delete();
      } else if (kind == _MeshPathKind.regular) {
        await File(resolved).delete();
      } else {
        await _sendFileError(peer, req, 'Could not delete that file.');
        return;
      }
    } catch (_) {
      await _sendFileError(peer, req, 'Could not delete that file.');
      return;
    }
    await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.fileDeleteAck,
        from: identity.id,
        to: peer.id,
        payload: {'req': req},
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  @override
  Future<void> _handleFileDeleteAck(NexusMessage msg) async {
    final req = msg.payload['req'];
    final completer = req is String ? _pendingDeletes.remove(req) : null;
    if (completer != null && !completer.isCompleted) completer.complete(true);
  }

  @override
  Future<void> _handleFileOperationAck(NexusMessage msg) async {
    final req = msg.payload['req'];
    final completer = req is String ? _pendingOperations.remove(req) : null;
    if (completer != null && !completer.isCompleted) {
      completer.complete(msg.payload['path'] as String?);
    }
  }

  /// Asks [peer] to perform a filesystem operation on its served root.
  /// [operation] is `rename`, `move`, `copy`, or `mkdir`; [source] is omitted
  /// for `mkdir`. Returns the resulting path or null on failure.
  Future<String?> operateRemoteFile(
    PairedDevice peer, {
    required String operation,
    String source = '',
    required String destination,
  }) async {
    final req = _newId();
    final completer = Completer<String?>();
    _pendingOperations[req] = completer;
    final sent = await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.fileOperation,
        from: identity.id,
        to: peer.id,
        payload: {
          'req': req,
          'operation': operation,
          'source': source,
          'destination': destination,
        },
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (!sent) {
      _pendingOperations.remove(req);
      lastFileError = 'Could not reach ${peer.name}.';
      return null;
    }
    final timer = Timer(const Duration(seconds: 15), () {
      if (!completer.isCompleted) {
        _pendingOperations.remove(req);
        lastFileError = 'Timed out performing that file operation.';
        completer.complete(null);
      }
    });
    final result = await completer.future;
    timer.cancel();
    return result;
  }

  /// Copies or moves a remote file or directory between two paired devices.
  /// Directories are transferred recursively; a move removes the source only
  /// after every child has arrived at the destination.
  Future<String?> transferRemoteFile(
    PairedDevice source,
    String sourcePath,
    PairedDevice target,
    String destinationPath, {
    bool move = false,
  }) async {
    if (source.id == target.id) {
      return operateRemoteFile(
        target,
        operation: move ? 'move' : 'copy',
        source: sourcePath,
        destination: destinationPath,
      );
    }
    final temp = File(
      '${Directory.systemTemp.path}/nexus-transfer-${_newId()}',
    );
    try {
      final entries = await listRemoteFiles(source, sourcePath);
      if (entries != null) {
        final created = await operateRemoteFile(
          target,
          operation: 'mkdir',
          destination: destinationPath,
        );
        if (created == null) return null;
        for (final entry in entries) {
          final childDestination = _joinFilePath(destinationPath, entry.name);
          final copied = await transferRemoteFile(
            source,
            entry.path,
            target,
            childDestination,
            move: move,
          );
          if (copied == null) return null;
        }
        if (move && await deleteRemoteFile(source, sourcePath)) {
          return destinationPath;
        }
        if (move) return null;
        return destinationPath;
      }
      final pulled = await pullRemoteFile(
        source,
        sourcePath,
        savePath: temp.path,
      );
      if (pulled == null) return null;
      final saved = await pushLocalFile(
        target,
        temp.path,
        destinationPath: destinationPath,
      );
      if (saved == null) return null;
      if (move && !await deleteRemoteFile(source, sourcePath)) return null;
      return saved;
    } finally {
      try {
        if (await temp.exists()) await temp.delete();
      } catch (_) {}
    }
  }

  static String _joinFilePath(String directory, String name) {
    if (directory.isEmpty) return name;
    final separator = Platform.pathSeparator;
    return '${directory.endsWith(separator) ? directory.substring(0, directory.length - 1) : directory}$separator$name';
  }

  /// Asks [peer] to delete the file at [path] on its served root. Returns
  /// false on failure — [lastFileError] says why (a folder that is not empty
  /// is refused, so a deleted folder is always an empty one).
  Future<bool> deleteRemoteFile(PairedDevice peer, String path) async {
    final req = _newId();
    final completer = Completer<bool>();
    _pendingDeletes[req] = completer;
    final sent = await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.fileDelete,
        from: identity.id,
        to: peer.id,
        payload: {'req': req, 'path': path},
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (!sent) {
      _pendingDeletes.remove(req);
      lastFileError = 'Could not reach ${peer.name}.';
      return false;
    }
    final timer = Timer(const Duration(seconds: 15), () {
      if (!completer.isCompleted) {
        _pendingDeletes.remove(req);
        lastFileError =
            'Timed out deleting ${path.split(RegExp(r'[/\\]')).last}.';
        completer.complete(false);
      }
    });
    final ok = await completer.future;
    timer.cancel();
    return ok;
  }

  Future<void> _cleanupPullTemp(_FilePull pull) async {
    if (pull.tmpPath.isEmpty) return;
    final path = pull.tmpPath;
    pull.tmpPath = '';
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.file) {
        await File(path).delete();
      }
    } catch (_) {}
  }

  void _failPull(String req, String message) {
    final pull = _pendingPulls.remove(req);
    if (pull == null) return;
    pull.watchdog?.cancel();
    pull.sink?.close().catchError((_) {});
    pull.sink = null;
    unawaited(_cleanupPullTemp(pull));
    lastFileError = message;
    if (!pull.done.isCompleted) pull.done.complete(null);
  }

  /// Requests a directory listing from [peer]. `path` is an absolute path on
  /// the peer ('' or '/' = its home). Returns null on failure — [lastFileError]
  /// says why.
  Future<List<FileEntry>?> listRemoteFiles(
    PairedDevice peer,
    String path,
  ) async {
    final req = _newId();
    final completer = Completer<List<FileEntry>?>();
    _pendingLists[req] = completer;
    final sent = await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.fileList,
        from: identity.id,
        to: peer.id,
        payload: {'req': req, 'path': path},
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (!sent) {
      _pendingLists.remove(req);
      lastFileError = 'Could not reach ${peer.name}.';
      return null;
    }
    final timer = Timer(const Duration(seconds: 15), () {
      if (!completer.isCompleted) {
        _pendingLists.remove(req);
        lastFileError = 'Timed out reading ${path.isEmpty ? 'home' : path}.';
        completer.complete(null);
      }
    });
    final result = await completer.future;
    timer.cancel();
    return result;
  }

  /// Streams a file from [peer] into [savePath], reporting progress via
  /// [onProgress] (received, total). Returns the saved file, or null on
  /// failure — [lastFileError] says why.
  Future<File?> pullRemoteFile(
    PairedDevice peer,
    String path, {
    required String savePath,
    void Function(int received, int total)? onProgress,
  }) async {
    try {
      if (Platform.isLinux && await _meshAnySymlinkInPath(savePath)) {
        lastFileError = 'Could not save the file: unsafe destination path.';
        return null;
      }
      var target = savePath;
      final kind = await _meshPathKind(target);
      if (kind == _MeshPathKind.link ||
          kind == _MeshPathKind.hardlink ||
          kind == _MeshPathKind.special ||
          kind == _MeshPathKind.directory) {
        lastFileError = 'Could not save the file: unsafe destination path.';
        return null;
      }
      if (kind == _MeshPathKind.regular) {
        target = await _meshConflictPath(target);
      }
      final req = _newId();
      final pull = _FilePull(
        savePath: target,
        onProgress: onProgress,
        peerName: peer.name,
      );
      _pendingPulls[req] = pull;
      // Watchdog covers the whole transfer: waiting for the first chunk counts
      // too, and any chunk resets it.
      pull.watchdog = Timer(const Duration(seconds: 15), () {
        _failPull(req, 'Timed out waiting for ${peer.name}.');
      });
      final sent = await _sendEnc(
        peer,
        NexusMessage(
          type: NexusMessage.fileGet,
          from: identity.id,
          to: peer.id,
          payload: {'req': req, 'path': path},
          id: _newId(),
          ts: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      if (!sent) {
        _failPull(req, 'Could not reach ${peer.name}.');
      }
      return pull.done.future;
    } catch (e) {
      lastFileError = 'Could not save the file: $e';
      return null;
    }
  }

  // --- File-fetch seam (core/file_fetch.dart) ------------------------------
  // The assistant's `file.fetch` runs on the requesting device and pulls
  // through these two primitives, so the transfer is exactly the one the
  // Files tab already uses — same peer, same encryption, same chunking. The
  // adapter only maps core's vocabulary onto this class's; no new transport.

  @override
  Future<List<RemoteFile>?> filesOnDevice(String peerId, String dir) async {
    final peer = _paired[peerId];
    if (peer == null) return null;
    final entries = await listRemoteFiles(peer, dir);
    if (entries == null) return null;
    return [
      for (final entry in entries)
        RemoteFile(name: entry.name, path: entry.path, isDir: entry.isDir),
    ];
  }

  @override
  Future<String?> fetchFileFromDevice(
    String peerId,
    String remotePath, {
    required String savePath,
    void Function(int received, int total)? onProgress,
  }) async {
    final peer = _paired[peerId];
    if (peer == null) return null;
    final file = await pullRemoteFile(
      peer,
      remotePath,
      savePath: savePath,
      onProgress: onProgress,
    );
    return file?.path;
  }

  /// Reads one exact byte range [offset, offset+length) from a file on
  /// [peer] — what the FUSE gateway needs for arbitrary file-manager reads.
  /// Returns the bytes (possibly shorter than requested near EOF, empty past
  /// it), or null on failure — [lastFileError] says why.
  Future<Uint8List?> pullRemoteRange(
    PairedDevice peer,
    String path, {
    required int offset,
    required int length,
  }) async {
    final req = _newId();
    final completer = Completer<Uint8List?>();
    _pendingRanges[req] = completer;
    final sent = await _sendEnc(
      peer,
      NexusMessage(
        type: NexusMessage.fileGet,
        from: identity.id,
        to: peer.id,
        payload: {'req': req, 'path': path, 'offset': offset, 'length': length},
        id: _newId(),
        ts: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (!sent) {
      _pendingRanges.remove(req);
      lastFileError = 'Could not reach ${peer.name}.';
      return null;
    }
    final timer = Timer(const Duration(seconds: 15), () {
      if (!completer.isCompleted) {
        _pendingRanges.remove(req);
        lastFileError = 'Timed out reading that range.';
        completer.complete(null);
      }
    });
    final result = await completer.future;
    timer.cancel();
    return result;
  }

  /// Streams a local file to [peer] over the
  /// encrypted mesh. The peer writes it into its "Nexus Incoming" folder and
  /// acks when every chunk has landed; returns the path it was saved to on
  /// the peer, or null on failure — [lastFileError] says why.
  Future<String?> pushLocalFile(
    PairedDevice peer,
    String localPath, {
    String? destinationPath,
    bool overwrite = false,
    void Function(int sent, int total)? onProgress,
  }) async {
    final req = _newId();
    final completer = Completer<String?>();
    _outgoingPushes[req] = completer;
    RandomAccessFile raf;
    try {
      raf = await File(localPath).open();
    } catch (_) {
      _failOutgoingPush(req, 'Could not open that file on this device.');
      return null;
    }
    var watchdog = Timer(const Duration(seconds: 15), () {
      _failOutgoingPush(req, 'Timed out sending to ${peer.name}.');
    });
    try {
      final total = await raf.length();
      final name = localPath.split(RegExp(r'[/\\]')).last;
      // Same chunk size as the pull side — well under the frame guard.
      const chunkSize = 256 * 1024;
      var offset = 0;
      var first = true;
      while (true) {
        final data = await raf.read(chunkSize);
        final done = offset + data.length >= total;
        final ok = await _sendEnc(
          peer,
          NexusMessage(
            type: NexusMessage.filePush,
            from: identity.id,
            to: peer.id,
            payload: {
              'req': req,
              if (first) 'name': name,
              if (first && destinationPath != null)
                'destination': destinationPath,
              if (first && destinationPath != null) 'overwrite': overwrite,
              'offset': offset,
              'data': base64Encode(data),
              'total': total,
              'done': done,
            },
            id: _newId(),
            ts: DateTime.now().millisecondsSinceEpoch,
          ),
        );
        if (!ok) {
          _failOutgoingPush(req, 'Could not reach ${peer.name}.');
          return null;
        }
        first = false;
        offset += data.length;
        onProgress?.call(offset, total);
        // Any sent chunk proves the connection is alive — reset the watchdog.
        watchdog.cancel();
        watchdog = Timer(const Duration(seconds: 15), () {
          _failOutgoingPush(req, 'Timed out sending to ${peer.name}.');
        });
        if (done) break;
      }
    } catch (_) {
      _failOutgoingPush(req, 'Could not read the file while sending.');
      return null;
    } finally {
      await raf.close();
    }
    final saved = await completer.future;
    watchdog.cancel();
    return saved;
  }

  void _failOutgoingPush(String req, String message) {
    final completer = _outgoingPushes.remove(req);
    if (completer == null) return;
    lastFileError = message;
    if (!completer.isCompleted) completer.complete(null);
  }
}
