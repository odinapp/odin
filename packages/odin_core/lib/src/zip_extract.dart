import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

import 'upload_preparation.dart' show maxShareEntries;

const int _defaultMaxExtractedBytes = 5 * 1024 * 1024 * 1024;
const int _maxSingleReadCdBytes = 32 * 1024 * 1024;
const int _storeBufBytes = 1 << 20; // 1 MiB reusable buffer for STORE entries
const int _deflateBufBytes = 64 * 1024; // 64 KiB reusable buffer for DEFLATE

const int _lfhSignature = 0x04034b50;
const int _cdSignature = 0x02014b50;
const int _eocdSignature = 0x06054b50;
const int _zip64EocdSignature = 0x06064b50;
const int _zip64LocatorSignature = 0x07064b50;
const int _zip64ExtraTag = 0x0001;

const int _methodStore = 0;
const int _methodDeflate = 8;
const int _methodBZip2 = 12;

/// Throws [ArchiveException] unless the zip at [zipPath] is structurally valid
/// (0-byte archive comment, no stray EOCD signature, valid ZIP64 locator/EOCD
/// if present) and holds at most [maxShareEntries] entries.
///
/// Runs off the caller isolate and reads the entire Central Directory in a
/// single syscall for archives whose CD is <= 32 MiB.
Future<void> fastCheckZipEntryCount(String zipPath) =>
    Isolate.run(() => _checkZipEntryCountSync(zipPath));

/// Extracts the zip at [zipPath] into [outDir] off the main isolate, preserving
/// every security invariant of Odin's zip extraction:
/// - EOCD / ZIP64 / [maxShareEntries] validation before allocating entry state
/// - Rejects encrypted entries, negative or out-of-bounds sizes/offsets,
///   local-vs-central header mismatches, Unix symlinks, unsupported compression
///   methods, NUL bytes, absolute/drive-letter paths, and `..` traversal
/// - Sanitizes segments for Windows reserved names and 200-byte UTF-8 caps
/// - Caps actual decompressed bytes written at [maxBytes] (5 GiB by default)
/// - Atomic staging directory `.odin-extract-` + rename when [outDir] does not
///   exist, or clean rollback of newly created files/dirs when [outDir] exists
///
/// Uses a single reusable 1 MiB buffer reading directly from [RandomAccessFile]
/// for STORE entries and an in-memory case-folded collision set for staging
/// directories.
Future<void> fastExtractZip(
  String zipPath,
  String outDir, {
  int maxBytes = _defaultMaxExtractedBytes,
}) async {
  if (maxBytes < 0) {
    throw ArchiveException('The archive expands to more than $maxBytes bytes');
  }
  await Isolate.run(() => _extractZipSync(zipPath, outDir, maxBytes));
}

ArchiveException _badArchive() =>
    ArchiveException('Invalid or truncated zip archive');

ArchiveException _tooManyEntries() =>
    ArchiveException('The archive holds more than $maxShareEntries files');

typedef _CdBounds = ({int count, int cdOffset, int cdSize, int eocdAbs});

_CdBounds _locateCentralDirectory(RandomAccessFile raf, int size) {
  ByteData readAt(int pos, int len) {
    raf.setPositionSync(pos);
    final b = raf.readSync(len);
    if (b.length != len) throw _badArchive();
    return ByteData.sublistView(b);
  }

  if (size < 22) throw _badArchive();
  final eocdAbs = size - 22;
  final eocd = readAt(eocdAbs, 22);
  // ZipDirectory takes the last signature starting 8 or more bytes before
  // the end, so ours must be the only one there.
  for (var i = 0; i <= 14; i++) {
    if ((eocd.getUint32(i, Endian.little) == _eocdSignature) != (i == 0)) {
      throw _badArchive();
    }
  }
  if (eocd.getUint16(20, Endian.little) != 0) throw _badArchive();

  var count = eocd.getUint16(10, Endian.little);
  var cdSize = eocd.getUint32(12, Endian.little);
  var cdOffset = eocd.getUint32(16, Endian.little);

  // Like ZipDirectory, a locator before the EOCD wins, sentinels or not.
  if (eocdAbs >= 20) {
    final loc = readAt(eocdAbs - 20, 20);
    if (loc.getUint32(0, Endian.little) == _zip64LocatorSignature) {
      final off = loc.getUint64(8, Endian.little);
      if (off < 0 || off > eocdAbs - 20 - 56) throw _badArchive();
      final z = readAt(off, 56);
      if (z.getUint32(0, Endian.little) != _zip64EocdSignature) {
        throw _badArchive();
      }
      // getUint64 is signed, so a value past 2^63 reads as negative.
      count = z.getUint64(32, Endian.little);
      cdSize = z.getUint64(40, Endian.little);
      cdOffset = z.getUint64(48, Endian.little);
    }
  }

  if (count > maxShareEntries) throw _tooManyEntries();
  if (count < 0 ||
      cdOffset < 0 ||
      cdSize < 0 ||
      cdOffset > eocdAbs ||
      cdSize > eocdAbs - cdOffset) {
    throw _badArchive();
  }

  return (count: count, cdOffset: cdOffset, cdSize: cdSize, eocdAbs: eocdAbs);
}

