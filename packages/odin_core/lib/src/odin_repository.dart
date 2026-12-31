import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Hmac, SecretKey;
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import 'crypto_pool.dart';
import 'end_points.dart';
import 'environment.dart';
import 'http_transport.dart';
import 'models/file_info.dart';
import 'models/upload_job.dart';
import 'odin_v3.dart';
import 'oprf.dart';
import 'raw_extent.dart';
import 'responses.dart';
import 'result.dart';
import 'share_code.dart';
import 'upload_preparation.dart';
import 'virtual_zip.dart';
import 'zip_extract.dart';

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
  /// Whether the link was opened and downloaded. Null: this server doesn't say.
  Future<Result<LinkActivity?, OdinFailure>> linkActivity(
    String id,
    String ownerSecret, {
    CancelToken? cancelToken,
  });

  void close();
}

/// Optional Odin v4 capabilities (raw-extent zero-copy uploads, instant
/// cut-through share links, and O(fileSize) selective single-file download).
abstract interface class OdinV4Repository {
  /// Prepares and uploads files as a v4 raw-extent share (zero temp ZIP,
  /// zero CRC-32 pre-pass). Invokes [onLinkReady] as soon as metadata is
  /// registered in `ShareDO`, before part 0 finishes uploading.
  Future<Result<UploadResult, OdinFailure>> uploadV4Extent(
    List<String> inputPaths, {
    int expiryDays = 1,
    bool once = false,
    bool splitKey = true,
    bool oprf = false,
    String? from,
    String? note,
    String? customerId,
    void Function(ShareCode code)? onLinkReady,
    OdinProgress? onProgress,
    CancelToken? cancelToken,
  });

  /// Downloads and authenticates a single file (`fileIndex`) from a multi-file
  /// v4 raw-extent share by fetching only the overlapping ciphertext chunk range.
  Future<Result<DownloadResult, OdinFailure>> downloadSingleFile(
    ShareCode code,
    int fileIndex,
    String saveDir, {
    OdinProgress? onProgress,
    CancelToken? cancelToken,
  });
}

class OdinRepositoryImpl implements OdinRepository, OdinV4Repository {
  OdinRepositoryImpl({
    required OdinClientConfig config,
    Dio? dio,
    OdinHttpTransport? transport,
    Duration completeRetryWindow = _defaultCompleteRetryWindow,
    Duration completeRetryInitialWait = const Duration(seconds: 1),
    Duration stallTimeout = const Duration(seconds: 60),
    Duration parallelMapFlushInterval = const Duration(seconds: 2),
    Future<void> Function(Duration delay)? sleep,
  }) : _config = config,
       _stallTimeout = stallTimeout,
       _parallelMapFlushInterval = parallelMapFlushInterval,
       _sleep = sleep ?? Future<void>.delayed,
       _ownsDio = dio == null,
       _completeRetryWindow = completeRetryWindow,
       _completeRetryInitialWait = completeRetryInitialWait,
       _dio = dio {
    _transport =
        transport ??
        (dio != null
            ? DioHttpTransport(dio)
            : IoHttpTransport(
                baseUri: Uri.parse(config.baseUrl),
                clientProvider: _client,
                appVersion: config.appVersion,
                defaultTimeout: stallTimeout,
              ));
  }

  final OdinClientConfig _config;
  final bool _ownsDio;
  final Duration _completeRetryWindow;
  final Duration _completeRetryInitialWait;

  /// How long a transfer may go without progress before it fails (and can be
  /// resumed). Without it a half-open connection hangs forever.
  final Duration _stallTimeout;

  /// How often parallel range downloads flush written chunks and snapshot the
  /// `.odin-part.map` bitmap to disk.
  final Duration _parallelMapFlushInterval;

  /// Waits between retries. Tests pass a fake so nothing really sleeps.
  final Future<void> Function(Duration delay) _sleep;
  final Dio? _dio;
  late final OdinHttpTransport _transport;
  HttpClient? _httpClient;
  CryptoPool? _cryptoPool;
  bool _closed = false;

  /// Short-lived cache of `_open()` results so `fetchInfo()` followed by
  /// `download()` avoids a duplicate `GET /api/v3/files/:id` + HKDF + manifest
  /// decrypt.
  final _openCache =
      <ShareCode, ({V3Keys keys, FileInfo info, DateTime cachedAt})>{};

  late final _deviceKey = SecretKey(_config.deviceKey ?? _randomBytes(32));

  /// Tells a one-download link that all these requests are one downloader. Made
  /// from the id, so two links can't be tied to one device.
  Future<String> _downloadToken(String id) async => _b64(
    (await Hmac.sha256().calculateMac(
      utf8.encode(id),
      secretKey: _deviceKey,
    )).bytes,
  );

  static const _openCacheTtl = Duration(seconds: 60);
  static const _openCacheMaxEntries = 16;

  /// The owner secret each single-shot job was first sent with.
  static final _pendingOwnerSecrets = Expando<String>();

  /// Origins known to return 404/405 for `POST /api/v3/uploads/single`.
  static final _singleUploadUnsupportedOrigins = <String>{};
  static const _maxUnsupportedOrigins = 64;
  static const _maxSingleMetaHeader = 12 * 1024;

  /// Clears the cached single-upload capability probe table (intended for tests).
  static void clearSingleUploadSupportCache() =>
      _singleUploadUnsupportedOrigins.clear();

