import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart' show CancelToken;

import 'crypto_pool.dart';
import 'native_crypto.dart';

const int _lfhSignature = 0x04034b50;
const int _cdSignature = 0x02014b50;
const int _eocdSignature = 0x06054b50;
const int _zip64EocdSignature = 0x06064b50;
const int _zip64LocatorSignature = 0x07064b50;
const int _zip64ExtraTag = 0x0001;

const int _zip64Limit32 = 0xffffffff;
const int _zip64Limit16 = 0xffff;
const int _utf8FlagBit = 0x0800;

const int _crcBufBytes = 1 << 20;
const int _defaultCrcConcurrency = 8;
const int _verifyBatchSize = 64;

/// Verification result for source files backing a [VirtualZipLayout].
enum VirtualZipSourceStatus {
  /// Every entry exists as a regular file with matching size and mtimeMs.
  ok,

  /// At least one source file no longer exists on disk.
  missing,

  /// At least one source file changed type, size, or modification timestamp.
  changed,
}

/// One entry in a zero-copy virtual STORE ZIP archive.
final class VirtualZipEntry {
  const VirtualZipEntry({
    required this.sourcePath,
    required this.archiveName,
    required this.size,
    required this.mtimeMs,
    required this.crc32,
    required this.lfhOffset,
    required this.dataOffset,
  });

  /// Absolute/normalized local path to the backing file on disk.
  final String sourcePath;

  /// POSIX path stored inside the ZIP archive.
  final String archiveName;

  /// Exact uncompressed (and stored) file size in bytes.
  final int size;

  /// File modification timestamp in milliseconds since Unix epoch.
  final int mtimeMs;

  /// IEEE 802.3 CRC-32 of the file payload (unsigned 32-bit integer).
  final int crc32;

  /// Byte offset of this entry's Local File Header in the virtual ZIP stream.
  final int lfhOffset;

  /// Byte offset where this entry's raw file payload begins in the virtual ZIP.
  final int dataOffset;

  Map<String, Object?> toJson() => <String, Object?>{
    'sourcePath': sourcePath,
    'archiveName': archiveName,
    'size': size,
    'mtimeMs': mtimeMs,
    'crc32': crc32,
    'lfhOffset': lfhOffset,
    'dataOffset': dataOffset,
  };

  factory VirtualZipEntry.fromJson(Map<String, dynamic> json) =>
      VirtualZipEntry(
        sourcePath: json['sourcePath'] as String,
        archiveName: json['archiveName'] as String,
        size: json['size'] as int,
        mtimeMs: json['mtimeMs'] as int,
        crc32: json['crc32'] as int,
        lfhOffset: json['lfhOffset'] as int,
        dataOffset: json['dataOffset'] as int,
      );
}

/// Deterministic, zero-copy layout of an uncompressed STORE (method 0) ZIP
/// archive (with ZIP64 support) backed directly by source files on disk.
final class VirtualZipLayout {
  VirtualZipLayout._({
    required this.entries,
    required this.totalSize,
    required this.trailerBytes,
    required this.trailerOffset,
    required List<Uint8List> lfhHeaders,
  }) : _lfhHeaders = lfhHeaders;

  /// Builds a deterministic [VirtualZipLayout] from entries whose IEEE CRC-32
  /// values are already known.
  factory VirtualZipLayout.fromEntries(
    List<
      ({
        String sourcePath,
        String archiveName,
        int size,
        int mtimeMs,
        int crc32,
      })
    >
    files,
  ) => _assembleLayout(files);

  /// Ordered entries inside this virtual ZIP.
  final List<VirtualZipEntry> entries;

  /// Exact total byte length of the virtual STORE ZIP archive.
  final int totalSize;

  /// Central Directory + optional ZIP64 EOCD/Locator + 22-byte EOCD bytes,
  /// starting at [trailerOffset].
  final Uint8List trailerBytes;

