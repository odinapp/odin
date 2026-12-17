import 'dart:io';
import 'dart:math';

import 'package:archive/archive_io.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:path/path.dart' as p;

/// Prefix for per-upload private temp directories created by [prepareSource].
const tempZipDirPrefix = 'odin-upload-';

/// The most files one share may hold. Checked when sending, and again from the
/// zip's own directory before a receiver builds any per-entry objects.
const maxShareEntries = 10000;

/// Shown to the user when a selection holds more than [maxShareEntries] files.
const tooManyFilesMessage =
    'That is more than 10,000 files. Send them in smaller groups.';

/// The selection holds more than [maxShareEntries] files.
class TooManyFilesException implements Exception {
  const TooManyFilesException();

  @override
  String toString() => tooManyFilesMessage;
}

/// Shown to the user when every picked folder holds no files.
const emptyFolderMessage =
    'That folder is empty. Choose a folder with files in it.';

/// Every input is a folder with no files in it.
class EmptyFolderException implements Exception {
  const EmptyFolderException();

  @override
  String toString() => emptyFolderMessage;
}

/// The file to encrypt, and the v3 manifest that describes it.
typedef PreparedSource = ({
  String path,
  bool isTempZip,
  int size,
  int mtimeMs,
  Map<String, Object?> manifest,
  String summary,
});

/// A single file is used in place. Several inputs, or any folder, are zipped
/// with STORE (no compression) into [tempDirectory]: the content is streamed,
/// never buffered whole.
///
/// [cancelToken] is checked between files; a cancel throws its error and
/// removes the partial zip. ponytail: one huge file inside a folder is zipped
/// to the end before the cancel lands.
Future<PreparedSource> prepareSource(
  List<String> inputPaths, {
  Directory? tempDirectory,
  CancelToken? cancelToken,
}) async {
  if (inputPaths.isEmpty) {
    throw ArgumentError.value(inputPaths, 'inputPaths', 'Must not be empty.');
  }
  void checkCancel() {
    if (cancelToken?.cancelError case final e?) throw e;
  }

  final entries = <(File, String)>[];
  void checkCount() {
    checkCancel();
    if (entries.length > maxShareEntries) throw const TooManyFilesException();
  }

  final usedTop = <String>{};
  var single = inputPaths.length == 1;
  for (final raw in inputPaths) {
    final path = p.normalize(raw);
    switch (await FileSystemEntity.type(path)) {
      case FileSystemEntityType.file:
        final base = _inputName(path);
        final name = inputPaths.length > 1
            ? _uniqueName(base, usedTop, isDirectory: false)
            : base;
        entries.add((File(path), name));
        checkCount();
      case FileSystemEntityType.directory:
        single = false;
        // A lone folder extracts into a directory named after it already.
        final root = [
          if (inputPaths.length > 1)
            _uniqueName(_inputName(path), usedTop, isDirectory: true),
        ];
        await for (final e in Directory(
          path,
        ).list(recursive: true, followLinks: false)) {
          if (e is! File) continue;
          final rel = p.split(p.relative(e.path, from: path));
          entries.add((e, p.posix.joinAll([...root, ...rel])));
          checkCount();
        }
      case FileSystemEntityType.notFound:
        throw FileSystemException('Input path not found', path);
      default:
        throw FileSystemException('Unsupported input path type', path);
    }
  }
  if (entries.isEmpty) throw const EmptyFolderException();

  final files = <Map<String, Object?>>[];
  FileStat? singleStat;
  for (final (f, name) in entries) {
    final stat = await f.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw FileSystemException('Input path not found', f.path);
    }
    if (single) singleStat = stat;
    files.add({'path': name, 'size': stat.size});
  }
  final summary = inputPaths.length == 1
      ? _inputName(inputPaths.first)
      : '${inputPaths.length} files';

  if (single) {
    final (file, name) = entries.single;
    final stat = singleStat!;
    return (
      path: file.path,
      isTempZip: false,
      size: stat.size,
      mtimeMs: stat.modified.millisecondsSinceEpoch,
      manifest: {
        'name': name,
        'size': stat.size,
        'zipped': false,
        'fileCount': 1,
        'files': files,
      },
      summary: summary,
    );
  }

  final root = tempDirectory ?? Directory.systemTemp;
  await root.create(recursive: true);
  // mkdtemp makes the directory 0700, so other local users can't read the zip.
  final tmp = await root.createTemp(tempZipDirPrefix);
  final zipPath = p.join(
    tmp.path,
    'odin_upload_${DateTime.now().microsecondsSinceEpoch}_'
    '${Random.secure().nextInt(1 << 32).toRadixString(16)}.zip',
  );
  OutputFileStream? output;
  final FileStat zipStat;
  try {
    output = OutputFileStream(zipPath);
    final encoder = ZipFileEncoder()..createWithStream(output);
    for (final (file, name) in entries) {
      checkCancel();
      final input = InputFileStream(file.path);
      try {
        encoder.addArchiveFile(
          ArchiveFile.stream(name, input)
            ..compression = CompressionType.none
            ..lastModTime =
                (await file.lastModified()).millisecondsSinceEpoch ~/ 1000,
        );
      } finally {
        await input.close();
      }
    }
    await encoder.close();
    zipStat = await File(zipPath).stat();
  } catch (_) {
    try {
      await output?.close();
    } on Object {
      // Best-effort close before removing tmp.
    }
    await tmp.delete(recursive: true).catchError((_) => tmp);
    rethrow;
  }

  final onlyDir = inputPaths.length == 1;
  return (
    path: zipPath,
    isTempZip: true,
    size: zipStat.size,
    mtimeMs: zipStat.modified.millisecondsSinceEpoch,
    manifest: {
      'name': onlyDir ? '$summary.zip' : 'Odin files.zip',
      'size': zipStat.size,
      'zipped': true,
      'fileCount': files.length,
      'files': files,
    },
    summary: summary,
  );
}

