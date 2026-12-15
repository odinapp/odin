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
    Directory? tempDirectory,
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
  Future<Result<void, OdinFailure>> abortUpload(
    UploadJob job, {
    CancelToken? cancelToken,
  });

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
  ///
  /// KV can take about a minute to show a new upload at another location. If
  /// [createdAt] is less than 2 minutes ago, a 404 is retried for up to 90 s
  /// (stop early with [cancelToken]) before it counts as gone.
  Future<Result<void, OdinFailure>> delete(
    String id,
    String ownerSecret, {
    DateTime? createdAt,
    CancelToken? cancelToken,
  });

  /// Releases underlying HTTP clients owned by this repository.
  void close();
}

class OdinRepositoryImpl implements OdinRepository {
  OdinRepositoryImpl({
    required OdinClientConfig config,
    Dio? dio,
    Duration completeRetryWindow = _defaultCompleteRetryWindow,
    Duration completeRetryInitialWait = const Duration(seconds: 1),
  }) : _config = config,
       _ownsDio = dio == null,
       _completeRetryWindow = completeRetryWindow,
       _completeRetryInitialWait = completeRetryInitialWait,
       _dio =
           dio ??
           Dio(
             BaseOptions(
               baseUrl: config.baseUrl,
               validateStatus: (_) => true,
               connectTimeout: config.connectTimeout,
               headers: {'X-App-Version': config.appVersion},
             ),
           );

  final OdinClientConfig _config;
  final bool _ownsDio;
  final Duration _completeRetryWindow;
  final Duration _completeRetryInitialWait;
  final Dio _dio;
  HttpClient? _httpClient;

  static const _parallelParts = 3;
  static const _defaultCompleteRetryWindow = Duration(seconds: 90);
  static const _freshUploadAge = Duration(minutes: 2);

  HttpClient _client() => _httpClient ??= HttpClient()
    ..connectionTimeout = _config.connectTimeout
    ..idleTimeout = const Duration(seconds: 3)
    ..autoUncompress = false;

  @override
  void close() {
    if (_ownsDio) _dio.close(force: true);
    _httpClient?.close(force: true);
    _httpClient = null;
  }