void _checkZipEntryCountSync(String zipPath) {
  final raf = File(zipPath).openSync();
  try {
    final size = raf.lengthSync();
    final bounds = _locateCentralDirectory(raf, size);
    if (bounds.cdSize <= _maxSingleReadCdBytes) {
      raf.setPositionSync(bounds.cdOffset);
      final cdBytes = raf.readSync(bounds.cdSize);
      if (cdBytes.length != bounds.cdSize) throw _badArchive();
      final cd = ByteData.sublistView(cdBytes);
      var n = 0;
      var pos = 0;
      while (pos < bounds.cdSize) {
        if (bounds.cdSize - pos < 4) break;
        if (cd.getUint32(pos, Endian.little) != _cdSignature) break;
        if (bounds.cdSize - pos < 46) throw _badArchive();
        if (++n > maxShareEntries) throw _tooManyEntries();
        final entryLen =
            46 +
            cd.getUint16(pos + 28, Endian.little) +
            cd.getUint16(pos + 30, Endian.little) +
            cd.getUint16(pos + 32, Endian.little);
        if (pos + entryLen > bounds.cdSize) throw _badArchive();
        pos += entryLen;
      }
      if (n != bounds.count) throw _badArchive();
    } else {
      // Streaming fallback so a forged huge cdSize can never OOM the isolate.
      var n = 0;
      final cdEnd = bounds.cdOffset + bounds.cdSize;
      for (var pos = bounds.cdOffset; pos < cdEnd;) {
        raf.setPositionSync(pos);
        final h = raf.readSync(46);
        if (h.length < 4) break;
        final hd = ByteData.sublistView(h);
        if (hd.getUint32(0, Endian.little) != _cdSignature) break;
        if (h.length < 46) throw _badArchive();
        if (++n > maxShareEntries) throw _tooManyEntries();
        final entryLen =
            46 +
            hd.getUint16(28, Endian.little) +
            hd.getUint16(30, Endian.little) +
            hd.getUint16(32, Endian.little);
        if (pos + entryLen > cdEnd) throw _badArchive();
        pos += entryLen;
      }
      if (n != bounds.count) throw _badArchive();
    }
  } finally {
    raf.closeSync();
  }
}

final class _ParsedEntry {
  const _ParsedEntry({
    required this.relPath,
    required this.method,
    required this.dataOffset,
    required this.compressedSize,
  });

  final String relPath;
  final int method;
  final int dataOffset;
  final int compressedSize;
}