  /// Byte offset in the virtual ZIP where [trailerBytes] begins.
  final int trailerOffset;

  final List<Uint8List> _lfhHeaders;

  /// Compact JSON representation (no binary headers/trailers; [fromJson]
  /// deterministically reconstructs LFH headers and [trailerBytes]).
  Map<String, Object?> toJson() => <String, Object?>{
    'entries': <Map<String, Object?>>[for (final e in entries) e.toJson()],
  };

  /// Restores a [VirtualZipLayout] from [toJson], deterministically rebuilding
  /// all Local File Headers and [trailerBytes] bit-for-bit.
  factory VirtualZipLayout.fromJson(Map<String, dynamic> json) {
    final raw = json['entries'];
    if (raw is! List) {
      throw const FormatException(
        'VirtualZipLayout JSON must contain an entries list.',
      );
    }
    final parsed = <VirtualZipEntry>[
      for (final item in raw)
        VirtualZipEntry.fromJson((item as Map).cast<String, dynamic>()),
    ];
    final rebuilt = _assembleLayout(<
      ({
        String sourcePath,
        String archiveName,
        int size,
        int mtimeMs,
        int crc32,
      })
    >[
      for (final e in parsed)
        (
          sourcePath: e.sourcePath,
          archiveName: e.archiveName,
          size: e.size,
          mtimeMs: e.mtimeMs,
          crc32: e.crc32,
        ),
    ]);
    for (var i = 0; i < parsed.length; i++) {
      if (parsed[i].lfhOffset != rebuilt.entries[i].lfhOffset ||
          parsed[i].dataOffset != rebuilt.entries[i].dataOffset) {
        throw FormatException(
          'VirtualZipLayout offset mismatch for entry $i '
          '(${parsed[i].archiveName}).',
        );
      }
    }
    return rebuilt;
  }

  /// Verifies that every backing source file still exists as a regular file
  /// with exact matching [VirtualZipEntry.size] and [VirtualZipEntry.mtimeMs].
  ///
  /// Preserves AES-GCM nonce-reuse safety across upload retries and resumes.
  Future<VirtualZipSourceStatus> verifySources() async {
    for (var start = 0; start < entries.length; start += _verifyBatchSize) {
      final end = min(start + _verifyBatchSize, entries.length);
      final stats = await Future.wait<FileStat>(<Future<FileStat>>[
        for (var i = start; i < end; i++) File(entries[i].sourcePath).stat(),
      ]);
      for (var i = 0; i < stats.length; i++) {
        final entry = entries[start + i];
        final stat = stats[i];
        if (stat.type == FileSystemEntityType.notFound) {
          return VirtualZipSourceStatus.missing;
        }
        if (stat.type != FileSystemEntityType.file ||
            stat.size != entry.size ||
            stat.modified.millisecondsSinceEpoch != entry.mtimeMs) {
          return VirtualZipSourceStatus.changed;
        }
      }
    }
    return VirtualZipSourceStatus.ok;
  }

  /// Verifies that every backing source file overlapping the virtual byte range
  /// `[rangeStart, rangeEnd)` still has matching size, mtime, AND IEEE CRC-32.
  ///
  /// Used before re-encrypting a retried part so even a same-size in-place edit
  /// within FAT/exFAT 1–2 s mtime granularity cannot cause AES-GCM nonce reuse.
  Future<VirtualZipSourceStatus> verifyRangeCrc32(
    int rangeStart,
    int rangeEnd, {
    CryptoPool? pool,
  }) async {
    Uint8List? fallbackBuf;
    for (final entry in entries) {
      final entryEnd = entry.dataOffset + entry.size;
      if (entryEnd <= rangeStart) continue;
      if (entry.dataOffset >= rangeEnd) break;
      final stat = await File(entry.sourcePath).stat();
      if (stat.type == FileSystemEntityType.notFound) {
        return VirtualZipSourceStatus.missing;
      }
      if (stat.type != FileSystemEntityType.file ||
          stat.size != entry.size ||
          stat.modified.millisecondsSinceEpoch != entry.mtimeMs) {
        return VirtualZipSourceStatus.changed;
      }
      try {
        final actualCrc = pool != null
            ? await pool.crc32File(entry.sourcePath)
            : await _crc32FileAsync(
                entry.sourcePath,
                fallbackBuf ??= Uint8List(1 << 20),
              );
        if (actualCrc != entry.crc32) {
          return VirtualZipSourceStatus.changed;
        }
      } on FileSystemException {
        return VirtualZipSourceStatus.missing;
      }
    }
    return VirtualZipSourceStatus.ok;
  }

