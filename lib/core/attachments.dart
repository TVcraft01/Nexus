// The things a user can put into a conversation besides words: a photo from
// the camera, a picture from the gallery, a screenshot of the phone, and a
// document from the file browser.
//
// The words matter as much as the bytes. Each attachment leaves a caption in
// the thread ("Photo attached") and a bracketed sentence describing it, which
// travels with the path to `VisionAiService` — never to a text model. The
// brains this app ships cannot see images, and a model given the bracketed
// sentence as its only context answers a question about a picture with an
// invention. One place decides both strings so the thread and the question put
// to the vision layer can never drift apart.
//
// Files are copied out of the camera's and the screenshot's own temporary
// folders into one attachments folder, because the conversation is persisted
// and a thumbnail that pointed at a cache file would be a grey box after the
// next restart. When that folder cannot be reached — a desktop run, a widget
// test — the capture's own path is kept: the picture is still on screen for
// this session, which is better than refusing the attachment outright.
import 'private_file.dart';
import 'dart:io';
import 'dart:math' show Random;

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:path_provider/path_provider.dart'
    show getApplicationDocumentsDirectory;

/// What the user attached.
enum AttachmentKind {
  photo,
  screenshot,

  /// A picture chosen from the phone's gallery. It is a photo as far as the
  /// conversation is concerned — same caption, same prompt, same bubble — and
  /// a kind of its own only so the kept file's name says where it came from.
  gallery,

  /// A document chosen from the phone's file browser. Not a picture: the thread
  /// draws it as a file chip, and the vision layer is never asked about it.
  document;

  /// The line the thread shows under (and speaks of) the picture.
  String get caption => switch (this) {
    AttachmentKind.photo || AttachmentKind.gallery => kPhotoCaption,
    AttachmentKind.screenshot => kScreenshotCaption,
    AttachmentKind.document => kFileCaption,
  };

  /// What a picture turn says about itself: bracketed on purpose, so it reads
  /// as an annotation about the turn rather than as something the user typed.
  /// It is handed to [VisionAiService] with the path — never to a text brain.
  String get prompt => switch (this) {
    AttachmentKind.photo || AttachmentKind.gallery => kPhotoPrompt,
    AttachmentKind.screenshot => kScreenshotPrompt,
    AttachmentKind.document => kFilePrompt,
  };

  /// The word a failure message uses, e.g. "The photo did not come back."
  String get noun => switch (this) {
    AttachmentKind.photo || AttachmentKind.gallery => 'photo',
    AttachmentKind.screenshot => 'screenshot',
    AttachmentKind.document => 'file',
  };

  /// The tooltip on the composer button that starts one.
  String get action => switch (this) {
    AttachmentKind.photo => 'Take a photo',
    AttachmentKind.screenshot => 'Share a screen',
    AttachmentKind.gallery => 'Choose a photo',
    AttachmentKind.document => 'Choose a file',
  };

  /// True for the kinds whose bytes are an image the thread can draw. A
  /// document is kept and named, never decoded.
  bool get isImage =>
      this == AttachmentKind.photo ||
      this == AttachmentKind.screenshot ||
      this == AttachmentKind.gallery;
}

/// The caption left in the thread by a camera photo.
const String kPhotoCaption = 'Photo attached';

/// The caption left in the thread by a screen capture.
const String kScreenshotCaption = 'Screenshot attached';

/// The line the thread shows for a picked document, before its own name.
const String kFileCaption = 'File attached';

/// What a file turn says about itself. The vision layer is not asked this — a
/// document is not an image — but every attachment kind names its turn the same
/// way so nothing has to guess.
const String kFilePrompt = '[User attached a file]';

/// What a photo turn is described by — the question put to the vision layer.
const String kPhotoPrompt = '[User attached a photo]';

/// What a screenshot turn is described by — the question put to the vision
/// layer.
const String kScreenshotPrompt = '[User attached a screenshot]';