void _extractZipSync(String zipPath, String outDir, int maxBytes) {
  final rafIn = File(zipPath).openSync();
  try {
    final zipSize = rafIn.lengthSync();
    final bounds = _locateCentralDirectory(rafIn, zipSize);

    final root = p.normalize(p.absolute(outDir));
    final dirs = <String>[];
    final targets = <_ParsedEntry>[];

    // Reusable buffer for Local File Header validation (grown only if needed).
    var lfhBuf = Uint8List(512);

    void processCdEntry(
      Uint8List src,
      ByteData bd,
      int pos,
      int fnameLen,
      int extraLen,
    ) {
      final flags = bd.getUint16(pos + 8, Endian.little);
      final method = bd.getUint16(pos + 10, Endian.little);
      var compSize = bd.getUint32(pos + 20, Endian.little);
      var uncompSize = bd.getUint32(pos + 24, Endian.little);
      final extAttrs = bd.getUint32(pos + 38, Endian.little);
      var lfhOffset = bd.getUint32(pos + 42, Endian.little);

      final nameStart = pos + 46;
      final nameEnd = nameStart + fnameLen;
      final cdNameBytes = Uint8List.sublistView(src, nameStart, nameEnd);
      final cdFilename = _decodeFilename(cdNameBytes);

      final needUncomp64 = uncompSize == 0xffffffff;
      final needComp64 = compSize == 0xffffffff;
      final needLfh64 = lfhOffset == 0xffffffff;
      var gotUncomp64 = !needUncomp64;
      var gotComp64 = !needComp64;
      var gotLfh64 = !needLfh64;

      // Parse ZIP64 extra field if present.
      if (extraLen >= 4) {
        var ep = nameEnd;
        final extraEnd = nameEnd + extraLen;
        while (ep + 4 <= extraEnd) {
          final id = bd.getUint16(ep, Endian.little);
          final sz = bd.getUint16(ep + 2, Endian.little);
          ep += 4;
          final blockEnd = min(ep + sz, extraEnd);
          if (id == _zip64ExtraTag) {
            var p64 = ep;
            if (needUncomp64) {
              if (p64 + 8 > blockEnd) throw _badArchive();
              uncompSize = bd.getUint64(p64, Endian.little);
              p64 += 8;
              gotUncomp64 = true;
            }
            if (needComp64) {
              if (p64 + 8 > blockEnd) throw _badArchive();
              compSize = bd.getUint64(p64, Endian.little);
              p64 += 8;
              gotComp64 = true;
            }
            if (needLfh64) {
              if (p64 + 8 > blockEnd) throw _badArchive();
              lfhOffset = bd.getUint64(p64, Endian.little);
              p64 += 8;
              gotLfh64 = true;
            }
          }
          ep += sz;
        }
      }
      if (!gotUncomp64 || !gotComp64 || !gotLfh64) {
        throw _badArchive();
      }

      if ((flags & 0x1) != 0) {
        throw ArchiveException('Encrypted zip entries are not supported');
      }
      if (compSize < 0 ||
          uncompSize < 0 ||
          lfhOffset < 0 ||
          compSize > zipSize ||
          lfhOffset > zipSize) {
        throw ArchiveException('Invalid size in zip entry: $cdFilename');
      }
      final entryMode = extAttrs >> 16;
      if ((entryMode & 0xf000) == 0xa000) {
        throw ArchiveException('Unsafe path in archive: $cdFilename');
      }
      if (method != _methodStore &&
          method != _methodDeflate &&
          method != _methodBZip2) {
        throw ArchiveException('Unsupported compression method: $method');
      }

      // Validate Local File Header with a single seek + readInto.
      if (lfhOffset > zipSize - 30) {
        throw _badArchive();
      }
      final wantLfh = min(30 + fnameLen, zipSize - lfhOffset);
      if (lfhBuf.length < wantLfh) {
        lfhBuf = Uint8List(wantLfh);
      }
      rafIn.setPositionSync(lfhOffset);
      final gotLfh = _readExactSync(rafIn, lfhBuf, wantLfh);
      if (gotLfh < 30) {
        throw _badArchive();
      }
      final lfhBd = ByteData.sublistView(lfhBuf, 0, gotLfh);
      if (lfhBd.getUint32(0, Endian.little) != _lfhSignature) {
        throw ArchiveException('Invalid zip entry header: $cdFilename');
      }
      final localFlags = lfhBd.getUint16(6, Endian.little);
      if ((localFlags & 0x1) != 0) {
        throw ArchiveException('Encrypted zip entries are not supported');
      }
      final localMethod = lfhBd.getUint16(8, Endian.little);
      if (localMethod != method) {
        throw ArchiveException('Unsupported compression method: $method');
      }
      final localFnameLen = lfhBd.getUint16(26, Endian.little);
      final localExtraLen = lfhBd.getUint16(28, Endian.little);
      if (localFnameLen != fnameLen || gotLfh < 30 + localFnameLen) {
        throw ArchiveException('Invalid zip entry header: $cdFilename');
      }
      for (var i = 0; i < fnameLen; i++) {
        if (lfhBuf[30 + i] != cdNameBytes[i]) {
          throw ArchiveException('Invalid zip entry header: $cdFilename');
        }
      }

      final dataOffset = lfhOffset + 30 + localFnameLen + localExtraLen;
      if (dataOffset < 0 ||
          dataOffset > zipSize ||
          compSize > zipSize - dataOffset) {
        throw ArchiveException('Invalid size in zip entry: $cdFilename');
      }

      final isDir = cdFilename.endsWith('/') || cdFilename.endsWith('\\');
      final name = cdFilename.replaceAll('\\', '/');
      if (isDir && (name.isEmpty || name == '.' || name == './')) {
        return;
      }
      final norm = p.posix.normalize(name);
      if (name.contains('\x00') ||
          name.startsWith('/') ||
          _driveLetterRe.hasMatch(name) ||
          p.isAbsolute(name) ||
          norm == '.' ||
          norm == '..' ||
          norm.startsWith('../')) {
        throw ArchiveException('Unsafe path in archive: $cdFilename');
      }
      final rel = p.joinAll(norm.split('/').map(_safeSegment));
      if (!p.isWithin(root, p.normalize(p.join(root, rel)))) {
        throw ArchiveException('Unsafe path in archive: $cdFilename');
      }
      if (isDir) {
        dirs.add(rel);
      } else {
        targets.add(
          _ParsedEntry(
            relPath: rel,
            method: method,
            dataOffset: dataOffset,
            compressedSize: compSize,
          ),
        );
      }
    }

    if (bounds.cdSize <= _maxSingleReadCdBytes) {
      rafIn.setPositionSync(bounds.cdOffset);
      final cdBytes = rafIn.readSync(bounds.cdSize);
      if (cdBytes.length != bounds.cdSize) throw _badArchive();
      final cd = ByteData.sublistView(cdBytes);
      var n = 0;
      var pos = 0;
      while (pos < bounds.cdSize) {
        if (bounds.cdSize - pos < 4) break;
        if (cd.getUint32(pos, Endian.little) != _cdSignature) break;
        if (bounds.cdSize - pos < 46) throw _badArchive();
        if (++n > maxShareEntries) throw _tooManyEntries();
        final fnameLen = cd.getUint16(pos + 28, Endian.little);
        final extraLen = cd.getUint16(pos + 30, Endian.little);
        final commentLen = cd.getUint16(pos + 32, Endian.little);
        final entryLen = 46 + fnameLen + extraLen + commentLen;
        if (pos + entryLen > bounds.cdSize) throw _badArchive();
        processCdEntry(cdBytes, cd, pos, fnameLen, extraLen);
        pos += entryLen;
      }
      if (n != bounds.count) throw _badArchive();
    } else {
      var n = 0;
      final cdEnd = bounds.cdOffset + bounds.cdSize;
      for (var pos = bounds.cdOffset; pos < cdEnd;) {
        rafIn.setPositionSync(pos);
        final fixed = rafIn.readSync(46);
        if (fixed.length < 4) break;
        final fbd = ByteData.sublistView(fixed);
        if (fbd.getUint32(0, Endian.little) != _cdSignature) break;
        if (fixed.length < 46) throw _badArchive();
        if (++n > maxShareEntries) throw _tooManyEntries();
        final fnameLen = fbd.getUint16(28, Endian.little);
        final extraLen = fbd.getUint16(30, Endian.little);
        final commentLen = fbd.getUint16(32, Endian.little);
        final entryLen = 46 + fnameLen + extraLen + commentLen;
        if (pos + entryLen > cdEnd) throw _badArchive();
        final entryBytes = Uint8List(46 + fnameLen + extraLen);
        entryBytes.setRange(0, 46, fixed);
        if (fnameLen + extraLen > 0) {
          final rest = _readExactSync(
            rafIn,
            Uint8List.sublistView(entryBytes, 46),
            fnameLen + extraLen,
          );
          if (rest != fnameLen + extraLen) throw _badArchive();
        }
        processCdEntry(
          entryBytes,
          ByteData.sublistView(entryBytes),
          0,
          fnameLen,
          extraLen,
        );
        pos += entryLen;
      }
      if (n != bounds.count) throw _badArchive();
    }

    final rootType = FileSystemEntity.typeSync(root, followLinks: false);
    if (rootType != FileSystemEntityType.notFound &&
        rootType != FileSystemEntityType.directory) {
      throw ArchiveException('Output path is not a directory: $outDir');
    }

    var written = 0;
    final storeBuf = Uint8List(_storeBufBytes);
    Uint8List? deflateBuf;

    void writeEntrySync(_ParsedEntry entry, String dest) {
      final rafOut = File(dest).openSync(mode: FileMode.write);
      try {
        void writeChunk(List<int> bytes, [int start = 0, int? end]) {
          final stop = end ?? bytes.length;
          final len = stop - start;
          if (start < 0 || stop > bytes.length || len < 0) {
            throw ArchiveException('Invalid write length');
          }
          if (len == 0) return;
          if (len > maxBytes - written) {
            throw ArchiveException(
              'The archive expands to more than $maxBytes bytes',
            );
          }
          written += len;
          rafOut.writeFromSync(bytes, start, stop);
        }

        switch (entry.method) {
          case _methodStore:
            if (entry.compressedSize > maxBytes - written) {
              throw ArchiveException(
                'The archive expands to more than $maxBytes bytes',
              );
            }
            if (entry.compressedSize == 0) return;
            rafIn.setPositionSync(entry.dataOffset);
            var remaining = entry.compressedSize;
            while (remaining > 0) {
              final want = min(storeBuf.length, remaining);
              final got = rafIn.readIntoSync(storeBuf, 0, want);
              if (got <= 0) throw _badArchive();
              writeChunk(storeBuf, 0, got);
              remaining -= got;
            }
          case _methodDeflate:
            final buf = deflateBuf ??= Uint8List(_deflateBufBytes);
            final inSink = ZLibCodec(
              raw: true,
            ).decoder.startChunkedConversion(_CappedByteSink(writeChunk));
            rafIn.setPositionSync(entry.dataOffset);
            var remaining = entry.compressedSize;
            while (remaining > 0) {
              final want = min(buf.length, remaining);
              final got = rafIn.readIntoSync(buf, 0, want);
              if (got <= 0) throw _badArchive();
              inSink.add(Uint8List.sublistView(buf, 0, got));
              remaining -= got;
            }
            inSink.close();
          case _methodBZip2:
            final bzipInput = InputFileStream(zipPath);
            try {
              final raw = bzipInput.subset(
                position: entry.dataOffset,
                length: entry.compressedSize,
              );
              final outStream = _CappedOutputStream(
                writeChunk,
                () => written,
                maxBytes,
              );
              final ok = BZip2Decoder().decodeStream(raw, outStream);
              outStream.flush();
              if (!ok) {
                throw ArchiveException('Invalid bzip2 data in archive');
              }
            } finally {
              bzipInput.closeSync();
            }
        }
      } finally {
        rafOut.closeSync();
      }
    }

    if (rootType == FileSystemEntityType.notFound) {
      final parent = Directory(p.dirname(root));
      parent.createSync(recursive: true);
      final staging = parent.createTempSync('.odin-extract-');
      try {
        // Track all created directory and file paths case-insensitively in
        // memory so pure-ASCII collision checks avoid per-file lstat syscalls.
        final usedLower = <String>{};
        final createdParents = <String>{};

        void registerDirAncestors(String relDir) {
          final normDir = p.normalize(relDir);
          if (normDir == '.' || normDir.isEmpty) return;
          var cur = '';
          for (final part in p.split(normDir)) {
            cur = cur.isEmpty ? part : p.join(cur, part);
            usedLower.add(cur.toLowerCase());
          }
        }

        for (final rel in dirs) {
          Directory(p.join(staging.path, rel)).createSync(recursive: true);
          registerDirAncestors(rel);
        }
        for (final entry in targets) {
          final parentRel = p.dirname(entry.relPath);
          if (parentRel != '.' &&
              parentRel.isNotEmpty &&
              createdParents.add(parentRel)) {
            Directory(
              p.join(staging.path, parentRel),
            ).createSync(recursive: true);
            registerDirAncestors(parentRel);
          }
        }

        final nextIndex = <String, int>{};
        for (final entry in targets) {
          final dest = _freeStagingPath(
            staging.path,
            entry.relPath,
            usedLower: usedLower,
            nextIndex: nextIndex,
          );
          writeEntrySync(entry, dest);
        }
        staging.renameSync(root);
      } on Object {
        _deleteQuietlySync(staging.path);
        rethrow;
      }
    } else {
      final createdFiles = <String>[];
      final createdDirs = <String>[];
      final verifiedDirs = <String>{root};

      void ensureDir(String dirPath) {
        final normDir = p.normalize(dirPath);
        if (verifiedDirs.contains(normDir) || !p.isWithin(root, normDir)) {
          return;
        }
        var cur = root;
        for (final part in p.split(p.relative(normDir, from: root))) {
          cur = p.join(cur, part);
          if (verifiedDirs.contains(cur)) continue;
          final type = FileSystemEntity.typeSync(cur, followLinks: false);
          if (type == FileSystemEntityType.notFound) {
            Directory(cur).createSync();
            createdDirs.add(cur);
            verifiedDirs.add(cur);
          } else if (type == FileSystemEntityType.directory) {
            verifiedDirs.add(cur);
          } else {
            throw ArchiveException(
              'Cannot overwrite non-directory with directory: $cur',
            );
          }
        }
      }

      try {
        for (final rel in dirs) {
          ensureDir(p.join(root, rel));
        }
        for (final entry in targets) {
          final dest = p.join(root, entry.relPath);
          ensureDir(p.dirname(dest));
          final existingType = FileSystemEntity.typeSync(
            dest,
            followLinks: false,
          );
          if (existingType != FileSystemEntityType.notFound &&
              existingType != FileSystemEntityType.file) {
            throw ArchiveException('Unsafe path in archive: ${entry.relPath}');
          }
          if (existingType == FileSystemEntityType.notFound) {
            createdFiles.add(dest);
          }
          writeEntrySync(entry, dest);
        }
      } on Object {
        for (final path in createdFiles) {
          try {
            File(path).deleteSync();
          } on FileSystemException {
            // Already gone.
          }
        }
        for (final path in createdDirs.reversed) {
          try {
            Directory(path).deleteSync();
          } on FileSystemException {
            // Non-empty or already gone.
          }
        }
        rethrow;
      }
    }
  } finally {
    rafIn.closeSync();
  }
}

