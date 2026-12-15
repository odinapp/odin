import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import 'end_points.dart';
import 'environment.dart';
import 'models/file_info.dart';
import 'models/upload_job.dart';
import 'odin_v3.dart';
import 'responses.dart';
import 'result.dart';
import 'share_code.dart';
import 'upload_preparation.dart';

typedef OdinProgress = void Function(int done, int total);

final class DownloadResult {
  const DownloadResult({
    required this.path,
    required this.extracted,
    required this.info,
  });

  /// The saved file, or the folder an archive was extracted into.
  final String path;
  final bool extracted;
  final FileInfo info;
}

abstract class OdinRepository {
  /// Zips (STORE) several inputs or a folder into a temp file, and makes a
  /// fresh secret and salt. Nothing is sent yet.
  Future<Result<UploadJob, OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    int expiryDays = 1,
  });

  /// Starts or resumes [job]. [onJobUpdate] runs after init and after each
  /// part, one call at a time; persist the job there. On `cancelled` or a
  /// network error the job stays resumable; call this again with it.
  Future<Result<UploadResult, OdinFailure>> runUpload(
    UploadJob job, {
    OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(UploadJob job)? onJobUpdate,
  });

  /// Gives up on [job]: deletes it on the server and removes its temp zip.
  Future<Result<void, OdinFailure>> abortUpload(UploadJob job);

  Future<Result<FileInfo, OdinFailure>> fetchInfo(
    ShareCode code, {
    CancelToken? cancelToken,
  });

  /// Saves into [saveDir]. A call after a cancel or a dropped connection
  /// resumes from the `.odin-part` file it left.
  Future<Result<DownloadResult, OdinFailure>> download(
    ShareCode code,
    String saveDir, {
    OdinProgress? onProgress,
    CancelToken? cancelToken,
    bool autoExtract = true,
  });

  /// Deletes an upload or a finished file. Already gone counts as success.
  Future<Result<void, OdinFailure>> delete(String id, String ownerSecret);

  Future<Result<Map<String, dynamic>, OdinFailure>> fetchConfig({
    CancelToken? cancelToken,
  });
}