/// Keeps captured images where the conversation can find them again.
///
/// Deliberately tiny: one folder, one copy, one answer. The interesting
/// decisions — where the folder is, and what happens when there is none — are
/// arguments, so a test drives both without a phone.
class AttachmentStore {
  AttachmentStore({Future<Directory?> Function()? directory})
    : _directory = directory ?? _defaultDirectory;

  /// Test seam, in the same shape as [ChatLog.override]: a test states where
  /// attachments live instead of touching the platform. The app never sets it.
  @visibleForTesting
  static AttachmentStore Function()? override;

  /// The app's store: the one Settings' "clear conversation" and the composer
  /// share.
  static AttachmentStore get instance => override?.call() ?? AttachmentStore();

  final Future<Directory?> Function() _directory;

  /// Android's app documents folder, which survives a restart and needs no
  /// permission. Created on first use.
  static Future<Directory?> _defaultDirectory() async {
    try {
      final Directory documents = await getApplicationDocumentsDirectory();
      // Awaited inside the try so a refused mkdir is caught here rather than
      // surfacing as an unhandled error in the caller's future.
      return await Directory('${documents.path}/attachments')
          .create(recursive: true);
    } catch (error) {
      // No path provider (desktop, tests): the capture's own file is enough.
      debugPrint('ATTACH: no documents folder (${error.runtimeType})');
      return null;
    }
  }

  /// Returns the attachment folder only when its own path is a real folder,
  /// never a symlink or special file. A missing folder is created only when
  /// asked, and only then receives the private owner-only mode.
  Future<Directory?> _checkedFolder({required bool create}) async {
    final Directory? folder = await _directory();
    if (folder == null) return null;
    FileSystemEntityType type = FileSystemEntity.typeSync(
      folder.path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.notFound) {
      if (!create) return null;
      try {
        await folder.create(recursive: true);
      } catch (_) {
        return null;
      }
      makePrivatePath(folder.path, mode: '700');
      type = FileSystemEntity.typeSync(folder.path, followLinks: false);
    }
    if (type != FileSystemEntityType.directory) return null;
    return folder;
  }

  /// True when the path has more than one hard link on Unix, so deleting or
  /// overwriting it could touch a person's file outside the store.
  static bool _isHardlinked(String path) {
    if (!Platform.isLinux && !Platform.isMacOS && !Platform.isAndroid) {
      return false;
    }
    try {
      final ProcessResult result = Process.runSync('stat', <String>[
        '-c',
        '%h',
        path,
      ]);
      if (result.exitCode != 0) return true;
      final int? links = int.tryParse((result.stdout as String).trim());
      return links == null || links > 1;
    } catch (_) {
      return true;
    }
  }

  static String _token() =>
      Random.secure().nextInt(1 << 32).toRadixString(16).padLeft(8, '0');