  /// Opens a lightweight random-access reader holding at most one lazily opened
  /// [RandomAccessFile] handle at a time. Safe to open one reader per parallel
  /// upload worker.
  VirtualZipReader openReader() => VirtualZipReader._(this);
}

/// Lightweight random-access reader over a [VirtualZipLayout].
///
/// Holds at most one lazily opened [RandomAccessFile] at a time and serves
/// arbitrary byte ranges across synthesized Local File Headers, backing file
/// payloads, and the Central Directory / EOCD trailer.
final class VirtualZipReader {
  VirtualZipReader._(this._layout);

  final VirtualZipLayout _layout;

  RandomAccessFile? _raf;
  int _openEntryIndex = -1;
  int _rafPos = 0;
  bool _closed = false;

  /// Reads `[offset, offset + length)` from the virtual ZIP stream.
  ///
  /// Verifies each opened backing file's length matches its recorded
  /// [VirtualZipEntry.size] and throws [StateError] on size mismatch or
  /// unexpected short read.
  Future<Uint8List> readRange(int offset, int length) async {
    if (_closed) {
      throw StateError('VirtualZipReader has been closed.');
    }
    if (offset < 0 ||
        length < 0 ||
        offset > _layout.totalSize ||
        length > _layout.totalSize - offset) {
      throw RangeError(
        'Range [$offset, ${offset + length}) out of bounds for virtual ZIP '
        'of length ${_layout.totalSize}.',
      );
    }
    if (length == 0) {
      return Uint8List(0);
    }

    final out = Uint8List(length);
    var pos = offset;
    var outPos = 0;
    var remaining = length;

    final entries = _layout.entries;
    var idx = pos < _layout.trailerOffset ? _findEntryIndex(entries, pos) : -1;

    while (remaining > 0) {
      if (pos >= _layout.trailerOffset) {
        final trailerPos = pos - _layout.trailerOffset;
        final take = min(remaining, _layout.totalSize - pos);
        out.setRange(outPos, outPos + take, _layout.trailerBytes, trailerPos);
        pos += take;
        outPos += take;
        remaining -= take;
        break;
      }

      final entry = entries[idx];
      if (pos < entry.dataOffset) {
        final lfh = _layout._lfhHeaders[idx];
        final lfhPos = pos - entry.lfhOffset;
        final take = min(remaining, entry.dataOffset - pos);
        out.setRange(outPos, outPos + take, lfh, lfhPos);
        pos += take;
        outPos += take;
        remaining -= take;
        if (remaining == 0) break;
      }

      final entryEnd = entry.dataOffset + entry.size;
      if (pos < entryEnd) {
        final fileOffset = pos - entry.dataOffset;
        final take = min(remaining, entryEnd - pos);
        final raf = await _openForEntry(idx, entry);
        if (_rafPos != fileOffset) {
          await raf.setPosition(fileOffset);
          _rafPos = fileOffset;
        }
        var got = 0;
        while (got < take) {
          final n = await raf.readInto(out, outPos + got, outPos + take);
          if (n <= 0) {
            throw StateError(
              'Source file ${entry.sourcePath} is no longer '
              '${entry.size} bytes (unexpected short read).',
            );
          }
          got += n;
          _rafPos += n;
        }
        pos += take;
        outPos += take;
        remaining -= take;
      }

      if (pos >= entryEnd) {
        idx++;
        if (idx >= entries.length) {
          // Remaining bytes (if any) fall in the trailer.
          assert(pos == _layout.trailerOffset);
        }
      }
    }

    return out;
  }