int _readExactSync(RandomAccessFile raf, Uint8List out, int len) {
  var got = 0;
  while (got < len) {
    final n = raf.readIntoSync(out, got, len);
    if (n <= 0) break;
    got += n;
  }
  return got;
}

String _decodeFilename(Uint8List bytes) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return String.fromCharCodes(bytes);
  }
}

bool _isAscii(String s) {
  for (var i = 0; i < s.length; i++) {
    if (s.codeUnitAt(i) >= 0x80) return false;
  }
  return true;
}

String _freeStagingPath(
  String stagingRoot,
  String relPath, {
  required Set<String> usedLower,
  required Map<String, int> nextIndex,
}) {
  final normRel = p.normalize(relPath);
  final key = normRel.toLowerCase();
  final ascii = _isAscii(normRel);

  bool isFree(String candidateRel, String candidateKey) {
    if (usedLower.contains(candidateKey)) return false;
    if (ascii) return true;
    // Non-ASCII names may collide via Unicode NFC/NFD normalization on macOS.
    return FileSystemEntity.typeSync(
          p.join(stagingRoot, candidateRel),
          followLinks: false,
        ) ==
        FileSystemEntityType.notFound;
  }

  if (isFree(normRel, key)) {
    usedLower.add(key);
    return p.join(stagingRoot, normRel);
  }

  final ext = p.extension(normRel);
  final stem = normRel.substring(0, normRel.length - ext.length);
  var i = nextIndex[key] ?? 1;
  while (true) {
    final candidateRel = '$stem ($i)$ext';
    final candidateKey = candidateRel.toLowerCase();
    if (isFree(candidateRel, candidateKey)) {
      usedLower.add(candidateKey);
      nextIndex[key] = i + 1;
      return p.join(stagingRoot, candidateRel);
    }
    i++;
  }
}

