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
  const FileEntry({required this.path, required this.size, this.offset});

  final String path;
  final int size;

  /// Plaintext byte offset inside a v4 raw-extent share (null for legacy v3 zips).
  final int? offset;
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
    this.version = 3,
    this.layout = 'zip',
    this.status = 'complete',
    this.partSize,
    this.partCount,
    this.uploadedParts = const [],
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

  /// Protocol version: 3 (legacy single-object zip) or 4 (independent 32 MiB parts + raw extent).
  final int version;
  final String layout;
  final String status;
  final int? partSize;
  final int? partCount;
  final List<int> uploadedParts;

  bool get isV4 => version == 4;
  bool get isExtent => layout == 'extent';
  bool get isLiveUploading => status == 'uploading';
  bool get supportsSelectiveDownload =>
      isV4 &&
      isExtent &&
      !once &&
      files.length > 1 &&
      files.every((f) => f.offset != null);

  /// Throws on a manifest that authenticated but has the wrong shape.
  factory FileInfo.fromManifest(
    Map<String, dynamic> m, {
    required int ctSize,
    required DateTime expiresAt,
    bool once = false,
    int version = 3,
    String layout = 'zip',
    String status = 'complete',
    int? partSize,
    int? partCount,
    List<int> uploadedParts = const [],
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
      final rawOffset = f['offset'];
      if (entrySize < 0) {
        throw const FormatException(
          'Manifest file entry size must not be negative.',
        );
      }
      int? offset;
      if (rawOffset != null) {
        if (rawOffset is! int || rawOffset < 0) {
          throw const FormatException(
            'Manifest file entry offset must be a non-negative integer.',
          );
        }
        offset = rawOffset;
      }
      files.add(FileEntry(path: path, size: entrySize, offset: offset));
    }
    if (version == 4 && layout == 'extent') {
      if (files.isEmpty || files.length != fileCount) {
        throw const FormatException(
          'Incomplete file table in v4 raw-extent manifest.',
        );
      }
      var expectedOffset = 0;
      for (final f in files) {
        if (f.offset == null || f.offset != expectedOffset) {
          throw const FormatException(
            'Non-contiguous or missing offset in v4 raw-extent manifest.',
          );
        }
        expectedOffset += f.size;
      }
      if (expectedOffset != size) {
        throw const FormatException(
          'File sizes do not match total size in v4 raw-extent manifest.',
        );
      }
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
      version: version,
      layout: layout,
      status: status,
      partSize: partSize,
      partCount: partCount,
      uploadedParts: uploadedParts,
    );
  }
}