class OdinRepositoryImpl implements OdinRepository {
  OdinRepositoryImpl({required OdinClientConfig config, Dio? dio})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              baseUrl: config.baseUrl,
              validateStatus: (_) => true,
              connectTimeout: config.connectTimeout,
              headers: {'X-App-Version': config.appVersion},
            ),
          );

  final Dio _dio;

  static const _parallelParts = 3;
  static const _completeRetryWindow = Duration(seconds: 90);

  @override
  Future<Result<UploadJob, OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    int expiryDays = 1,
  }) async {
    try {
      final src = await prepareSource(inputPaths);
      final stat = await File(src.path).stat();
      final ctSize = ctLen(stat.size);
      return Success(
        UploadJob(
          sourcePath: src.path,
          isTempZip: src.isTempZip,
          sourceSize: stat.size,
          sourceMtimeMs: stat.modified.millisecondsSinceEpoch,
          secret: ShareCode.newSecret(),
          salt: _randomBytes(16),
          expiryDays: expiryDays,
          ctSize: ctSize,
          partCount: partCountFor(ctSize),
          manifest: src.manifest,
          fileSummary: src.summary,
        ),
      );
    } on Object catch (e) {
      return Failure(
        OdinFailure(OdinFailureReason.invalidRequest, message: '$e'),
      );
    }
  }

  @override
  Future<Result<UploadResult, OdinFailure>> runUpload(
    UploadJob job, {
    OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(UploadJob job)? onJobUpdate,
  }) async {
    var updates = Future<void>.value();
    Future<void> jobChanged() =>
        updates = updates.then((_) => onJobUpdate?.call(job));

    try {
      // Never re-encrypt changed bytes under the old secret: the nonces would
      // repeat with different plaintext.
      if (await _sourceChanged(job)) return await _abortChanged(job);

      if (job.id == null) {
        final keys = await V3Keys.derive(job.secret, job.salt);
        final r = await _dio.post<Object?>(
          OdinEndPoint.uploads,
          data: {
            'ctSize': job.ctSize,
            'expiryDays': job.expiryDays,
            'salt': _b64(job.salt),
            'manifest': _b64(await sealManifest(keys, job.manifest)),
          },
          options: Options(contentType: Headers.jsonContentType),
          cancelToken: cancelToken,
        );
        if (r.statusCode != 200) return Failure(_httpFailure(r));
        final body = _map(r);
        if (body['partCount'] != job.partCount) {
          return Failure(
            OdinFailure(
              OdinFailureReason.unknown,
              message: 'The server expects a different part layout.',
            ),
          );
        }
        job
          ..id = body['id'] as String
          ..ownerSecret = body['ownerSecret'] as String
          ..uploadToken = body['uploadToken'] as String;
        await jobChanged();
      }

      final failure = await _putMissingParts(
        job,
        onProgress: onProgress,
        cancelToken: cancelToken,
        jobChanged: jobChanged,
      );
      if (failure != null) {
        if (failure.reason != OdinFailureReason.cancelled &&
            await _sourceChanged(job)) {
          return await _abortChanged(job);
        }
        return Failure(failure);
      }

      final done = await _complete(job, cancelToken);
      if (done is Failure) return done;
      await updates;
      if (job.isTempZip) await _deleteQuietly(job.sourcePath);
      return done;
    } on Object catch (e) {
      return Failure(_failureFrom(e, cancelToken));
    } finally {
      await updates.catchError((_) {});
    }
  }

  Future<OdinFailure?> _putMissingParts(
    UploadJob job, {
    required OdinProgress? onProgress,
    required CancelToken? cancelToken,
    required Future<void> Function() jobChanged,
  }) async {
    final keys = await V3Keys.derive(job.secret, job.salt);
    final queue = [
      for (var n = 1; n <= job.partCount; n++)
        if (!job.etags.containsKey(n)) n,
    ];
    var doneBytes = 0;
    for (final n in job.etags.keys) {
      doneBytes += _partLength(job, n);
    }
    final inFlight = <int, int>{};
    void report() => onProgress?.call(
      doneBytes + inFlight.values.fold(0, (a, b) => a + b),
      job.ctSize,
    );
    report();

    // One failure stops the other parts too.
    final inner = CancelToken();
    cancelToken?.whenCancel.then((e) => inner.cancel(e.error));
    OdinFailure? failure;

    Future<void> worker() async {
      while (queue.isNotEmpty && failure == null) {
        final n = queue.removeAt(0);
        final len = _partLength(job, n);
        try {
          final r = await _dio.put<Object?>(
            OdinEndPoint.part(job.id!, n),
            data: encryptPart(keys, File(job.sourcePath), job.sourceSize, n),
            options: Options(
              contentType: 'application/octet-stream',
              headers: {
                Headers.contentLengthHeader: '$len',
                'Authorization': 'Bearer ${job.uploadToken}',
              },
            ),
            cancelToken: inner,
            onSendProgress: (sent, _) {
              inFlight[n] = sent;
              report();
            },
          );
          inFlight.remove(n);
          if (r.statusCode != 200) {
            failure ??= _httpFailure(r);
          } else {
            job.etags[n] = _map(r)['etag'] as String;
            doneBytes += len;
            report();
            await jobChanged();
          }
        } on Object catch (e) {
          inFlight.remove(n);
          failure ??= _failureFrom(e, cancelToken);
        }
        if (failure != null && !inner.isCancelled) inner.cancel();
      }
    }

    await Future.wait([for (var i = 0; i < _parallelParts; i++) worker()]);
    return failure;
  }

  Future<Result<UploadResult, OdinFailure>> _complete(
    UploadJob job,
    CancelToken? cancelToken,
  ) async {
    final parts = [
      for (final n in job.etags.keys.toList()..sort())
        {'n': n, 'etag': job.etags[n]},
    ];
    final deadline = DateTime.now().add(_completeRetryWindow);
    var wait = const Duration(seconds: 1);
    while (true) {
      final r = await _dio.post<Object?>(
        OdinEndPoint.complete(job.id!),
        data: {'parts': parts},
        options: Options(
          contentType: Headers.jsonContentType,
          headers: {'Authorization': 'Bearer ${job.uploadToken}'},
        ),
        cancelToken: cancelToken,
      );
      if (r.statusCode == 200) {
        return Success(
          UploadResult(
            code: ShareCode(job.id!, job.secret),
            ownerSecret: job.ownerSecret!,
            expiresAt: DateTime.parse(_map(r)['expiresAt'] as String),
          ),
        );
      }
      // KV is eventually consistent: right after init, another location may
      // not see the record yet.
      if (r.statusCode != 404 || DateTime.now().isAfter(deadline)) {
        return Failure(_httpFailure(r));
      }
      await Future<void>.delayed(wait);
      wait = Duration(seconds: min(wait.inSeconds * 2, 10));
    }
  }

  @override
  Future<Result<void, OdinFailure>> abortUpload(UploadJob job) async {
    Result<void, OdinFailure> result = const Success(null);
    if (job.id != null && job.ownerSecret != null) {
      result = await delete(job.id!, job.ownerSecret!);
    }
    if (job.isTempZip) await _deleteQuietly(job.sourcePath);
    return result;
  }

  Future<Result<UploadResult, OdinFailure>> _abortChanged(UploadJob job) async {
    await abortUpload(job);
    return const Failure(
      OdinFailure(
        OdinFailureReason.sourceChanged,
        message: 'The file changed during the upload. Start it again.',
      ),
    );
  }

  Future<bool> _sourceChanged(UploadJob job) async {
    final stat = await File(job.sourcePath).stat();
    return stat.type != FileSystemEntityType.file ||
        stat.size != job.sourceSize ||
        stat.modified.millisecondsSinceEpoch != job.sourceMtimeMs;
  }

  @override
  Future<Result<FileInfo, OdinFailure>> fetchInfo(
    ShareCode code, {
    CancelToken? cancelToken,
  }) async {
    try {
      return switch (await _open(code, cancelToken)) {
        Success(:final value) => Success(value.$2),
        Failure(:final value) => Failure(value),
      };
    } on Object catch (e) {
      return Failure(_failureFrom(e, cancelToken));
    }
  }

  Future<Result<(V3Keys, FileInfo), OdinFailure>> _open(
    ShareCode code,
    CancelToken? cancelToken,
  ) async {
    final r = await _dio.get<Object?>(
      OdinEndPoint.info(code.id),
      cancelToken: cancelToken,
    );
    if (r.statusCode != 200) return Failure(_httpFailure(r));
    final body = _map(r);
    final keys = await V3Keys.derive(
      code.secret,
      base64Url.decode(base64Url.normalize(body['salt'] as String)),
    );
    final Map<String, dynamic> manifest;
    try {
      manifest = await openManifest(
        keys,
        base64Url.decode(base64Url.normalize(body['manifest'] as String)),
      );
    } on V3AuthException {
      return const Failure(
        OdinFailure(
          OdinFailureReason.wrongCode,
          message: "That code doesn't match.",
        ),
      );
    }
    final info = FileInfo.fromManifest(
      manifest,
      ctSize: body['ctSize'] as int,
      expiresAt: DateTime.parse(body['expiresAt'] as String),
    );
    if (info.size < 0 || info.ctSize != ctLen(info.size)) {
      return const Failure(
        OdinFailure(
          OdinFailureReason.corrupted,
          message: 'The file size does not match its manifest.',
        ),
      );
    }
    return Success((keys, info));
  }

  @override
  Future<Result<DownloadResult, OdinFailure>> download(
    ShareCode code,
    String saveDir, {
    OdinProgress? onProgress,
    CancelToken? cancelToken,
    bool autoExtract = true,
  }) async {
    RandomAccessFile? out;
    File? partFile;
    try {
      final V3Keys keys;
      final FileInfo info;
      switch (await _open(code, cancelToken)) {
        case Success(:final value):
          (keys, info) = value;
        case Failure(:final value):
          return Failure(value);
      }

      final name = safeFileName(info.name);
      await Directory(saveDir).create(recursive: true);
      // The id is in the name so a resume never splices another share's bytes.
      partFile = File(p.join(saveDir, '$name.${code.id}.odin-part'));
      final have = await partFile.exists() ? await partFile.length() : 0;
      final chunks = max(1, (info.size + chunkPt - 1) ~/ chunkPt);
      var startChunk = min(have ~/ chunkPt, chunks - 1);

      final r = await _dio.get<ResponseBody>(
        OdinEndPoint.payload(code.id),
        options: Options(
          responseType: ResponseType.stream,
          headers: {
            if (startChunk > 0) 'Range': 'bytes=${startChunk * chunkCt}-',
          },
        ),
        cancelToken: cancelToken,
      );
      if (r.statusCode == 200) {
        startChunk = 0; // The server ignored the range.
      } else if (r.statusCode != 206 || startChunk == 0) {
        await r.data?.stream.drain<void>().catchError((_) {});
        return Failure(_httpFailure(r));
      }
      out = await partFile.open(mode: FileMode.append);
      await out.truncate(startChunk * chunkPt);
      await out.setPosition(startChunk * chunkPt);

      var received = startChunk * chunkCt;
      final body = r.data!.stream.map((b) {
        // dio does not stop a stream that is already flowing.
        if (cancelToken?.cancelError case final e?) throw e;
        received += b.length;
        onProgress?.call(received, info.ctSize);
        return b;
      });
      try {
        await for (final plain in decryptPayload(
          keys,
          body,
          ctSize: info.ctSize,
          plainSize: info.size,
          startChunk: startChunk,
        )) {
          await out.writeFrom(plain);
        }
      } on V3AuthException catch (e) {
        await out.close();
        out = null;
        await _deleteQuietly(partFile.path);
        return Failure(
          OdinFailure(OdinFailureReason.corrupted, message: e.message),
        );
      }
      await out.flush();
      await out.close();
      out = null;

      if (!(info.zipped && autoExtract)) {
        final dest = await _freePath(p.join(saveDir, name));
        await partFile.rename(dest);
        return Success(
          DownloadResult(path: dest, extracted: false, info: info),
        );
      }
      final outDir = await _freePath(
        p.join(saveDir, p.basenameWithoutExtension(name)),
      );
      try {
        await extractZip(partFile.path, outDir);
      } on Object catch (e) {
        await _deleteQuietly(outDir);
        await _deleteQuietly(partFile.path);
        return Failure(
          OdinFailure(
            OdinFailureReason.corrupted,
            message: 'Could not extract the archive: $e',
          ),
        );
      }
      await _deleteQuietly(partFile.path);
      return Success(DownloadResult(path: outDir, extracted: true, info: info));
    } on Object catch (e) {
      // The .odin-part file stays: the next call resumes from it.
      return Failure(_failureFrom(e, cancelToken));
    } finally {
      await out?.close().catchError((_) {});
    }
  }

  @override
  Future<Result<void, OdinFailure>> delete(
    String id,
    String ownerSecret,
  ) async {
    try {
      final r = await _dio.delete<Object?>(
        OdinEndPoint.upload(id),
        options: Options(headers: {'Authorization': 'Bearer $ownerSecret'}),
      );
      if (r.statusCode == 204 || r.statusCode == 404) {
        return const Success(null);
      }
      return Failure(_httpFailure(r));
    } on Object catch (e) {
      return Failure(_failureFrom(e, null));
    }
  }

  @override
  Future<Result<Map<String, dynamic>, OdinFailure>> fetchConfig({
    CancelToken? cancelToken,
  }) async {
    try {
      final r = await _dio.get<Object?>(
        OdinEndPoint.config,
        cancelToken: cancelToken,
      );
      if (r.statusCode != 200) return Failure(_httpFailure(r));
      return Success(_map(r));
    } on Object catch (e) {
      return Failure(_failureFrom(e, cancelToken));
    }
  }
}