  Future<RandomAccessFile> _openForEntry(int idx, VirtualZipEntry entry) async {
    if (_openEntryIndex == idx && _raf != null) {
      return _raf!;
    }
    await _closeCurrent();
    final file = File(entry.sourcePath);
    final stat = await file.stat();
    if (stat.type == FileSystemEntityType.notFound) {
      throw FileSystemException(
        'Source file is no longer present',
        entry.sourcePath,
      );
    }
    if (stat.type != FileSystemEntityType.file ||
        stat.size != entry.size ||
        stat.modified.millisecondsSinceEpoch != entry.mtimeMs) {
      throw StateError(
        'Source file ${entry.sourcePath} changed during read '
        '(expected ${entry.size} bytes @ ${entry.mtimeMs}ms, '
        'found ${stat.size} bytes @ '
        '${stat.modified.millisecondsSinceEpoch}ms).',
      );
    }
    final raf = await file.open(mode: FileMode.read);
    try {
      final actualLen = await raf.length();
      if (actualLen != entry.size) {
        throw StateError(
          'Source file ${entry.sourcePath} is no longer ${entry.size} bytes '
          '(found $actualLen bytes).',
        );
      }
    } on Object {
      await raf.close();
      rethrow;
    }
    _raf = raf;
    _openEntryIndex = idx;
    _rafPos = 0;
    return raf;
  }

  Future<void> _closeCurrent() async {
    final raf = _raf;
    _raf = null;
    _openEntryIndex = -1;
    _rafPos = 0;
    if (raf != null) {
      await raf.close();
    }
  }

  /// Closes any currently open [RandomAccessFile] handle.
  Future<void> close() async {
    _closed = true;
    await _closeCurrent();
  }
}

/// Computes per-file IEEE CRC-32 in parallel and builds a deterministic
/// zero-copy STORE [VirtualZipLayout] without writing any temp zip to disk.
Future<VirtualZipLayout> buildVirtualZip(
  List<({String sourcePath, String archiveName, int size, int mtimeMs})>
  files, {
  CryptoPool? pool,
  CancelToken? cancelToken,
}) async {
  void checkCancel() {
    if (cancelToken?.cancelError case final e?) throw e;
  }

  checkCancel();
  if (files.isEmpty) {
    return _assembleLayout(const []);
  }

  final crcs = Uint32List(files.length);
  final nonEmptyIndices = <int>[
    for (var i = 0; i < files.length; i++)
      if (files[i].size > 0) i,
  ];

  if (nonEmptyIndices.isNotEmpty) {
    final usePool = pool != null && !pool.isClosed;
    final concurrency = min(
      nonEmptyIndices.length,
      usePool ? max(2, pool.workerCount * 2) : _defaultCrcConcurrency,
    );

    var cursor = 0;
    Object? firstError;
    StackTrace? firstStack;

    Future<void> worker() async {
      final buf = usePool ? null : Uint8List(_crcBufBytes);
      while (true) {
        if (firstError != null) return;
        if (cancelToken?.isCancelled ?? false) return;
        final pos = cursor++;
        if (pos >= nonEmptyIndices.length) return;
        final idx = nonEmptyIndices[pos];
        final entry = files[idx];
        try {
          if (usePool) {
            crcs[idx] = await pool.crc32File(entry.sourcePath);
          } else {
            crcs[idx] = await _crc32FileAsync(
              entry.sourcePath,
              buf!,
              cancelToken: cancelToken,
            );
          }
        } on Object catch (e, st) {
          if (firstError == null) {
            firstError = e;
            firstStack = st;
          }
          return;
        }
      }
    }

    await Future.wait<void>(<Future<void>>[
      for (var w = 0; w < concurrency; w++) worker(),
    ]);

    checkCancel();
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStack!);
    }
  }

  checkCancel();
  return _assembleLayout(<
    ({String sourcePath, String archiveName, int size, int mtimeMs, int crc32})
  >[
    for (var i = 0; i < files.length; i++)
      (
        sourcePath: files[i].sourcePath,
        archiveName: files[i].archiveName,
        size: files[i].size,
        mtimeMs: files[i].mtimeMs,
        crc32: crcs[i],
      ),
  ]);
}

