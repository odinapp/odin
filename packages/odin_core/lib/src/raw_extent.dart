import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'crypto_pool.dart';
import 'models/file_info.dart';
import 'odin_v3.dart';

/// 32 MiB independent part objects (32 x 1 MiB STREAM chunks) for Odin v4.
const int v4PartChunks = 32;
const int v4PartSize = chunkCt * v4PartChunks; // 33,554,944 bytes

int v4PartCountFor(int ctSize, {int partSize = v4PartSize}) =>
    max(1, (ctSize + partSize - 1) ~/ partSize);

int v4PartLength(
  int ctSize,
  int partCount,
  int partIndex, {
  int partSize = v4PartSize,
}) =>
    partIndex < partCount - 1 ? partSize : ctSize - (partCount - 1) * partSize;

/// One source file mapped into a contiguous plaintext extent `[offset, offset + size)`.
final class ExtentSourceEntry {
  const ExtentSourceEntry({
    required this.relativePath,
    required this.sourcePath,
    required this.offset,
    required this.size,
  });

  final String relativePath;
  final String sourcePath;
  final int offset;
  final int size;
}

/// Zero-copy Raw Extent Stream layout for Odin v4.
///
/// Replaces the v3 STORE ZIP container (CRC-32 pre-pass + local headers +
/// central directory) with a pure concatenation of raw file bytes whose
/// `(path, size, offset)` table lives inside the AEAD-authenticated manifest.
final class RawExtentLayout {
  const RawExtentLayout({
    required this.displayName,
    required this.entries,
    required this.totalPlainSize,
    required this.ctSize,
  });

  final String displayName;
  final List<ExtentSourceEntry> entries;
  final int totalPlainSize;
  final int ctSize;

  int get totalChunks => max(1, (totalPlainSize + chunkPt - 1) ~/ chunkPt);
  int get partCount => v4PartCountFor(ctSize);

  List<Map<String, Object>> toManifestFiles() => [
    for (final e in entries)
      {'path': e.relativePath, 'size': e.size, 'offset': e.offset},
  ];

  /// Walks [inputPaths] using `stat()` only—zero file reads, zero CRC-32,
  /// zero temp `.zip` copy.
  static Future<RawExtentLayout> prepare(List<String> inputPaths) async {
    if (inputPaths.isEmpty) {
      throw ArgumentError('At least one input path is required.');
    }
    final entries = <ExtentSourceEntry>[];
    var offset = 0;

    Future<void> addFile(String fsPath, String relPath) async {
      final stat = await File(fsPath).stat();
      if (stat.type != FileSystemEntityType.file) return;
      entries.add(
        ExtentSourceEntry(
          relativePath: relPath,
          sourcePath: fsPath,
          offset: offset,
          size: stat.size,
        ),
      );
      offset += stat.size;
    }

    Future<void> walkDir(Directory dir, String prefix) async {
      final children = await dir.list(followLinks: false).toList();
      children.sort((a, b) => a.path.compareTo(b.path));
      for (final entity in children) {
        final base = p.basename(entity.path);
        if (base == '.DS_Store') continue;
        final rel = prefix.isEmpty ? base : '$prefix/$base';
        if (entity is File) {
          await addFile(entity.path, rel);
        } else if (entity is Directory) {
          await walkDir(entity, rel);
        }
      }
    }

    String displayName;
    if (inputPaths.length == 1) {
      final single = inputPaths.single;
      final type = await FileSystemEntity.type(single, followLinks: false);
      if (type == FileSystemEntityType.directory) {
        displayName = p.basename(p.normalize(single));
        await walkDir(Directory(single), '');
      } else if (type == FileSystemEntityType.file) {
        displayName = p.basename(single);
        await addFile(single, displayName);
      } else {
        throw FileSystemException('Input not found', single);
      }
    } else {
      displayName = 'Odin files';
      final used = <String>{};
      for (final path in inputPaths) {
        final type = await FileSystemEntity.type(path, followLinks: false);
        var base = p.basename(p.normalize(path));
        if (!used.add(base)) {
          var n = 2;
          while (!used.add(
            '${p.basenameWithoutExtension(base)} ($n)${p.extension(base)}',
          )) {
            n++;
          }
          base = '${p.basenameWithoutExtension(base)} ($n)${p.extension(base)}';
        }
        if (type == FileSystemEntityType.directory) {
          await walkDir(Directory(path), base);
        } else if (type == FileSystemEntityType.file) {
          await addFile(path, base);
        }
      }
    }

    if (entries.isEmpty) {
      throw const FileSystemException('No readable files in selection');
    }
    return RawExtentLayout(
      displayName: displayName.isEmpty ? 'Odin files' : displayName,
      entries: entries,
      totalPlainSize: offset,
      ctSize: ctLen(offset),
    );
  }

