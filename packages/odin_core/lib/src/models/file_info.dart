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
  }) => FileInfo(
    name: m['name'] as String,
    size: m['size'] as int,
    zipped: m['zipped'] as bool,
    fileCount: m['fileCount'] as int,
    files: [
      for (final f in m['files'] as List)
        FileEntry(path: f['path'] as String, size: f['size'] as int),
    ],
    ctSize: ctSize,
    expiresAt: expiresAt,
  );
}