  static const _singleAttempts = 3;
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
    ..maxConnectionsPerHost = 16;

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
      final req = await _client().getUrl(uri);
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
      if (tempDirectory != null) {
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
      }
      final src = await prepareVirtualSource(
        inputPaths,
        pool: _pool(),
        cancelToken: cancelToken,
      );
      final ctSize = ctLen(src.size);
      return Success(
        UploadJob(
          sourcePath: src.path,
          isTempZip: false,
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
          virtualZip: src.virtualZip,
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
            once: job.once,
          ),
        );
      }

      final needsParts = job.id == null || !_allPartsUploaded(job);
      if (needsParts) {
        // Never re-encrypt changed bytes under the old secret: the nonces would
        // repeat with different plaintext.
        if (await sourceProblem(job) case final problem?) {
          return await _abortSource(job, problem, cancelToken);
        }

        final keys = await V3Keys.derive(job.secret, job.salt);

        if (job.id == null) {
          if (job.once) {
            // An older server ignores `once` and would make a normal link.
            switch (await getConfig(cancelToken: cancelToken)) {
              case Failure(:final value):
                return Failure(value);
              case Success(:final value) when !value.oneDownload:
                return const Failure(
                  OdinFailure(
                    OdinFailureReason.oneDownloadUnavailable,
                    message:
                        "This server can't stop a link after one download.",
                  ),
                );
              case Success():
            }
          }
          final wordsId = ShareCode.isWordsSecret(job.secret)
              ? await ShareCode.wordsIdFor(job.secret)
              : null;
          final sealed = _b64(await sealManifest(keys, job.manifest));

          // Fast path: 1-RTT single-shot upload for <= 8 MiB (1-part) files.
          if (job.partCount == 1 && job.ctSize <= partSize) {
            // Supply a client-generated ownerSecret so a lost-reply retry after
            // commit replays idempotently instead of hitting 409 id taken,
            // without mutating job.ownerSecret before the server accepts it.
            // Kept for the job, so running it again replays too.
            final pendingOwnerSecret = _pendingOwnerSecrets[job] ??= _b64(
              _randomBytes(32),
            );
            final metaHeader = _b64(
              utf8.encode(
                jsonEncode({
                  'id': ?wordsId,
                  'ctSize': job.ctSize,
                  'expiryDays': job.expiryDays,
                  'salt': _b64(job.salt),
                  'manifest': sealed,
                  if (job.once) 'once': true,
                  'ownerSecret': pendingOwnerSecret,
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

          Future<OdinHttpResponse> init() => _transport.send(
            method: 'POST',
            path: OdinEndPoint.uploads,
            jsonBody: {
              // A words code's id comes from the words, so the receiver can
              // find the file from them alone. ponytail: a taken id (odds
              // about 1 in 10^9 per upload at a million live files) fails
              // this job; the user sends again and gets new words.
              'id': ?wordsId,
              'ctSize': job.ctSize,
              'expiryDays': job.expiryDays,
              'salt': _b64(job.salt),
              'manifest': sealed,
              if (job.once) 'once': true,
            },
            timeout: _stallTimeout,
            headers: {'X-Odin-Customer': ?customerId},
            cancelToken: cancelToken,
          );
          var r = await init();
          if (r.statusCode == 503 ||
              (r.statusCode == 429 && _config.waitOutRateLimit)) {
            // Busy or rate limited: wait as told, once, before giving up.
            final wait = _transportFailure(r).retryAfter;
            if (wait != null && wait <= _maxRetryWait) {
              if (!await _pause(wait, cancelToken)) {
                return const Failure(_cancelled);
              }
              r = await init();
            }
          }
          if (r.statusCode != 200) return Failure(_transportFailure(r));
          final body = _transportMap(r);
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
            return Failure(
              OdinFailure(
                OdinFailureReason.unknown,
                // An answer, not a lost connection: never worth another try.
                statusCode: r.statusCode,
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
              : await sourceProblem(job);
          if (problem != null) {
            return await _abortSource(job, problem, cancelToken);
          }
          return Failure(failure);
        }

        if (await sourceProblem(job) case final problem?) {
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
      if (job.virtualZip case final vzip?) {
        final reader = vzip.openReader();
        try {
          final totalChunks = max(1, (job.sourceSize + chunkPt - 1) ~/ chunkPt);
          final keyBytes = Uint8List.fromList(keys.payload.bytes);
          if (job.sourceSize > chunkPt) {
            final futures = <Future<Uint8List>>[];
            try {
              for (var c = 0; c < totalChunks; c++) {
                final offset = c * chunkPt;
                final len = min(chunkPt, job.sourceSize - offset);
                final plain = len > 0
                    ? await reader.readRange(offset, len)
                    : Uint8List(0);
                futures.add(
                  _pool().sealChunk(keyBytes, plain, c, c == totalChunks - 1),
                );
              }
            } on Object {
              for (final f in futures) {
                unawaited(f.then<void>((_) {}, onError: (_) {}));
              }
              rethrow;
            }
            final encrypted = await Future.wait(futures);
            final builder = BytesBuilder(copy: false);
            for (final ct in encrypted) {
              builder.add(ct);
            }
            ctBytes = builder.takeBytes();
          } else {
            final plain = job.sourceSize > 0
                ? await reader.readRange(0, job.sourceSize)
                : Uint8List(0);
            ctBytes = await sealChunk(keys, plain, 0, true);
          }
        } finally {
          await reader.close();
        }
      } else if (job.sourceSize <= chunkPt) {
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
      if (await sourceProblem(job) case final problem?) {
        return await _abortSource(job, problem, cancelToken);
      }
      return Failure(_failureFrom(e, cancelToken));
    }

    if (await sourceProblem(job) case final problem?) {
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

    void Function()? activeAbort;
    cancelToken?.whenCancel.then((_) => activeAbort?.call());

    Future<_HttpRawResponse> sendOnce() async {
      if (cancelToken?.cancelError case final e?) throw e;
      emitProgress(0, force: true);
      if (_ownsDio) {
        final uri = Uri.parse(
          _config.baseUrl,
        ).resolve(OdinEndPoint.singleUpload);
        final activeReq = await _client().postUrl(uri);
        HttpClientRequest? req = activeReq;
        var reqDone = false;
        var stalled = false;
        void abortReq() {
          if (reqDone) return;
          reqDone = true;
          final current = req;
          req = null;
          try {
            current?.abort();
          } on Object {
            // Already closed or aborted.
          }
        }

        activeAbort = abortReq;
        if (cancelToken?.cancelError case final e?) {
          abortReq();
          activeAbort = null;
          throw e;
        }

        activeReq.contentLength = job.ctSize;
        activeReq.headers.set('X-Odin-Meta', metaHeader);
        activeReq.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/octet-stream',
        );
        activeReq.headers.set('X-App-Version', _config.appVersion);
        if (customerId != null) {
          activeReq.headers.set('X-Odin-Customer', customerId);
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
            activeReq.add(
              off == 0 && end == ctBytes.length
                  ? ctBytes
                  : Uint8List.sublistView(ctBytes, off, end),
            );
            if (end < ctBytes.length) {
              await activeReq.flush();
            }
            sent = end;
            armTimer(_stallTimeout);
            emitProgress(sent);
          }
          armTimer(receiveBudget);
          final resp = await activeReq.close();
          reqDone = true;
          req = null;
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
          req = null;
          if (identical(activeAbort, abortReq)) activeAbort = null;
          stallTimer?.cancel();
        }
      }

      // Custom injected Dio path (used by mock-Dio tests).
      final partCancel = CancelToken();
      void cancelPart([Object? reason]) {
        if (!partCancel.isCancelled) partCancel.cancel(reason);
      }

      void onOuterCancel() => cancelPart(cancelToken?.cancelError?.error);
      activeAbort = onOuterCancel;
      if (cancelToken?.isCancelled ?? false) {
        cancelPart(cancelToken?.cancelError?.error);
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
        final r = await _dio!.post<dynamic>(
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
        if (identical(activeAbort, onOuterCancel)) activeAbort = null;
        stallTimer?.cancel();
      }
    }

    for (var attempt = 1; ; attempt++) {
      _HttpRawResponse? res;
      OdinFailure? attemptFailure;
      try {
        res = await sendOnce();
      } on _UploadStalledException {
        attemptFailure = const OdinFailure(
          OdinFailureReason.unknown,
          message: 'The upload timed out.',
        );
      } on Object catch (e) {
        attemptFailure = _failureFrom(e, cancelToken);
      }

      if (res != null) {
        if (res.statusCode == 404 || res.statusCode == 405) {
          _rememberSingleUploadUnsupported();
          return null;
        }
        if (res.statusCode == 200) {
          try {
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
                once: job.once,
              ),
            );
          } on Object catch (e) {
            attemptFailure = _failureFrom(e, cancelToken);
          }
        } else {
          attemptFailure = _statusFailure(
            res.statusCode,
            body: res.body,
            retryAfterHeader: res.retryAfterHeader,
          );
        }
      }

      final f = attemptFailure!;
      if (cancelToken?.isCancelled ?? false) {
        return const Failure(_cancelled);
      }
      // Match multipart init: `billing_unavailable` with Retry-After waits once.
      if (f.reason == OdinFailureReason.billingUnavailable) {
        final wait = f.retryAfter;
        if (attempt == 1 && wait != null && wait <= _maxRetryWait) {
          if (!await _pause(wait, cancelToken)) {
            return const Failure(_cancelled);
          }
          continue;
        }
        return Failure(f);
      }
      if (!_config.waitOutRateLimit &&
          f.reason == OdinFailureReason.rateLimited) {
        return Failure(f);
      }
      if (attempt >= _singleAttempts ||
          !isRetryableFailure(f) ||
          !await _backoff(attempt, f.retryAfter, cancelToken)) {
        return Failure((cancelToken?.isCancelled ?? false) ? _cancelled : f);
      }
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

    // One failure stops the other parts too. Register a single cancellation
    // listener and track active part aborts in a bounded set so 640-part
    // uploads never accumulate per-part closures on `inner.whenCancel`.
    final inner = CancelToken();
    cancelToken?.whenCancel.then((e) {
      if (!inner.isCancelled) inner.cancel(e.error);
    });
    final activeAborts = <void Function()>{};
    inner.whenCancel.then((_) {
      for (final cb in List<void Function()>.of(activeAborts)) {
        cb();
      }
      activeAborts.clear();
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

    /// Direct `HttpClient` streaming PUT using the worker's persistent source
    /// reader (`RandomAccessFile` or [VirtualZipReader]) and pipelined native
    /// AES-GCM via `CryptoPool`.
    Future<OdinFailure?> putPartDirect(
      int n, {
      RandomAccessFile? raf,
      VirtualZipReader? vzipReader,
    }) async {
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
        final current = req;
        req = null;
        try {
          current?.abort();
        } on Object {
          // Already closed or aborted.
        }
      }

      if (inner.isCancelled) {
        return _cancelled;
      }
      activeAborts.add(abortReq);

      final watch = _StallWatch(
        lastActivityMs: clock.elapsedMilliseconds,
        timeoutMs: _stallTimeout.inMilliseconds,
        onStall: () {
          stalled = true;
          abortReq();
        },
      );
      watched[n] = watch;

      Future<({Uint8List? ok, Object? err, StackTrace? st})>? nextChunkFuture;
      try {
        Future<({Uint8List? ok, Object? err, StackTrace? st})>
        startEncryptChunk(int chunkIdx) {
          final offset = chunkIdx * chunkPt;
          final plainLen = min(chunkPt, job.sourceSize - offset);
          return () async {
            final Uint8List plain;
            if (vzipReader != null) {
              plain = plainLen > 0
                  ? await vzipReader.readRange(offset, plainLen)
                  : Uint8List(0);
            } else {
              plain = Uint8List(plainLen);
              if (plainLen > 0) {
                await raf!.setPosition(offset);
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
            }
            return _pool().sealChunk(
              keyBytes,
              plain,
              chunkIdx,
              chunkIdx == totalChunks - 1,
            );
          }().then(
            (v) => (ok: v, err: null, st: null),
            onError: (Object e, StackTrace st) => (ok: null, err: e, st: st),
          );
        }

        // Kick off chunk 0 encryption before opening/writing the HTTP request.
        nextChunkFuture = startEncryptChunk(startChunk);
        final uri = Uri.parse(
          _config.baseUrl,
        ).resolve(OdinEndPoint.part(job.id!, n));
        final activeReq = await _client().putUrl(uri);
        req = activeReq;
        if (inner.isCancelled) {
          abortReq();
          return _cancelled;
        }
        activeReq.contentLength = len;
        activeReq.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/octet-stream',
        );
        activeReq.headers.set(
          HttpHeaders.authorizationHeader,
          'Bearer ${job.uploadToken}',
        );
        activeReq.headers.set('X-App-Version', _config.appVersion);

        var sent = 0;
        for (var c = startChunk; c < endChunk; c++) {
          final currentFuture = nextChunkFuture!;
          nextChunkFuture = null;
          final chunkRes = await currentFuture;
          if (chunkRes.err != null) {
            Error.throwWithStackTrace(chunkRes.err!, chunkRes.st!);
          }
          final ct = chunkRes.ok!;
          // Overlap encrypting chunk c+1 on a worker isolate while chunk c
          // streams into the TCP socket.
          if (c + 1 < endChunk && !inner.isCancelled && !stalled) {
            nextChunkFuture = startEncryptChunk(c + 1);
          }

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
          activeReq.add(ct);
          if (c + 1 < endChunk) {
            await activeReq.flush();
          }
          sent += ct.length;
          inFlight[n] = sent;
          watch.lastActivityMs = clock.elapsedMilliseconds;
          report();
        }

        // All bytes handed off; switch watchdog budget to response drain time.
        watch
          ..lastActivityMs = clock.elapsedMilliseconds
          ..timeoutMs = receiveBudgetMs;
        final resp = await activeReq.close();
        reqDone = true;
        req = null;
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
        req = null;
        activeAborts.remove(abortReq);
        watched.remove(n);
        nextChunkFuture = null;
        inFlight.remove(n);
        if (!(cancelToken?.isCancelled ?? false)) report();
      }
    }

    Stream<List<int>> encryptPartForJob(int n) async* {
      final vzip = job.virtualZip;
      if (vzip == null) {
        yield* encryptPart(keys, File(job.sourcePath), job.sourceSize, n);
        return;
      }
      final reader = vzip.openReader();
      try {
        final start = (n - 1) * partChunks;
        final end = min(n * partChunks, totalChunks);
        for (var i = start; i < end; i++) {
          final offset = i * chunkPt;
          final len = min(chunkPt, job.sourceSize - offset);
          final plain = len > 0
              ? await reader.readRange(offset, len)
              : Uint8List(0);
          yield await sealChunk(keys, plain, i, i == totalChunks - 1);
        }
      } finally {
        await reader.close();
      }
    }

    /// Dio fallback path for custom injected `Dio` instances (unit tests).
    Future<OdinFailure?> putPartDio(int n) async {
      final len = _partLength(job, n);
      final partCancel = CancelToken();
      void cancelPart([Object? reason]) {
        if (!partCancel.isCancelled) partCancel.cancel(reason);
      }

      void onInnerCancel() => cancelPart(inner.cancelError?.error);
      if (inner.isCancelled) {
        cancelPart(inner.cancelError?.error);
      } else {
        activeAborts.add(onInnerCancel);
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
        final r = await _dio!.put<dynamic>(
          OdinEndPoint.part(job.id!, n),
          data: _sliceStream(encryptPartForJob(n)),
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
        activeAborts.remove(onInnerCancel);
        watched.remove(n);
        inFlight.remove(n);
        if (!(cancelToken?.isCancelled ?? false)) report();
      }
    }

    Future<void> worker() async {
      RandomAccessFile? raf;
      VirtualZipReader? vzipReader;
      if (_ownsDio) {
        if (job.virtualZip case final vzip?) {
          vzipReader = vzip.openReader();
        } else {
          try {
            raf = await File(job.sourcePath).open();
            if (await raf.length() != job.sourceSize) {
              failure ??= _sourceChanged;
              if (!inner.isCancelled) inner.cancel();
              return;
            }
          } on Object catch (e) {
            failure ??=
                await sourceProblem(job) ?? _failureFrom(e, cancelToken);
            if (!inner.isCancelled) inner.cancel();
            return;
          }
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
            if (attempt > 1) {
              if (await sourceProblem(job) case final problem?) {
                failure ??= problem;
                break;
              }
              if (job.virtualZip case final vzip?) {
                final partStart = (n - 1) * partChunks * chunkPt;
                final partEnd = min(job.sourceSize, n * partChunks * chunkPt);
                final crcStatus = await vzip.verifyRangeCrc32(
                  partStart,
                  partEnd,
                  pool: _pool(),
                );
                if (crcStatus != VirtualZipSourceStatus.ok) {
                  failure ??= crcStatus == VirtualZipSourceStatus.missing
                      ? _sourceMissing
                      : _sourceChanged;
                  break;
                }
              }
            }
            final f = (raf != null || vzipReader != null)
                ? await putPartDirect(n, raf: raf, vzipReader: vzipReader)
                : await putPartDio(n);
            if (f == null) {
              unawaited(jobChanged());
              break;
            }
            if (inner.isCancelled ||
                attempt >= _partAttempts ||
                !isRetryableFailure(f) ||
                !await _backoff(attempt, f.retryAfter, inner)) {
              failure ??= (cancelToken?.isCancelled ?? false) ? _cancelled : f;
              break;
            }
          }
          if (failure != null && !inner.isCancelled) inner.cancel();
        }
      } finally {
        await raf?.close().catchError((_) {});
        await vzipReader?.close().catchError((_) {});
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
      final r = await _transport.send(
        method: 'POST',
        path: OdinEndPoint.complete(job.id!),
        jsonBody: {'parts': parts},
        timeout: _stallTimeout,
        headers: {'Authorization': 'Bearer ${job.uploadToken}'},
        cancelToken: cancelToken,
      );
      if (r.statusCode == 200) {
        final DateTime expiresAt;
        try {
          expiresAt = DateTime.parse(_transportMap(r)['expiresAt'] as String);
        } on Object {
          throw const _BadResponse();
        }
        return Success(
          UploadResult(
            code: ShareCode(job.id!, job.secret),
            ownerSecret: job.ownerSecret!,
            expiresAt: expiresAt,
            once: job.once,
          ),
        );
      }
      // KV is eventually consistent: right after init, another location may
      // not see the record yet.
      if (r.statusCode != 404 || !DateTime.now().isBefore(deadline)) {
        if (r.statusCode == 422 || r.statusCode == 401 || r.statusCode == 404) {
          job.skipNotFoundRetry = true;
        }
        return Failure(_transportFailure(r));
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

    Future<OdinHttpResponse> get([String? token]) => _transport.send(
      method: 'GET',
      path: OdinEndPoint.info(code.id),
      timeout: _stallTimeout,
      headers: {'X-Odin-Download': ?token},
      cancelToken: cancelToken,
    );
    var r = await get();
    if (r.statusCode != 200) {
      final failure = _transportFailure(r);
      if (failure.reason != OdinFailureReason.linkUsed &&
          failure.reason != OdinFailureReason.linkInUse) {
        return Failure(failure);
      }
      // Perhaps by this device, which holds the claim or lost the last bytes.
      r = await get(await _downloadToken(code.id));
      if (r.statusCode != 200) return Failure(_transportFailure(r));
    }
    final body = _transportMap(r);

    final V3Keys keys;
    final List<int> sealedManifest;
    final int ctSize;
    final DateTime expiresAt;
    final int version;
    final String layout;
    final String status;
    final int? v4PartSizeResp;
    final int? v4PartCountResp;
    final List<int> uploadedParts;
    try {
      final rawVersion = body['v'];
      if (rawVersion != 3 && rawVersion != 4) {
        return const Failure(
          OdinFailure(
            OdinFailureReason.corrupted,
            message: 'Unsupported share format version.',
          ),
        );
      }
      version = rawVersion as int;
      layout = body['layout'] is String ? body['layout'] as String : 'zip';
      status = body['status'] is String ? body['status'] as String : 'complete';
      v4PartSizeResp = body['partSize'] is int ? body['partSize'] as int : null;
      v4PartCountResp = body['partCount'] is int
          ? body['partCount'] as int
          : null;
      uploadedParts = [
        if (body['uploadedParts'] is List)
          for (final item in body['uploadedParts'] as List)
            if (item is int) item,
      ];
      final salt = base64Url.decode(
        base64Url.normalize(body['salt'] as String),
      );
      final useOprf = version == 4 && body['oprf'] == true;
      sealedManifest = base64Url.decode(
        base64Url.normalize(body['manifest'] as String),
      );
      ctSize = body['ctSize'] as int;
      expiresAt = DateTime.parse(body['expiresAt'] as String);
      if (version == 4) {
        if (v4PartSizeResp == null ||
            v4PartSizeResp <= 0 ||
            v4PartSizeResp % chunkCt != 0 ||
            v4PartCountResp !=
                v4PartCountFor(ctSize, partSize: v4PartSizeResp)) {
          return const Failure(
            OdinFailure(
              OdinFailureReason.corrupted,
              message: 'Malformed v4 part geometry in metadata.',
            ),
          );
        }
      }
      if (useOprf) {
        final (:blindScalar, :blinded) = oprfBlind(code.secret);
        final OdinHttpResponse oprfResp;
        try {
          oprfResp = await _transport.send(
            method: 'POST',
            path: OdinEndPoint.v4Oprf(code.id),
            jsonBody: {'blinded': base64Url.encode(blinded).replaceAll('=', '')},
            timeout: _stallTimeout,
            cancelToken: cancelToken,
          );
        } on Object catch (e) {
          return Failure(_failureFrom(e, cancelToken));
        }
        if (oprfResp.statusCode != 200) {
          return Failure(_transportFailure(oprfResp));
        }
        final oprfBody = _transportMap(oprfResp);
        final evaluated = base64Url.decode(
          base64Url.normalize(oprfBody['evaluated'] as String),
        );
        final oprfOut = oprfFinalize(code.secret, blindScalar, evaluated);
        keys = await V3Keys.deriveFromOprf(oprfOut, salt);
      } else {
        keys = await V3Keys.derive(code.secret, salt);
      }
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
        once: body['once'] == true,
        version: version,
        layout: layout,
        status: status,
        partSize: v4PartSizeResp,
        partCount: v4PartCountResp,
        uploadedParts: uploadedParts,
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
    if (!info.isLiveUploading) {
      _openCache.remove(code);
      _openCache[code] = (keys: keys, info: info, cachedAt: DateTime.now());
      if (_openCache.length > _openCacheMaxEntries) {
        _openCache.remove(_openCache.keys.first);
      }
    }
    return Success((keys, info));
  }

  /// A payload 404 just after /info found the file is usually KV catching up
  /// at this location, so the download retries it for up to 90 s. When /info
  /// now says 404 as well, the file was deleted or has expired: retrying would
  /// only hold the download at "Starting" for those 90 s.
  Future<bool> _isGone(String id, CancelToken? cancelToken) async {
    try {
      final r = await _transport.send(
        method: 'GET',
        path: OdinEndPoint.info(id),
        timeout: _stallTimeout,
        cancelToken: cancelToken,
      );
      return r.statusCode == 404;
    } on Object {
      return false;
    }
  }

  Future<_PayloadStream> _openPayloadStream(
    String id, {
    int? rangeStart,
    int? rangeEnd,
    String? token,
    CancelToken? cancelToken,
  }) async {
    if (cancelToken?.cancelError case final e?) throw e;
    final uri = Uri.parse(_config.baseUrl).resolve(OdinEndPoint.payload(id));
    final activeReq = await _client().getUrl(uri);
    HttpClientRequest? req = activeReq;
    var done = false;
    void abortReq() {
      if (done) return;
      done = true;
      final current = req;
      req = null;
      try {
        current?.abort();
      } on Object {
        // Already closed or aborted.
      }
    }

    if (cancelToken?.cancelError case final e?) {
      abortReq();
      throw e;
    }
    cancelToken?.whenCancel.then((_) => abortReq());
    activeReq.headers.set('X-App-Version', _config.appVersion);
    if (token != null) activeReq.headers.set('X-Odin-Download', token);
    // Ciphertext is incompressible; never negotiate content-encoding on payload
    // streams so Range byte offsets stay exact and no CPU is wasted.
    activeReq.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    if (rangeStart != null && rangeEnd != null) {
      activeReq.headers.set(
        HttpHeaders.rangeHeader,
        'bytes=$rangeStart-$rangeEnd',
      );
    } else if (rangeStart != null && rangeStart > 0) {
      activeReq.headers.set(HttpHeaders.rangeHeader, 'bytes=$rangeStart-');
    }
    final HttpClientResponse resp;
    try {
      resp = await activeReq.close().timeout(
        _stallTimeout,
        onTimeout: () {
          abortReq();
          throw TimeoutException('The server stopped responding.');
        },
      );
    } finally {
      done = true;
      req = null;
    }
    if (cancelToken?.cancelError case final e?) {
      final s = resp.listen((_) {}, onError: (_) {}, cancelOnError: true);
      await s.cancel().catchError((_) {});
      throw e;
    }

    var respClosed = false;
    HttpClientResponse? activeResp = resp;
    StreamSubscription<List<int>>? sub;
    late final StreamController<List<int>> controller;

    void abortResp([Object? error]) {
      if (respClosed) return;
      respClosed = true;
      final active = sub;
      sub = null;
      final r = activeResp;
      activeResp = null;
      if (active != null) {
        unawaited(active.cancel().catchError((_) {}));
      } else if (r != null) {
        final s = r.listen((_) {}, onError: (_) {}, cancelOnError: true);
        unawaited(s.cancel().catchError((_) {}));
      }
      if (!controller.isClosed) {
        if (error != null) controller.addError(error);
        unawaited(controller.close());
      }
    }

    controller = StreamController<List<int>>(
      onListen: () {
        final r = activeResp;
        if (respClosed || r == null) return;
        sub = r.listen(
          controller.add,
          onError: (Object error, StackTrace st) {
            if (!controller.isClosed) controller.addError(error, st);
          },
          onDone: () {
            respClosed = true;
            sub = null;
            activeResp = null;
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
        activeResp = null;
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
      onDone: () {
        respClosed = true;
        sub = null;
        activeResp = null;
      },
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
    final result = await _download(
      code,
      saveDir,
      onProgress: onProgress,
      cancelToken: cancelToken,
      autoExtract: autoExtract,
    );
    if (result case Success(:final value)) {
      await _sayReceived(code, once: value.info.once);
    }
    return result;
  }

  /// Lets the sender see "Downloaded", and closes a one-download link. Best
  /// effort: the files are saved, so nothing here may fail the download.
  Future<void> _sayReceived(ShareCode code, {required bool once}) async {
    if (once) _openCache.remove(code);
    const patience = Duration(seconds: 5);
    try {
      await _transport
          .send(
            method: 'POST',
            path: OdinEndPoint.received(code.id),
            timeout: patience,
            headers: {
              if (once) 'X-Odin-Download': await _downloadToken(code.id),
            },
          )
          .timeout(patience);
    } on Object {
      // The sender keeps seeing "Opened".
    }
  }

  Future<Result<DownloadResult, OdinFailure>> _download(
    ShareCode code,
    String saveDir, {
    required OdinProgress? onProgress,
    required CancelToken? cancelToken,
    required bool autoExtract,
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

      if (info.isV4) {
        return await _downloadV4(
          code,
          keys,
          info,
          saveDir,
          onProgress: onProgress,
          cancelToken: cancelToken,
          autoExtract: autoExtract,
        );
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
      final mapTmpType = await FileSystemEntity.type(
        '${mapFile.path}.tmp',
        followLinks: false,
      );
      if ((mapType != FileSystemEntityType.notFound &&
              mapType != FileSystemEntityType.file) ||
          (mapTmpType != FileSystemEntityType.notFound &&
              mapTmpType != FileSystemEntityType.file)) {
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
            f.reason == OdinFailureReason.linkUsed ||
            f.reason == OdinFailureReason.wrongCode ||
            f.reason == OdinFailureReason.corrupted) {
          _openCache.remove(code);
        }
        // A dropped or cut-short stream resumes from the last verified chunk.
        if (attempt >= _downloadAttempts ||
            !isRetryableFailure(f) ||
            !await _backoff(attempt, f.retryAfter, cancelToken)) {
          return Failure((cancelToken?.isCancelled ?? false) ? _cancelled : f);
        }
      }
      await _deleteMapFiles(mapFile);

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
      await _deleteMapFiles(mapFile);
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
    var checkedGone = false;
    late _PayloadStream payload;
    while (true) {
      if (cancelToken?.isCancelled ?? false) return _cancelled;
      final resp = await _openPayloadStream(
        id,
        rangeStart: effectiveStart > 0 ? effectiveStart * chunkCt : null,
        token: info.once ? await _downloadToken(id) : null,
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
      if (resp.statusCode == 404) {
        String? errBody;
        var consumed = false;
        var gone = false;
        if (!checkedGone && DateTime.now().isBefore(deadline)) {
          checkedGone = true;
          errBody = await _readErrorBody(resp, timeout: _stallTimeout);
          consumed = true;
          if (cancelToken?.isCancelled ?? false) return _cancelled;
          final parsed = _statusFailure(
            resp.statusCode,
            body: errBody,
            retryAfterHeader: resp.retryAfterHeader,
          );
          if (parsed.reason == OdinFailureReason.linkUsed) return parsed;
          gone = await _isGone(id, cancelToken);
          if (cancelToken?.isCancelled ?? false) return _cancelled;
        }
        final remaining = gone
            ? Duration.zero
            : deadline.difference(DateTime.now());
        if (remaining > Duration.zero) {
          if (!consumed) await _discardPayload(resp);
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
        if (!consumed) {
          errBody = await _readErrorBody(resp, timeout: _stallTimeout);
          if (cancelToken?.isCancelled ?? false) return _cancelled;
        }
        return _statusFailure(
          resp.statusCode,
          body: errBody,
          retryAfterHeader: resp.retryAfterHeader,
        );
      }
      final errBody = await _readErrorBody(resp, timeout: _stallTimeout);
      if (cancelToken?.isCancelled ?? false) return _cancelled;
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
          await _deleteMapFiles(mapFile);
        }
        return OdinFailure(OdinFailureReason.corrupted, message: e.message);
      }
      await out.flush();
      await out.close();
      out = null;
      await _deleteMapFiles(mapFile);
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
    final token = info.once ? await _downloadToken(id) : null;
    final workRanges = _partitionMissingRanges(
      bitmap.missingRuns(),
      targetStreams: targetStreams,
    );
    if (workRanges.isEmpty) {
      await _deleteMapFiles(mapFile);
      onProgress?.call(info.ctSize, info.ctSize);
      return null;
    }

    // Ensure partFile exists without truncating previously verified chunks,
    // and atomically persist the initial bitmap BEFORE spawning any range
    // worker so a crash never mistakes sparse holes for a verified prefix.
    await (await partFile.open(mode: FileMode.append)).close();
    await _writeFileAtomic(mapFile, bitmap.encode());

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

    // Only chunks already flushed by their owning writer are marked in bitmap,
    // so flushing the map never touches another worker's RandomAccessFile.
    Future<void> flushBitmap() {
      if (!bitmapDirty) return bitmapSaving;
      bitmapDirty = false;
      final snapshot = bitmap.encode();
      bitmapSaving = bitmapSaving
          .catchError((_) {})
          .then((_) => _writeFileAtomic(mapFile, snapshot))
          .catchError((_) {});
      return bitmapSaving;
    }

    final flushTimer = Timer.periodic(_parallelMapFlushInterval, (_) {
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
    Future<bool>? goneCheck;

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
      var checkedGone = false;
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
          token: token,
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
        if (resp.statusCode == 404) {
          String? errBody;
          var consumed = false;
          var gone = false;
          if (!checkedGone && DateTime.now().isBefore(deadline)) {
            checkedGone = true;
            errBody = await _readErrorBody(resp, timeout: _stallTimeout);
            consumed = true;
            if (workerCancel.isCancelled ||
                inner.isCancelled ||
                (cancelToken?.isCancelled ?? false)) {
              return;
            }
            final parsed = _statusFailure(
              resp.statusCode,
              body: errBody,
              retryAfterHeader: resp.retryAfterHeader,
            );
            if (parsed.reason == OdinFailureReason.linkUsed) {
              failure ??= parsed;
              if (!inner.isCancelled) inner.cancel();
              return;
            }
            gone = await (goneCheck ??= _isGone(id, inner));
            if (workerCancel.isCancelled ||
                inner.isCancelled ||
                (cancelToken?.isCancelled ?? false)) {
              return;
            }
          }
          final remaining = gone
              ? Duration.zero
              : deadline.difference(DateTime.now());
          if (remaining > Duration.zero) {
            if (!consumed) await _discardPayload(resp);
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
          if (!consumed) {
            errBody = await _readErrorBody(resp, timeout: _stallTimeout);
            if (workerCancel.isCancelled ||
                inner.isCancelled ||
                (cancelToken?.isCancelled ?? false)) {
              return;
            }
          }
          failure ??= _statusFailure(
            resp.statusCode,
            body: errBody,
            retryAfterHeader: resp.retryAfterHeader,
          );
          if (!inner.isCancelled) inner.cancel();
          return;
        }
        final errBody = await _readErrorBody(resp, timeout: _stallTimeout);
        if (workerCancel.isCancelled ||
            inner.isCancelled ||
            (cancelToken?.isCancelled ?? false)) {
          return;
        }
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
          flushInterval: _parallelMapFlushInterval,
          onChunkWritten: (_, chunkBytes) {
            completedCt += chunkBytes;
            emitProgress();
          },
          onChunksFlushed: (flushedChunks) {
            for (final chunkIdx in flushedChunks) {
              if (bitmap.markDone(chunkIdx)) {
                bitmapDirty = true;
              }
            }
          },
        );
        streamDone = true;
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
        if (out != null) {
          await out.close().catchError((_) {});
        }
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

    Future<void> resetSparsePartBeforeSingleFallback() async {
      // Truncate the sparse parallel .odin-part file BEFORE removing the map so
      // a crash in between can never let prefix resume trust sparse holes.
      final handle = await partFile.open(mode: FileMode.writeOnly);
      try {
        await handle.truncate(0);
        await handle.flush();
      } finally {
        await handle.close();
      }
      await _deleteMapFiles(mapFile);
    }

    // If the server ignored Range and returned 200, reuse that stream directly!
    if (fallback200Stream != null) {
      if (cancelToken?.isCancelled ?? false) {
        await _discardPayload(fallback200Stream!);
        if (bitmap.completedCount > 0) {
          bitmapDirty = true;
          await flushBitmap();
        }
        return _cancelled;
      }
      await resetSparsePartBeforeSingleFallback();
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
      if (cancelToken?.isCancelled ?? false) {
        if (bitmap.completedCount > 0) {
          bitmapDirty = true;
          await flushBitmap();
        }
        return _cancelled;
      }
      await resetSparsePartBeforeSingleFallback();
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
      await _deleteMapFiles(mapFile);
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
    await _deleteMapFiles(mapFile);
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
    Duration flushInterval = const Duration(seconds: 2),
    void Function(int firstTotalBytes)? onFirstBytes,
    required void Function(int chunkIndex, int chunkCtBytes) onChunkWritten,
    void Function(List<int> flushedChunks)? onChunksFlushed,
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
      final unflushed = <int>[];
      final flushClock = Stopwatch()..start();

      Future<void> flushPending() async {
        if (unflushed.isEmpty) return;
        await out.flush();
        final flushed = List<int>.of(unflushed);
        unflushed.clear();
        flushClock.reset();
        onChunksFlushed?.call(flushed);
      }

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
          if (onChunksFlushed != null) {
            unflushed.add(chunkIdx);
            if (unflushed.length >= partChunks ||
                flushClock.elapsed >= flushInterval) {
              await flushPending();
            }
          }
        }
        if (onChunksFlushed != null &&
            unflushed.isNotEmpty &&
            authError == null &&
            writeError == null) {
          await flushPending();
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
      final r = await _transport.send(
        method: 'POST',
        path: OdinEndPoint.reports,
        jsonBody: {
          'id': id,
          'reason': reason.name,
          'details': ?opt(details),
          'contact': ?opt(contact),
          'link': ?opt(link),
        },
        cancelToken: cancelToken,
      );
      if (r.statusCode == 202) return const Success(null);
      return Failure(_transportFailure(r));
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
      final r = await _transport.send(
        method: 'GET',
        path: OdinEndPoint.config,
        timeout: timeout,
        cancelToken: cancelToken,
      );
      if (r.statusCode != 200) return Failure(_transportFailure(r));
      final body = _transportMap(r);
      final min = body['minAppVersion'];
      final free = switch (body['tiers']) {
        {'free': {'maxBytes': final int n}} when n > 0 => n,
        _ => null,
      };
      return Success(
        RemoteConfig(
          minAppVersion: min is String ? min : null,
          freeMaxBytes: free,
          oneDownload: body['oneDownload'] == true,
          v4: body['v4'] == true,
          v4PartSize: body['v4PartSize'] is int
              ? body['v4PartSize'] as int
              : null,
          cutThrough: body['cutThrough'] == true,
          splitKey: body['splitKey'] == true,
          oprf: body['oprf'] == true,
        ),
      );
    } on Object catch (e) {
      return Failure(_failureFrom(e, cancelToken));
    }
  }

  static bool _pathOccupied(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false) !=
      FileSystemEntityType.notFound;

  Future<void> _sleepCancellable(
    Duration delay,
    CancelToken? cancelToken,
  ) async {
    if (cancelToken == null) {
      await _sleep(delay);
      return;
    }
    if (cancelToken.isCancelled) throw cancelToken.cancelError!;
    final done = Completer<void>();
    unawaited(
      cancelToken.whenCancel.then((e) {
        if (!done.isCompleted) done.completeError(e);
      }),
    );
    unawaited(
      _sleep(delay).then((_) {
        if (!done.isCompleted) done.complete();
      }),
    );
    await done.future;
  }

  Future<Uint8List> _fetchV4PartBytes(
    String id,
    int partIndex, {
    int? rangeStart,
    int? rangeEnd,
    String? token,
    CancelToken? cancelToken,
  }) async {
    final uri = Uri.parse(
      _config.baseUrl,
    ).resolve(OdinEndPoint.v4Part(id, partIndex));
    var pendingAttempts = 0;
    var transientAttempts = 0;
    while (true) {
      if (cancelToken?.isCancelled ?? false) throw cancelToken!.cancelError!;
      HttpClientRequest? activeReq;
      var aborted = false;
      void onCancel() {
        aborted = true;
        try {
          activeReq?.abort();
        } catch (_) {}
      }

      unawaited(cancelToken?.whenCancel.then((_) => onCancel()));
      try {
        final req = await _client().getUrl(uri).timeout(_stallTimeout);
        activeReq = req;
        if (aborted || (cancelToken?.isCancelled ?? false)) {
          req.abort();
          throw cancelToken!.cancelError!;
        }
        req.headers.set('X-App-Version', _config.appVersion);
        if (token != null) req.headers.set('X-Odin-Download', token);
        if (rangeStart != null && rangeEnd != null) {
          req.headers.set(
            HttpHeaders.rangeHeader,
            'bytes=$rangeStart-$rangeEnd',
          );
        }
        final resp = await req.close().timeout(_stallTimeout);
        final builder = BytesBuilder(copy: false);
        await for (final chunk in resp.timeout(_stallTimeout)) {
          if (aborted || (cancelToken?.isCancelled ?? false)) {
            throw cancelToken!.cancelError!;
          }
          builder.add(chunk);
        }
        final bytes = builder.takeBytes();
        if (resp.statusCode == 200 || resp.statusCode == 206) {
          return bytes;
        }
        final bodyText = utf8.decode(bytes, allowMalformed: true);
        if (resp.statusCode == 404 &&
            bodyText.contains('part_pending') &&
            ++pendingAttempts <= 90) {
          await _sleepCancellable(const Duration(seconds: 1), cancelToken);
          continue;
        }
        if (resp.statusCode >= 500 && ++transientAttempts <= 3) {
          await _sleepCancellable(
            Duration(milliseconds: 500 * transientAttempts),
            cancelToken,
          );
          continue;
        }
        throw _V4HttpException(
          _statusFailure(
            resp.statusCode,
            body: bodyText,
            retryAfterHeader: resp.headers.value(HttpHeaders.retryAfterHeader),
          ),
        );
      } on _V4HttpException {
        rethrow;
      } on Object catch (e) {
        if (aborted || (cancelToken?.isCancelled ?? false)) {
          throw cancelToken!.cancelError!;
        }
        if (++transientAttempts <= 3 &&
            (e is SocketException ||
                e is HttpException ||
                e is TimeoutException)) {
          await _sleepCancellable(
            Duration(milliseconds: 500 * transientAttempts),
            cancelToken,
          );
          continue;
        }
        rethrow;
      } finally {
        activeReq = null;
      }
    }
  }

  Future<Result<DownloadResult, OdinFailure>> _downloadV4(
    ShareCode code,
    V3Keys keys,
    FileInfo info,
    String saveDir, {
    required OdinProgress? onProgress,
    required CancelToken? cancelToken,
    required bool autoExtract,
  }) async {
    try {
      await Directory(saveDir).create(recursive: true);
      final pSize = info.partSize ?? v4PartSize;
      final pCount =
          info.partCount ?? v4PartCountFor(info.ctSize, partSize: pSize);
      if (pSize <= 0 ||
          pSize % chunkCt != 0 ||
          pCount != v4PartCountFor(info.ctSize, partSize: pSize)) {
        return const Failure(
          OdinFailure(
            OdinFailureReason.corrupted,
            message: 'Invalid v4 part geometry.',
          ),
        );
      }
      final chunksPerPart = pSize ~/ chunkCt;
      final totalChunks = max(1, (info.size + chunkPt - 1) ~/ chunkPt);
      final token = info.once ? await _downloadToken(code.id) : null;
      var doneBytes = 0;
      var sawFinalChunk = false;

      Stream<Uint8List> decryptedChunks() async* {
        for (var pIdx = 0; pIdx < pCount; pIdx++) {
          final ctPart = await _fetchV4PartBytes(
            code.id,
            pIdx,
            token: token,
            cancelToken: cancelToken,
          );
          final expectedLen = v4PartLength(
            info.ctSize,
            pCount,
            pIdx,
            partSize: pSize,
          );
          if (ctPart.length != expectedLen) {
            throw const V3AuthException('v4 part length mismatch');
          }
          final startChunk = pIdx * chunksPerPart;
          final endChunk = min(startChunk + chunksPerPart, totalChunks);
          var pos = 0;
          for (var c = startChunk; c < endChunk; c++) {
            final isLast = c == totalChunks - 1;
            final ctChunkLen = isLast ? (ctPart.length - pos) : chunkCt;
            if (ctChunkLen < 16 || pos + ctChunkLen > ctPart.length) {
              throw const V3AuthException('v4 chunk truncated');
            }
            final slice = Uint8List.sublistView(ctPart, pos, pos + ctChunkLen);
            pos += ctChunkLen;
            final plain = await openChunk(
              keys,
              slice,
              c,
              isLast,
              pool: _pool(),
            );
            if (isLast) sawFinalChunk = true;
            doneBytes += plain.length;
            onProgress?.call(min(doneBytes, info.size), info.size);
            yield plain;
          }
          if (pos != ctPart.length) {
            throw const V3AuthException('v4 trailing ciphertext bytes');
          }
        }
      }

      if (info.isExtent && info.files.length > 1) {
        final baseName = safeFileName(
          info.name,
        ).replaceAll(RegExp(r'\.zip$', caseSensitive: false), '');
        var outDir = p.join(
          saveDir,
          baseName.isEmpty ? 'Odin files' : baseName,
        );
        if (_pathOccupied(outDir)) {
          var n = 2;
          while (_pathOccupied('$outDir ($n)')) {
            n++;
          }
          outDir = '$outDir ($n)';
        }
        // Stage into a hidden temp directory and atomically rename ONLY after
        // every chunk (including GCM isLast) authenticates.
        final stageDir = p.join(
          saveDir,
          '.odin-stage-${code.id}-${DateTime.now().microsecondsSinceEpoch}',
        );
        try {
          await decryptExtentDirectToDir(
            decryptedChunks(),
            info.files,
            stageDir,
          );
          if (!sawFinalChunk || doneBytes != info.size) {
            throw const V3AuthException('v4 extent stream truncated');
          }
          await Directory(stageDir).rename(outDir);
        } on Object {
          await _deleteQuietly(stageDir);
          rethrow;
        }
        return Success(
          DownloadResult(path: outDir, extracted: true, info: info),
        );
      }

      final singleName = safeFileName(
        info.files.length == 1 ? p.basename(info.files.single.path) : info.name,
      );
      var outPath = p.join(saveDir, singleName);
      if (_pathOccupied(outPath)) {
        final stem = p.basenameWithoutExtension(singleName);
        final ext = p.extension(singleName);
        var n = 2;
        while (_pathOccupied(p.join(saveDir, '$stem ($n)$ext'))) {
          n++;
        }
        outPath = p.join(saveDir, '$stem ($n)$ext');
      }
      final tmpFile = File(
        p.join(
          saveDir,
          '.odin-part-${code.id}-${DateTime.now().microsecondsSinceEpoch}',
        ),
      );
      final sink = tmpFile.openWrite();
      try {
        await for (final chunk in decryptedChunks()) {
          sink.add(chunk);
        }
        await sink.flush();
        await sink.close();
        if (!sawFinalChunk || doneBytes != info.size) {
          throw const V3AuthException('v4 single-file stream truncated');
        }
        await tmpFile.rename(outPath);
      } on Object {
        await sink.close();
        await _deleteQuietly(tmpFile.path);
        rethrow;
      }
      return Success(
        DownloadResult(path: outPath, extracted: false, info: info),
      );
    } on _V4HttpException catch (e) {
      return Failure(e.failure);
    } on V3AuthException catch (e) {
      return Failure(
        OdinFailure(OdinFailureReason.corrupted, message: e.message),
      );
    } on FormatException catch (e) {
      return Failure(
        OdinFailure(OdinFailureReason.corrupted, message: e.message),
      );
    } on Object catch (e) {
      return Failure(_failureFrom(e, cancelToken));
    }
  }

  @override
  Future<Result<DownloadResult, OdinFailure>> downloadSingleFile(
    ShareCode code,
    int fileIndex,
    String saveDir, {
    OdinProgress? onProgress,
    CancelToken? cancelToken,
  }) async {
    try {
      final V3Keys keys;
      final FileInfo info;
      switch (await _open(code, cancelToken)) {
        case Success(:final value):
          (keys, info) = value;
        case Failure(:final value):
          return Failure(value);
      }
      if (!info.isV4 || !info.isExtent) {
        return const Failure(
          OdinFailure(
            OdinFailureReason.invalidRequest,
            message: 'Selective download requires a v4 raw-extent share.',
          ),
        );
      }
      if (info.once) {
        return const Failure(
          OdinFailure(
            OdinFailureReason.invalidRequest,
            message: 'One-download shares must be downloaded in full.',
          ),
        );
      }
      if (fileIndex < 0 || fileIndex >= info.files.length) {
        return const Failure(
          OdinFailure(
            OdinFailureReason.invalidRequest,
            message: 'File index out of range.',
          ),
        );
      }
      final target = info.files[fileIndex];
      final plan = planSingleFileRanges(
        target,
        info.size,
        partSize: info.partSize ?? v4PartSize,
      );
      await Directory(saveDir).create(recursive: true);
      final fileName = safeFileName(p.basename(target.path));
      var outPath = p.join(saveDir, fileName);
      if (_pathOccupied(outPath)) {
        final stem = p.basenameWithoutExtension(fileName);
        final ext = p.extension(fileName);
        var n = 2;
        while (_pathOccupied(p.join(saveDir, '$stem ($n)$ext'))) {
          n++;
        }
        outPath = p.join(saveDir, '$stem ($n)$ext');
      }

      final token = info.once ? await _downloadToken(code.id) : null;

      Stream<Uint8List> decryptedSliceChunks() async* {
        for (final pr in plan.partRanges) {
          final ctSlice = await _fetchV4PartBytes(
            code.id,
            pr.partIndex,
            rangeStart: pr.byteStart,
            rangeEnd: pr.byteEnd,
            token: token,
            cancelToken: cancelToken,
          );
          final expectedLen = pr.byteEnd - pr.byteStart + 1;
          if (ctSlice.length != expectedLen) {
            throw const V3AuthException('selective range length mismatch');
          }
          var pos = 0;
          for (var c = pr.startChunk; c < pr.endChunk; c++) {
            final isLast = c == plan.totalChunks - 1;
            final ctChunkLen = isLast ? (ctSlice.length - pos) : chunkCt;
            if (ctChunkLen < 16 || pos + ctChunkLen > ctSlice.length) {
              throw const V3AuthException('selective chunk truncated');
            }
            final chunkBytes = Uint8List.sublistView(
              ctSlice,
              pos,
              pos + ctChunkLen,
            );
            pos += ctChunkLen;
            yield await openChunk(keys, chunkBytes, c, isLast, pool: _pool());
          }
        }
      }

      final tmpFile = File(
        p.join(
          saveDir,
          '.odin-single-${code.id}-${DateTime.now().microsecondsSinceEpoch}',
        ),
      );
      try {
        await decryptSingleExtentFile(
          decryptedSliceChunks(),
          plan.skipHead,
          target.size,
          tmpFile,
          onProgress: onProgress,
        );
        await tmpFile.rename(outPath);
      } on Object {
        await _deleteQuietly(tmpFile.path);
        rethrow;
      }
      onProgress?.call(target.size, target.size);
      final singleInfo = FileInfo(
        name: fileName,
        size: target.size,
        zipped: false,
        fileCount: 1,
        files: [FileEntry(path: target.path, size: target.size)],
        ctSize: ctLen(target.size),
        expiresAt: info.expiresAt,
        from: info.from,
        note: info.note,
        once: info.once,
        version: info.version,
        layout: info.layout,
      );
      return Success(
        DownloadResult(path: outPath, extracted: false, info: singleInfo),
      );
    } on _V4HttpException catch (e) {
      return Failure(e.failure);
    } on V3AuthException catch (e) {
      return Failure(
        OdinFailure(OdinFailureReason.corrupted, message: e.message),
      );
    } on FormatException catch (e) {
      return Failure(
        OdinFailure(OdinFailureReason.corrupted, message: e.message),
      );
    } on Object catch (e) {
      return Failure(_failureFrom(e, cancelToken));
    }
  }

  @override
  Future<Result<UploadResult, OdinFailure>> uploadV4Extent(
    List<String> inputPaths, {
    int expiryDays = 1,
    bool once = false,
    bool splitKey = true,
    bool oprf = false,
    String? from,
    String? note,
    String? customerId,
    void Function(ShareCode code)? onLinkReady,
    OdinProgress? onProgress,
    CancelToken? cancelToken,
  }) async {
    try {
      final layout = await RawExtentLayout.prepare(inputPaths);
      final rng = Random.secure();
      final String secret;
      final String? wantedId;
      final useOprf = !splitKey && oprf;
      if (splitKey) {
        secret = ShareCode.randomV4Link().secret;
        wantedId = null;
      } else {
        secret = ShareCode.newWords();
        wantedId = await ShareCode.wordsIdFor(secret);
      }
      final salt = Uint8List.fromList(
        List.generate(16, (_) => rng.nextInt(256)),
      );

      final manifestObj = <String, Object?>{
        'v': 4,
        'layout': 'extent',
        'name': layout.displayName,
        'size': layout.totalPlainSize,
        'zipped': false,
        'fileCount': layout.entries.length,
        'files': layout.toManifestFiles(),
        if (from != null && from.trim().isNotEmpty) 'from': from.trim(),
        if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
      };
      if (utf8.encode(jsonEncode(manifestObj)).length > manifestCtMax - 16) {
        return const Failure(
          OdinFailure(
            OdinFailureReason.tooManyFiles,
            message: 'Too many files for a single v4 extent manifest.',
          ),
        );
      }

      final V3Keys keys;
      final OdinHttpResponse initResp;
      if (useOprf) {
        final (:blindScalar, :blinded) = oprfBlind(secret);
        initResp = await _transport.send(
          method: 'POST',
          path: OdinEndPoint.v4Shares,
          headers: {'X-Odin-Customer': ?customerId},
          jsonBody: {
            'id': ?wantedId,
            'ctSize': layout.ctSize,
            'expiryDays': expiryDays,
            'salt': base64Url.encode(salt).replaceAll('=', ''),
            'layout': 'extent',
            'oprf': true,
            'blinded': base64Url.encode(blinded).replaceAll('=', ''),
            if (once) 'once': true,
          },
          timeout: _stallTimeout,
          cancelToken: cancelToken,
        );
        if (initResp.statusCode != 200) {
          return Failure(_transportFailure(initResp));
        }
        final initBody = _transportMap(initResp);
        final id = initBody['id'] as String;
        final uploadToken = initBody['uploadToken'] as String;
        final oprfEvaluated = base64Url.decode(
          base64Url.normalize(initBody['oprfEvaluated'] as String),
        );
        final oprfOut = oprfFinalize(secret, blindScalar, oprfEvaluated);
        keys = await V3Keys.deriveFromOprf(oprfOut, salt);
        final sealedManifest = await sealManifest(keys, manifestObj);
        final manifestResp = await _transport.send(
          method: 'PUT',
          path: OdinEndPoint.v4Manifest(id),
          headers: {HttpHeaders.authorizationHeader: 'Bearer $uploadToken'},
          jsonBody: {
            'manifest': base64Url.encode(sealedManifest).replaceAll('=', ''),
          },
          timeout: _stallTimeout,
          cancelToken: cancelToken,
        );
        if (manifestResp.statusCode != 204) {
          return Failure(_transportFailure(manifestResp));
        }
      } else {
        keys = await V3Keys.derive(secret, salt);
        final sealedManifest = await sealManifest(keys, manifestObj);
        initResp = await _transport.send(
          method: 'POST',
          path: OdinEndPoint.v4Shares,
          headers: {'X-Odin-Customer': ?customerId},
          jsonBody: {
            'id': ?wantedId,
            'ctSize': layout.ctSize,
            'expiryDays': expiryDays,
            'salt': base64Url.encode(salt).replaceAll('=', ''),
            'manifest': base64Url.encode(sealedManifest).replaceAll('=', ''),
            'layout': 'extent',
            if (once) 'once': true,
          },
          timeout: _stallTimeout,
          cancelToken: cancelToken,
        );
        if (initResp.statusCode != 200) {
          return Failure(_transportFailure(initResp));
        }
      }
      final initBody = _transportMap(initResp);
      final id = initBody['id'] as String;
      final ownerSecret = initBody['ownerSecret'] as String;
      final uploadToken = initBody['uploadToken'] as String;
      final expiresAt = DateTime.parse(initBody['expiresAt'] as String);
      final partCount = initBody['partCount'] as int;
      final presigned = initBody['presignedPutUrls'] is List
          ? (initBody['presignedPutUrls'] as List).cast<String>()
          : null;

      final shareCode = ShareCode(id, secret);
      // Cut-through: share link is valid and openable immediately before part 0 finishes!
      onLinkReady?.call(shareCode);

      var uploadedBytes = 0;
      for (var pIdx = 0; pIdx < partCount; pIdx++) {
        if (cancelToken?.isCancelled ?? false) return const Failure(_cancelled);
        final ctPart = await encryptExtentPart(
          keys,
          layout,
          pIdx,
          pool: _pool(),
        );
        var uploadedDirect = false;
        if (presigned != null && pIdx < presigned.length) {
          final putReq = await _client()
              .putUrl(Uri.parse(presigned[pIdx]))
              .timeout(_stallTimeout);
          putReq.contentLength = ctPart.length;
          putReq.add(ctPart);
          final putResp = await putReq.close().timeout(_stallTimeout);
          await putResp.drain<void>().catchError((_) {});
          if (putResp.statusCode >= 200 && putResp.statusCode < 300) {
            final ackResp = await _transport.send(
              method: 'POST',
              path: OdinEndPoint.v4PartAck(id, pIdx),
              headers: {HttpHeaders.authorizationHeader: 'Bearer $uploadToken'},
              timeout: _stallTimeout,
              cancelToken: cancelToken,
            );
            if (ackResp.statusCode != 200) {
              return Failure(_transportFailure(ackResp));
            }
            uploadedDirect = true;
          } else if (putResp.statusCode != 403) {
            return Failure(
              OdinFailure(
                OdinFailureReason.unknown,
                statusCode: putResp.statusCode,
                message:
                    'Direct R2 part upload failed (${putResp.statusCode}).',
              ),
            );
          }
          // On HTTP 403 (e.g. 15-minute presigned PUT expired during a slow
          // multi-GB upload), fall through to the 24-hour Worker-proxied PUT.
        }
        if (!uploadedDirect) {
          final putUri = Uri.parse(
            _config.baseUrl,
          ).resolve(OdinEndPoint.v4Part(id, pIdx));
          final putReq = await _client().putUrl(putUri).timeout(_stallTimeout);
          putReq.headers.set('X-App-Version', _config.appVersion);
          putReq.headers.set(
            HttpHeaders.authorizationHeader,
            'Bearer $uploadToken',
          );
          putReq.headers.set(
            HttpHeaders.contentTypeHeader,
            'application/octet-stream',
          );
          putReq.contentLength = ctPart.length;
          putReq.add(ctPart);
          final putResp = await putReq.close().timeout(_stallTimeout);
          final respText = await _readHttpResponseText(
            putResp,
            timeout: _stallTimeout,
          );
          if (putResp.statusCode != 200) {
            return Failure(
              _statusFailure(
                putResp.statusCode,
                body: respText,
                retryAfterHeader: putResp.headers.value(
                  HttpHeaders.retryAfterHeader,
                ),
              ),
            );
          }
        }
        uploadedBytes += ctPart.length;
        onProgress?.call(min(uploadedBytes, layout.ctSize), layout.ctSize);
      }

      return Success(
        UploadResult(
          code: shareCode,
          ownerSecret: ownerSecret,
          expiresAt: expiresAt,
          once: once,
        ),
      );
    } on Object catch (e) {
      return Failure(_failureFrom(e, cancelToken));
    }
  }

  @override
  Future<Result<LinkActivity?, OdinFailure>> linkActivity(
    String id,
    String ownerSecret, {
    CancelToken? cancelToken,
  }) async {
    try {
      final r = await _transport.send(
        method: 'GET',
        path: OdinEndPoint.upload(id),
        headers: {'Authorization': 'Bearer $ownerSecret'},
        cancelToken: cancelToken,
      );
      if (r.statusCode != 200) return Failure(_transportFailure(r));
      return Success(switch (_transportMap(r)) {
        {'downloaded': true} => LinkActivity.downloaded,
        {'opened': true} => LinkActivity.opened,
        {'opened': false} => LinkActivity.notOpened,
        _ => null,
      });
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
        final r = await _transport.send(
          method: 'DELETE',
          path: OdinEndPoint.upload(id),
          timeout: _stallTimeout,
          headers: {'Authorization': 'Bearer $ownerSecret'},
          cancelToken: cancelToken,
        );
        if (r.statusCode == 204) {
          _openCache.removeWhere((code, _) => code.id == id);
          return const Success(null);
        }
        if (r.statusCode != 404) return Failure(_transportFailure(r));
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
    final mapExists = await mapFile.exists();
    final mapTmpFile = File('${mapFile.path}.tmp');
    final mapTmpExists = await mapTmpFile.exists();

    _ChunkBitmap emptyBitmap() => _ChunkBitmap._(
      totalChunks: totalChunks,
      ctSize: ctSize,
      bits: Uint8List(bitBytes),
      completedCount: 0,
      completedCtBytes: 0,
    );

    if (mapExists) {
      if (partExists) {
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
                if (mapTmpExists) {
                  await _deleteQuietly(mapTmpFile.path);
                }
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
          // Corrupt or unreadable map: fall through to fresh reset below.
        }
      }
      // A parallel-download map existed but failed validation (or partFile was
      // missing). Never trust `partLen ~/ chunkPt` because partFile may hold
      // unverified sparse holes from out-of-order range writes; start fresh.
      await _deleteMapFiles(mapFile);
      if (partExists) {
        await (await partFile.open(mode: FileMode.write)).close();
      }
      return emptyBitmap();
    }

    if (mapTmpExists) {
      // A stray `.map.tmp` without a valid `.map` indicates a crash during
      // parallel map persistence. Reset to 0 rather than trusting `partLen`.
      await _deleteQuietly(mapTmpFile.path);
      if (partExists) {
        await (await partFile.open(mode: FileMode.write)).close();
      }
      return emptyBitmap();
    }

    // Backward-compatible sequential prefix resume from an existing `.odin-part`
    // file (no parallel sidecar map present).
    final prefix = partExists ? min(partLen ~/ chunkPt, totalChunks - 1) : 0;
    final bmp = emptyBitmap();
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
/// Delegates to [fastCheckZipEntryCount] (single-syscall Central Directory
/// validation off the caller isolate).
Future<void> checkZipEntryCount(String zipPath) =>
    fastCheckZipEntryCount(zipPath);

/// Extracts the zip at [zipPath] into [outDir] off the main isolate.
///
/// Delegates to [fastExtractZip], preserving every security check and atomic
/// staging invariant while streaming STORE entries with a 1 MiB reusable buffer.
Future<void> extractZip(
  String zipPath,
  String outDir, {
  int maxBytes = maxExtractedBytes,
}) => fastExtractZip(zipPath, outDir, maxBytes: maxBytes);

/// The most an archive may write when extracted: the largest tier.
const maxExtractedBytes = 5 * 1024 * 1024 * 1024;

final _unsafeNameChars = RegExp(
  r'[\x00-\x1f\x7f-\x9f<>:"|?*\u202A-\u202E\u2066-\u2069]',
);
final _windowsReserved = RegExp(
  r'^(?:CON|PRN|AUX|NUL|COM[1-9\u00b9\u00b2\u00b3]|LPT[1-9\u00b9\u00b2\u00b3]|CONIN\$|CONOUT\$)(?:\s*\.|$)',
  caseSensitive: false,
);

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
    404 when message == 'used' => OdinFailureReason.linkUsed,
    // 401 is an expired upload token: the upload is gone.
    401 || 404 => OdinFailureReason.notFound,
    400 when message == 'one-download links are not available' =>
      OdinFailureReason.oneDownloadUnavailable,
    400 || 411 => OdinFailureReason.invalidRequest,
    403 => OdinFailureReason.wrongCode,
    413 => OdinFailureReason.tooLarge,
    426 => OdinFailureReason.updateRequired,
    422 => OdinFailureReason.corrupted,
    429 when message == 'daily_limit' => OdinFailureReason.dailyLimit,
    429 when message == 'in_use' => OdinFailureReason.linkInUse,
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

Map<String, dynamic> _transportMap(OdinHttpResponse r) =>
    _decodeJsonMap(r.body);

OdinFailure _transportFailure(OdinHttpResponse r) => _statusFailure(
  r.statusCode,
  body: r.body,
  retryAfterHeader: r.header(HttpHeaders.retryAfterHeader),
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

/// [_sourceMissing] or [_sourceChanged] when the bytes to send are not the
/// ones the job was made from; null when they are.
Future<OdinFailure?> sourceProblem(UploadJob job) async {
  if (job.virtualZip case final vzip?) {
    return switch (await vzip.verifySources()) {
      VirtualZipSourceStatus.ok => null,
      VirtualZipSourceStatus.missing => _sourceMissing,
      VirtualZipSourceStatus.changed => _sourceChanged,
    };
  }
  final stat = await File(job.sourcePath).stat();
  if (stat.type == FileSystemEntityType.notFound) return _sourceMissing;
  if (stat.type != FileSystemEntityType.file ||
      stat.size != job.sourceSize ||
      stat.modified.millisecondsSinceEpoch != job.sourceMtimeMs) {
    return _sourceChanged;
  }
  return null;
}

const _sourceMissing = OdinFailure(
  OdinFailureReason.sourceMissing,
  message: 'The file is no longer on this device. Choose it again.',
);

bool _isSourceFailure(OdinFailure f) =>
    f.reason == OdinFailureReason.sourceChanged ||
    f.reason == OdinFailureReason.sourceMissing;

/// A dropped connection, a stall, an odd reply, or a busy server: worth
/// another try. A request the server refused, a cancel, or a full disk is not.
bool isRetryableFailure(OdinFailure f) => switch (f.statusCode) {
  null => f.reason == OdinFailureReason.unknown,
  408 || 429 || 500 || 502 || 503 || 504 =>
    f.reason != OdinFailureReason.billingUnavailable &&
        f.reason != OdinFailureReason.dailyLimit &&
        f.reason != OdinFailureReason.linkInUse,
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

Future<void> _writeFileAtomic(File target, Uint8List bytes) async {
  final tmp = File('${target.path}.tmp');
  await tmp.writeAsBytes(bytes, flush: true);
  await tmp.rename(target.path);
}

Future<void> _deleteMapFiles(File mapFile) async {
  await _deleteQuietly(mapFile.path);
  await _deleteQuietly('${mapFile.path}.tmp');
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

final class _V4HttpException implements Exception {
  const _V4HttpException(this.failure);
  final OdinFailure failure;
}