  /// Reads `[plainOffset, plainOffset + length)` directly across source files.
  Future<Uint8List> readPlainRange(int plainOffset, int length) async {
    if (length <= 0) return Uint8List(0);
    final out = Uint8List(length);
    var outPos = 0;
    var remaining = length;
    var cur = plainOffset;

    // Binary search first entry with offset + size > cur.
    var lo = 0;
    var hi = entries.length - 1;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (entries[mid].offset + entries[mid].size <= cur) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }

    for (var i = lo; i < entries.length && remaining > 0; i++) {
      final e = entries[i];
      if (e.size == 0) continue;
      if (cur >= e.offset + e.size) continue;
      final inFile = cur - e.offset;
      final take = min(remaining, e.size - inFile);
      final raf = await File(e.sourcePath).open(mode: FileMode.read);
      try {
        await raf.setPosition(inFile);
        var readTotal = 0;
        while (readTotal < take) {
          final n = await raf.readInto(out, outPos + readTotal, outPos + take);
          if (n <= 0) {
            throw FileSystemException(
              'Source file shrank during read',
              e.sourcePath,
            );
          }
          readTotal += n;
        }
      } finally {
        await raf.close();
      }
      outPos += take;
      cur += take;
      remaining -= take;
    }
    if (remaining != 0) {
      throw StateError('RawExtentLayout read past end of extent');
    }
    return out;
  }
}

/// Encrypts one 0-based v4 part (`partIndex`) directly from source files into
/// AES-256-GCM STREAM ciphertext chunks.
Future<Uint8List> encryptExtentPart(
  V3Keys keys,
  RawExtentLayout layout,
  int partIndex, {
  CryptoPool? pool,
  int partChunksCount = v4PartChunks,
}) async {
  final totalChunks = layout.totalChunks;
  final startChunk = partIndex * partChunksCount;
  final endChunk = min(startChunk + partChunksCount, totalChunks);
  if (startChunk >= totalChunks) {
    throw RangeError.index(
      partIndex,
      List<void>.filled(layout.partCount, null),
    );
  }

  final builder = BytesBuilder(copy: false);
  for (var c = startChunk; c < endChunk; c++) {
    final offset = c * chunkPt;
    final len = min(chunkPt, layout.totalPlainSize - offset);
    final plain = len > 0
        ? await layout.readPlainRange(offset, len)
        : Uint8List(0);
    final ct = await sealChunk(
      keys,
      plain,
      c,
      c == totalChunks - 1,
      pool: pool,
    );
    builder.add(ct);
  }
  return builder.takeBytes();
}

/// One HTTP Range request against one v4 part needed to decrypt a selected file.
final class ExtentPartRange {
  const ExtentPartRange({
    required this.partIndex,
    required this.byteStart,
    required this.byteEnd,
    required this.startChunk,
    required this.endChunk,
  });

  final int partIndex;
  final int byteStart;
  final int byteEnd;
  final int startChunk;
  final int endChunk;
}

