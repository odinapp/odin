import 'dart:io';
import 'dart:math';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

/// The file to encrypt, and the v3 manifest that describes it.
typedef PreparedSource = ({
  String path,
  bool isTempZip,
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
  var single = inputPaths.length == 1;
  for (final raw in inputPaths) {
    final path = p.normalize(raw);
    switch (await FileSystemEntity.type(path)) {
      case FileSystemEntityType.file:
        entries.add((File(path), p.basename(path)));
      case FileSystemEntityType.directory:
        single = false;
        // A lone folder extracts into a directory named after it already.
        final root = [if (inputPaths.length > 1) p.basename(path)];
        await for (final e in Directory(path).list(recursive: true)) {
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

  final files = [
    for (final (f, name) in entries) {'path': name, 'size': await f.length()},
  ];
  final summary = inputPaths.length == 1
      ? p.basename(p.normalize(inputPaths.first))
      : '${inputPaths.length} files';

  if (single) {
    final (file, name) = entries.single;
    return (
      path: file.path,
      isTempZip: false,
      manifest: {
        'name': name,
        'size': files.single['size'],
        'zipped': false,
        'fileCount': 1,
        'files': files,
      },
      summary: summary,
    );
  }

  final tmp = tempDirectory ?? Directory.systemTemp;
  await tmp.create(recursive: true);
  final zipPath = p.join(
    tmp.path,
    'odin_upload_${DateTime.now().microsecondsSinceEpoch}_'
    '${Random.secure().nextInt(1 << 32).toRadixString(16)}.zip',
  );
  final encoder = ZipFileEncoder()..create(zipPath);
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
    await File(zipPath).delete().catchError((_) => File(zipPath));
    rethrow;
  }

  final onlyDir = inputPaths.length == 1;
  return (
    path: zipPath,
    isTempZip: true,
    manifest: {
      'name': onlyDir ? '$summary.zip' : 'files.zip',
      'size': await File(zipPath).length(),
      'zipped': true,
      'fileCount': files.length,
      'files': files,
    },
    summary: summary,
  );
}
