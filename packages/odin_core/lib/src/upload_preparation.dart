import 'dart:io';
import 'dart:math';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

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
Future<PreparedSource> prepareSource(
  List<String> inputPaths, {
  Directory? tempDirectory,
}) async {
  if (inputPaths.isEmpty) {
    throw ArgumentError.value(inputPaths, 'inputPaths', 'Must not be empty.');
  }
  final entries = <(File, String)>[];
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
        }
      case FileSystemEntityType.notFound:
        throw FileSystemException('Input path not found', path);
      default:
        throw FileSystemException('Unsupported input path type', path);
    }
  }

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
  final tmp = await root.createTemp('odin-');
  final zipPath = p.join(
    tmp.path,
    'odin_upload_${DateTime.now().microsecondsSinceEpoch}_'
    '${Random.secure().nextInt(1 << 32).toRadixString(16)}.zip',
  );
  final output = OutputFileStream(zipPath);
  final encoder = ZipFileEncoder()..createWithStream(output);
  try {
    for (final (file, name) in entries) {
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
  } catch (_) {
    await output.close().catchError((_) {});
    await tmp.delete(recursive: true).catchError((_) => tmp);
    rethrow;
  }

  final zipStat = await File(zipPath).stat();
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

/// Deletes a temp zip made by [prepareSource], and its private folder once
/// that is empty. A zip from an older version sits in the temp root, which is
/// never empty, so only the file goes.
Future<void> deleteTempZip(String path) async {
  try {
    await File(path).delete();
  } on FileSystemException {
    // Already gone.
  }
  try {
    await Directory(p.dirname(path)).delete();
  } on FileSystemException {
    // Not empty, or already gone.
  }
}