/// Plan for O(fileSize) selective download of a single file inside a v4 extent share.
final class SingleFileExtentPlan {
  const SingleFileExtentPlan({
    required this.file,
    required this.totalChunks,
    required this.startChunk,
    required this.endChunk,
    required this.skipHead,
    required this.partRanges,
  });

  final FileEntry file;
  final int totalChunks;
  final int startChunk;
  final int endChunk;

  /// Plaintext bytes to discard at the start of [startChunk] before [file] begins.
  final int skipHead;
  final List<ExtentPartRange> partRanges;
}

/// Computes the exact minimal ciphertext part-local byte ranges needed to fetch
/// and authenticate [file] inside an extent share of [totalPlainSize] bytes.
SingleFileExtentPlan planSingleFileRanges(
  FileEntry file,
  int totalPlainSize, {
  int partSize = v4PartSize,
}) {
  final fileOffset = file.offset;
  if (fileOffset == null ||
      fileOffset < 0 ||
      file.size < 0 ||
      fileOffset > totalPlainSize - file.size) {
    throw const FormatException('Invalid file extent offset in manifest.');
  }
  final totalChunks = max(1, (totalPlainSize + chunkPt - 1) ~/ chunkPt);
  if (file.size == 0) {
    return SingleFileExtentPlan(
      file: file,
      totalChunks: totalChunks,
      startChunk: 0,
      endChunk: 0,
      skipHead: 0,
      partRanges: const [],
    );
  }

  final startChunk = fileOffset ~/ chunkPt;
  final endChunk = ((fileOffset + file.size - 1) ~/ chunkPt) + 1;
  final skipHead = fileOffset - startChunk * chunkPt;
  final ctTotal = ctLen(totalPlainSize);
  final chunksPerPart = partSize ~/ chunkCt;
  if (chunksPerPart <= 0 || partSize % chunkCt != 0) {
    throw ArgumentError.value(
      partSize,
      'partSize',
      'must be a positive multiple of chunkCt',
    );
  }

  final partRanges = <ExtentPartRange>[];
  var c = startChunk;
  while (c < endChunk) {
    final partIdx = c ~/ chunksPerPart;
    final partStartChunk = partIdx * chunksPerPart;
    final nextPartChunk = partStartChunk + chunksPerPart;
    final sliceEndChunk = min(endChunk, nextPartChunk);

    final byteStart = (c - partStartChunk) * chunkCt;
    final int byteEnd;
    if (sliceEndChunk == totalChunks) {
      final partBase = partIdx * partSize;
      byteEnd = (ctTotal - partBase) - 1;
    } else {
      byteEnd = (sliceEndChunk - partStartChunk) * chunkCt - 1;
    }
    partRanges.add(
      ExtentPartRange(
        partIndex: partIdx,
        byteStart: byteStart,
        byteEnd: byteEnd,
        startChunk: c,
        endChunk: sliceEndChunk,
      ),
    );
    c = sliceEndChunk;
  }

  return SingleFileExtentPlan(
    file: file,
    totalChunks: totalChunks,
    startChunk: startChunk,
    endChunk: endChunk,
    skipHead: skipHead,
    partRanges: partRanges,
  );
}

final _windowsReserved = RegExp(
  r'^(?:CON|PRN|AUX|NUL|COM[1-9\u00b9\u00b2\u00b3]|LPT[1-9\u00b9\u00b2\u00b3]|CONIN\$|CONOUT\$)(?:\s*\.|$)',
  caseSensitive: false,
);
final _unsafeSegChars = RegExp(
  r'[<>:"/\\|?*\x00-\x1f\x7f-\x9f\u061c\u200b-\u200f\u2028-\u202e\u2066-\u2069\ufeff]',
);

String _tailUtf8(String s, int maxBytes) {
  if (utf8.encode(s).length <= maxBytes) return s;
  final runes = s.runes.toList();
  var bytes = 0;
  var i = runes.length;
  while (i > 0) {
    final len = utf8.encode(String.fromCharCode(runes[i - 1])).length;
    if (bytes + len > maxBytes) break;
    bytes += len;
    i--;
  }
  return String.fromCharCodes(runes.sublist(i));
}