String _inputName(String path) {
  var name = p.basename(p.normalize(path));
  if (name.isEmpty ||
      name == '.' ||
      name == '..' ||
      name == p.rootPrefix(path)) {
    final abs = p.normalize(p.absolute(path));
    name = p.basename(abs);
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name == p.rootPrefix(abs)) {
      return 'files';
    }
  }
  return name;
}

String _uniqueName(String base, Set<String> used, {required bool isDirectory}) {
  if (used.add(base)) return base;
  final ext = isDirectory ? '' : p.posix.extension(base);
  final stem = base.substring(0, base.length - ext.length);
  for (var i = 1; ; i++) {
    final candidate = '$stem ($i)$ext';
    if (used.add(candidate)) return candidate;
  }
}

/// Deletes a temp zip made by [prepareSource], and its private
/// [tempZipDirPrefix] folder once that is empty. Never removes any other
/// directory, even if it becomes empty.
Future<void> deleteTempZip(String path) async {
  try {
    await File(path).delete();
  } on FileSystemException {
    // Already gone.
  }
  final parent = Directory(p.dirname(p.normalize(path)));
  if (!p.basename(parent.path).startsWith(tempZipDirPrefix)) return;
  try {
    if (await FileSystemEntity.type(parent.path, followLinks: false) ==
        FileSystemEntityType.directory) {
      await parent.delete();
    }
  } on FileSystemException {
    // Not empty, or already gone.
  }
}

/// Sweeps stale temp zips under [root], both legacy top-level
/// `odin_upload_*` files and those inside [tempZipDirPrefix] subdirectories.
/// Removes emptied [tempZipDirPrefix] subdirectories; never descends into
/// unrelated directories and never follows symlinks. Returns the number of
/// deleted files.
Future<int> sweepTempZips(
  Directory root, {
  Duration maxAge = const Duration(days: 2),
  bool Function(File file)? canDelete,
  DateTime? now,
}) async {
  final cutoff = (now ?? DateTime.now()).subtract(maxAge);
  var deleted = 0;
  try {
    if (!await root.exists()) return 0;
    await for (final entity in root.list(
      recursive: false,
      followLinks: false,
    )) {
      if (entity is File) {
        if (!p.basename(entity.path).startsWith('odin_upload_')) continue;
        if (!(canDelete?.call(entity) ?? true)) continue;
        try {
          if ((await entity.lastModified()).isBefore(cutoff)) {
            await entity.delete();
            deleted++;
          }
        } on FileSystemException {
          // Gone or locked; the next sweep tries again.
        }
        continue;
      }
      if (entity is Directory &&
          p.basename(entity.path).startsWith(tempZipDirPrefix)) {
        try {
          if (await FileSystemEntity.type(entity.path, followLinks: false) !=
              FileSystemEntityType.directory) {
            continue;
          }
          var deletedChild = false;
          await for (final child in entity.list(
            recursive: false,
            followLinks: false,
          )) {
            if (child is! File) continue;
            if (!p.basename(child.path).startsWith('odin_upload_')) continue;
            if (!(canDelete?.call(child) ?? true)) continue;
            try {
              if ((await child.lastModified()).isBefore(cutoff)) {
                await child.delete();
                deleted++;
                deletedChild = true;
              }
            } on FileSystemException {
              // Gone or locked; the next sweep tries again.
            }
          }
          if (await entity.list(followLinks: false).isEmpty) {
            var shouldDeleteDir = deletedChild;
            if (!shouldDeleteDir) {
              final stat = await entity.stat();
              shouldDeleteDir =
                  stat.type == FileSystemEntityType.directory &&
                  stat.modified.isBefore(cutoff);
            }
            if (shouldDeleteDir) {
              await entity.delete();
            }
          }
        } on FileSystemException {
          // Gone, unreadable, or non-empty; the next sweep tries again.
        }
      }
    }
  } on FileSystemException {
    // Unreadable root.
  }
  return deleted;
}
