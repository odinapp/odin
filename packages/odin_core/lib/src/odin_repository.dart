import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:path/path.dart' as p;

import 'crypto_pool.dart';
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
           ) {
    if (_ownsDio) {
      _dio.httpClientAdapter = IOHttpClientAdapter(createHttpClient: _client);
    }
  }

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
  CryptoPool? _cryptoPool;
  bool _closed = false;

  /// Short-lived cache of `_open()` results so `fetchInfo()` followed by
  /// `download()` avoids a duplicate `GET /api/v3/files/:id` + HKDF + manifest
  /// decrypt.
  final _openCache =
      <ShareCode, ({V3Keys keys, FileInfo info, DateTime cachedAt})>{};

  static const _openCacheTtl = Duration(seconds: 60);
  static const _openCacheMaxEntries = 16;

  /// Origins known to return 404/405 for `POST /api/v3/uploads/single`.
  static final _singleUploadUnsupportedOrigins = <String>{};
  static const _maxUnsupportedOrigins = 64;
  static const _maxSingleMetaHeader = 12 * 1024;

  /// Clears the cached single-upload capability probe table (intended for tests).
  static void clearSingleUploadSupportCache() =>
      _singleUploadUnsupportedOrigins.clear();

  static const _partAttempts = 5;
  static const _downloadAttempts = 4;
  static const _progressThrottleMs = 50;
  static const _directSliceBytes = 256 * 1024;

  static int get _maxTransferConcurrency =>
      (Platform.isIOS || Platform.isAndroid) ? 6 : 8;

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
    ..idleTimeout = const Duration(seconds: 30)
    ..maxConnectionsPerHost = 16
    ..autoUncompress = false;

  CryptoPool _pool() => _cryptoPool ??= CryptoPool();

  String _originKey() {
    final u = Uri.parse(_config.baseUrl);
    return '${u.scheme}://${u.host}:${u.port}';
  }

  void _rememberSingleUploadUnsupported() {
    if (!_ownsDio) return;
    final key = _originKey();
    _singleUploadUnsupportedOrigins.remove(key);
    _singleUploadUnsupportedOrigins.add(key);
    if (_singleUploadUnsupportedOrigins.length > _maxUnsupportedOrigins) {
      _singleUploadUnsupportedOrigins.remove(
        _singleUploadUnsupportedOrigins.first,
      );
    }
  }

  /// Initiates a lightweight background request to warm up DNS + TCP + TLS
  /// connections in the shared [HttpClient] pool (for example while Argon2id
  /// runs off-thread).
  Future<void> prewarmConnection() async {
    if (!_ownsDio || _closed) return;
    try {
      final uri = Uri.parse(_config.baseUrl).resolve(OdinEndPoint.config);
      final req = await _client().openUrl('HEAD', uri);
      req.headers.set('X-App-Version', _config.appVersion);
      final resp = await req.close().timeout(_config.connectTimeout);
      await resp.drain<void>();
    } on Object {
      // Best-effort warmup; ignore errors.
    }
  }

  @override
  void close() {
    _closed = true;
    _openCache.clear();
    if (_ownsDio) _dio.close(force: true);
    _httpClient?.close(force: true);
    _httpClient = null;
    final pool = _cryptoPool;
    _cryptoPool = null;
    if (pool != null) {
      unawaited(pool.close());
    }
  }

  @override
  Future<Result<UploadJob, OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    int expiryDays = 1,
    Directory? tempDirectory,
    CancelToken? cancelToken,
  }) async {
    try {
      // Generate the share words and kick off Argon2id off-thread BEFORE
      // stat/zipping so key stretching overlaps with upload preparation.
      final secret = ShareCode.newWords();
      ShareCode.prewarmWords(secret);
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
          secret: secret,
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
      // A single-shot upload that was already completed on the server before
      // the caller crashed needs no network calls to finish.
      if (job.id != null &&
          job.ownerSecret != null &&
          job.completedExpiresAt != null) {
        onProgress?.call(job.ctSize, job.ctSize);
        if (job.isTempZip) await deleteTempZip(job.sourcePath);
        return Success(
          UploadResult(
            code: ShareCode(job.id!, job.secret),
            ownerSecret: job.ownerSecret!,
            expiresAt: job.completedExpiresAt!,
          ),
        );
      }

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

          // Fast path: 1-RTT single-shot upload for <= 8 MiB (1-part) files.
          if (job.partCount == 1 && job.ctSize <= partSize) {
            final metaHeader = _b64(
              utf8.encode(
                jsonEncode({
                  'id': ?wordsId,
                  'ctSize': job.ctSize,
                  'expiryDays': job.expiryDays,
                  'salt': _b64(job.salt),
                  'manifest': sealed,
                }),
              ),
            );
            final singleAllowed =
                metaHeader.length <= _maxSingleMetaHeader &&
                (!_ownsDio ||
                    !_singleUploadUnsupportedOrigins.contains(_originKey()));
            if (singleAllowed) {
              final singleResult = await _trySingleUpload(
                job,
                keys: keys,
                wordsId: wordsId,
                metaHeader: metaHeader,
                customerId: customerId,
                onProgress: onProgress,
                cancelToken: cancelToken,
                jobChanged: jobChanged,
              );
              if (singleResult != null) {
                return singleResult;
              }
            }
          }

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
        await updates.catchError((_) {});
        if (cancelToken?.isCancelled ?? false) {
          return const Failure(_cancelled);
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

  /// Attempts the 1-RTT `POST /api/v3/uploads/single` fast path. Returns `null`
  /// when the server answers 404 or 405 so the caller falls back transparently
  /// to the 3-step multipart upload.
  Future<Result<UploadResult, OdinFailure>?> _trySingleUpload(
    UploadJob job, {
    required V3Keys keys,
    required String? wordsId,
    required String metaHeader,
    required String? customerId,
    required OdinProgress? onProgress,
    required CancelToken? cancelToken,
    required Future<void> Function() jobChanged,
  }) async {
    if (cancelToken?.isCancelled ?? false) return const Failure(_cancelled);

    // Encrypt the single part into a contiguous buffer (<= 8 MiB). For <= 1 MiB
    // (1 chunk) encrypt inline via native C without spawning a CryptoPool
    // isolate; for multi-chunk parts (2..8 MiB), encrypt chunks in parallel.
    final Uint8List ctBytes;
    try {
      if (job.sourceSize <= chunkPt) {
        final builder = BytesBuilder(copy: false);
        await for (final chunk in encryptPart(
          keys,
          File(job.sourcePath),
          job.sourceSize,
          1,
        )) {
          builder.add(chunk);
        }
        ctBytes = builder.takeBytes();
      } else {
        ctBytes = await _pool().encryptFilePart(
          Uint8List.fromList(keys.payload.bytes),
          job.sourcePath,
          job.sourceSize,
          1,
        );
      }
      if (ctBytes.length != job.ctSize) {
        throw StateError('Source file is no longer ${job.sourceSize} bytes.');
      }
    } on Object catch (e) {
      if (await _sourceProblem(job) case final problem?) {
        return await _abortSource(job, problem, cancelToken);
      }
      return Failure(_failureFrom(e, cancelToken));
    }

    if (await _sourceProblem(job) case final problem?) {
      return await _abortSource(job, problem, cancelToken);
    }
    if (cancelToken?.isCancelled ?? false) return const Failure(_cancelled);

    final receiveBudget = Duration(
      milliseconds: max(
        _stallTimeout.inMilliseconds,
        min(job.ctSize, 4 * 1024 * 1024) * 1000 ~/ _minDrainBytesPerSecond,
      ),
    );
    final clock = Stopwatch()..start();
    var lastProgressMs = -_progressThrottleMs;
    var lastProgressBytes = -1;
    void emitProgress(int sent, {bool force = false}) {
      if (onProgress == null) return;
      final nowMs = clock.elapsedMilliseconds;
      if (!force &&
          nowMs - lastProgressMs < _progressThrottleMs &&
          sent - lastProgressBytes < 2 * chunkCt) {
        return;
      }
      lastProgressMs = nowMs;
      lastProgressBytes = sent;
      onProgress(min(sent, job.ctSize), job.ctSize);
    }

    Future<_HttpRawResponse> sendOnce() async {
      if (cancelToken?.cancelError case final e?) throw e;
      emitProgress(0, force: true);
      if (_ownsDio) {
        final uri = Uri.parse(
          _config.baseUrl,
        ).resolve(OdinEndPoint.singleUpload);
        final req = await _client().postUrl(uri);
        var reqDone = false;
        var stalled = false;
        void abortReq() {
          if (reqDone) return;
          reqDone = true;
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

        req.contentLength = job.ctSize;
        req.headers.set('X-Odin-Meta', metaHeader);
        req.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/octet-stream',
        );
        req.headers.set('X-App-Version', _config.appVersion);
        if (customerId != null) {
          req.headers.set('X-Odin-Customer', customerId);
        }

        Timer? stallTimer;
        void armTimer(Duration d) {
          stallTimer?.cancel();
          if (reqDone || (cancelToken?.isCancelled ?? false)) return;
          stallTimer = Timer(d, () {
            stalled = true;
            abortReq();
          });
        }

        armTimer(_stallTimeout);
        try {
          var sent = 0;
          for (var off = 0; off < ctBytes.length; off += _directSliceBytes) {
            if (cancelToken?.isCancelled ?? false) {
              abortReq();
              throw cancelToken!.cancelError!;
            }
            final end = min(off + _directSliceBytes, ctBytes.length);
            req.add(
              off == 0 && end == ctBytes.length
                  ? ctBytes
                  : Uint8List.sublistView(ctBytes, off, end),
            );
            if (end < ctBytes.length) {
              await req.flush();
            }
            sent = end;
            armTimer(_stallTimeout);
            emitProgress(sent);
          }
          armTimer(receiveBudget);
          final resp = await req.close();
          reqDone = true;
          stallTimer?.cancel();
          stallTimer = null;
          if (cancelToken?.isCancelled ?? false) {
            await resp.drain<void>().catchError((_) {});
            throw cancelToken!.cancelError!;
          }
          final body = await _readHttpResponseText(
            resp,
            timeout: _stallTimeout,
          );
          return _HttpRawResponse(
            statusCode: resp.statusCode,
            body: body,
            retryAfterHeader: resp.headers.value(HttpHeaders.retryAfterHeader),
          );
        } on Object {
          if (stalled && !(cancelToken?.isCancelled ?? false)) {
            throw const _UploadStalledException();
          }
          rethrow;
        } finally {
          reqDone = true;
          stallTimer?.cancel();
        }
      }

      // Custom injected Dio path (used by mock-Dio tests).
      final partCancel = CancelToken();
      void cancelPart([Object? reason]) {
        if (!partCancel.isCancelled) partCancel.cancel(reason);
      }

      if (cancelToken?.isCancelled ?? false) {
        cancelPart(cancelToken?.cancelError?.error);
      } else {
        cancelToken?.whenCancel.then((e) => cancelPart(e.error));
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
        final r = await _dio.post<dynamic>(
          OdinEndPoint.singleUpload,
          data: _sliceBytesStream(ctBytes),
          options: Options(
            contentType: 'application/octet-stream',
            responseType: ResponseType.plain,
            receiveTimeout: receiveBudget,
            headers: {
              'X-Odin-Meta': metaHeader,
              Headers.contentLengthHeader: '${job.ctSize}',
              'X-Odin-Customer': ?customerId,
            },
          ),
          cancelToken: partCancel,
          onSendProgress: (sent, _) {
            if ((cancelToken?.isCancelled ?? false) || partCancel.isCancelled) {
              return;
            }
            if (sent >= job.ctSize) {
              stallTimer?.cancel();
              stallTimer = null;
            } else {
              armStallTimer();
            }
            emitProgress(sent);
          },
        );
        return _HttpRawResponse(
          statusCode: r.statusCode ?? 0,
          body: r.data,
          retryAfterHeader: r.headers.value(HttpHeaders.retryAfterHeader),
        );
      } on Object {
        if (stalled && !(cancelToken?.isCancelled ?? false)) {
          throw const _UploadStalledException();
        }
        rethrow;
      } finally {
        partDone = true;
        stallTimer?.cancel();
      }
    }

    try {
      var res = await sendOnce();
      if (res.statusCode == 429 || res.statusCode == 503) {
        final wait = _statusFailure(
          res.statusCode,
          body: res.body,
          retryAfterHeader: res.retryAfterHeader,
        ).retryAfter;
        if (wait != null && wait <= _maxRetryWait) {
          if (!await _pause(wait, cancelToken)) {
            return const Failure(_cancelled);
          }
          res = await sendOnce();
        }
      }
      if (res.statusCode == 404 || res.statusCode == 405) {
        _rememberSingleUploadUnsupported();
        return null;
      }
      if (res.statusCode != 200) {
        return Failure(
          _statusFailure(
            res.statusCode,
            body: res.body,
            retryAfterHeader: res.retryAfterHeader,
          ),
        );
      }

      final body = _decodeJsonMap(res.body);
      final id = body['id'];
      final ownerSecret = body['ownerSecret'];
      final rawExpiresAt = body['expiresAt'];
      if (id is! String ||
          ownerSecret is! String ||
          ownerSecret.isEmpty ||
          rawExpiresAt is! String) {
        throw const _BadResponse();
      }
      final DateTime expiresAt;
      try {
        expiresAt = DateTime.parse(rawExpiresAt);
        ShareCode(id, job.secret);
      } on Object {
        throw const _BadResponse();
      }
      if (wordsId != null && id != wordsId) throw const _BadResponse();

      job
        ..id = id
        ..ownerSecret = ownerSecret
        ..createdAt = DateTime.now()
        ..abortedOnServer = false
        ..skipNotFoundRetry = false
        ..etags[1] = 'single'
        ..completedExpiresAt = expiresAt;
      onProgress?.call(job.ctSize, job.ctSize);
      await jobChanged();
      if (job.isTempZip) await deleteTempZip(job.sourcePath);
      return Success(
        UploadResult(
          code: ShareCode(id, job.secret),
          ownerSecret: ownerSecret,
          expiresAt: expiresAt,
        ),
      );
    } on _UploadStalledException {
      return const Failure(
        OdinFailure(
          OdinFailureReason.unknown,
          message: 'The upload timed out.',
        ),
      );
    } on Object catch (e) {
      return Failure(_failureFrom(e, cancelToken));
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
      return _cancelled;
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
    if (queue.isEmpty) {
      onProgress?.call(job.ctSize, job.ctSize);
      return null;
    }

    final clock = Stopwatch()..start();
    var lastProgressMs = -_progressThrottleMs;
    var lastProgressBytes = -1;
    final inFlight = <int, int>{};
    void report({bool force = false}) {
      if (onProgress == null) return;
      final nowMs = clock.elapsedMilliseconds;
      final total = min(
        doneBytes + inFlight.values.fold<int>(0, (a, b) => a + b),
        job.ctSize,
      );
      if (!force &&
          nowMs - lastProgressMs < _progressThrottleMs &&
          total - lastProgressBytes < 2 * chunkCt) {
        return;
      }
      lastProgressMs = nowMs;
      lastProgressBytes = total;
      onProgress(total, job.ctSize);
    }

    report(force: true);

    // One failure stops the other parts too.
    final inner = CancelToken();
    cancelToken?.whenCancel.then((e) {
      if (!inner.isCancelled) inner.cancel(e.error);
    });
    OdinFailure? failure;

    // Single shared periodic stall watchdog across all in-flight parts.
    final watched = <int, _StallWatch>{};
    final watchdogTick = _stallTimeout < const Duration(seconds: 1)
        ? Duration(milliseconds: max(50, _stallTimeout.inMilliseconds ~/ 4))
        : const Duration(seconds: 1);
    final watchdog = Timer.periodic(watchdogTick, (_) {
      final nowMs = clock.elapsedMilliseconds;
      for (final entry in watched.entries.toList()) {
        final w = entry.value;
        if (nowMs - w.lastActivityMs >= w.timeoutMs) {
          watched.remove(entry.key);
          w.onStall();
        }
      }
    });

    final totalChunks = max(1, (job.sourceSize + chunkPt - 1) ~/ chunkPt);
    final keyBytes = Uint8List.fromList(keys.payload.bytes);

    /// Direct `HttpClient` streaming PUT using the worker's persistent
    /// [RandomAccessFile] and pipelined native AES-GCM via `CryptoPool`.
    Future<OdinFailure?> putPartDirect(int n, RandomAccessFile raf) async {
      final len = _partLength(job, n);
      final receiveBudgetMs = max(
        _stallTimeout.inMilliseconds,
        min(len, 4 * 1024 * 1024) * 1000 ~/ _minDrainBytesPerSecond,
      );
      final startChunk = (n - 1) * partChunks;
      final endChunk = min(n * partChunks, totalChunks);

      HttpClientRequest? req;
      var reqDone = false;
      var stalled = false;
      void abortReq() {
        if (reqDone) return;
        reqDone = true;
        try {
          req?.abort();
        } on Object {
          // Already closed or aborted.
        }
      }

      if (inner.isCancelled) {
        return _cancelled;
      }
      inner.whenCancel.then((_) => abortReq());

      final watch = _StallWatch(
        lastActivityMs: clock.elapsedMilliseconds,
        timeoutMs: _stallTimeout.inMilliseconds,
        onStall: () {
          stalled = true;
          abortReq();
        },
      );
      watched[n] = watch;

      Future<Uint8List>? nextChunkFuture;
      try {
        Future<Uint8List> startEncryptChunk(int chunkIdx) async {
          final offset = chunkIdx * chunkPt;
          final plainLen = min(chunkPt, job.sourceSize - offset);
          final plain = Uint8List(plainLen);
          if (plainLen > 0) {
            await raf.setPosition(offset);
            var got = 0;
            while (got < plainLen) {
              final r = await raf.readInto(plain, got, plainLen);
              if (r <= 0) {
                throw StateError(
                  'Source file is no longer ${job.sourceSize} bytes.',
                );
              }
              got += r;
            }
          }
          return _pool().sealChunk(
            keyBytes,
            plain,
            chunkIdx,
            chunkIdx == totalChunks - 1,
          );
        }

        // Kick off chunk 0 encryption before opening/writing the HTTP request.
        nextChunkFuture = startEncryptChunk(startChunk);
        final uri = Uri.parse(
          _config.baseUrl,
        ).resolve(OdinEndPoint.part(job.id!, n));
        req = await _client().putUrl(uri);
        if (inner.isCancelled) {
          abortReq();
          return _cancelled;
        }
        req.contentLength = len;
        req.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/octet-stream',
        );
        req.headers.set(
          HttpHeaders.authorizationHeader,
          'Bearer ${job.uploadToken}',
        );
        req.headers.set('X-App-Version', _config.appVersion);

        var sent = 0;
        for (var c = startChunk; c < endChunk; c++) {
          final currentFuture = nextChunkFuture!;
          nextChunkFuture = null;
          final ct = await currentFuture;
          // Overlap encrypting chunk c+1 on a worker isolate while chunk c
          // streams into the TCP socket.
          if (c + 1 < endChunk && !inner.isCancelled && !stalled) {
            nextChunkFuture = startEncryptChunk(c + 1);
          }

          for (var off = 0; off < ct.length; off += _directSliceBytes) {
            if (inner.isCancelled || stalled) {
              abortReq();
              if (stalled && !(cancelToken?.isCancelled ?? false)) {
                return const OdinFailure(
                  OdinFailureReason.unknown,
                  message: 'The upload timed out.',
                );
              }
              return _cancelled;
            }
            final end = min(off + _directSliceBytes, ct.length);
            req.add(
              off == 0 && end == ct.length
                  ? ct
                  : Uint8List.sublistView(ct, off, end),
            );
            if (end < ct.length || c + 1 < endChunk) {
              await req.flush();
            }
            sent += end - off;
            inFlight[n] = sent;
            watch.lastActivityMs = clock.elapsedMilliseconds;
            report();
          }
        }

        // All bytes handed off; switch watchdog budget to response drain time.
        watch
          ..lastActivityMs = clock.elapsedMilliseconds
          ..timeoutMs = receiveBudgetMs;
        final resp = await req.close();
        reqDone = true;
        watched.remove(n);

        if (cancelToken?.isCancelled ?? false) {
          await resp.drain<void>().catchError((_) {});
          return _cancelled;
        }
        final bodyText = await _readHttpResponseText(
          resp,
          timeout: _stallTimeout,
        );
        if (cancelToken?.isCancelled ?? false) return _cancelled;
        if (resp.statusCode != 200) {
          if (resp.statusCode == 401 || resp.statusCode == 404) {
            job.skipNotFoundRetry = true;
          }
          return _statusFailure(
            resp.statusCode,
            body: bodyText,
            retryAfterHeader: resp.headers.value(HttpHeaders.retryAfterHeader),
          );
        }
        final etag = _decodeJsonMap(bodyText)['etag'];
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
        reqDone = true;
        watched.remove(n);
        if (nextChunkFuture != null) {
          unawaited(nextChunkFuture.catchError((_) => Uint8List(0)));
        }
        inFlight.remove(n);
        if (!(cancelToken?.isCancelled ?? false)) report();
      }
    }

    /// Dio fallback path for custom injected `Dio` instances (unit tests).
    Future<OdinFailure?> putPartDio(int n) async {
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
      final watch = _StallWatch(
        lastActivityMs: clock.elapsedMilliseconds,
        timeoutMs: _stallTimeout.inMilliseconds,
        onStall: () {
          stalled = true;
          cancelPart('upload stalled');
        },
      );
      watched[n] = watch;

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
              watched.remove(n);
            } else {
              watch.lastActivityMs = clock.elapsedMilliseconds;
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
        watched.remove(n);
        inFlight.remove(n);
        if (!(cancelToken?.isCancelled ?? false)) report();
      }
    }

    Future<void> worker() async {
      RandomAccessFile? raf;
      if (_ownsDio) {
        try {
          raf = await File(job.sourcePath).open();
          if (await raf.length() != job.sourceSize) {
            failure ??= _sourceChanged;
            if (!inner.isCancelled) inner.cancel();
            return;
          }
        } on Object catch (e) {
          failure ??= await _sourceProblem(job) ?? _failureFrom(e, cancelToken);
          if (!inner.isCancelled) inner.cancel();
          return;
        }
      }
      try {
        while (queue.isNotEmpty &&
            failure == null &&
            !(cancelToken?.isCancelled ?? false)) {
          final n = queue.removeAt(0);
          // A dropped connection or a busy server costs this part a retry, not
          // the whole upload.
          for (var attempt = 1; ; attempt++) {
            final f = raf != null
                ? await putPartDirect(n, raf)
                : await putPartDio(n);
            if (f == null) {
              unawaited(jobChanged());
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
      } finally {
        await raf?.close().catchError((_) {});
      }
    }

    final workerCount = min(queue.length, _maxTransferConcurrency);
    try {
      await Future.wait([for (var i = 0; i < workerCount; i++) worker()]);
    } finally {
      watchdog.cancel();
    }
    if (failure == null && (cancelToken?.isCancelled ?? false)) {
      return _cancelled;
    }
    if (failure == null) {
      report(force: true);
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
    final cached = _openCache[code];
    if (cached != null) {
      final now = DateTime.now();
      if (now.difference(cached.cachedAt) < _openCacheTtl &&
          cached.info.expiresAt.isAfter(now.toUtc())) {
        // Refresh LRU order.
        _openCache.remove(code);
        _openCache[code] = cached;
        return Success((cached.keys, cached.info));
      }
      _openCache.remove(code);
    }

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
    _openCache.remove(code);
    _openCache[code] = (keys: keys, info: info, cachedAt: DateTime.now());
    if (_openCache.length > _openCacheMaxEntries) {
      _openCache.remove(_openCache.keys.first);
    }
    return Success((keys, info));
  }

  Future<_PayloadStream> _openPayloadStream(
    String id, {
    int? rangeStart,
    int? rangeEnd,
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
    if (rangeStart != null && rangeEnd != null) {
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$rangeStart-$rangeEnd');
    } else if (rangeStart != null && rangeStart > 0) {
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
    File? mapFile;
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
      mapFile = File('${partFile.path}.map');
      if (!p.isWithin(saveRoot, p.normalize(p.absolute(partFile.path))) ||
          !p.isWithin(saveRoot, p.normalize(p.absolute(mapFile.path)))) {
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
      final mapType = await FileSystemEntity.type(
        mapFile.path,
        followLinks: false,
      );
      if (mapType != FileSystemEntityType.notFound &&
          mapType != FileSystemEntityType.file) {
        return const Failure(
          OdinFailure(
            OdinFailureReason.corrupted,
            message: 'The partial download map is not a regular file.',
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
            mapFile,
            onProgress: onProgress,
            cancelToken: cancelToken,
          );
        } on Object catch (e) {
          f = _failureFrom(e, cancelToken);
        }
        if (f == null) break;
        if (f.reason == OdinFailureReason.notFound ||
            f.reason == OdinFailureReason.wrongCode ||
            f.reason == OdinFailureReason.corrupted) {
          _openCache.remove(code);
        }
        // A dropped or cut-short stream resumes from the last verified chunk.
        if (attempt >= _downloadAttempts ||
            !_retryable(f) ||
            !await _backoff(attempt, f.retryAfter, cancelToken)) {
          return Failure((cancelToken?.isCancelled ?? false) ? _cancelled : f);
        }
      }
      await _deleteQuietly(mapFile.path);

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
      // The .odin-part (and .map) stay: the next call resumes from them.
      return Failure(_failureFrom(e, cancelToken));
    }
  }

  /// One pass at the payload: chooses parallel chunk-aligned range streams for
  /// large remaining payloads (>= 16 MiB, minimum 8 MiB per stream) or a
  /// pipelined single stream for smaller payloads. Null once every chunk is
  /// verified and written. A chunk that fails authentication deletes both
  /// [partFile] and [mapFile].
  Future<OdinFailure?> _receive(
    String id,
    V3Keys keys,
    FileInfo info,
    File partFile,
    File mapFile, {
    required OdinProgress? onProgress,
    required CancelToken? cancelToken,
  }) async {
    final chunks = max(1, (info.size + chunkPt - 1) ~/ chunkPt);
    final bitmap = await _ChunkBitmap.load(
      mapFile: mapFile,
      partFile: partFile,
      totalChunks: chunks,
      plainSize: info.size,
      ctSize: info.ctSize,
    );
    if (bitmap.isComplete) {
      await _deleteQuietly(mapFile.path);
      onProgress?.call(info.ctSize, info.ctSize);
      return null;
    }

    final remainingChunks = chunks - bitmap.completedCount;
    final parallelStreams = min(
      _maxTransferConcurrency,
      remainingChunks ~/ partChunks,
    );
    final hasGaps = !bitmap.isPrefixContiguous;
    if (parallelStreams >= 2 || hasGaps) {
      return _receiveParallel(
        id,
        keys,
        info,
        partFile,
        mapFile,
        bitmap: bitmap,
        targetStreams: max(parallelStreams, 1),
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
    }

    return _receiveSingleStream(
      id,
      keys,
      info,
      partFile,
      mapFile,
      startChunk: bitmap.prefixCompletedChunks,
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
  }

  /// Single-stream payload download (<= 15 MiB remaining, or fallback when the
  /// server ignores Range headers). Decryption is pipelined in native C off
  /// the main isolate via `CryptoPool` for multi-chunk payloads.
  Future<OdinFailure?> _receiveSingleStream(
    String id,
    V3Keys keys,
    FileInfo info,
    File partFile,
    File mapFile, {
    required int startChunk,
    required OdinProgress? onProgress,
    required CancelToken? cancelToken,
  }) async {
    var effectiveStart = startChunk;
    final deadline = DateTime.now().add(_completeRetryWindow);
    var wait = _completeRetryInitialWait;
    var retriedFull = false;
    late _PayloadStream payload;
    while (true) {
      if (cancelToken?.isCancelled ?? false) return _cancelled;
      final resp = await _openPayloadStream(
        id,
        rangeStart: effectiveStart > 0 ? effectiveStart * chunkCt : null,
        cancelToken: cancelToken,
      );
      if (resp.statusCode == 200) {
        effectiveStart = 0; // The server returned the full payload.
        payload = resp;
        break;
      }
      if (resp.statusCode == 206 && effectiveStart > 0) {
        final expected =
            'bytes ${effectiveStart * chunkCt}-${info.ctSize - 1}/${info.ctSize}';
        if (resp.contentRange?.trim() == expected) {
          payload = resp;
          break;
        }
        await _discardPayload(resp);
        if (!retriedFull) {
          retriedFull = true;
          effectiveStart = 0;
          continue;
        }
        return const OdinFailure(
          OdinFailureReason.corrupted,
          message: 'The server returned an invalid Content-Range.',
        );
      }
      if (resp.statusCode == 416 && effectiveStart > 0 && !retriedFull) {
        await _discardPayload(resp);
        retriedFull = true;
        effectiveStart = 0;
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

    return _consumeSingleStream(
      keys,
      info,
      partFile,
      mapFile,
      payload: payload,
      startChunk: effectiveStart,
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
  }

  Future<OdinFailure?> _consumeSingleStream(
    V3Keys keys,
    FileInfo info,
    File partFile,
    File mapFile, {
    required _PayloadStream payload,
    required int startChunk,
    required OdinProgress? onProgress,
    required CancelToken? cancelToken,
  }) async {
    final chunks = max(1, (info.size + chunkPt - 1) ~/ chunkPt);
    final keyBytes = Uint8List.fromList(keys.payload.bytes);
    final usePool = chunks > 1;
    final clock = Stopwatch()..start();
    var lastProgressMs = -_progressThrottleMs;
    var lastProgressBytes = -1;
    var writtenCt = startChunk * chunkCt;
    var emittedFirstBytes = false;

    void emitProgress(int bytes, {bool force = false}) {
      if (onProgress == null) return;
      final nowMs = clock.elapsedMilliseconds;
      final clamped = min(bytes, info.ctSize);
      if (!force &&
          nowMs - lastProgressMs < _progressThrottleMs &&
          clamped - lastProgressBytes < 2 * chunkCt) {
        return;
      }
      lastProgressMs = nowMs;
      lastProgressBytes = clamped;
      onProgress(clamped, info.ctSize);
    }

    var streamDone = false;
    RandomAccessFile? out;
    try {
      out = await partFile.open(mode: FileMode.append);
      await out.truncate(startChunk * chunkPt);
      await out.setPosition(startChunk * chunkPt);

      try {
        await _streamRangeToFile(
          keys: keys,
          keyBytes: keyBytes,
          payload: payload,
          out: out,
          ctSize: info.ctSize,
          plainSize: info.size,
          startChunk: startChunk,
          endChunk: chunks,
          usePool: usePool,
          maxInFlight: usePool ? _pool().workerCount : 1,
          cancelToken: cancelToken,
          onFirstBytes: (firstTotal) {
            if (!emittedFirstBytes && writtenCt == startChunk * chunkCt) {
              emittedFirstBytes = true;
              emitProgress(startChunk * chunkCt + firstTotal, force: true);
            }
          },
          onChunkWritten: (_, chunkBytes) {
            writtenCt += chunkBytes;
            emitProgress(writtenCt);
          },
        );
        streamDone = true;
      } on _TruncatedStreamException {
        return const OdinFailure(
          OdinFailureReason.unknown,
          message: 'The download was cut off.',
        );
      } on V3AuthException catch (e) {
        payload.abort();
        try {
          await out.close();
        } finally {
          out = null;
          await _deleteQuietly(partFile.path);
          await _deleteQuietly(mapFile.path);
        }
        return OdinFailure(OdinFailureReason.corrupted, message: e.message);
      }
      await out.flush();
      await out.close();
      out = null;
      await _deleteQuietly(mapFile.path);
      emitProgress(info.ctSize, force: true);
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

  /// Parallel chunk-aligned range download. Splits missing chunks across up to
  /// `6` (mobile) / `8` (desktop) concurrent `Range` streams, overlapping HTTP
  /// reads with multi-core native decryption in `CryptoPool` and tracking
  /// completed chunks in [mapFile].
  Future<OdinFailure?> _receiveParallel(
    String id,
    V3Keys keys,
    FileInfo info,
    File partFile,
    File mapFile, {
    required _ChunkBitmap bitmap,
    required int targetStreams,
    required OdinProgress? onProgress,
    required CancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled ?? false) return _cancelled;

    final chunks = max(1, (info.size + chunkPt - 1) ~/ chunkPt);
    final keyBytes = Uint8List.fromList(keys.payload.bytes);
    final workRanges = _partitionMissingRanges(
      bitmap.missingRuns(),
      targetStreams: targetStreams,
    );
    if (workRanges.isEmpty) {
      await _deleteQuietly(mapFile.path);
      onProgress?.call(info.ctSize, info.ctSize);
      return null;
    }

    // Ensure partFile exists without truncating previously verified chunks.
    await (await partFile.open(mode: FileMode.append)).close();

    final clock = Stopwatch()..start();
    var lastProgressMs = -_progressThrottleMs;
    var lastProgressBytes = -1;
    var completedCt = bitmap.completedCtBytes;
    var bitmapDirty = false;
    var bitmapSaving = Future<void>.value();

    void emitProgress({bool force = false}) {
      if (onProgress == null) return;
      final nowMs = clock.elapsedMilliseconds;
      final clamped = min(completedCt, info.ctSize);
      if (!force &&
          nowMs - lastProgressMs < _progressThrottleMs &&
          clamped - lastProgressBytes < 2 * chunkCt) {
        return;
      }
      lastProgressMs = nowMs;
      lastProgressBytes = clamped;
      onProgress(clamped, info.ctSize);
    }

    Future<void> flushBitmap() {
      if (!bitmapDirty) return bitmapSaving;
      bitmapDirty = false;
      final snapshot = bitmap.encode();
      bitmapSaving = bitmapSaving
          .catchError((_) {})
          .then((_) async {
            await mapFile.writeAsBytes(snapshot, flush: true);
          })
          .catchError((_) {});
      return bitmapSaving;
    }

    final flushTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (bitmapDirty) unawaited(flushBitmap());
    });

    final inner = CancelToken();
    cancelToken?.whenCancel.then((e) {
      if (!inner.isCancelled) inner.cancel(e.error);
    });

    OdinFailure? failure;
    var authFailed = false;
    _PayloadStream? fallback200Stream;
    CancelToken? fallbackOwnerCancel;
    var fallbackNeededWithoutStream = false;

    Future<void> rangeWorker(int startChunk, int endChunk) async {
      final workerCancel = CancelToken();
      void cancelWorker([Object? reason]) {
        if (!workerCancel.isCancelled) workerCancel.cancel(reason);
      }

      if (cancelToken?.isCancelled ?? false) {
        cancelWorker(cancelToken?.cancelError?.error);
      } else {
        cancelToken?.whenCancel.then((e) => cancelWorker(e.error));
      }
      if (inner.isCancelled) {
        cancelWorker(inner.cancelError?.error);
      } else {
        inner.whenCancel.then((e) {
          if (!identical(workerCancel, fallbackOwnerCancel)) {
            cancelWorker(e.error);
          }
        });
      }

      final startByte = startChunk * chunkCt;
      final endByte = endChunk == chunks
          ? info.ctSize - 1
          : endChunk * chunkCt - 1;
      final expectedRange = 'bytes $startByte-$endByte/${info.ctSize}';

      final deadline = DateTime.now().add(_completeRetryWindow);
      var wait = _completeRetryInitialWait;
      _PayloadStream? payload;
      while (true) {
        if (workerCancel.isCancelled ||
            inner.isCancelled ||
            (cancelToken?.isCancelled ?? false)) {
          return;
        }
        final resp = await _openPayloadStream(
          id,
          rangeStart: startByte,
          rangeEnd: endByte,
          cancelToken: workerCancel,
        );
        if (resp.statusCode == 200) {
          // Server ignored Range: keep this stream if we're first to claim
          // single-stream fallback, and abort all other range workers.
          if (fallback200Stream == null &&
              !fallbackNeededWithoutStream &&
              failure == null &&
              !(cancelToken?.isCancelled ?? false)) {
            fallbackOwnerCancel = workerCancel;
            fallback200Stream = resp;
            if (!inner.isCancelled) inner.cancel('fallback_200');
          } else {
            await _discardPayload(resp);
          }
          return;
        }
        if (resp.statusCode == 206) {
          if (resp.contentRange?.trim() == expectedRange) {
            payload = resp;
            break;
          }
          await _discardPayload(resp);
          // Bad Content-Range: fall back cleanly to single-stream download.
          if (fallback200Stream == null && !fallbackNeededWithoutStream) {
            fallbackNeededWithoutStream = true;
            if (!inner.isCancelled) inner.cancel('fallback_bad_range');
          }
          return;
        }
        if (resp.statusCode == 416) {
          await _discardPayload(resp);
          if (fallback200Stream == null && !fallbackNeededWithoutStream) {
            fallbackNeededWithoutStream = true;
            if (!inner.isCancelled) inner.cancel('fallback_416');
          }
          return;
        }
        if (resp.statusCode == 404 && DateTime.now().isBefore(deadline)) {
          await _discardPayload(resp);
          final remaining = deadline.difference(DateTime.now());
          final sleep = wait < remaining ? wait : remaining;
          if (sleep > Duration.zero &&
              !await _delayOrCancel(sleep, workerCancel)) {
            return;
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
        failure ??= _statusFailure(
          resp.statusCode,
          body: errBody,
          retryAfterHeader: resp.retryAfterHeader,
        );
        if (!inner.isCancelled) inner.cancel();
        return;
      }

      var streamDone = false;
      RandomAccessFile? out;
      try {
        out = await partFile.open(mode: FileMode.append);
        await _streamRangeToFile(
          keys: keys,
          keyBytes: keyBytes,
          payload: payload,
          out: out,
          ctSize: info.ctSize,
          plainSize: info.size,
          startChunk: startChunk,
          endChunk: endChunk,
          usePool: true,
          maxInFlight: 2,
          cancelToken: workerCancel,
          onChunkWritten: (chunkIdx, chunkBytes) {
            if (bitmap.markDone(chunkIdx)) {
              completedCt += chunkBytes;
              bitmapDirty = true;
            }
            emitProgress();
          },
        );
        streamDone = true;
        await out.flush();
      } on _TruncatedStreamException {
        failure ??= const OdinFailure(
          OdinFailureReason.unknown,
          message: 'The download was cut off.',
        );
        if (!inner.isCancelled) inner.cancel();
      } on V3AuthException catch (e) {
        authFailed = true;
        failure = OdinFailure(OdinFailureReason.corrupted, message: e.message);
        payload.abort();
        if (!inner.isCancelled) inner.cancel();
      } on Object catch (e) {
        if (fallback200Stream == null && !fallbackNeededWithoutStream) {
          failure ??= _failureFrom(e, cancelToken);
          if (!inner.isCancelled) inner.cancel();
        }
      } finally {
        await out?.close().catchError((_) {});
        if (streamDone) {
          payload.onDone();
        } else {
          payload.abort();
        }
      }
    }

    try {
      await Future.wait([
        for (final (s, e) in workRanges)
          rangeWorker(s, e).catchError((Object err) {
            if (fallback200Stream == null && !fallbackNeededWithoutStream) {
              failure ??= _failureFrom(err, cancelToken);
              if (!inner.isCancelled) inner.cancel();
            }
          }),
      ]);
    } finally {
      flushTimer.cancel();
      await bitmapSaving.catchError((_) {});
    }

    // If the server ignored Range and returned 200, reuse that stream directly!
    if (fallback200Stream != null) {
      await _deleteQuietly(mapFile.path);
      return _consumeSingleStream(
        keys,
        info,
        partFile,
        mapFile,
        payload: fallback200Stream!,
        startChunk: 0,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
    }
    if (fallbackNeededWithoutStream) {
      await _deleteQuietly(mapFile.path);
      return _receiveSingleStream(
        id,
        keys,
        info,
        partFile,
        mapFile,
        startChunk: 0,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
    }

    if (authFailed) {
      await _deleteQuietly(partFile.path);
      await _deleteQuietly(mapFile.path);
      return failure ??
          const OdinFailure(
            OdinFailureReason.corrupted,
            message: 'Payload authentication failed.',
          );
    }

    if (failure != null || (cancelToken?.isCancelled ?? false)) {
      if (bitmap.completedCount > 0) {
        bitmapDirty = true;
        await flushBitmap();
      }
      return (cancelToken?.isCancelled ?? false) ? _cancelled : failure;
    }

    if (!bitmap.isComplete) {
      bitmapDirty = true;
      await flushBitmap();
      return const OdinFailure(
        OdinFailureReason.unknown,
        message: 'The download was cut off.',
      );
    }

    // All chunks verified and written. Remove sidecar map and ensure exact size.
    await _deleteQuietly(mapFile.path);
    final finalRaf = await partFile.open(mode: FileMode.append);
    try {
      if (await finalRaf.length() != info.size) {
        await finalRaf.truncate(info.size);
      }
      await finalRaf.flush();
    } finally {
      await finalRaf.close();
    }
    emitProgress(force: true);
    return null;
  }

  /// Streams ciphertext chunks for `[startChunk, endChunk)` from [payload],
  /// overlapping network reads with multi-core native decryption (`CryptoPool`)
  /// and writing verified plaintext to [out] at `chunkIndex * chunkPt`.
  Future<void> _streamRangeToFile({
    required V3Keys keys,
    required Uint8List keyBytes,
    required _PayloadStream payload,
    required RandomAccessFile out,
    required int ctSize,
    required int plainSize,
    required int startChunk,
    required int endChunk,
    required bool usePool,
    required int maxInFlight,
    required CancelToken? cancelToken,
    void Function(int firstTotalBytes)? onFirstBytes,
    required void Function(int chunkIndex, int chunkCtBytes) onChunkWritten,
  }) async {
    if (plainSize < 0 || ctSize != ctLen(plainSize)) {
      throw const V3AuthException(
        'ciphertext size does not match the manifest',
      );
    }
    final totalChunks = max(1, (plainSize + chunkPt - 1) ~/ chunkPt);
    final lastLen = ctSize - (totalChunks - 1) * chunkCt;
    final pending = Queue<(int, int, Future<(Uint8List?, Object?)>)>();

    var readerDone = false;
    var writerAborted = false;
    var nextChunk = startChunk;
    V3AuthException? authError;
    Object? readError;
    Object? writeError;
    Completer<void>? writerWake;
    Completer<void>? slotFreed;

    void wakeWriter() {
      final w = writerWake;
      writerWake = null;
      if (w != null && !w.isCompleted) w.complete();
    }

    void wakeReader() {
      final s = slotFreed;
      slotFreed = null;
      if (s != null && !s.isCompleted) s.complete();
    }

    cancelToken?.whenCancel.then((_) {
      writerAborted = true;
      wakeReader();
      wakeWriter();
    });

    Future<void> reader() async {
      final iter = StreamIterator<List<int>>(
        payload.stream.timeout(_stallTimeout),
      );
      var chunkSize = nextChunk == totalChunks - 1 ? lastLen : chunkCt;
      var buf = Uint8List(chunkSize);
      var fill = 0;
      var readTotal = 0;
      try {
        while (!writerAborted && !(cancelToken?.isCancelled ?? false)) {
          final hasNext = await iter.moveNext();
          if (!hasNext) break;
          if (writerAborted || (cancelToken?.isCancelled ?? false)) break;
          final piece = iter.current;
          if (piece.isEmpty) continue;
          readTotal += piece.length;
          onFirstBytes?.call(readTotal);

          var at = 0;
          while (at < piece.length) {
            if (nextChunk >= endChunk) {
              authError ??= const V3AuthException(
                'trailing bytes after the final chunk',
              );
              payload.abort();
              return;
            }
            final want = chunkSize - fill;
            final take = min(want, piece.length - at);
            buf.setRange(fill, fill + take, piece, at);
            fill += take;
            at += take;
            if (take == want) {
              while (pending.length >= maxInFlight &&
                  !writerAborted &&
                  !(cancelToken?.isCancelled ?? false)) {
                slotFreed ??= Completer<void>();
                await slotFreed!.future;
              }
              if (writerAborted || (cancelToken?.isCancelled ?? false)) return;
              final chunkIdx = nextChunk;
              final isLast = chunkIdx == totalChunks - 1;
              final completedBuf = buf;
              final completedLen = chunkSize;
              // Catch errors into a value tuple immediately so a chunk that
              // fails auth before writer awaits it never becomes an unhandled
              // zone error.
              final rawFuture = usePool
                  ? _pool().openChunk(keyBytes, completedBuf, chunkIdx, isLast)
                  : openChunk(keys, completedBuf, chunkIdx, isLast);
              final safeFuture = rawFuture.then<(Uint8List?, Object?)>(
                (plain) => (plain, null),
                onError: (Object err) => (null, err),
              );
              pending.add((chunkIdx, completedLen, safeFuture));
              wakeWriter();

              nextChunk++;
              fill = 0;
              if (nextChunk < endChunk) {
                chunkSize = nextChunk == totalChunks - 1 ? lastLen : chunkCt;
                buf = Uint8List(chunkSize);
              }
            }
          }
        }
      } on Object catch (e) {
        if (!writerAborted && authError == null) {
          readError = e;
        }
      } finally {
        readerDone = true;
        wakeWriter();
        await iter.cancel().catchError((_) {});
      }
    }

    Future<void> writer() async {
      try {
        while (true) {
          if (authError != null ||
              writeError != null ||
              (cancelToken?.isCancelled ?? false)) {
            break;
          }
          if (pending.isEmpty) {
            if (readerDone) break;
            writerWake ??= Completer<void>();
            await writerWake!.future;
            continue;
          }
          final (chunkIdx, chunkCtLen, future) = pending.removeFirst();
          wakeReader();
          final (plain, err) = await future;
          if (err != null) {
            if (err is V3AuthException) {
              authError ??= err;
            } else {
              writeError ??= err;
            }
            writerAborted = true;
            payload.abort();
            wakeReader();
            break;
          }
          if (cancelToken?.isCancelled ?? false) {
            writerAborted = true;
            payload.abort();
            wakeReader();
            break;
          }
          await out.setPosition(chunkIdx * chunkPt);
          await out.writeFrom(plain!);
          onChunkWritten(chunkIdx, chunkCtLen);
        }
      } on Object catch (e) {
        writeError ??= e;
        writerAborted = true;
        payload.abort();
      } finally {
        writerAborted = true;
        wakeReader();
      }
    }

    try {
      await Future.wait([reader(), writer()]);
    } finally {
      pending.clear();
    }

    if (cancelToken?.cancelError case final ce?) throw ce;
    if (authError != null) throw authError!;
    if (writeError != null) throw writeError!;
    if (readError != null) throw readError!;
    if (nextChunk != endChunk) throw const _TruncatedStreamException();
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
        if (r.statusCode == 204) {
          _openCache.removeWhere((code, _) => code.id == id);
          return const Success(null);
        }
        if (r.statusCode != 404) return Failure(_httpFailure(r));
        // A 404 on a fresh upload may be KV lag, not "already gone".
        final remaining = _completeRetryWindow - elapsed.elapsed;
        if (!fresh || remaining <= Duration.zero) {
          _openCache.removeWhere((code, _) => code.id == id);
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

final class _HttpRawResponse {
  const _HttpRawResponse({
    required this.statusCode,
    required this.body,
    required this.retryAfterHeader,
  });

  final int statusCode;
  final Object? body;
  final String? retryAfterHeader;
}

final class _StallWatch {
  _StallWatch({
    required this.lastActivityMs,
    required this.timeoutMs,
    required this.onStall,
  });

  int lastActivityMs;
  int timeoutMs;
  final void Function() onStall;
}

final class _UploadStalledException implements Exception {
  const _UploadStalledException();
}

final class _TruncatedStreamException implements Exception {
  const _TruncatedStreamException();
}

/// Compact sidecar bitmap (`<partFile>.map`) recording which 1 MiB chunks have
/// passed AEAD authentication and been written to the `.odin-part` file.
///
/// Format (big-endian):
/// - 4 bytes magic `ODMP`
/// - 4 bytes uint32 version (`1`)
/// - 4 bytes uint32 `totalChunks`
/// - `ceil(totalChunks / 8)` bytes bitset (bit `i & 7` of byte `i >> 3`)
final class _ChunkBitmap {
  _ChunkBitmap._({
    required this.totalChunks,
    required this.ctSize,
    required this.bits,
    required int completedCount,
    required int completedCtBytes,
  }) : _completedCount = completedCount,
       _completedCtBytes = completedCtBytes;

  static const _magic = 0x4F444D50; // 'ODMP'
  static const _version = 1;
  static const _headerBytes = 12;

  final int totalChunks;
  final int ctSize;
  final Uint8List bits;
  int _completedCount;
  int _completedCtBytes;

  int get completedCount => _completedCount;
  int get completedCtBytes => _completedCtBytes;
  bool get isComplete => _completedCount == totalChunks;

  int _ctLenForChunk(int i) =>
      i == totalChunks - 1 ? ctSize - (totalChunks - 1) * chunkCt : chunkCt;

  bool isDone(int i) => (bits[i >> 3] & (1 << (i & 7))) != 0;

  /// Marks chunk [i] done. Returns true if it transitioned from not-done to done.
  bool markDone(int i) {
    final mask = 1 << (i & 7);
    final idx = i >> 3;
    if ((bits[idx] & mask) != 0) return false;
    bits[idx] |= mask;
    _completedCount++;
    _completedCtBytes += _ctLenForChunk(i);
    return true;
  }

  /// Number of contiguous completed chunks starting at index 0.
  int get prefixCompletedChunks {
    var i = 0;
    while (i < totalChunks && isDone(i)) {
      i++;
    }
    return i;
  }

  /// True when every completed chunk forms a single prefix `[0, prefixCompletedChunks)`.
  bool get isPrefixContiguous => prefixCompletedChunks == _completedCount;

  /// Contiguous maximal `[start, end)` intervals of chunks not yet completed.
  List<(int, int)> missingRuns() {
    final runs = <(int, int)>[];
    var i = 0;
    while (i < totalChunks) {
      while (i < totalChunks && isDone(i)) {
        i++;
      }
      if (i >= totalChunks) break;
      final start = i;
      while (i < totalChunks && !isDone(i)) {
        i++;
      }
      runs.add((start, i));
    }
    return runs;
  }

  Uint8List encode() {
    final out = Uint8List(_headerBytes + bits.length);
    final bd = ByteData.sublistView(out);
    bd.setUint32(0, _magic, Endian.big);
    bd.setUint32(4, _version, Endian.big);
    bd.setUint32(8, totalChunks, Endian.big);
    out.setRange(_headerBytes, out.length, bits);
    return out;
  }

  static Future<_ChunkBitmap> load({
    required File mapFile,
    required File partFile,
    required int totalChunks,
    required int plainSize,
    required int ctSize,
  }) async {
    final bitBytes = (totalChunks + 7) >> 3;
    final partExists = await partFile.exists();
    final partLen = partExists ? await partFile.length() : 0;

    if (partExists && await mapFile.exists()) {
      try {
        final raw = await mapFile.readAsBytes();
        if (raw.length == _headerBytes + bitBytes) {
          final bd = ByteData.sublistView(raw);
          if (bd.getUint32(0, Endian.big) == _magic &&
              bd.getUint32(4, Endian.big) == _version &&
              bd.getUint32(8, Endian.big) == totalChunks) {
            final bits = Uint8List.fromList(raw.sublist(_headerBytes));
            // Verify partFile is at least large enough to cover every marked chunk.
            var valid = true;
            var count = 0;
            var doneCt = 0;
            final lastCtLen = ctSize - (totalChunks - 1) * chunkCt;
            for (var i = 0; i < totalChunks; i++) {
              if ((bits[i >> 3] & (1 << (i & 7))) != 0) {
                final endOff = i == totalChunks - 1
                    ? plainSize
                    : (i + 1) * chunkPt;
                if (endOff > partLen) {
                  valid = false;
                  break;
                }
                count++;
                doneCt += i == totalChunks - 1 ? lastCtLen : chunkCt;
              }
            }
            if (valid) {
              return _ChunkBitmap._(
                totalChunks: totalChunks,
                ctSize: ctSize,
                bits: bits,
                completedCount: count,
                completedCtBytes: doneCt,
              );
            }
          }
        }
      } on Object {
        // Corrupt or unreadable map: delete and fall back to prefix resume.
      }
      await _deleteQuietly(mapFile.path);
    }

    // Backward-compatible prefix resume from existing `.odin-part` file.
    final prefix = partExists ? min(partLen ~/ chunkPt, totalChunks - 1) : 0;
    final bits = Uint8List(bitBytes);
    final bmp = _ChunkBitmap._(
      totalChunks: totalChunks,
      ctSize: ctSize,
      bits: bits,
      completedCount: 0,
      completedCtBytes: 0,
    );
    for (var i = 0; i < prefix; i++) {
      bmp.markDone(i);
    }
    return bmp;
  }
}

/// Splits contiguous missing chunk runs into balanced chunk-aligned ranges
/// (up to [targetStreams] ranges, keeping each split >= [partChunks]).
List<(int, int)> _partitionMissingRanges(
  List<(int, int)> runs, {
  required int targetStreams,
}) {
  if (runs.isEmpty) return const [];
  final maxStreams = max(1, targetStreams);
  if (runs.length == 1) {
    final (start, end) = runs.single;
    final len = end - start;
    final k = min(maxStreams, max(1, len ~/ partChunks));
    if (k <= 1) return runs;
    final base = len ~/ k;
    final rem = len % k;
    final out = <(int, int)>[];
    var cur = start;
    for (var i = 0; i < k; i++) {
      final sliceLen = base + (i < rem ? 1 : 0);
      out.add((cur, cur + sliceLen));
      cur += sliceLen;
    }
    return out;
  }

  // Multiple runs (resuming a partial parallel download): split any large run
  // while keeping total ranges <= maxStreams.
  final out = List<(int, int)>.of(runs);
  while (out.length < maxStreams) {
    var bestIdx = -1;
    var bestLen = 0;
    for (var i = 0; i < out.length; i++) {
      final len = out[i].$2 - out[i].$1;
      if (len >= 2 * partChunks && len > bestLen) {
        bestLen = len;
        bestIdx = i;
      }
    }
    if (bestIdx < 0) break;
    final (s, e) = out.removeAt(bestIdx);
    final mid = s + (e - s) ~/ 2;
    out.insert(bestIdx, (mid, e));
    out.insert(bestIdx, (s, mid));
  }
  return out;
}

Future<String?> _readHttpResponseText(
  HttpClientResponse resp, {
  Duration timeout = const Duration(seconds: 60),
}) async {
  const limit = 64 * 1024;
  final buf = BytesBuilder(copy: false);
  await for (final chunk in resp.timeout(timeout)) {
    final take = min(chunk.length, limit - buf.length);
    if (take > 0) {
      buf.add(take == chunk.length ? chunk : chunk.sublist(0, take));
    }
    if (buf.length >= limit) break;
  }
  if (buf.isEmpty) return null;
  return utf8.decode(buf.takeBytes(), allowMalformed: true);
}

Stream<List<int>> _sliceBytesStream(
  Uint8List bytes, [
  int chunkSize = 65536,
]) async* {
  if (bytes.length <= chunkSize) {
    yield bytes;
    return;
  }
  for (var off = 0; off < bytes.length; off += chunkSize) {
    yield Uint8List.sublistView(bytes, off, min(off + chunkSize, bytes.length));
  }
}

Map<String, dynamic> _decodeJsonMap(Object? data) {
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