void _deleteQuietlySync(String path) {
  try {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.directory) {
      Directory(path).deleteSync(recursive: true);
    } else if (type != FileSystemEntityType.notFound) {
      File(path).deleteSync();
    }
  } on FileSystemException {
    // Best-effort cleanup.
  }
}

final _driveLetterRe = RegExp(r'^[A-Za-z]:/');
final _trailingDotOrSpace = RegExp(r'[. ]+$');
final _unsafeNameChars = RegExp(
  r'[\x00-\x1f\x7f-\x9f<>:"|?*\u202A-\u202E\u2066-\u2069]',
);
final _windowsReserved = RegExp(
  r'^(?:CON|PRN|AUX|NUL|COM[1-9\u00b9\u00b2\u00b3]|LPT[1-9\u00b9\u00b2\u00b3]|CONIN\$|CONOUT\$)(?:\s*\.|$)',
  caseSensitive: false,
);

/// One path segment inside an archive, made creatable on every OS.
String _safeSegment(String segment) {
  var s = segment
      .replaceAll(_unsafeNameChars, '_')
      .replaceAll(_trailingDotOrSpace, '');
  if (s.isEmpty) return '_';
  if (_windowsReserved.hasMatch(s)) s = '_$s';
  return _truncateUtf8(s, 200, fallback: '_');
}