String _sanitizeSegment(String raw) {
  var s = raw.replaceAll(_unsafeSegChars, '_').trim();
  while (s.endsWith('.')) {
    s = s.substring(0, s.length - 1).trim();
  }
  if (s.isEmpty || s == '.' || s == '..') {
    throw const FormatException('Unsafe path segment in extent manifest.');
  }
  if (_windowsReserved.hasMatch(s)) s = '_$s';
  s = _tailUtf8(s, 200).trim();
  while (s.endsWith('.')) {
    s = s.substring(0, s.length - 1).trim();
  }
  if (s.isEmpty || s == '.' || s == '..') {
    throw const FormatException('Unsafe path segment in extent manifest.');
  }
  if (_windowsReserved.hasMatch(s)) s = '_$s';
  return s;
}

/// Validates and joins a manifest relative path under [rootDir], rejecting
/// absolute paths, `..` traversal, control/null characters, and escaping paths.
String safeExtentChildPath(String rootDir, String rawRelativePath) {
  if (rawRelativePath.isEmpty || rawRelativePath.contains('\x00')) {
    throw const FormatException('Unsafe file path in extent manifest.');
  }
  final normalized = rawRelativePath.replaceAll('\\', '/');
  if (normalized.startsWith('/') ||
      RegExp(r'^[A-Za-z]:').hasMatch(normalized)) {
    throw const FormatException('Absolute file path in extent manifest.');
  }
  final rawSegments = normalized.split('/').where((s) => s.isNotEmpty).toList();
  if (rawSegments.isEmpty) {
    throw const FormatException('Empty file path in extent manifest.');
  }
  final cleanSegments = <String>[];
  for (final seg in rawSegments) {
    if (seg == '.' || seg == '..') {
      throw const FormatException('Path traversal in extent manifest.');
    }
    cleanSegments.add(_sanitizeSegment(seg));
  }
  final rootAbs = p.normalize(p.absolute(rootDir));
  final joined = p.normalize(p.joinAll([rootAbs, ...cleanSegments]));
  if (!p.isWithin(rootAbs, joined)) {
    throw const FormatException('Escaping path in extent manifest.');
  }
  return joined;
}

