/// One entry of a shared archive, as the sender's manifest lists it. The path
/// is untrusted: display it, never join it onto a directory.
final class FileEntry {
  const FileEntry({required this.path, required this.size});

  final String path;
  final int size;
}

/// The decrypted manifest of a share, plus what the worker knows about it.
final class FileInfo {
  const FileInfo({
    required this.name,
    required this.size,
    required this.zipped,
    required this.fileCount,
    required this.files,
    required this.ctSize,
    required this.expiresAt,
  });

  /// The sender's file name. Untrusted; the download sanitizes it.
  final String name;

  /// Plaintext size of the payload (the zip itself when [zipped]).
  final int size;
  final bool zipped;

  /// Exact count of files. [files] may be shorter: the manifest is trimmed to
  /// fit in 64 KiB.
  final int fileCount;
  final List<FileEntry> files;
  final int ctSize;
  final DateTime expiresAt;

  /// Throws on a manifest that authenticated but has the wrong shape.
  factory FileInfo.fromManifest(
    Map<String, dynamic> m, {
    required int ctSize,
    required DateTime expiresAt,
  }) {
    final name = m['name'] as String;
    final size = m['size'] as int;
    final zipped = m['zipped'] as bool;
    final fileCount = m['fileCount'] as int;
    if (size < 0) {
      throw const FormatException('Manifest size must not be negative.');
    }
    if (fileCount < 0) {
      throw const FormatException('Manifest fileCount must not be negative.');
    }
    final files = <FileEntry>[];
    for (final raw in m['files'] as List) {
      final f = raw as Map;
      final path = f['path'] as String;
      final entrySize = f['size'] as int;
      if (entrySize < 0) {
        throw const FormatException(
          'Manifest file entry size must not be negative.',
        );
      }
      files.add(FileEntry(path: path, size: entrySize));
    }
    return FileInfo(
      name: name,
      size: size,
      zipped: zipped,
      fileCount: fileCount,
      files: files,
      ctSize: ctSize,
      expiresAt: expiresAt,
    );
  }
}
