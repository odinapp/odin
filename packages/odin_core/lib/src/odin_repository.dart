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
    this.extractionFailed = false,
  });

  /// The saved file, or the folder an archive was extracted into.
  final String path;
  final bool extracted;

  /// The download decrypted, but the folder could not be unpacked, so [path]
  /// is the decrypted `.zip` itself. [extracted] is false.
  final bool extractionFailed;
  final FileInfo info;
}

abstract class OdinRepository {
  /// Zips (STORE) several inputs or a folder into a temp file, and makes a
  /// fresh secret and salt. Nothing is sent yet. [cancelToken] stops the
  /// zipping between files.
  Future<Result<UploadJob, OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    int expiryDays = 1,
    Directory? tempDirectory,
    CancelToken? cancelToken,
  });

  /// Starts or resumes [job]. [onJobUpdate] runs after init and after each
  /// part, one call at a time; persist the job there. On `cancelled` or a
  /// network error the job stays resumable; call this again with it.
  ///
  /// Each part is tried up to 5 times with exponential backoff, honoring
  /// `Retry-After` on 429 and 503. A 429 or 503 with `Retry-After` on init is
  /// retried once after that wait.
  ///
  /// [customerId] is the RevenueCat app user id of a subscriber. It goes in
  /// `X-Odin-Customer` on init only, so the server can check the plan. Leave
  /// it null for free users.
  Future<Result<UploadResult, OdinFailure>> runUpload(
    UploadJob job, {
    OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(UploadJob job)? onJobUpdate,
    String? customerId,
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

  /// Saves into [saveDir]. A dropped or cut-short stream resumes by itself
  /// from the last verified chunk a few times. A call after a cancel or a
  /// failure resumes from the `.odin-part` file it left; only a chunk that
  /// fails authentication deletes it.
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

  /// Reports a file to the moderators. [link] (the full share link or code,
  /// key included) is sent only when the reporter opts in.
  Future<Result<void, OdinFailure>> reportFile({
    required String id,
    required ReportReason reason,
    String? details,
    String? contact,
    String? link,
    CancelToken? cancelToken,
  });

  /// The server's config. Short [timeout] for boot-time checks.
  Future<Result<RemoteConfig, OdinFailure>> getConfig({
    Duration timeout = const Duration(seconds: 5),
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
    Duration stallTimeout = const Duration(seconds: 60),
    Future<void> Function(Duration delay)? sleep,
  }) : _config = config,
       _stallTimeout = stallTimeout,
       _sleep = sleep ?? Future<void>.delayed,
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
               receiveTimeout: stallTimeout,
               responseType: ResponseType.plain,
               headers: {'X-App-Version': config.appVersion},
             ),
           );

  final OdinClientConfig _config;
  final bool _ownsDio;
  final Duration _completeRetryWindow;
  final Duration _completeRetryInitialWait;

  /// How long a transfer may go without progress before it fails (and can be
  /// resumed). Without it a half-open connection hangs forever.
  final Duration _stallTimeout;

  /// Waits between retries. Tests pass a fake so nothing really sleeps.
  final Future<void> Function(Duration delay) _sleep;
  final Dio _dio;
  HttpClient? _httpClient;

  static const _parallelParts = 3;
  static const _partAttempts = 5;
  static const _downloadAttempts = 4;

  /// A longer `Retry-After` is not waited out; the failure is returned.
  static const _maxRetryWait = Duration(seconds: 60);
  static final _jitter = Random();

  /// Lower bound used to budget OS socket-buffer drain time on slow uplinks
  /// after the request stream has handed off its last byte.
  static const _minDrainBytesPerSecond = 8 * 1024;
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
    CancelToken? cancelToken,
  }) async {
    try {
      final src = await prepareSource(
        inputPaths,
        tempDirectory: tempDirectory,
        cancelToken: cancelToken,
      );
      final ctSize = ctLen(src.size);
      return Success(
        UploadJob(
          sourcePath: src.path,
          isTempZip: src.isTempZip,
          sourceSize: src.size,
          sourceMtimeMs: src.mtimeMs,
          secret: ShareCode.newWords(),
          salt: _randomBytes(16),
          expiryDays: expiryDays,
          ctSize: ctSize,
          partCount: partCountFor(ctSize),
          manifest: src.manifest,
          fileSummary: src.summary,
          createdAt: DateTime.now(),
        ),
      );
    } on TooManyFilesException catch (e) {
      return Failure(
        OdinFailure(OdinFailureReason.tooManyFiles, message: '$e'),
      );
    } on Object catch (e) {
      final f = _failureFrom(e, cancelToken);
      if (f.reason == OdinFailureReason.cancelled ||
          f.reason == OdinFailureReason.diskFull) {
        return Failure(f);
      }
      if (e is FileSystemException && e.message == 'Input path not found') {
        return const Failure(_sourceMissing);
      }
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
    String? customerId,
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
        if (await _sourceProblem(job) case final problem?) {
          return await _abortSource(job, problem, cancelToken);
        }

        final keys = await V3Keys.derive(job.secret, job.salt);

        if (job.id == null) {
          final wordsId = ShareCode.isWordsSecret(job.secret)
              ? await ShareCode.wordsIdFor(job.secret)
              : null;
          final sealed = _b64(await sealManifest(keys, job.manifest));
          Future<Response<dynamic>> init() => _dio.post<dynamic>(
            OdinEndPoint.uploads,
            data: {
              // A words code's id comes from the words, so the receiver can
              // find the file from them alone. ponytail: a taken id (odds
              // about 1 in 10^9 per upload at a million live files) fails
              // this job; the user sends again and gets new words.
              'id': ?wordsId,
              'ctSize': job.ctSize,
              'expiryDays': job.expiryDays,
              'salt': _b64(job.salt),
              'manifest': sealed,
            },
            // Use `<dynamic>` so Dio preserves `ResponseType.plain` instead of
            // forcing `ResponseType.json` (which Dio does for any non-dynamic,
            // non-String type argument).
            options: Options(
              contentType: Headers.jsonContentType,
              responseType: ResponseType.plain,
              sendTimeout: _dio.options.sendTimeout ?? _stallTimeout,
              receiveTimeout: _dio.options.receiveTimeout ?? _stallTimeout,
              headers: {'X-Odin-Customer': ?customerId},
            ),
            cancelToken: cancelToken,
          );
          var r = await init();
          if (r.statusCode == 429 || r.statusCode == 503) {
            // Busy or rate limited: wait as told, once, before giving up.
            final wait = _httpFailure(r).retryAfter;
            if (wait != null && wait <= _maxRetryWait) {
              if (!await _pause(wait, cancelToken)) {
                return const Failure(_cancelled);
              }
              r = await init();
            }
          }
          if (r.statusCode != 200) return Failure(_httpFailure(r));
          final body = _map(r);
          if (body['partSize'] != partSize ||
              body['partCount'] != job.partCount) {
            final serverId = body['id'];
            final serverOwner = body['ownerSecret'];
            if (serverId is String &&
                serverOwner is String &&
                serverOwner.isNotEmpty) {
              var validId = false;
              try {
                ShareCode(serverId, job.secret);
                validId = true;
              } on Object {
                // Ignore invalid server id instead of sending a bogus DELETE.
              }
              if (validId) {
                await delete(
                  serverId,
                  serverOwner,
                  createdAt: DateTime.now(),
                  cancelToken: cancelToken,
                );
              }
            }
            return const Failure(
              OdinFailure(
                OdinFailureReason.unknown,
                message: 'The server expects a different part layout.',
              ),
            );
          }
          final id = body['id'];
          final ownerSecret = body['ownerSecret'];
          final uploadToken = body['uploadToken'];
          if (id is! String ||
              ownerSecret is! String ||
              ownerSecret.isEmpty ||
              uploadToken is! String ||
              uploadToken.isEmpty) {
            throw const _BadResponse();
          }
          try {
            ShareCode(id, job.secret);
          } on Object {
            throw const _BadResponse();
          }
          if (wordsId != null && id != wordsId) throw const _BadResponse();
          job
            ..id = id
            ..ownerSecret = ownerSecret
            ..uploadToken = uploadToken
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
          final problem = _isSourceFailure(failure)
              ? failure
              : failure.reason == OdinFailureReason.cancelled
              ? null
              : await _sourceProblem(job);
          if (problem != null) {
            return await _abortSource(job, problem, cancelToken);
          }
          return Failure(failure);
        }

        if (await _sourceProblem(job) case final problem?) {
          return await _abortSource(job, problem, cancelToken);
        }
      } else {
        onProgress?.call(job.ctSize, job.ctSize);
      }

      final done = await _complete(job, cancelToken);
      if (done is Failure) return done;
      await updates.catchError((_) {});
      if (job.isTempZip) await deleteTempZip(job.sourcePath);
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

    /// One try at part [n]: null once its etag is saved.
    Future<OdinFailure?> putPart(int n) async {
      if (await _sourceProblem(job) case final problem?) return problem;
      final len = _partLength(job, n);
      final partCancel = CancelToken();
      void cancelPart([Object? reason]) {
        if (!partCancel.isCancelled) partCancel.cancel(reason);
      }

      if (inner.isCancelled) {
        cancelPart(inner.cancelError?.error);
      } else {
        inner.whenCancel.then((e) => cancelPart(e.error));
      }

      var stalled = false;
      var partDone = false;
      Timer? stallTimer;
      void armStallTimer() {
        stallTimer?.cancel();
        if (partDone || partCancel.isCancelled) return;
        stallTimer = Timer(_stallTimeout, () {
          stalled = true;
          cancelPart('upload stalled');
        });
      }

      armStallTimer();
      try {
        final r = await _dio.put<dynamic>(
          OdinEndPoint.part(job.id!, n),
          data: _sliceStream(
            encryptPart(keys, File(job.sourcePath), job.sourceSize, n),
          ),
          options: Options(
            contentType: 'application/octet-stream',
            responseType: ResponseType.plain,
            receiveTimeout: Duration(
              milliseconds: max(
                _stallTimeout.inMilliseconds,
                min(len, 4 * 1024 * 1024) * 1000 ~/ _minDrainBytesPerSecond,
              ),
            ),
            headers: {
              Headers.contentLengthHeader: '$len',
              'Authorization': 'Bearer ${job.uploadToken}',
            },
          ),
          cancelToken: partCancel,
          onSendProgress: (sent, _) {
            if ((cancelToken?.isCancelled ?? false) || partCancel.isCancelled) {
              return;
            }
            if (sent >= len) {
              stallTimer?.cancel();
              stallTimer = null;
            } else {
              armStallTimer();
            }
            inFlight[n] = sent;
            report();
          },
        );
        if (cancelToken?.isCancelled ?? false) return _cancelled;
        if (r.statusCode != 200) {
          if (r.statusCode == 401 || r.statusCode == 404) {
            job.skipNotFoundRetry = true;
          }
          return _httpFailure(r);
        }
        if (await _sourceProblem(job) case final problem?) return problem;
        if (cancelToken?.isCancelled ?? false) return _cancelled;
        final etag = _map(r)['etag'];
        if (etag is! String || etag.isEmpty) throw const _BadResponse();
        job.etags[n] = etag;
        doneBytes += len;
        return null;
      } on Object catch (e) {
        if (stalled && !(cancelToken?.isCancelled ?? false)) {
          return const OdinFailure(
            OdinFailureReason.unknown,
            message: 'The upload timed out.',
          );
        }
        return _failureFrom(e, cancelToken);
      } finally {
        partDone = true;
        stallTimer?.cancel();
        inFlight.remove(n);
        if (!(cancelToken?.isCancelled ?? false)) report();
      }
    }

    Future<void> worker() async {
      while (queue.isNotEmpty &&
          failure == null &&
          !(cancelToken?.isCancelled ?? false)) {
        final n = queue.removeAt(0);
        // A dropped connection or a busy server costs this part a retry, not
        // the whole upload.
        for (var attempt = 1; ; attempt++) {
          final f = await putPart(n);
          if (f == null) {
            await jobChanged();
            break;
          }
          if (inner.isCancelled ||
              attempt >= _partAttempts ||
              !_retryable(f) ||
              !await _backoff(attempt, f.retryAfter, inner)) {
            failure ??= (cancelToken?.isCancelled ?? false) ? _cancelled : f;
            break;
          }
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
      final r = await _dio.post<dynamic>(
        OdinEndPoint.complete(job.id!),
        data: {'parts': parts},
        options: Options(
          contentType: Headers.jsonContentType,
          responseType: ResponseType.plain,
          sendTimeout: _dio.options.sendTimeout ?? _stallTimeout,
          receiveTimeout: _dio.options.receiveTimeout ?? _stallTimeout,
          headers: {'Authorization': 'Bearer ${job.uploadToken}'},
        ),
        cancelToken: cancelToken,
      );
      if (r.statusCode == 200) {
        final DateTime expiresAt;
        try {
          expiresAt = DateTime.parse(_map(r)['expiresAt'] as String);
        } on Object {
          throw const _BadResponse();
        }
        return Success(
          UploadResult(
            code: ShareCode(job.id!, job.secret),
            ownerSecret: job.ownerSecret!,
            expiresAt: expiresAt,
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
      await deleteTempZip(job.sourcePath);
    }
    return result;
  }

  Future<Result<UploadResult, OdinFailure>> _abortSource(
    UploadJob job,
    OdinFailure problem,
    CancelToken? cancelToken,
  ) async {
    await abortUpload(job, cancelToken: cancelToken);
    return Failure(problem);
  }

  /// [_sourceMissing] or [_sourceChanged] when the bytes to send are not the
  /// ones the job was made from; null when they are.
  Future<OdinFailure?> _sourceProblem(UploadJob job) async {
    final stat = await File(job.sourcePath).stat();
    if (stat.type == FileSystemEntityType.notFound) return _sourceMissing;
    if (stat.type != FileSystemEntityType.file ||
        stat.size != job.sourceSize ||
        stat.modified.millisecondsSinceEpoch != job.sourceMtimeMs) {
      return _sourceChanged;
    }
    return null;
  }

  /// Sleeps [delay] through [_sleep]. False if [cancelToken] fires first.
  Future<bool> _pause(Duration delay, CancelToken? cancelToken) async {
    if (cancelToken?.isCancelled ?? false) return false;
    if (cancelToken == null) {
      await _sleep(delay);
      return true;
    }
    return Future.any([
      _sleep(delay).then((_) => !cancelToken.isCancelled),
      cancelToken.whenCancel.then((_) => false),
    ]);
  }

  /// Waits before retry number [attempt] (1-based): 1 s, 2 s, 4 s ... up to
  /// 16 s, minus up to half at random so clients don't retry in step, and
  /// never less than [retryAfter]. False when [retryAfter] is too long to
  /// wait out or [cancelToken] fires.
  Future<bool> _backoff(
    int attempt,
    Duration? retryAfter,
    CancelToken? cancelToken,
  ) {
    if (retryAfter != null && retryAfter > _maxRetryWait) {
      return Future.value(false);
    }
    final base = 1000 << min(attempt - 1, 4);
    var wait = Duration(milliseconds: base - _jitter.nextInt(base ~/ 2 + 1));
    if (retryAfter != null && retryAfter > wait) wait = retryAfter;
    return _pause(wait, cancelToken);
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
    final r = await _dio.get<dynamic>(
      OdinEndPoint.info(code.id),
      options: Options(
        responseType: ResponseType.plain,
        receiveTimeout: _dio.options.receiveTimeout ?? _stallTimeout,
      ),
      cancelToken: cancelToken,
    );
    if (r.statusCode != 200) return Failure(_httpFailure(r));
    final body = _map(r);

    final V3Keys keys;
    final List<int> sealedManifest;
    final int ctSize;
    final DateTime expiresAt;
    try {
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
    // The cap also keeps ctLen() far from integer overflow.
    if (info.size < 0 ||
        info.size > maxExtractedBytes ||
        info.ctSize != ctLen(info.size)) {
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
    final resp = await req.close().timeout(
      _stallTimeout,
      onTimeout: () {
        abortReq();
        throw TimeoutException('The server stopped responding.');
      },
    );
    done = true;
    if (cancelToken?.cancelError case final e?) {
      final s = resp.listen((_) {}, onError: (_) {}, cancelOnError: true);
      await s.cancel().catchError((_) {});
      throw e;
    }

    var respClosed = false;
    StreamSubscription<List<int>>? sub;
    late final StreamController<List<int>> controller;

    void abortResp([Object? error]) {
      if (respClosed) return;
      respClosed = true;
      final active = sub;
      sub = null;
      if (active != null) {
        unawaited(active.cancel().catchError((_) {}));
      } else {
        final s = resp.listen((_) {}, onError: (_) {}, cancelOnError: true);
        unawaited(s.cancel().catchError((_) {}));
      }
      if (!controller.isClosed) {
        if (error != null) controller.addError(error);
        unawaited(controller.close());
      }
    }

    controller = StreamController<List<int>>(
      onListen: () {
        if (respClosed) return;
        sub = resp.listen(
          controller.add,
          onError: (Object error, StackTrace st) {
            if (!controller.isClosed) controller.addError(error, st);
          },
          onDone: () {
            respClosed = true;
            sub = null;
            if (!controller.isClosed) unawaited(controller.close());
          },
        );
      },
      onPause: () => sub?.pause(),
      onResume: () => sub?.resume(),
      onCancel: () {
        respClosed = true;
        final active = sub;
        sub = null;
        return active?.cancel().catchError((_) {});
      },
    );

    cancelToken?.whenCancel.then((e) => abortResp(e));

    return _PayloadStream(
      statusCode: resp.statusCode,
      stream: controller.stream,
      contentRange: resp.headers.value(HttpHeaders.contentRangeHeader),
      retryAfterHeader: resp.headers.value(HttpHeaders.retryAfterHeader),
      abort: () => abortResp(),
      onDone: () => respClosed = true,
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
      // A planted symlink here would get its target truncated and overwritten.
      final partType = await FileSystemEntity.type(
        partFile.path,
        followLinks: false,
      );
      if (partType != FileSystemEntityType.notFound &&
          partType != FileSystemEntityType.file) {
        return const Failure(
          OdinFailure(
            OdinFailureReason.corrupted,
            message: 'The partial download is not a regular file.',
          ),
        );
      }
      for (var attempt = 1; ; attempt++) {
        OdinFailure? f;
        try {
          f = await _receive(
            code.id,
            keys,
            info,
            partFile,
            onProgress: onProgress,
            cancelToken: cancelToken,
          );
        } on Object catch (e) {
          f = _failureFrom(e, cancelToken);
        }
        if (f == null) break;
        // A dropped or cut-short stream resumes from the last verified chunk.
        if (attempt >= _downloadAttempts ||
            !_retryable(f) ||
            !await _backoff(attempt, f.retryAfter, cancelToken)) {
          return Failure((cancelToken?.isCancelled ?? false) ? _cancelled : f);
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
      final outDir = await _freePath(
        p.join(saveDir, dirName),
        isDirectory: true,
      );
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
        // Odin writes STORE zips, so nothing honest expands past the archive.
        await extractZip(partFile.path, outDir, maxBytes: info.size);
      } on Object {
        // Decryption passed, so the bytes are the sender's. Keep them as a
        // .zip rather than lose the download; extractZip left nothing behind.
        final keep = await _freePath(
          p.join(saveDir, safeFileName(_withZipExt(name))),
        );
        if (!p.isWithin(saveRoot, p.normalize(p.absolute(keep)))) {
          await _deleteQuietly(partFile.path);
          return const Failure(
            OdinFailure(
              OdinFailureReason.corrupted,
              message: 'Unsafe archive name in manifest.',
            ),
          );
        }
        await partFile.rename(keep);
        return Success(
          DownloadResult(
            path: keep,
            extracted: false,
            extractionFailed: true,
            info: info,
          ),
        );
      }
      await _deleteQuietly(partFile.path);
      return Success(DownloadResult(path: outDir, extracted: true, info: info));
    } on Object catch (e) {
      // The .odin-part file stays: the next call resumes from it.
      return Failure(_failureFrom(e, cancelToken));
    }
  }

  /// One pass at the payload: resumes [partFile] from its last whole chunk
  /// and appends verified plaintext. Null once every chunk is written. A
  /// chunk that fails authentication deletes [partFile]; any other failure
  /// keeps it for the next pass.
  Future<OdinFailure?> _receive(
    String id,
    V3Keys keys,
    FileInfo info,
    File partFile, {
    required OdinProgress? onProgress,
    required CancelToken? cancelToken,
  }) async {
    final have = await partFile.exists() ? await partFile.length() : 0;
    final chunks = max(1, (info.size + chunkPt - 1) ~/ chunkPt);
    var startChunk = min(have ~/ chunkPt, chunks - 1);

    final deadline = DateTime.now().add(_completeRetryWindow);
    var wait = _completeRetryInitialWait;
    var retriedFull = false;
    late _PayloadStream payload;
    while (true) {
      if (cancelToken?.isCancelled ?? false) return _cancelled;
      final resp = await _openPayloadStream(
        id,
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
        return const OdinFailure(
          OdinFailureReason.corrupted,
          message: 'The server returned an invalid Content-Range.',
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
          return _cancelled;
        }
        wait = Duration(
          microseconds: min(
            wait.inMicroseconds * 2,
            const Duration(seconds: 10).inMicroseconds,
          ),
        );
        continue;
      }
      final errBody = await _readErrorBody(resp, timeout: _stallTimeout);
      return _statusFailure(
        resp.statusCode,
        body: errBody,
        retryAfterHeader: resp.retryAfterHeader,
      );
    }

    var streamDone = false;
    RandomAccessFile? out;
    try {
      out = await partFile.open(mode: FileMode.append);
      await out.truncate(startChunk * chunkPt);
      await out.setPosition(startChunk * chunkPt);

      var received = startChunk * chunkCt;
      var bodyEnded = false;
      final body = payload.stream
          .timeout(_stallTimeout)
          .map((b) {
            if (cancelToken?.cancelError case final e?) throw e;
            received += b.length;
            onProgress?.call(received, info.ctSize);
            return b;
          })
          .transform(
            StreamTransformer<List<int>, List<int>>.fromHandlers(
              handleDone: (sink) {
                bodyEnded = true;
                sink.close();
              },
            ),
          );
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
        // A body that closed cleanly but short is a dropped connection, not
        // tampering: every chunk already written passed its tag.
        if (bodyEnded && received < info.ctSize) {
          return const OdinFailure(
            OdinFailureReason.unknown,
            message: 'The download was cut off.',
          );
        }
        payload.abort();
        try {
          await out.close();
        } finally {
          out = null;
          await _deleteQuietly(partFile.path);
        }
        return OdinFailure(OdinFailureReason.corrupted, message: e.message);
      }
      await out.flush();
      await out.close();
      out = null;
      return null;
    } finally {
      await out?.close().catchError((_) {});
      if (streamDone) {
        payload.onDone();
      } else {
        payload.abort();
      }
    }
  }

  @override
  Future<Result<void, OdinFailure>> reportFile({
    required String id,
    required ReportReason reason,
    String? details,
    String? contact,
    String? link,
    CancelToken? cancelToken,
  }) async {
    String? opt(String? s) => (s == null || s.trim().isEmpty) ? null : s.trim();
    try {
      final r = await _dio.post<Object?>(
        OdinEndPoint.reports,
        data: {
          'id': id,
          'reason': reason.name,
          'details': ?opt(details),
          'contact': ?opt(contact),
          'link': ?opt(link),
        },
        options: Options(contentType: Headers.jsonContentType),
        cancelToken: cancelToken,
      );
      if (r.statusCode == 202) return const Success(null);
      return Failure(_httpFailure(r));
    } on Object catch (e) {
      return Failure(_failureFrom(e, cancelToken));
    }
  }

  @override
  Future<Result<RemoteConfig, OdinFailure>> getConfig({
    Duration timeout = const Duration(seconds: 5),
    CancelToken? cancelToken,
  }) async {
    try {
      final r = await _dio.get<Object?>(
        OdinEndPoint.config,
        options: Options(receiveTimeout: timeout),
        cancelToken: cancelToken,
      );
      if (r.statusCode != 200) return Failure(_httpFailure(r));
      final min = _map(r)['minAppVersion'];
      return Success(RemoteConfig(minAppVersion: min is String ? min : null));
    } on Object catch (e) {
      return Failure(_failureFrom(e, cancelToken));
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
        final r = await _dio.delete<dynamic>(
          OdinEndPoint.upload(id),
          options: Options(
            responseType: ResponseType.plain,
            receiveTimeout: _dio.options.receiveTimeout ?? _stallTimeout,
            headers: {'Authorization': 'Bearer $ownerSecret'},
          ),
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

Stream<List<int>> _sliceStream(
  Stream<List<int>> source, [
  int chunkSize = 65536,
]) async* {
  await for (final chunk in source) {
    if (chunk.length <= chunkSize) {
      yield chunk;
      continue;
    }
    final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
    for (var off = 0; off < bytes.length; off += chunkSize) {
      yield Uint8List.sublistView(
        bytes,
        off,
        min(off + chunkSize, bytes.length),
      );
    }
  }
}

Future<String?> _readErrorBody(
  _PayloadStream payload, {
  Duration timeout = const Duration(seconds: 60),
}) async {
  const limit = 64 * 1024;
  final buf = BytesBuilder(copy: false);
  var completed = false;
  try {
    await for (final chunk in payload.stream.timeout(timeout)) {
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

String _withZipExt(String name) =>
    p.extension(name).toLowerCase() == '.zip' ? name : '$name.zip';

/// Throws unless the zip at [zipPath] holds at most [maxShareEntries] entries.
///
/// It finds the central directory the way `ZipDirectory.read` will and counts
/// its headers without building them, so a forged count, a spoofed EOCD or a
/// stray ZIP64 locator can't make the two disagree. Odin writes no archive
/// comment, so the EOCD must be the file's last 22 bytes.
Future<void> checkZipEntryCount(String zipPath) async {
  final raf = File(zipPath).openSync();
  try {
    final size = raf.lengthSync();
    ArchiveException bad() =>
        ArchiveException('Invalid or truncated zip archive');
    ArchiveException tooMany() =>
        ArchiveException('The archive holds more than $maxShareEntries files');
    ByteData at(int pos, int len) {
      raf.setPositionSync(pos);
      final b = raf.readSync(len);
      if (b.length != len) throw bad();
      return ByteData.sublistView(b);
    }

    if (size < 22) throw bad();
    final eocdAbs = size - 22;
    final eocd = at(eocdAbs, 22);
    // ZipDirectory takes the last signature starting 8 or more bytes before
    // the end, so ours must be the only one there.
    for (var i = 0; i <= 14; i++) {
      if ((eocd.getUint32(i, Endian.little) == 0x06054b50) != (i == 0)) {
        throw bad();
      }
    }
    if (eocd.getUint16(20, Endian.little) != 0) throw bad();
    var count = eocd.getUint16(10, Endian.little);
    var cdSize = eocd.getUint32(12, Endian.little);
    var cdOffset = eocd.getUint32(16, Endian.little);
    // Like ZipDirectory, a locator before the EOCD wins, sentinels or not.
    if (eocdAbs >= 20) {
      final loc = at(eocdAbs - 20, 20);
      if (loc.getUint32(0, Endian.little) == 0x07064b50) {
        final off = loc.getUint64(8, Endian.little);
        if (off < 0 || off > eocdAbs - 20 - 56) throw bad();
        final z = at(off, 56);
        if (z.getUint32(0, Endian.little) != 0x06064b50) throw bad();
        // getUint64 is signed, so a value past 2^63 reads as negative.
        count = z.getUint64(32, Endian.little);
        cdSize = z.getUint64(40, Endian.little);
        cdOffset = z.getUint64(48, Endian.little);
      }
    }
    if (count > maxShareEntries) throw tooMany();
    if (count < 0 ||
        cdOffset < 0 ||
        cdSize < 0 ||
        cdOffset > size ||
        cdSize > size - cdOffset) {
      throw bad();
    }
    // ZipDirectory reads headers until the directory ends or a signature
    // doesn't match; the declared count doesn't stop it.
    var n = 0;
    for (var pos = cdOffset; pos < cdOffset + cdSize;) {
      raf.setPositionSync(pos);
      final h = raf.readSync(46);
      if (h.length < 4) break;
      final hd = ByteData.sublistView(h);
      if (hd.getUint32(0, Endian.little) != 0x02014b50) break;
      if (h.length < 46) throw bad();
      if (++n > maxShareEntries) throw tooMany();
      pos +=
          46 +
          hd.getUint16(28, Endian.little) +
          hd.getUint16(30, Endian.little) +
          hd.getUint16(32, Endian.little);
    }
    if (n != count) throw bad();
  } finally {
    raf.closeSync();
  }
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
  await checkZipEntryCount(zipPath);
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
          zfh.localHeaderOffset < 0 ||
          zfh.compressedSize > zipSize ||
          zfh.localHeaderOffset > zipSize) {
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
      final norm = p.posix.normalize(name);
      if (name.contains('\x00') ||
          name.startsWith('/') ||
          RegExp(r'^[A-Za-z]:/').hasMatch(name) ||
          p.isAbsolute(name) ||
          norm == '.' ||
          norm == '..' ||
          norm.startsWith('../')) {
        throw ArchiveException('Unsafe path in archive: ${zf.filename}');
      }
      // A name legal where it was zipped (`a:b.txt` on Linux, `aux.c` on
      // macOS) is mapped to one every OS can create, instead of failing the
      // whole archive for every recipient. Mapping before the join also keeps
      // a drive-relative `C:x` from re-rooting it on Windows.
      final rel = p.joinAll(norm.split('/').map(_safeSegment));
      if (!p.isWithin(root, p.normalize(p.join(root, rel)))) {
        throw ArchiveException('Unsafe path in archive: ${zf.filename}');
      }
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
        final createdParents = <String>{};
        for (final (_, rel) in targets) {
          final parentRel = p.dirname(rel);
          if (parentRel != '.' &&
              parentRel.isNotEmpty &&
              createdParents.add(parentRel)) {
            await Directory(
              p.join(staging.path, parentRel),
            ).create(recursive: true);
          }
        }
        final nextIndex = <String, int>{};
        for (final (zf, rel) in targets) {
          // Duplicate entries, or names that differ only in case or Unicode
          // normalization on this file system, must not overwrite each other.
          final dest = await _freePath(
            p.join(staging.path, rel),
            nextIndex: nextIndex,
          );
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
      .replaceAll(RegExp(r'[. ]+$'), '');
  if (s.isEmpty) return '_';
  if (_windowsReserved.hasMatch(s)) s = '_$s';
  return _truncateUtf8(s, 200, stripLeadingDots: false, fallback: '_');
}

/// The sender's name reduced to one safe file name.
String safeFileName(String raw) {
  final segments = raw.split(RegExp(r'[/\\]+')).where((s) => s.isNotEmpty);
  if (segments.isEmpty) return 'download';
  // Leading dots go too (as in browsers): a share must not drop `.npmrc` or
  // `.envrc` into the folder it is saved in.
  var name = segments.last
      .replaceAll(_unsafeNameChars, '_')
      .replaceAll(RegExp(r'[. ]+$'), '')
      .replaceAll(RegExp(r'^[\s.]+'), '');
  if (name.isEmpty || name == '.' || name == '..') return 'download';
  if (_windowsReserved.hasMatch(name)) {
    name = '_$name';
  }
  return _truncateUtf8(name, 200);
}

String _truncateUtf8(
  String name,
  int maxBytes, {
  bool stripLeadingDots = true,
  String fallback = 'download',
}) {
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
  var result = '${out.toString().replaceAll(RegExp(r'[. ]+$'), '')}$suffix';
  result = stripLeadingDots
      ? result.replaceAll(RegExp(r'^[\s.]+|[. ]+$'), '')
      : result.replaceAll(RegExp(r'[. ]+$'), '');
  if (result.isEmpty || result == '.' || result == '..') return fallback;
  if (_windowsReserved.hasMatch(result)) {
    result = '_$result';
    if (utf8.encode(result).length > maxBytes) {
      return _truncateUtf8(
        result,
        maxBytes,
        stripLeadingDots: stripLeadingDots,
        fallback: fallback,
      );
    }
  }
  return result;
}

/// [path] if it is free, otherwise `name (1).ext`, `name (2).ext`, ...
Future<String> _freePath(
  String path, {
  bool isDirectory = false,
  Map<String, int>? nextIndex,
}) async {
  if (await FileSystemEntity.type(path, followLinks: false) ==
      FileSystemEntityType.notFound) {
    return path;
  }
  final ext = isDirectory ? '' : p.extension(path);
  final stem = path.substring(0, path.length - ext.length);
  final key = path.toLowerCase();
  var i = nextIndex?[key] ?? 1;
  while (true) {
    final candidate = '$stem ($i)$ext';
    if (await FileSystemEntity.type(candidate, followLinks: false) ==
        FileSystemEntityType.notFound) {
      if (nextIndex != null) nextIndex[key] = i + 1;
      return candidate;
    }
    i++;
  }
}

int _partLength(UploadJob job, int n) =>
    n < job.partCount ? partSize : job.ctSize - (job.partCount - 1) * partSize;

String _b64(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

Uint8List _randomBytes(int n) {
  final r = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

/// A 200 whose body isn't what the worker sends: a captive portal, a proxy,
/// a broken server. Retryable, unlike a request the worker rejected.
final class _BadResponse implements Exception {
  const _BadResponse();

  @override
  String toString() => 'Unexpected response from the server.';
}

Map<String, dynamic> _map(Response<Object?> r) {
  final data = r.data;
  if (data is Map) return data.cast<String, dynamic>();
  if (data is String) {
    try {
      final decoded = jsonDecode(data);
      if (decoded is Map) return decoded.cast<String, dynamic>();
    } on FormatException {
      // Falls through.
    }
  }
  throw const _BadResponse();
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
    426 => OdinFailureReason.updateRequired,
    422 => OdinFailureReason.corrupted,
    429 => OdinFailureReason.rateLimited,
    503 when message == 'billing_unavailable' =>
      OdinFailureReason.billingUnavailable,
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

const _cancelled = OdinFailure(
  OdinFailureReason.cancelled,
  message: 'Cancelled',
);

const _sourceChanged = OdinFailure(
  OdinFailureReason.sourceChanged,
  message: 'The file changed during the upload. Start it again.',
);

const _sourceMissing = OdinFailure(
  OdinFailureReason.sourceMissing,
  message: 'The file is no longer on this device. Choose it again.',
);

bool _isSourceFailure(OdinFailure f) =>
    f.reason == OdinFailureReason.sourceChanged ||
    f.reason == OdinFailureReason.sourceMissing;

/// A dropped connection, a stall, an odd reply, or a busy server: worth
/// another try. A request the server refused, a cancel, or a full disk is not.
bool _retryable(OdinFailure f) => switch (f.statusCode) {
  null => f.reason == OdinFailureReason.unknown,
  408 ||
  429 ||
  500 ||
  502 ||
  503 ||
  504 => f.reason != OdinFailureReason.billingUnavailable,
  _ => false,
};

/// True for "no space left on device": ENOSPC (28) on POSIX, or
/// ERROR_HANDLE_DISK_FULL (39) / ERROR_DISK_FULL (112) on Windows.
bool isDiskFullError(Object e) {
  if (e is! FileSystemException) return false;
  final code = e.osError?.errorCode;
  return Platform.isWindows ? (code == 39 || code == 112) : code == 28;
}

OdinFailure _failureFrom(Object e, CancelToken? cancelToken) {
  if ((e is DioException && e.type == DioExceptionType.cancel) ||
      (cancelToken?.isCancelled ?? false)) {
    return _cancelled;
  }
  if (isDiskFullError(e)) {
    return const OdinFailure(
      OdinFailureReason.diskFull,
      message: 'This device is out of space. Free some up and try again.',
    );
  }
  if (e is _BadResponse || e is TimeoutException) {
    return OdinFailure(OdinFailureReason.unknown, message: '$e');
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
    await (FileSystemEntity.typeSync(path, followLinks: false) ==
            FileSystemEntityType.directory
        ? Directory(path).delete(recursive: true)
        : File(path).delete());
  } on FileSystemException {
    // Already gone.
  }
}
