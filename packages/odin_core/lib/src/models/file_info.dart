/// The most a sender can type. Receivers take more, for later versions.
const maxSenderName = 40, maxSenderNote = 300;
const _maxShownName = 100, _maxShownNote = 1000;

/// Same characters as UNSAFE_TEXT in the receive page's format.js: controls,
/// invisible ones, and those that turn the writing direction around.
final _unsafeText = RegExp(
  r'[\u0000-\u001f\u007f-\u009f\u00ad\u034f\u061c\u115f\u1160\u17b4\u17b5\u180e'
  r'\u200b-\u200f\u2028\u2029\u202a-\u202e\u2060-\u206f\u3164\ufeff\uffa0'
  r'\u{e0000}-\u{e007f}]',
  unicode: true,
);

/// Typed text made safe to show, or null when nothing is left. [lines] keeps
/// line breaks.
String? senderText(Object? raw, int max, {bool lines = false}) {
  if (raw is! String) return null;
  final clean = (lines ? raw.split(RegExp(r'\r\n?|\n')) : [raw])
      .map((l) => l.replaceAll(_unsafeText, '').trimRight())
      .join('\n')
      .trim();
  if (clean.isEmpty) return null;
  return String.fromCharCodes(clean.runes.take(max)).trimRight();
}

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
    this.from,
    this.note,
    this.once = false,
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

  /// The name and note the sender typed. Nobody checked them, so always show
  /// them as the sender's words. Null: left out, or sent by an older app.
  final String? from;
  final String? note;

  /// The link closes after one download.
  final bool once;

  /// Throws on a manifest that authenticated but has the wrong shape.
  factory FileInfo.fromManifest(
    Map<String, dynamic> m, {
    required int ctSize,
    required DateTime expiresAt,
    bool once = false,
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
      from: senderText(m['from'], _maxShownName),
      note: senderText(m['note'], _maxShownNote, lines: true),
      once: once,
    );
  }
}