String _truncateUtf8(String name, int maxBytes, {String fallback = '_'}) {
  if (utf8.encode(name).length <= maxBytes) return name;
  final ext = p.posix.extension(name);
  final extBytes = utf8.encode(ext).length;
  final keepExt = ext.isNotEmpty && extBytes <= 32 && extBytes < maxBytes;
  final suffix = keepExt ? ext : '';
  final budget = maxBytes - (keepExt ? extBytes : 0);
  final stem = keepExt ? name.substring(0, name.length - ext.length) : name;

  final out = StringBuffer();
  var used = 0;
  for (final rune in stem.runes) {
    final char = String.fromCharCode(rune);
    final len = utf8.encode(char).length;
    if (used + len > budget) break;
    out.write(char);
    used += len;
  }
  var result = '${out.toString().replaceAll(_trailingDotOrSpace, '')}$suffix'
      .replaceAll(_trailingDotOrSpace, '');
  if (result.isEmpty || result == '.' || result == '..') return fallback;
  if (_windowsReserved.hasMatch(result)) {
    result = '_$result';
    if (utf8.encode(result).length > maxBytes) {
      return _truncateUtf8(result, maxBytes, fallback: fallback);
    }
  }
  return result;
}

final class _CappedByteSink extends ByteConversionSinkBase {
  _CappedByteSink(this._write);