/// Streams decrypted plaintext chunks directly to individual files inside
/// [outputDir] with 1x peak disk usage (zero temporary `.zip` file).
Future<List<String>> decryptExtentDirectToDir(
  Stream<Uint8List> plainChunks,
  List<FileEntry> files,
  String outputDir,
) async {
  await Directory(outputDir).create(recursive: true);
  final written = <String>[];
  if (files.isEmpty) return written;

  // Verify contiguous non-overlapping offsets if present.
  var expectedOffset = 0;
  for (final f in files) {
    if (f.offset != null && f.offset != expectedOffset) {
      throw const FormatException(
        'Non-contiguous file offsets in extent manifest.',
      );
    }
    expectedOffset += f.size;
  }

  var fileIdx = 0;
  var remainingInFile = 0;
  IOSink? sink;
  final usedLowerPaths = <String>{};
  final rootAbs = p.normalize(p.absolute(outputDir));

  bool claimTarget(String candidate) {
    final rel = p.relative(candidate, from: rootAbs).toLowerCase();
    if (usedLowerPaths.contains(rel)) return false;
    // Also probe the actual filesystem (without following symlinks) so OS-level
    // Unicode normalization (e.g. macOS APFS/HFS+ NFC vs NFD) or locale case
    // folding cannot silently overwrite an already-extracted file. Symlinks are
    // intentionally NOT treated as collisions here so ensureNoSymlinks rejects them.
    final type = FileSystemEntity.typeSync(candidate, followLinks: false);
    if (type == FileSystemEntityType.file ||
        type == FileSystemEntityType.directory) {
      return false;
    }
    usedLowerPaths.add(rel);
    return true;
  }

  String deduplicateTarget(String candidate) {
    if (claimTarget(candidate)) return candidate;
    final dir = p.dirname(candidate);
    final stem = p.basenameWithoutExtension(candidate);
    final ext = p.extension(candidate);
    for (var n = 2; ; n++) {
      final alt = p.join(dir, '$stem ($n)$ext');
      if (claimTarget(alt)) return alt;
    }
  }

  Future<void> ensureNoSymlinks(String filePath) async {
    var cur = p.dirname(filePath);
    final ancestors = <String>[];
    while (p.isWithin(rootAbs, cur)) {
      ancestors.add(cur);
      cur = p.dirname(cur);
    }
    for (final dir in ancestors.reversed) {
      final type = FileSystemEntity.typeSync(dir, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw const FormatException(
          'Symlink directory encountered during extent extraction.',
        );
      }
      if (type == FileSystemEntityType.notFound) {
        await Directory(dir).create();
      }
    }
    if (FileSystemEntity.typeSync(filePath, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const FormatException(
        'Symlink file encountered during extent extraction.',
      );
    }
  }

  Future<void> openNext() async {
    while (fileIdx < files.length) {
      final entry = files[fileIdx];
      final target = deduplicateTarget(
        safeExtentChildPath(outputDir, entry.path),
      );
      await ensureNoSymlinks(target);
      written.add(target);
      if (entry.size == 0) {
        await File(target).writeAsBytes(const <int>[], flush: true);
        fileIdx++;
        continue;
      }
      sink = File(target).openWrite();
      remainingInFile = entry.size;
      return;
    }
  }

  try {
    await openNext();
    await for (final chunk in plainChunks) {
      var pos = 0;
      while (pos < chunk.length) {
        if (sink == null) {
          throw const FormatException(
            'Unexpected trailing plaintext bytes in extent stream.',
          );
        }
        final take = min(remainingInFile, chunk.length - pos);
        sink!.add(Uint8List.sublistView(chunk, pos, pos + take));
        pos += take;
        remainingInFile -= take;
        if (remainingInFile == 0) {
          await sink!.flush();
          await sink!.close();
          sink = null;
          fileIdx++;
          await openNext();
        }
      }
    }
    if (sink != null || fileIdx < files.length) {
      throw const FormatException('Truncated extent plaintext stream.');
    }
    return written;
  } on Object {
    await sink?.close();
    rethrow;
  }
}

/// Writes the exact `[skipHead, skipHead + fileSize)` slice from decrypted
/// overlapping STREAM chunks directly to [outFile].
Future<void> decryptSingleExtentFile(
  Stream<Uint8List> plainChunks,
  int skipHead,
  int fileSize,
  File outFile, {
  void Function(int written, int total)? onProgress,
}) async {
  await outFile.parent.create(recursive: true);
  if (fileSize == 0) {
    await outFile.writeAsBytes(const <int>[], flush: true);
    onProgress?.call(0, 0);
    return;
  }
  final sink = outFile.openWrite();
  var toSkip = skipHead;
  var remaining = fileSize;
  var written = 0;
  try {
    await for (final chunk in plainChunks) {
      if (remaining <= 0) continue;
      var pos = 0;
      if (toSkip > 0) {
        if (toSkip >= chunk.length) {
          toSkip -= chunk.length;
          continue;
        }
        pos = toSkip;
        toSkip = 0;
      }
      final take = min(remaining, chunk.length - pos);
      if (take > 0) {
        sink.add(Uint8List.sublistView(chunk, pos, pos + take));
        remaining -= take;
        written += take;
        onProgress?.call(written, fileSize);
      }
    }
    if (remaining != 0) {
      throw const FormatException('Truncated selective extent stream.');
    }
    await sink.flush();
    await sink.close();
  } on Object {
    await sink.close();
    if (FileSystemEntity.typeSync(outFile.path, followLinks: false) ==
        FileSystemEntityType.file) {
      await outFile.delete().catchError((_) => outFile);
    }
    rethrow;
  }
}