/// Extracts the zip at [zipPath] into [outDir], streaming from the file.
/// Every entry is checked before anything is written: one that would land
/// outside [outDir] (`..`, an absolute path) or is a symlink fails the whole
/// archive.
Future<void> extractZip(String zipPath, String outDir) async {
  final input = InputFileStream(zipPath);
  try {
    final archive = ZipDecoder().decodeStream(input);
    final root = p.absolute(outDir);
    final targets = <(ArchiveFile, String)>[];
    for (final entry in archive) {
      final name = entry.name.replaceAll('\\', '/');
      final target = p.normalize(p.join(root, name));
      if (entry.isSymbolicLink ||
          p.isAbsolute(name) ||
          !p.isWithin(root, target)) {
        throw ArchiveException('Unsafe path in archive: ${entry.name}');
      }
      if (entry.isFile) targets.add((entry, target));
    }
    await Directory(root).create(recursive: true);
    for (final (entry, target) in targets) {
      await Directory(p.dirname(target)).create(recursive: true);
      final output = OutputFileStream(target);
      try {
        entry.writeContent(output);
      } finally {
        await output.close();
      }
    }
  } finally {
    await input.close();
  }
}

/// The sender's name reduced to one safe file name.
String safeFileName(String raw) {
  final base = p.basename(
    raw.replaceAll('\\', '/').replaceAll(RegExp(r'[\x00-\x1f<>:"|?*]'), '_'),
  );
  return base.isEmpty || base == '.' || base == '..' ? 'download' : base;
}