  final void Function(List<int> bytes, [int start, int? end]) _write;

  @override
  void add(List<int> chunk) => _write(chunk);

  @override
  void addSlice(List<int> chunk, int start, int end, bool isLast) {
    _write(chunk, start, end);
    if (isLast) close();
  }

  @override
  void close() {}
}

final class _CappedOutputStream extends OutputStream {
  _CappedOutputStream(this._writeChunk, this._getWritten, this._maxBytes)
    : super(byteOrder: ByteOrder.littleEndian);

  final void Function(List<int> bytes, [int start, int? end]) _writeChunk;
  final int Function() _getWritten;
  final int _maxBytes;
  final _buf = Uint8List(16384);
  var _buffered = 0;
  var _length = 0;

  void _checkCap(int n) {
    if (n < 0) {
      throw ArchiveException('Invalid write length');
    }
    if (n > (_maxBytes - _getWritten()) - _buffered) {
      throw ArchiveException(
        'The archive expands to more than $_maxBytes bytes',
      );
    }
  }

  @override
  int get length => _length;

  @override
  void clear() {
    _buffered = 0;
  }

  @override
  void flush() {
    if (_buffered == 0) return;
    final n = _buffered;
    _buffered = 0;
    _writeChunk(_buf, 0, n);
  }

  @override
  void writeByte(int value) {
    _checkCap(1);
    _buf[_buffered++] = value;
    _length++;
    if (_buffered == _buf.length) flush();
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    final n = length ?? bytes.length;
    if (n < 0 || n > bytes.length) {
      throw ArchiveException('Invalid write length');
    }
    if (n == 0) return;
    _checkCap(n);
    if (n <= _buf.length - _buffered) {
      _buf.setRange(_buffered, _buffered + n, bytes);
      _buffered += n;
      _length += n;
      if (_buffered == _buf.length) flush();
    } else {
      flush();
      _writeChunk(bytes, 0, n);
      _length += n;
    }
  }

  @override
  void writeStream(InputStream stream) {
    while (!stream.isEOS) {
      final available = stream.length;
      if (available < 0) {
        throw ArchiveException('Invalid stream length');
      }
      if (available == 0) break;
      final take = min(_buf.length, available);
      _checkCap(take);
      writeBytes(stream.readBytes(take).toUint8List());
    }
  }

  @override
  Uint8List subset(int start, [int? end]) =>
      throw UnsupportedError('subset is not supported');
}