Future<int> _crc32FileAsync(
  String path,
  Uint8List buf, {
  CancelToken? cancelToken,
}) async {
  final raf = await File(path).open(mode: FileMode.read);
  var crc = 0;
  try {
    while (true) {
      if (cancelToken?.cancelError case final e?) throw e;
      final n = await raf.readInto(buf);
      if (n <= 0) break;
      crc = nativeCrc32Range(buf, n, crc);
    }
  } finally {
    await raf.close();
  }
  return crc;
}

int _findEntryIndex(List<VirtualZipEntry> entries, int pos) {
  var lo = 0;
  var hi = entries.length - 1;
  while (lo < hi) {
    final mid = (lo + hi + 1) >> 1;
    if (entries[mid].lfhOffset <= pos) {
      lo = mid;
    } else {
      hi = mid - 1;
    }
  }
  return lo;
}

VirtualZipLayout _assembleLayout(
  List<
    ({String sourcePath, String archiveName, int size, int mtimeMs, int crc32})
  >
  files,
) {
  final entries = <VirtualZipEntry>[];
  final lfhHeaders = <Uint8List>[];
  final encodedNames = <Uint8List>[];
  final flagsList = <int>[];
  final dosTimes = <int>[];
  final dosDates = <int>[];

  var offset = 0;
  for (final f in files) {
    if (f.size < 0) {
      throw ArgumentError.value(f.size, 'size', 'Must be non-negative.');
    }
    final nameBytes = utf8.encode(f.archiveName);
    if (nameBytes.length > _zip64Limit16) {
      throw ArgumentError.value(
        f.archiveName,
        'archiveName',
        'UTF-8 archive name exceeds 65535 bytes.',
      );
    }
    final flags = _hasNonAscii(nameBytes) ? _utf8FlagBit : 0;
    final (dosTime, dosDate) = _toDosTimeDate(f.mtimeMs);
    final crc = f.crc32 & 0xffffffff;

    final needsZip64Size = f.size >= _zip64Limit32;
    final lfhExtraLen = needsZip64Size ? 20 : 0;
    final lfhLen = 30 + nameBytes.length + lfhExtraLen;
    final lfh = Uint8List(lfhLen);
    final bd = ByteData.sublistView(lfh);

    bd.setUint32(0, _lfhSignature, Endian.little);
    bd.setUint16(4, needsZip64Size ? 45 : 20, Endian.little);
    bd.setUint16(6, flags, Endian.little);
    bd.setUint16(8, 0, Endian.little); // STORE (method 0)
    bd.setUint16(10, dosTime, Endian.little);
    bd.setUint16(12, dosDate, Endian.little);
    bd.setUint32(14, crc, Endian.little);
    bd.setUint32(18, needsZip64Size ? _zip64Limit32 : f.size, Endian.little);
    bd.setUint32(22, needsZip64Size ? _zip64Limit32 : f.size, Endian.little);
    bd.setUint16(26, nameBytes.length, Endian.little);
    bd.setUint16(28, lfhExtraLen, Endian.little);
    lfh.setRange(30, 30 + nameBytes.length, nameBytes);

    if (needsZip64Size) {
      final ep = 30 + nameBytes.length;
      bd.setUint16(ep, _zip64ExtraTag, Endian.little);
      bd.setUint16(ep + 2, 16, Endian.little);
      bd.setUint64(ep + 4, f.size, Endian.little);
      bd.setUint64(ep + 12, f.size, Endian.little);
    }

    final lfhOffset = offset;
    final dataOffset = lfhOffset + lfhLen;
    offset = dataOffset + f.size;

    entries.add(
      VirtualZipEntry(
        sourcePath: f.sourcePath,
        archiveName: f.archiveName,
        size: f.size,
        mtimeMs: f.mtimeMs,
        crc32: crc,
        lfhOffset: lfhOffset,
        dataOffset: dataOffset,
      ),
    );
    lfhHeaders.add(lfh);
    encodedNames.add(nameBytes);
    flagsList.add(flags);
    dosTimes.add(dosTime);
    dosDates.add(dosDate);
  }

  final trailerOffset = offset;
  final trailer = BytesBuilder(copy: false);
  var cdSize = 0;

  for (var i = 0; i < entries.length; i++) {
    final e = entries[i];
    final nameBytes = encodedNames[i];
    final flags = flagsList[i];
    final dosTime = dosTimes[i];
    final dosDate = dosDates[i];

    final needsZip64Size = e.size >= _zip64Limit32;
    final needsZip64Offset = e.lfhOffset >= _zip64Limit32;
    final needsZip64Entry = needsZip64Size || needsZip64Offset;
    final zip64PayloadLen =
        (needsZip64Size ? 16 : 0) + (needsZip64Offset ? 8 : 0);
    final cdExtraLen = needsZip64Entry ? 4 + zip64PayloadLen : 0;

    final cdLen = 46 + nameBytes.length + cdExtraLen;
    final cd = Uint8List(cdLen);
    final bd = ByteData.sublistView(cd);

    final version = needsZip64Entry ? 45 : 20;
    bd.setUint32(0, _cdSignature, Endian.little);
    bd.setUint16(4, version, Endian.little); // version made by
    bd.setUint16(6, version, Endian.little); // version needed to extract
    bd.setUint16(8, flags, Endian.little);
    bd.setUint16(10, 0, Endian.little); // STORE (method 0)
    bd.setUint16(12, dosTime, Endian.little);
    bd.setUint16(14, dosDate, Endian.little);
    bd.setUint32(16, e.crc32, Endian.little);
    bd.setUint32(20, needsZip64Size ? _zip64Limit32 : e.size, Endian.little);
    bd.setUint32(24, needsZip64Size ? _zip64Limit32 : e.size, Endian.little);
    bd.setUint16(28, nameBytes.length, Endian.little);
    bd.setUint16(30, cdExtraLen, Endian.little);
    bd.setUint16(32, 0, Endian.little); // file comment length
    bd.setUint16(34, 0, Endian.little); // disk number start
    bd.setUint16(36, 0, Endian.little); // internal file attributes
    bd.setUint32(38, 0, Endian.little); // external file attributes
    bd.setUint32(
      42,
      needsZip64Offset ? _zip64Limit32 : e.lfhOffset,
      Endian.little,
    );
    cd.setRange(46, 46 + nameBytes.length, nameBytes);

    if (needsZip64Entry) {
      var ep = 46 + nameBytes.length;
      bd.setUint16(ep, _zip64ExtraTag, Endian.little);
      bd.setUint16(ep + 2, zip64PayloadLen, Endian.little);
      ep += 4;
      if (needsZip64Size) {
        bd.setUint64(ep, e.size, Endian.little);
        bd.setUint64(ep + 8, e.size, Endian.little);
        ep += 16;
      }
      if (needsZip64Offset) {
        bd.setUint64(ep, e.lfhOffset, Endian.little);
      }
    }

    trailer.add(cd);
    cdSize += cdLen;
  }

  final count = entries.length;
  final needsZip64Eocd =
      count >= _zip64Limit16 ||
      cdSize >= _zip64Limit32 ||
      trailerOffset >= _zip64Limit32;

  if (needsZip64Eocd) {
    final zip64EocdOffset = trailerOffset + cdSize;
    final z64 = Uint8List(56);
    final zbd = ByteData.sublistView(z64);
    zbd.setUint32(0, _zip64EocdSignature, Endian.little);
    zbd.setUint64(4, 44, Endian.little); // remaining bytes after field
    zbd.setUint16(12, 45, Endian.little); // version made by
    zbd.setUint16(14, 45, Endian.little); // version needed to extract
    zbd.setUint32(16, 0, Endian.little); // disk number
    zbd.setUint32(20, 0, Endian.little); // disk with start of CD
    zbd.setUint64(24, count, Endian.little); // entries on this disk
    zbd.setUint64(32, count, Endian.little); // total entries
    zbd.setUint64(40, cdSize, Endian.little); // CD size
    zbd.setUint64(48, trailerOffset, Endian.little); // CD offset
    trailer.add(z64);

    final loc = Uint8List(20);
    final lbd = ByteData.sublistView(loc);
    lbd.setUint32(0, _zip64LocatorSignature, Endian.little);
    lbd.setUint32(4, 0, Endian.little); // disk with start of ZIP64 EOCD
    lbd.setUint64(8, zip64EocdOffset, Endian.little);
    lbd.setUint32(16, 1, Endian.little); // total disks
    trailer.add(loc);
  }

  // Standard 22-byte EOCD with 0-byte archive comment.
  final eocd = Uint8List(22);
  final ebd = ByteData.sublistView(eocd);
  ebd.setUint32(0, _eocdSignature, Endian.little);
  ebd.setUint16(4, 0, Endian.little); // number of this disk
  ebd.setUint16(6, 0, Endian.little); // disk with start of CD
  ebd.setUint16(
    8,
    count >= _zip64Limit16 ? _zip64Limit16 : count,
    Endian.little,
  );
  ebd.setUint16(
    10,
    count >= _zip64Limit16 ? _zip64Limit16 : count,
    Endian.little,
  );
  ebd.setUint32(
    12,
    cdSize >= _zip64Limit32 ? _zip64Limit32 : cdSize,
    Endian.little,
  );
  ebd.setUint32(
    16,
    trailerOffset >= _zip64Limit32 ? _zip64Limit32 : trailerOffset,
    Endian.little,
  );
  ebd.setUint16(20, 0, Endian.little); // archive comment length = 0
  trailer.add(eocd);

  final trailerBytes = trailer.takeBytes();
  return VirtualZipLayout._(
    entries: List<VirtualZipEntry>.unmodifiable(entries),
    totalSize: trailerOffset + trailerBytes.length,
    trailerBytes: trailerBytes,
    trailerOffset: trailerOffset,
    lfhHeaders: lfhHeaders,
  );
}

bool _hasNonAscii(Uint8List bytes) {
  for (var i = 0; i < bytes.length; i++) {
    if (bytes[i] >= 0x80) return true;
  }
  return false;
}

(int time, int date) _toDosTimeDate(int mtimeMs) {
  final dt = DateTime.fromMillisecondsSinceEpoch(mtimeMs, isUtc: true);
  if (dt.year < 1980) {
    // DOS epoch minimum: 1980-01-01 00:00:00.
    return (0, (1 << 5) | 1);
  }
  if (dt.year > 2107) {
    // DOS epoch maximum: 2107-12-31 23:59:58.
    return ((23 << 11) | (59 << 5) | 29, (127 << 9) | (12 << 5) | 31);
  }
  final dosTime = (dt.hour << 11) | (dt.minute << 5) | (dt.second >> 1);
  final dosDate = ((dt.year - 1980) << 9) | (dt.month << 5) | dt.day;
  return (dosTime, dosDate);
}