  @override
  Future<Result<UploadJob, OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    int expiryDays = 1,
    Directory? tempDirectory,
  }) async {
    try {
      final src = await prepareSource(inputPaths, tempDirectory: tempDirectory);
      final ctSize = ctLen(src.size);
      return Success(
        UploadJob(
          sourcePath: src.path,
          isTempZip: src.isTempZip,
          sourceSize: src.size,
          sourceMtimeMs: src.mtimeMs,
          secret: ShareCode.newSecret(),
          salt: _randomBytes(16),
          expiryDays: expiryDays,
          ctSize: ctSize,
          partCount: partCountFor(ctSize),
          manifest: src.manifest,
          fileSummary: src.summary,
          createdAt: DateTime.now(),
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
    Future<void> jobChanged() => updates = updates
        .catchError((_) {})
        .then((_) async {
          if (cancelToken?.isCancelled ?? false) return;
          await onJobUpdate?.call(job);
        })
        .catchError((_) {});

    try {
      final needsParts = job.id == null || !_allPartsUploaded(job);
      if (needsParts) {
        // Never re-encrypt changed bytes under the old secret: the nonces would
        // repeat with different plaintext.
        if (await _sourceChanged(job)) {
          return await _abortChanged(job, cancelToken);
        }

        final keys = await V3Keys.derive(job.secret, job.salt);

        if (job.id == null) {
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
          if (body['partSize'] != partSize ||
              body['partCount'] != job.partCount) {
            final serverId = body['id'];
            final serverOwner = body['ownerSecret'];
            if (serverId is String && serverOwner is String) {
              await delete(
                serverId,
                serverOwner,
                createdAt: DateTime.now(),
                cancelToken: cancelToken,
              );
            }
            return const Failure(
              OdinFailure(
                OdinFailureReason.unknown,
                message: 'The server expects a different part layout.',
              ),
            );
          }
          job
            ..id = body['id'] as String
            ..ownerSecret = body['ownerSecret'] as String
            ..uploadToken = body['uploadToken'] as String
            ..createdAt = DateTime.now()
            ..abortedOnServer = false
            ..skipNotFoundRetry = false;
          await jobChanged();
        }

        final failure = await _putMissingParts(
          job,
          keys: keys,
          onProgress: onProgress,
          cancelToken: cancelToken,
          jobChanged: jobChanged,
        );
        if (failure != null) {
          if (failure.reason == OdinFailureReason.sourceChanged ||
              (failure.reason != OdinFailureReason.cancelled &&
                  await _sourceChanged(job))) {
            return await _abortChanged(job, cancelToken);
          }
          return Failure(failure);
        }

        if (await _sourceChanged(job)) {
          return await _abortChanged(job, cancelToken);
        }
      } else {
        onProgress?.call(job.ctSize, job.ctSize);
      }

      final done = await _complete(job, cancelToken);
      if (done is Failure) return done;
      await updates.catchError((_) {});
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
    required V3Keys keys,
    required OdinProgress? onProgress,
    required CancelToken? cancelToken,
    required Future<void> Function() jobChanged,
  }) async {
    if (cancelToken?.isCancelled ?? false) {
      return const OdinFailure(
        OdinFailureReason.cancelled,
        message: 'Cancelled',
      );
    }
    final queue = [
      for (var n = 1; n <= job.partCount; n++)
        if (!job.etags.containsKey(n)) n,
    ];
    var doneBytes = 0;
    for (final n in job.etags.keys) {
      if (n >= 1 && n <= job.partCount) {
        doneBytes += _partLength(job, n);
      }
    }
    final inFlight = <int, int>{};
    void report() => onProgress?.call(
      doneBytes + inFlight.values.fold(0, (a, b) => a + b),
      job.ctSize,
    );
    report();

    // One failure stops the other parts too.
    final inner = CancelToken();
    cancelToken?.whenCancel.then((e) {
      if (!inner.isCancelled) inner.cancel(e.error);
    });
    OdinFailure? failure;

    Future<void> worker() async {
      while (queue.isNotEmpty &&
          failure == null &&
          !(cancelToken?.isCancelled ?? false)) {
        final n = queue.removeAt(0);
        if (await _sourceChanged(job)) {
          failure ??= const OdinFailure(
            OdinFailureReason.sourceChanged,
            message: 'The file changed during the upload. Start it again.',
          );
          if (!inner.isCancelled) inner.cancel();
          break;
        }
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
              if (cancelToken?.isCancelled ?? false) return;
              inFlight[n] = sent;
              report();
            },
          );
          inFlight.remove(n);
          if (cancelToken?.isCancelled ?? false) {
            failure ??= const OdinFailure(
              OdinFailureReason.cancelled,
              message: 'Cancelled',
            );
            break;
          }
          if (r.statusCode != 200) {
            if (r.statusCode == 401) job.skipNotFoundRetry = true;
            failure ??= _httpFailure(r);
          } else if (await _sourceChanged(job)) {
            failure ??= const OdinFailure(
              OdinFailureReason.sourceChanged,
              message: 'The file changed during the upload. Start it again.',
            );
          } else {
            if (cancelToken?.isCancelled ?? false) {
              failure ??= const OdinFailure(
                OdinFailureReason.cancelled,
                message: 'Cancelled',
              );
              break;
            }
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
    if (failure == null && (cancelToken?.isCancelled ?? false)) {
      return const OdinFailure(
        OdinFailureReason.cancelled,
        message: 'Cancelled',
      );
    }
    return failure;
  }

  Future<Result<UploadResult, OdinFailure>> _complete(
    UploadJob job,
    CancelToken? cancelToken,
  ) async {
    final parts = [
      for (var n = 1; n <= job.partCount; n++) {'n': n, 'etag': job.etags[n]},
    ];
    final deadline = DateTime.now().add(_completeRetryWindow);
    var wait = _completeRetryInitialWait;
    while (true) {
      if (cancelToken?.isCancelled ?? false) {
        return const Failure(
          OdinFailure(OdinFailureReason.cancelled, message: 'Cancelled'),
        );
      }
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
      if (r.statusCode != 404 || !DateTime.now().isBefore(deadline)) {
        if (r.statusCode == 422 || r.statusCode == 401 || r.statusCode == 404) {
          job.skipNotFoundRetry = true;
        }
        return Failure(_httpFailure(r));
      }
      final remaining = deadline.difference(DateTime.now());
      final sleep = wait < remaining ? wait : remaining;
      if (sleep > Duration.zero && !await _delayOrCancel(sleep, cancelToken)) {
        return const Failure(
          OdinFailure(OdinFailureReason.cancelled, message: 'Cancelled'),
        );
      }
      wait = Duration(
        microseconds: min(
          wait.inMicroseconds * 2,
          const Duration(seconds: 10).inMicroseconds,
        ),
      );
    }
  }

  @override
  Future<Result<void, OdinFailure>> abortUpload(
    UploadJob job, {
    CancelToken? cancelToken,
  }) async {
    Result<void, OdinFailure> result = const Success(null);
    if (!job.abortedOnServer && job.id != null && job.ownerSecret != null) {
      result = await delete(
        job.id!,
        job.ownerSecret!,
        createdAt: job.skipNotFoundRetry ? null : job.createdAt,
        cancelToken: cancelToken,
      );
      if (result is Success) {
        job.abortedOnServer = true;
      }
    }
    if (result is Success && job.isTempZip) {
      await _deleteQuietly(job.sourcePath);
    }
    return result;
  }

  Future<Result<UploadResult, OdinFailure>> _abortChanged(
    UploadJob job,
    CancelToken? cancelToken,
  ) async {
    await abortUpload(job, cancelToken: cancelToken);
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

    final V3Keys keys;
    final List<int> sealedManifest;
    final int ctSize;
    final DateTime expiresAt;
    try {
      final body = _map(r);
      if (body['v'] != 3) {
        return const Failure(
          OdinFailure(
            OdinFailureReason.corrupted,
            message: 'Unsupported share format version.',
          ),
        );
      }
      final salt = base64Url.decode(
        base64Url.normalize(body['salt'] as String),
      );
      keys = await V3Keys.derive(code.secret, salt);
      sealedManifest = base64Url.decode(
        base64Url.normalize(body['manifest'] as String),
      );
      ctSize = body['ctSize'] as int;
      expiresAt = DateTime.parse(body['expiresAt'] as String);
    } on Object {
      return const Failure(
        OdinFailure(
          OdinFailureReason.corrupted,
          message: 'The server returned malformed file metadata.',
        ),
      );
    }

    final Map<String, dynamic> manifest;
    try {
      manifest = await openManifest(keys, sealedManifest);
    } on V3AuthException {
      return const Failure(
        OdinFailure(
          OdinFailureReason.wrongCode,
          message: "That code doesn't match.",
        ),
      );
    }

    final FileInfo info;
    try {
      info = FileInfo.fromManifest(
        manifest,
        ctSize: ctSize,
        expiresAt: expiresAt,
      );
    } on Object {
      return const Failure(
        OdinFailure(
          OdinFailureReason.corrupted,
          message: 'The file manifest is malformed.',
        ),
      );
    }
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

  Future<_PayloadStream> _openPayloadStream(
    String id, {
    int? rangeStart,
    CancelToken? cancelToken,
  }) async {
    if (cancelToken?.cancelError case final e?) throw e;
    final uri = Uri.parse(_config.baseUrl).resolve(OdinEndPoint.payload(id));
    final req = await _client().getUrl(uri);
    var done = false;
    void abortReq() {
      if (done) return;
      done = true;
      try {
        req.abort();
      } on Object {
        // Already closed or aborted.
      }
    }

    if (cancelToken?.cancelError case final e?) {
      abortReq();
      throw e;
    }
    cancelToken?.whenCancel.then((_) => abortReq());
    req.headers.set('X-App-Version', _config.appVersion);
    if (rangeStart != null && rangeStart > 0) {
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$rangeStart-');
    }
    final resp = await req.close();
    if (cancelToken?.cancelError case final e?) {
      final sub = resp.listen((_) {}, onError: (_) {}, cancelOnError: true);
      abortReq();
      await sub.cancel().catchError((_) {});
      throw e;
    }
    return _PayloadStream(
      statusCode: resp.statusCode,
      stream: resp,
      contentRange: resp.headers.value(HttpHeaders.contentRangeHeader),
      retryAfterHeader: resp.headers.value(HttpHeaders.retryAfterHeader),
      abort: abortReq,
      onDone: () => done = true,
    );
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

      final saveRoot = p.normalize(p.absolute(saveDir));
      final name = safeFileName(info.name);
      await Directory(saveDir).create(recursive: true);
      // The id is in the name so a resume never splices another share's bytes.
      partFile = File(p.join(saveDir, '$name.${code.id}.odin-part'));
      if (!p.isWithin(saveRoot, p.normalize(p.absolute(partFile.path)))) {
        return const Failure(
          OdinFailure(
            OdinFailureReason.corrupted,
            message: 'Unsafe file name in manifest.',
          ),
        );
      }
      final have = await partFile.exists() ? await partFile.length() : 0;
      final chunks = max(1, (info.size + chunkPt - 1) ~/ chunkPt);
      var startChunk = min(have ~/ chunkPt, chunks - 1);

      final deadline = DateTime.now().add(_completeRetryWindow);
      var wait = _completeRetryInitialWait;
      var retriedFull = false;
      late _PayloadStream payload;
      while (true) {
        if (cancelToken?.isCancelled ?? false) {
          return const Failure(
            OdinFailure(OdinFailureReason.cancelled, message: 'Cancelled'),
          );
        }
        final resp = await _openPayloadStream(
          code.id,
          rangeStart: startChunk > 0 ? startChunk * chunkCt : null,
          cancelToken: cancelToken,
        );
        if (resp.statusCode == 200) {
          startChunk = 0; // The server returned the full payload.
          payload = resp;
          break;
        }
        if (resp.statusCode == 206 && startChunk > 0) {
          final expected =
              'bytes ${startChunk * chunkCt}-${info.ctSize - 1}/${info.ctSize}';
          if (resp.contentRange?.trim() == expected) {
            payload = resp;
            break;
          }
          await _discardPayload(resp);
          if (!retriedFull) {
            retriedFull = true;
            startChunk = 0;
            continue;
          }
          return const Failure(
            OdinFailure(
              OdinFailureReason.corrupted,
              message: 'The server returned an invalid Content-Range.',
            ),
          );
        }
        if (resp.statusCode == 416 && startChunk > 0 && !retriedFull) {
          await _discardPayload(resp);
          retriedFull = true;
          startChunk = 0;
          continue;
        }
        if (resp.statusCode == 404 && DateTime.now().isBefore(deadline)) {
          await _discardPayload(resp);
          final remaining = deadline.difference(DateTime.now());
          final sleep = wait < remaining ? wait : remaining;
          if (sleep > Duration.zero &&
              !await _delayOrCancel(sleep, cancelToken)) {
            return const Failure(
              OdinFailure(OdinFailureReason.cancelled, message: 'Cancelled'),
            );
          }
          wait = Duration(
            microseconds: min(
              wait.inMicroseconds * 2,
              const Duration(seconds: 10).inMicroseconds,
            ),
          );
          continue;
        }
        final errBody = await _readErrorBody(resp);
        return Failure(
          _statusFailure(
            resp.statusCode,
            body: errBody,
            retryAfterHeader: resp.retryAfterHeader,
          ),
        );
      }

      var streamDone = false;
      try {
        out = await partFile.open(mode: FileMode.append);
        await out.truncate(startChunk * chunkPt);
        await out.setPosition(startChunk * chunkPt);

        var received = startChunk * chunkCt;
        final body = payload.stream.map((b) {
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
          streamDone = true;
        } on V3AuthException catch (e) {
          payload.abort();
          try {
            await out.close();
          } finally {
            out = null;
            await _deleteQuietly(partFile.path);
          }
          return Failure(
            OdinFailure(OdinFailureReason.corrupted, message: e.message),
          );
        }
        await out.flush();
        await out.close();
        out = null;
      } finally {
        if (streamDone) {
          payload.onDone();
        } else {
          payload.abort();
        }
      }

      if (!(info.zipped && autoExtract)) {
        final dest = await _freePath(p.join(saveDir, name));
        if (!p.isWithin(saveRoot, p.normalize(p.absolute(dest)))) {
          await _deleteQuietly(partFile.path);
          return const Failure(
            OdinFailure(
              OdinFailureReason.corrupted,
              message: 'Unsafe file name in manifest.',
            ),
          );
        }
        await partFile.rename(dest);
        return Success(
          DownloadResult(path: dest, extracted: false, info: info),
        );
      }
      final dirName = safeFileName(p.basenameWithoutExtension(name));
      final outDir = await _freePath(p.join(saveDir, dirName));
      if (!p.isWithin(saveRoot, p.normalize(p.absolute(outDir)))) {
        await _deleteQuietly(partFile.path);
        return const Failure(
          OdinFailure(
            OdinFailureReason.corrupted,
            message: 'Unsafe archive name in manifest.',
          ),
        );
      }
      try {
        await extractZip(partFile.path, outDir);
      } on Object catch (e) {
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
    String ownerSecret, {
    DateTime? createdAt,
    CancelToken? cancelToken,
  }) async {
    final age = createdAt == null ? null : DateTime.now().difference(createdAt);
    final fresh =
        age != null && age > -_freshUploadAge && age < _freshUploadAge;
    final elapsed = Stopwatch()..start();
    const maxWait = Duration(seconds: 10);
    var wait = _completeRetryInitialWait <= Duration.zero
        ? const Duration(milliseconds: 50)
        : _completeRetryInitialWait;
    try {
      while (true) {
        if (cancelToken?.isCancelled ?? false) {
          return const Failure(
            OdinFailure(OdinFailureReason.cancelled, message: 'Cancelled'),
          );
        }
        final r = await _dio.delete<Object?>(
          OdinEndPoint.upload(id),
          options: Options(headers: {'Authorization': 'Bearer $ownerSecret'}),
          cancelToken: cancelToken,
        );
        if (r.statusCode == 204) return const Success(null);
        if (r.statusCode != 404) return Failure(_httpFailure(r));
        // A 404 on a fresh upload may be KV lag, not "already gone".
        final remaining = _completeRetryWindow - elapsed.elapsed;
        if (!fresh || remaining <= Duration.zero) {
          return const Success(null);
        }
        final sleep = wait < remaining ? wait : remaining;
        if (sleep > Duration.zero &&
            !await _delayOrCancel(sleep, cancelToken)) {
          return const Failure(
            OdinFailure(OdinFailureReason.cancelled, message: 'Cancelled'),
          );
        }
        wait = Duration(
          microseconds: min(
            wait.inMicroseconds <= maxWait.inMicroseconds
                ? wait.inMicroseconds * 2
                : maxWait.inMicroseconds,
            maxWait.inMicroseconds,
          ),
        );
      }
    } on Object catch (e) {
      return Failure(_failureFrom(e, cancelToken));
    }
  }
}

final class _PayloadStream {
  const _PayloadStream({
    required this.statusCode,
    required this.stream,
    required this.contentRange,
    required this.retryAfterHeader,
    required this.abort,
    required this.onDone,
  });

  final int statusCode;
  final Stream<List<int>> stream;
  final String? contentRange;
  final String? retryAfterHeader;
  final void Function() abort;
  final void Function() onDone;
}

bool _allPartsUploaded(UploadJob job) {
  for (var n = 1; n <= job.partCount; n++) {
    if (!job.etags.containsKey(n)) return false;
  }
  return true;
}

Future<bool> _delayOrCancel(Duration delay, CancelToken? cancelToken) {
  if (cancelToken?.isCancelled ?? false) return Future.value(false);
  if (cancelToken == null) {
    return Future<void>.delayed(delay).then((_) => true);
  }
  final completer = Completer<bool>();
  final timer = Timer(delay, () {
    if (!completer.isCompleted) completer.complete(true);
  });
  cancelToken.whenCancel.then((_) {
    timer.cancel();
    if (!completer.isCompleted) completer.complete(false);
  });
  return completer.future;
}

Future<void> _discardPayload(_PayloadStream payload) async {
  final sub = payload.stream.listen(
    (_) {},
    onError: (_) {},
    cancelOnError: true,
  );
  payload.abort();
  await sub.cancel().catchError((_) {});
}

Future<String?> _readErrorBody(_PayloadStream payload) async {
  const limit = 64 * 1024;
  final buf = BytesBuilder(copy: false);
  var completed = false;
  try {
    await for (final chunk in payload.stream) {
      final take = min(chunk.length, limit - buf.length);
      if (take > 0) {
        buf.add(take == chunk.length ? chunk : chunk.sublist(0, take));
      }
      if (buf.length >= limit) break;
    }
    completed = buf.length < limit;
  } on Object {
    // Return whatever was read so far.
  } finally {
    if (completed) {
      payload.onDone();
    } else {
      payload.abort();
    }
  }
  if (buf.isEmpty) return null;
  return utf8.decode(buf.takeBytes(), allowMalformed: true);
}

/// Extracts the zip at [zipPath] into [outDir], streaming from the file.
/// Every entry is checked before anything is written: one that would land
/// outside [outDir] (`..`, an absolute path) or is a symlink fails the whole
/// archive.
///
/// The bytes actually written (not the sizes the headers claim) are capped at
/// [maxBytes], 5 GiB by default; past it, the extraction stops and throws.
Future<void> extractZip(
  String zipPath,
  String outDir, {
  int maxBytes = maxExtractedBytes,
}) async {
  if (maxBytes < 0) {
    throw ArchiveException('The archive expands to more than $maxBytes bytes');
  }
  var written = 0;
  final zipSize = await File(zipPath).length();
  final input = InputFileStream(zipPath);
  try {
    final dir = ZipDirectory()..read(input);
    if (dir.filePosition < 0 ||
        dir.filePosition > zipSize - 22 ||
        dir.centralDirectoryOffset < 0 ||
        dir.centralDirectorySize < 0 ||
        dir.centralDirectoryOffset > dir.filePosition ||
        dir.centralDirectorySize >
            dir.filePosition - dir.centralDirectoryOffset ||
        dir.fileHeaders.length != dir.totalCentralDirectoryEntries) {
      throw ArchiveException('Invalid or truncated zip archive');
    }
    final root = p.normalize(p.absolute(outDir));
    final dirs = <String>[];
    final targets = <(ZipFile, String)>[];
    for (final zfh in dir.fileHeaders) {
      final zf = zfh.file;
      if (zf == null) {
        throw ArchiveException('Invalid zip entry');
      }
      if ((zfh.generalPurposeBitFlag & 0x1) != 0 || (zf.flags & 0x1) != 0) {
        throw ArchiveException('Encrypted zip entries are not supported');
      }
      if (zfh.compressedSize < 0 ||
          zfh.uncompressedSize < 0 ||
          zfh.localHeaderOffset < 0) {
        throw ArchiveException('Invalid size in zip entry: ${zfh.filename}');
      }
      if (zf.filename != zfh.filename) {
        throw ArchiveException('Invalid zip entry header: ${zfh.filename}');
      }
      final entryMode = zfh.externalFileAttributes >> 16;
      if ((entryMode & 0xf000) == 0xa000) {
        throw ArchiveException('Unsafe path in archive: ${zf.filename}');
      }
      final expectedCompression = switch (zfh.compressionMethod) {
        ZipFile.zipCompressionStore => CompressionType.none,
        ZipFile.zipCompressionDeflate => CompressionType.deflate,
        ZipFile.zipCompressionBZip2 => CompressionType.bzip2,
        _ => null,
      };
      if (expectedCompression == null ||
          zf.compressionMethod != expectedCompression) {
        throw ArchiveException(
          'Unsupported compression method: ${zfh.compressionMethod}',
        );
      }
      final isDir = zf.filename.endsWith('/') || zf.filename.endsWith('\\');
      final name = zf.filename.replaceAll('\\', '/');
      if (isDir && (name.isEmpty || name == '.' || name == './')) {
        continue;
      }
      if (name.isEmpty ||
          name.contains('\x00') ||
          name.startsWith('/') ||
          name.contains(':') ||
          p.isAbsolute(name) ||
          p.posix.isAbsolute(name)) {
        throw ArchiveException('Unsafe path in archive: ${zf.filename}');
      }
      for (final segment in name.split('/')) {
        if (segment.isNotEmpty &&
            _windowsReserved.hasMatch(
              segment.replaceAll(RegExp(r'[. ]+$'), ''),
            )) {
          throw ArchiveException('Unsafe path in archive: ${zf.filename}');
        }
      }
      final target = p.normalize(p.join(root, name));
      if (!p.isWithin(root, target)) {
        throw ArchiveException('Unsafe path in archive: ${zf.filename}');
      }
      final rel = p.relative(target, from: root);
      if (isDir) {
        dirs.add(rel);
      } else {
        targets.add((zf, rel));
      }
    }

    Future<void> writeEntry(ZipFile zf, String dest) async {
      final raf = await File(dest).open(mode: FileMode.write);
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
          raf.writeFromSync(bytes, start, stop);
        }

        final raw = zf.getStream(decompress: false);
        switch (zf.compressionMethod) {
          case CompressionType.none:
            while (!raw.isEOS) {
              final take = min(65536, raw.length);
              if (take <= 0) break;
              writeChunk(raw.readBytes(take).toUint8List());
            }
          case CompressionType.deflate:
            final inSink = ZLibCodec(
              raw: true,
            ).decoder.startChunkedConversion(_CappedByteSink(writeChunk));
            while (!raw.isEOS) {
              final take = min(16384, raw.length);
              if (take <= 0) break;
              inSink.add(raw.readBytes(take).toUint8List());
            }
            inSink.close();
          case CompressionType.bzip2:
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
        }
      } finally {
        await raf.close();
      }
    }

    final rootType = await FileSystemEntity.type(root, followLinks: false);
    if (rootType != FileSystemEntityType.notFound &&
        rootType != FileSystemEntityType.directory) {
      throw ArchiveException('Output path is not a directory: $outDir');
    }

    if (rootType == FileSystemEntityType.notFound) {
      final parent = Directory(p.dirname(root));
      await parent.create(recursive: true);
      final staging = await parent.createTemp('.odin-extract-');
      try {
        for (final rel in dirs) {
          await Directory(p.join(staging.path, rel)).create(recursive: true);
        }
        for (final (zf, rel) in targets) {
          final dest = p.join(staging.path, rel);
          await Directory(p.dirname(dest)).create(recursive: true);
          await writeEntry(zf, dest);
        }
        await staging.rename(root);
      } on Object {
        await _deleteQuietly(staging.path);
        rethrow;
      }
    } else {
      final createdFiles = <String>[];
      final createdDirs = <String>[];

      Future<void> ensureDir(String dirPath) async {
        final normDir = p.normalize(dirPath);
        if (normDir == root || !p.isWithin(root, normDir)) return;
        var cur = root;
        for (final part in p.split(p.relative(normDir, from: root))) {
          cur = p.join(cur, part);
          final type = await FileSystemEntity.type(cur, followLinks: false);
          if (type == FileSystemEntityType.notFound) {
            await Directory(cur).create();
            createdDirs.add(cur);
          } else if (type != FileSystemEntityType.directory) {
            throw ArchiveException(
              'Cannot overwrite non-directory with directory: $cur',
            );
          }
        }
      }

      try {
        for (final rel in dirs) {
          await ensureDir(p.join(root, rel));
        }
        for (final (zf, rel) in targets) {
          final dest = p.join(root, rel);
          await ensureDir(p.dirname(dest));
          final existingType = await FileSystemEntity.type(
            dest,
            followLinks: false,
          );
          if (existingType != FileSystemEntityType.notFound &&
              existingType != FileSystemEntityType.file) {
            throw ArchiveException('Unsafe path in archive: $rel');
          }
          if (existingType == FileSystemEntityType.notFound) {
            createdFiles.add(dest);
          }
          await writeEntry(zf, dest);
        }
      } on Object {
        for (final path in createdFiles) {
          try {
            await File(path).delete();
          } on FileSystemException {
            // Already gone.
          }
        }
        for (final path in createdDirs.reversed) {
          try {
            await Directory(path).delete();
          } on FileSystemException {
            // Non-empty or already gone.
          }
        }
        rethrow;
      }
    }
  } finally {
    await input.close();
  }
}

/// The most an archive may write when extracted: the largest tier.
const maxExtractedBytes = 5 * 1024 * 1024 * 1024;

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

final _unsafeNameChars = RegExp(
  r'[\x00-\x1f\x7f<>:"|?*\u202A-\u202E\u2066-\u2069]',
);
final _windowsReserved = RegExp(
  r'^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\s*\.|$)',
  caseSensitive: false,
);

/// The sender's name reduced to one safe file name.
String safeFileName(String raw) {
  final segments = raw.split(RegExp(r'[/\\]+')).where((s) => s.isNotEmpty);
  if (segments.isEmpty) return 'download';
  var name = segments.last
      .replaceAll(_unsafeNameChars, '_')
      .replaceAll(RegExp(r'[. ]+$'), '');
  if (name.isEmpty || name == '.' || name == '..') return 'download';
  if (_windowsReserved.hasMatch(name)) {
    name = '_$name';
  }
  return _truncateUtf8(name, 200);
}

String _truncateUtf8(String name, int maxBytes) {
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
  var result = '${out.toString().replaceAll(RegExp(r'[. ]+$'), '')}$suffix'
      .replaceAll(RegExp(r'[. ]+$'), '');
  if (result.isEmpty || result == '.' || result == '..') return 'download';
  if (_windowsReserved.hasMatch(result)) {
    result = '_$result';
    if (utf8.encode(result).length > maxBytes) {
      return _truncateUtf8(result, maxBytes);
    }
  }
  return result;
}

/// [path] if it is free, otherwise `name (1).ext`, `name (2).ext`, ...
Future<String> _freePath(String path) async {
  final ext = p.extension(path);
  final stem = path.substring(0, path.length - ext.length);
  var candidate = path;
  for (
    var i = 1;
    await FileSystemEntity.type(candidate, followLinks: false) !=
        FileSystemEntityType.notFound;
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

Duration? _parseRetryAfter(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final seconds = int.tryParse(trimmed);
  if (seconds != null) {
    return seconds <= 0 ? Duration.zero : Duration(seconds: seconds);
  }
  try {
    final at = HttpDate.parse(trimmed);
    final diff = at.difference(DateTime.now().toUtc());
    return diff.isNegative ? Duration.zero : diff;
  } on Object {
    return null;
  }
}

String? _extractErrorMessage(Object? data) {
  if (data is Map) return data['error']?.toString();
  if (data is String && data.isNotEmpty) {
    try {
      final decoded = jsonDecode(data);
      if (decoded is Map) return decoded['error']?.toString();
    } on Object {
      // Non-JSON error body.
    }
  }
  return null;
}

OdinFailure _statusFailure(
  int? statusCode, {
  Object? body,
  String? retryAfterHeader,
}) {
  var message = _extractErrorMessage(body);
  if (statusCode == 401 && message == 'invalid upload token') {
    message = 'The upload expired. Start it again.';
  }
  final reason = switch (statusCode) {
    // 401 is an expired upload token: the upload is gone.
    401 || 404 => OdinFailureReason.notFound,
    400 || 411 => OdinFailureReason.invalidRequest,
    403 => OdinFailureReason.wrongCode,
    413 => OdinFailureReason.tooLarge,
    422 => OdinFailureReason.corrupted,
    429 => OdinFailureReason.rateLimited,
    _ => OdinFailureReason.unknown,
  };
  return OdinFailure(
    reason,
    statusCode: statusCode,
    message: message ?? 'HTTP $statusCode',
    retryAfter: _parseRetryAfter(retryAfterHeader),
  );
}

OdinFailure _httpFailure(Response<Object?> r) => _statusFailure(
  r.statusCode,
  body: r.data,
  retryAfterHeader: r.headers.value(HttpHeaders.retryAfterHeader),
);

String _sanitizeMessage(String message) {
  if (message.contains('Bearer ') || message.contains('Authorization')) {
    return 'Invalid authorization credentials.';
  }
  return message;
}

OdinFailure _failureFrom(Object e, CancelToken? cancelToken) {
  if ((e is DioException && e.type == DioExceptionType.cancel) ||
      (cancelToken?.isCancelled ?? false)) {
    return const OdinFailure(OdinFailureReason.cancelled, message: 'Cancelled');
  }
  if (e is FormatException) {
    return OdinFailure(
      OdinFailureReason.invalidRequest,
      message: _sanitizeMessage('$e'),
    );
  }
  if (e is DioException) {
    final inner = e.error;
    if (inner is FormatException) {
      return OdinFailure(
        OdinFailureReason.invalidRequest,
        message: _sanitizeMessage('$inner'),
      );
    }
    final raw = e.message ?? inner?.toString() ?? e.type.name;
    return OdinFailure(
      OdinFailureReason.unknown,
      message: _sanitizeMessage(raw),
    );
  }
  return OdinFailure(
    OdinFailureReason.unknown,
    message: _sanitizeMessage('$e'),
  );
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