  /// Copies [sourcePath] into the store and answers where it now lives.
  ///
  /// Refuses a source that is a symlink, FIFO, device or folder, so nothing is
  /// followed or blocked on. Answers [sourcePath] unchanged when the copy
  /// cannot be made, so a capture is never thrown away because a folder was
  /// not there. A source that has already gone missing answers null.
  Future<String?> keep(
    String sourcePath, {
    required AttachmentKind kind,
  }) async {
    final FileSystemEntityType sourceType = FileSystemEntity.typeSync(
      sourcePath,
      followLinks: false,
    );
    if (sourceType == FileSystemEntityType.notFound) return null;
    if (sourceType != FileSystemEntityType.file) return null;
    final Directory? folder = await _checkedFolder(create: true);
    if (folder == null) {
      // No usable private folder (including a symlink): never copy through it.
      return sourcePath;
    }
    File? temp;
    File? claim;
    try {
      final String extension = _extensionOf(
        sourcePath,
        keepOriginal: kind == AttachmentKind.document,
      );
      final String stamp = DateTime.now().millisecondsSinceEpoch.toString();
      String? targetPath;
      for (int attempt = 0; attempt < 32; attempt++) {
        final String name = '${kind.name}-$stamp-${_token()}$extension';
        final String candidate =
            '${folder.path}${Platform.pathSeparator}$name';
        if (FileSystemEntity.typeSync(candidate, followLinks: false) !=
            FileSystemEntityType.notFound) {
          continue;
        }
        try {
          claim = await File(candidate).create(exclusive: true);
          targetPath = candidate;
          break;
        } on FileSystemException {
          continue;
        }
      }
      if (targetPath == null || claim == null) {
        throw FileSystemException('no free attachment name');
      }
      temp = File(
        '${folder.path}${Platform.pathSeparator}.attach-${_token()}.tmp',
      );
      await temp.create(exclusive: true);
      final IOSink sink = temp.openWrite();
      try {
        await sink.addStream(File(sourcePath).openRead());
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (FileSystemEntity.typeSync(temp.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw FileSystemException('temp path is not a regular file');
      }
      await temp.rename(targetPath);
      makePrivatePath(targetPath);
      return targetPath;
    } catch (error) {
      try {
        if (temp != null &&
            FileSystemEntity.typeSync(temp.path, followLinks: false) ==
                FileSystemEntityType.file) {
          await temp.delete();
        }
      } catch (_) {}
      try {
        if (claim != null &&
            FileSystemEntity.typeSync(claim.path, followLinks: false) ==
                FileSystemEntityType.file) {
          await claim.delete();
        }
      } catch (_) {}
      debugPrint(
        'ATTACH: could not keep the ${kind.noun} (${error.runtimeType})',
      );
      return sourcePath;
    }
  }

  /// Deletes these kept files, but only when the real path is inside the
  /// attachment folder. A symlink, a hard link, a gallery original that was
  /// never copied, or a path a message merely names stays untouched.
  Future<void> deleteFiles(Iterable<String> paths) async {
    final Directory? folder = await _checkedFolder(create: false);
    if (folder == null) return;
    String root;
    try {
      root = await folder.resolveSymbolicLinks();
    } catch (_) {
      root = folder.absolute.path;
    }
    final String prefix = root.endsWith(Platform.pathSeparator)
        ? root
        : '$root${Platform.pathSeparator}';
    for (final String raw in paths) {
      final String path = raw.trim();
      if (path.isEmpty) continue;
      try {
        // Never follow a symlink or touch a directory/special file.
        if (FileSystemEntity.typeSync(path, followLinks: false) !=
            FileSystemEntityType.file) {
          continue;
        }
        final File file = File(path);
        final String real = await file.resolveSymbolicLinks();
        if (!real.startsWith(prefix)) continue;
        if (_isHardlinked(real)) continue;
        await File(real).delete();
      } catch (_) {}
    }
  }

  /// Deletes every kept file — what "clear conversation" means for pictures.
  /// A missing folder is already the goal, so it is not a failure. A symlink
  /// at the folder path is left alone, never followed.
  Future<void> clear() async {
    final Directory? folder = await _checkedFolder(create: false);
    if (folder == null) return;
    try {
      if (await folder.exists()) await folder.delete(recursive: true);
    } catch (error) {
      debugPrint(
        'ATTACH: could not clear attachments (${error.runtimeType})',
      );
    }
  }

  /// The source file's extension, lower-cased. Pictures fall back to `.jpg`
  /// when the path has none, because a camera that hands back a bare path still
  /// yields a decodable name. A document keeps its own extension — or none —
  /// because a PDF renamed to `.jpg` is not a picture and would not open.
  static String _extensionOf(String path, {bool keepOriginal = false}) {
    final int dot = path.lastIndexOf('.');
    final bool hasExtension = dot > 0 && dot != path.length - 1;
    if (!hasExtension) return keepOriginal ? '' : '.jpg';
    final String extension = path.substring(dot).toLowerCase();
    if (keepOriginal) return extension.length > 12 ? '' : extension;
    return extension.length > 5 ? '.jpg' : extension;
  }
}