/// [path] if it is free, otherwise `name (1).ext`, `name (2).ext`, ...
Future<String> _freePath(String path) async {
  final ext = p.extension(path);
  final stem = path.substring(0, path.length - ext.length);
  var candidate = path;
  for (
    var i = 1;
    await FileSystemEntity.type(candidate) != FileSystemEntityType.notFound;
    i++
  ) {
    candidate = '$stem ($i)$ext';
  }
  return candidate;
}

int _partLength(UploadJob job, int n) =>
    n < job.partCount ? partSize : job.ctSize - (job.partCount - 1) * partSize;

String _b64(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

Uint8List _randomBytes(int n) {
  final r = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

Map<String, dynamic> _map(Response<Object?> r) {
  final data = r.data;
  if (data is Map) return data.cast<String, dynamic>();
  if (data is String) return (jsonDecode(data) as Map).cast<String, dynamic>();
  throw FormatException('Unexpected response from the server.');
}

OdinFailure _httpFailure(Response<Object?> r) {
  final data = r.data;
  final message = data is Map ? data['error']?.toString() : null;
  final reason = switch (r.statusCode) {
    // 401 is an expired upload token: the upload is gone.
    401 || 404 => OdinFailureReason.notFound,
    413 => OdinFailureReason.tooLarge,
    429 => OdinFailureReason.rateLimited,
    _ => OdinFailureReason.unknown,
  };
  return OdinFailure(
    reason,
    statusCode: r.statusCode,
    message: message ?? 'HTTP ${r.statusCode}',
  );
}

OdinFailure _failureFrom(Object e, CancelToken? cancelToken) {
  if ((e is DioException && e.type == DioExceptionType.cancel) ||
      (cancelToken?.isCancelled ?? false)) {
    return const OdinFailure(OdinFailureReason.cancelled, message: 'Cancelled');
  }
  if (e is DioException) {
    return OdinFailure(
      OdinFailureReason.unknown,
      message: e.message ?? e.error?.toString() ?? e.type.name,
    );
  }
  return OdinFailure(OdinFailureReason.unknown, message: '$e');
}

Future<void> _deleteQuietly(String path) async {
  try {
    await (FileSystemEntity.isDirectorySync(path)
        ? Directory(path).delete(recursive: true)
        : File(path).delete());
  } on FileSystemException {
    // Already gone.
  }
}
