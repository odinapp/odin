import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:odin/amenities/app_info/amenity.dart';
import 'package:flutter/services.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/cache_sweeper.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/logger.dart';
import 'package:odin/services/transfer_tracker.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:rxdart/rxdart.dart';

/// How long the worker keeps an unfinished upload (its KV TTL).
const _uploadingLifetime = Duration(hours: 24);

enum _ForegroundOp { none, upload, download }

/// What the foreground upload is doing, for the progress text.
enum UploadPhase { preparing, uploading, finishing }

class _ForegroundUpload {
  _ForegroundUpload({
    required this.token,
    required this.files,
    required this.done,
  });

  final CancelToken token;
  final List<File> files;
  final Future<void> done;
  String? id;
  core.UploadJob? job;
  core.UploadResult? completed;
}

/// Returns the folders holding app-made copies of picked or shared files.
///
/// Only Android (`<cache>/file_picker`, `<cache>/shared`) and iOS
/// (`Directory.systemTemp`, top-level only) make copies; desktop platforms
/// return direct user paths and must never treat temp folders as copy roots.
Future<({List<String> recursive, List<String> direct})> defaultCopyRoots({
  required bool isWeb,
  required bool isAndroid,
  required bool isIOS,
  required Future<String?> Function() temporaryDir,
  required String Function() systemTempPath,
}) async {
  if (isWeb) return (recursive: const <String>[], direct: const <String>[]);
  final recursive = <String>[];
  final direct = <String>[];
  Future<void> addWithResolved(List<String> target, String path) async {
    final norm = p.normalize(path);
    if (!target.contains(norm)) target.add(norm);
    try {
      final resolved = p.normalize(
        await Directory(norm).resolveSymbolicLinks(),
      );
      if (!target.contains(resolved)) target.add(resolved);
    } on FileSystemException {
      // Directory doesn't exist yet.
    }
  }

  if (isAndroid) {
    try {
      final cache = await temporaryDir();
      if (cache != null && cache.isNotEmpty) {
        await addWithResolved(recursive, p.join(cache, 'file_picker'));
        await addWithResolved(recursive, p.join(cache, 'shared'));
      }
    } on Object {
      // No path_provider (tests, unsupported platform).
    }
  }
  if (isIOS) {
    await addWithResolved(direct, systemTempPath());
  }
  return (recursive: recursive, direct: direct);
}

class OdinNotifier with ChangeNotifier {
  OdinNotifier({
    core.OdinRepository Function(core.OdinClientConfig config)?
    repositoryFactory,
    Future<String> Function()? saveDirProvider,
    TransferHost? transferHost,
    Future<String?> Function(String path)? publishDownload,
    List<String>? cachedCopyRoots,
    List<String>? directCopyRoots,
    String Function()? appVersion,
    BillingService? billing,
  }) : _repositoryFactory = repositoryFactory,
       _billingOverride = billing,
       _saveDirProvider = saveDirProvider,
       _publishDownload =
           publishDownload ??
           (!kIsWeb && Platform.isAndroid ? _publishToDownloads : null),
       _cachedCopyRoots = cachedCopyRoots,
       _directCopyRoots = directCopyRoots,
       _appVersion = appVersion ?? _defaultAppVersion,
       transfers = TransferTracker(
         transferHost ?? TransferTracker.platformHost(),
       );

  final core.OdinRepository Function(core.OdinClientConfig config)?
  _repositoryFactory;
  final Future<String> Function()? _saveDirProvider;
  final String Function() _appVersion;

  static String _defaultAppVersion() => AppInfoAmenity.instance.info.version;

  final BillingService? _billingOverride;
  BillingService? get _billing =>
      _billingOverride ??
      (locator.isRegistered<BillingService>()
          ? locator<BillingService>()
          : null);

  /// The RevenueCat id, sent only for subscribers so the server can check the
  /// plan. Free users never send it.
  String? get _customerId {
    final billing = _billing;
    return billing != null && billing.tier.isPaid ? billing.appUserId : null;
  }

  /// Moves a finished download somewhere the user can find it (Android: the
  /// public Downloads folder). Returns the new path, or null to keep it.
  final Future<String?> Function(String path)? _publishDownload;

  /// Folders holding app-made copies of picked or shared files.
  final List<String>? _cachedCopyRoots;
  final List<String>? _directCopyRoots;

  static const _downloadsChannel = MethodChannel('com.odin.odin/downloads');

  static Future<String?> _publishToDownloads(String path) =>
      _downloadsChannel.invokeMethod<String>('publish', {'path': path});

  /// Opens a download published to Android's Downloads folder via MediaStore,
  /// avoiding `open_filex`'s storage-permission checks. Returns null when not
  /// handled (caller falls back to `OpenFilex`), `''` on success, or an error
  /// message to show.
  static Future<String?> openPublishedDownload(
    String path, {
    required bool extracted,
    bool? isAndroid,
    MethodChannel? channel,
  }) async {
    final android = isAndroid ?? (!kIsWeb && Platform.isAndroid);
    if (!android || !path.contains('/Download/')) return null;
    try {
      final handled = await (channel ?? _downloadsChannel).invokeMethod<bool>(
        'open',
        {'path': path, 'extracted': extracted},
      );
      return handled == true ? '' : null;
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      return e.message ?? 'Could not open file.';
    }
  }

  /// Shares a download published to Android's Downloads folder via its
  /// MediaStore content URIs. Returns false when the caller should fall back.
  static Future<bool> sharePublishedDownload(
    String path, {
    required bool extracted,
    bool? isAndroid,
    MethodChannel? channel,
  }) async {
    final android = isAndroid ?? (!kIsWeb && Platform.isAndroid);
    if (!android || !path.contains('/Download/')) return false;
    try {
      final handled = await (channel ?? _downloadsChannel).invokeMethod<bool>(
        'share',
        {'path': path, 'extracted': extracted},
      );
      return handled == true;
    } on Object {
      return false;
    }
  }

  /// The upload started from the upload page, so Cancel can delete it.
  _ForegroundUpload? _foregroundUpload;

  /// Keeps Android's foreground service up while anything transfers.
  final TransferTracker transfers;

  double _progress = 0;
  int _progressPercentage = 0;

  List<File> selectedFiles = [];
  int selectedFilesSize = 0;

  // A cancelled token stays cancelled, so each operation gets a new one.
  CancelToken _cancelToken = CancelToken();
  CancelToken _lookupToken = CancelToken();
  _ForegroundOp _activeOp = _ForegroundOp.none;
  Future<void>? _activeDownload;
  bool _disposed = false;

  bool get hasForegroundTransfer => _activeOp != _ForegroundOp.none;

  double get progress => _progress;
  int get progressPercentage => _progressPercentage;

  core.TransferRate _rate = core.TransferRate();

  /// Bytes done and in total for the foreground upload or download.
  int transferDone = 0;
  int transferTotal = 0;

  /// "12.3 MB/s · about 2 min left" for the foreground transfer, or null
  /// until the speed is known.
  String? get transferStats => _rate.describe(transferTotal);

  UploadPhase get uploadPhase => _foregroundUpload?.job == null
      ? UploadPhase.preparing
      : transferTotal > 0 && transferDone >= transferTotal
      ? UploadPhase.finishing
      : UploadPhase.uploading;

  void _resetRate() {
    _rate = core.TransferRate();
    transferDone = 0;
    transferTotal = 0;
  }

  // Upload
  core.UploadResult? uploadResult;
  core.OdinFailure? uploadFailure;

  // Lookup (the decrypted manifest)
  core.ShareCode? _code;
  core.FileInfo? fileInfo;
  core.OdinFailure? fileInfoFailure;

  // Download
  core.DownloadResult? downloadResult;
  core.OdinFailure? downloadFailure;

  // Pending uploads
  final List<core.PendingUpload> _pendingItems = [];
  bool _pendingLoaded = false;
  Future<void>? _loadFuture;
  Future<void> _saveQueue = Future<void>.value();
  final _deletedIds = <String>{};
  final _deletingIds = <String>{};
  List<core.PendingUpload> get pendingItems => List.unmodifiable(_pendingItems);

  /// Server id to the cancel token of an upload running now.
  final _running = <String, CancelToken>{};
  final _runningProgress = <String, double>{};
  final _runFutures = <String, Future<void>>{};
  final _deleteTokens = <CancelToken>{};

  bool isUploading(core.PendingUpload u) => _running.containsKey(u.id);

  bool isDeleting(core.PendingUpload u) => _deletingIds.contains(u.id);

  /// 0..1 for an upload running now, otherwise null.
  double? uploadProgressOf(core.PendingUpload u) => _runningProgress[u.id];

  // Status streams
  final _apiStatusSubject = BehaviorSubject<ApiStatus>.seeded(ApiStatus.init);
  final _miniApiStatusSubject = BehaviorSubject<ApiStatus>.seeded(
    ApiStatus.init,
  );

  Stream<ApiStatus> get apiStatusStream => _apiStatusSubject.stream;
  ApiStatus? get apiStatus => _apiStatusSubject.valueOrNull;

  Stream<ApiStatus> get miniApiStatusStream => _miniApiStatusSubject.stream;
  ApiStatus? get miniApiStatus => _miniApiStatusSubject.valueOrNull;

  set apiStatus(ApiStatus? value) {
    if (_disposed) return;
    _apiStatusSubject.add(value ?? ApiStatus.init);
    notifyListeners();
  }

  set miniApiStatus(ApiStatus? value) {
    if (_disposed) return;
    _miniApiStatusSubject.add(value ?? ApiStatus.init);
    notifyListeners();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelToken.cancel();
    _lookupToken.cancel();
    for (final token in List.of(_running.values)) {
      token.cancel();
    }
    for (final token in List.of(_deleteTokens)) {
      token.cancel();
    }
    _deleteTokens.clear();
    _apiStatusSubject.close();
    _miniApiStatusSubject.close();
    super.dispose();
  }

  Future<T> _withDeleteToken<T>(
    Future<T> Function(CancelToken token) fn,
  ) async {
    final token = CancelToken();
    if (_disposed) token.cancel();
    _deleteTokens.add(token);
    try {
      return await fn(token);
    } finally {
      _deleteTokens.remove(token);
    }
  }

  /// The site that serves `/d/<id>` links: the worker itself.
  Uri get linkBase =>
      Uri.parse(locator<EnvironmentService>().environment.apiUrl);

  Future<core.OdinRepository> _createRepository() async {
    final envService = locator<EnvironmentService>();
    if (!envService.isInitialized) {
      await envService.init();
    }
    final config = core.OdinClientConfig(
      environment: envService.environment,
      appVersion: _appVersion(),
    );
    return _repositoryFactory?.call(config) ??
        core.OdinRepositoryImpl(config: config);
  }

  Future<String> getSaveDirectory() async {
    if (_saveDirProvider != null) {
      return _saveDirProvider();
    }
    if (Platform.isAndroid) {
      // External app-specific storage is visible to file managers and
      // openable by other apps, unlike internal app documents storage.
      // No special permissions required for the app's own external directory.
      final extDir = await getExternalStorageDirectory();
      if (extDir != null) return extDir.path;
      // Fallback if external storage is unavailable (e.g. emulated device
      // without an SD card partition).
      return (await getApplicationDocumentsDirectory()).path;
    }
    if (Platform.isIOS) {
      final dir = await getApplicationDocumentsDirectory();
      return dir.path;
    }
    // Desktop: prefer Downloads, fall back to Documents
    try {
      final downloads = await getDownloadsDirectory();
      if (downloads != null) return downloads.path;
    } catch (_) {}
    final docs = await getApplicationDocumentsDirectory();
    return docs.path;
  }

  void _updateProgressState(int done, int total) {
    if (total <= 0) return;
    _rate.add(done);
    transferDone = done;
    transferTotal = total;
    _progress = (done / total).clamp(0.0, 1.0);
    _progressPercentage = (_progress * 100).toInt();
  }

  void _setProgress(int done, int total) {
    if (total <= 0) return;
    _updateProgressState(done, total);
    notifyListeners();
  }

  // --- Upload ---

  /// Clears stale upload fields before starting a new upload (no notification,
  /// safe to call from `initState`).
  void resetUpload(List<File> files) {
    _foregroundUpload = null;
    selectedFiles = files;
    selectedFilesSize = 0;
    _resetRate();
    _progress = 0;
    _progressPercentage = 0;
    uploadResult = null;
    uploadFailure = null;
  }

  Future<void> upload(List<File> files) async {
    _cancelToken.cancel();
    final cancel = _cancelToken = CancelToken();
    final done = Completer<void>();
    final fg = _ForegroundUpload(
      token: cancel,
      files: List.of(files),
      done: done.future,
    );
    _foregroundUpload = fg;
    _activeOp = _ForegroundOp.upload;
    selectedFiles = files;
    selectedFilesSize = 0;
    _resetRate();
    _progress = 0;
    _progressPercentage = 0;
    uploadResult = null;
    uploadFailure = null;
    apiStatus = ApiStatus.loading;
    final transfer = transfers.begin(upload: true);

    core.OdinRepository? repo;
    core.UploadJob? preparedJob;
    core.Result<core.UploadResult, core.OdinFailure> result;
    try {
      var totalSize = 0;
      for (final file in files) {
        totalSize += await file.length();
      }
      if (cancel != _cancelToken || cancel.isCancelled) return;
      selectedFilesSize = totalSize;
      notifyListeners();

      final activeRepo = repo = await _createRepository();
      if (cancel != _cancelToken || cancel.isCancelled) return;

      final prepared = await activeRepo.prepareUpload([
        for (final f in files) f.path,
      ], expiryDays: _billing?.defaultExpiryDays ?? 1);
      switch (prepared) {
        case core.Success(:final value):
          preparedJob = value;
          fg.job = value;
          if (cancel != _cancelToken || cancel.isCancelled) {
            await _withDeleteToken(
              (token) => activeRepo.abortUpload(value, cancelToken: token),
            ); // Removes a temp zip.
            return;
          }
          result = await _run(
            activeRepo,
            value,
            cancel,
            transfer: transfer,
            runFuture: done.future,
            onUploadId: (id) => fg.id = id,
            onProgress: (sent, total) {
              if (cancel == _cancelToken) {
                _updateProgressState(sent, total);
              }
            },
          );
          if (result case core.Success(:final value)) {
            fg.completed = value;
          }
        case core.Failure(:final value):
          result = core.Failure(value);
      }
    } on Object catch (e) {
      logger.d('[OdinNotifier]: upload setup failed: $e');
      if (cancel != _cancelToken) return;
      result = const core.Failure(
        core.OdinFailure(
          core.OdinFailureReason.invalidRequest,
          message: 'Could not read the selected files.',
        ),
      );
    } finally {
      transfers.end(transfer);
      repo?.close();
      final id = preparedJob?.id;
      if (id != null && _runFutures[id] == done.future) {
        _runFutures.remove(id);
      }
      if (identical(_foregroundUpload, fg)) {
        _foregroundUpload = null;
      }
      if (!done.isCompleted) done.complete();
      if (cancel == _cancelToken && _activeOp == _ForegroundOp.upload) {
        _activeOp = _ForegroundOp.none;
      }
    }

    // The user left this upload; it lives on in "Your uploads".
    if (cancel != _cancelToken) return;

    switch (result) {
      case core.Success(:final value):
        uploadResult = value;
        apiStatus = ApiStatus.success;
        unawaited(_dropCachedCopies(files));
      case core.Failure(:final value):
        uploadFailure = value;
        apiStatus = ApiStatus.failed;
        logger.d('[OdinNotifier]: upload failed: ${value.reason} $value');
        if (value.reason == core.OdinFailureReason.updateRequired) {
          requireUpdate();
        }
    }
  }

  static bool _isPermanentUploadFailure(core.OdinFailureReason reason) =>
      switch (reason) {
        core.OdinFailureReason.notFound ||
        core.OdinFailureReason.sourceChanged ||
        core.OdinFailureReason.tooLarge ||
        core.OdinFailureReason.invalidRequest ||
        core.OdinFailureReason.tooManyFiles ||
        core.OdinFailureReason.corrupted => true,
        _ => false,
      };

  /// Runs [job] to the end, persisting it after every step so a killed app
  /// can resume it.
  Future<core.Result<core.UploadResult, core.OdinFailure>> _run(
    core.OdinRepository repo,
    core.UploadJob job,
    CancelToken cancel, {
    required Object transfer,
    DateTime? createdAt,
    Future<void>? runFuture,
    void Function(String id)? onUploadId,
    void Function(int done, int total)? onProgress,
  }) async {
    final created = createdAt ?? DateTime.now();
    final ownCompleter = runFuture == null ? Completer<void>() : null;
    final trackedFuture = runFuture ?? ownCompleter!.future;
    var trackedId = job.id;
    if (trackedId != null) {
      _running[trackedId] = cancel;
      _runFutures[trackedId] = trackedFuture;
    }
    final stopwatch = Stopwatch()..start();
    int? firstDone;

    try {
      final result = await repo.runUpload(
        job,
        cancelToken: cancel,
        customerId: _customerId,
        onProgress: (done, total) {
          firstDone ??= done;
          final id = job.id;
          if (id != null && total > 0) {
            _runningProgress[id] = (done / total).clamp(0.0, 1.0);
          }
          transfers.progress(transfer, done, total);
          onProgress?.call(done, total);
          notifyListeners();
        },
        onJobUpdate: (j) {
          final id = j.id!;
          onUploadId?.call(id);
          if (_deletedIds.contains(id)) return null;
          trackedId = id;
          _running[id] = cancel;
          _runFutures[id] = trackedFuture;
          final itemCreated = j.createdAt ?? created;
          return _upsertPending(
            core.PendingUpload(
              id: id,
              code: core.ShareCode(id, j.secret),
              ownerSecret: j.ownerSecret,
              expiresAt: itemCreated.add(_uploadingLifetime),
              createdAt: itemCreated,
              fileSummary: j.fileSummary,
              job: j,
            ),
          );
        },
      );
      stopwatch.stop();

      switch (result) {
        case core.Success(:final value):
          _logThroughput(job, job.ctSize - (firstDone ?? 0), stopwatch.elapsed);
          if (_deletedIds.contains(value.code.id)) break;
          await _upsertPending(
            core.PendingUpload(
              id: value.code.id,
              code: value.code,
              ownerSecret: value.ownerSecret,
              expiresAt: value.expiresAt,
              createdAt: job.createdAt ?? created,
              fileSummary: job.fileSummary,
            ),
          );
        case core.Failure(:final value):
          if (value.reason == core.OdinFailureReason.updateRequired) {
            requireUpdate();
          }
          if (job.id == null) {
            // It never reached the server, so there is nothing to resume.
            await _withDeleteToken(
              (token) => repo.abortUpload(job, cancelToken: token),
            );
            if (job.isTempZip) await core.deleteTempZip(job.sourcePath);
          } else if (_isPermanentUploadFailure(value.reason)) {
            await _withDeleteToken(
              (token) => repo.abortUpload(job, cancelToken: token),
            );
            await _removePending(job.id!);
            if (job.isTempZip) await core.deleteTempZip(job.sourcePath);
          }
        // Retryable failures (cancelled, unknown, rateLimited) stay saved.
      }
      return result;
    } finally {
      stopwatch.stop();
      final id = trackedId ?? job.id;
      if (id != null) {
        if (_running[id] == cancel) {
          _running.remove(id);
          _runningProgress.remove(id);
        }
        if (ownCompleter != null && _runFutures[id] == trackedFuture) {
          _runFutures.remove(id);
        }
      }
      if (ownCompleter != null && !ownCompleter.isCompleted) {
        ownCompleter.complete();
      }
      notifyListeners();
    }
  }

  void _logThroughput(core.UploadJob job, int bytes, Duration elapsed) {
    final seconds = elapsed.inMicroseconds / 1e6;
    if (bytes <= 0 || seconds <= 0) return;
    logger.i(
      '[upload] encrypt+send: ${_mibPerSecond(bytes, seconds)} MiB/s '
      '($bytes bytes in ${seconds.toStringAsFixed(2)} s)',
    );
    if (kDebugMode) {
      unawaited(_logEncryptThroughput(job));
    }
  }

  /// Encrypts the first part of the source again with a throwaway key, off the
  /// network, to log the cipher speed alone. A temp zip is already deleted.
  Future<void> _logEncryptThroughput(core.UploadJob job) async {
    try {
      final source = File(job.sourcePath);
      if (!await source.exists() || job.sourceSize == 0) return;
      final random = Random.secure();
      // A throwaway v3-style secret: skips the words key step.
      final keys = await core.V3Keys.derive(
        List.generate(20, (_) => 'ABCDEFGHJK'[random.nextInt(10)]).join(),
        List.generate(16, (_) => random.nextInt(256)),
      );
      final stopwatch = Stopwatch()..start();
      var bytes = 0;
      await for (final chunk in core.encryptPart(
        keys,
        source,
        job.sourceSize,
        1,
      )) {
        bytes += chunk.length;
      }
      final seconds = stopwatch.elapsedMicroseconds / 1e6;
      logger.i(
        '[upload] encrypt only: ${_mibPerSecond(bytes, seconds)} MiB/s '
        '($bytes bytes in ${seconds.toStringAsFixed(3)} s)',
      );
    } catch (e) {
      logger.d('[upload] encrypt benchmark skipped: $e');
    }
  }

  static String _mibPerSecond(int bytes, double seconds) =>
      (bytes / (1 << 20) / seconds).toStringAsFixed(1);

  /// Resumes every unfinished upload, one at a time.
  Future<void> resumePendingUploads() async {
    await _ensurePendingLoaded();
    Object? batch;
    try {
      for (final u in List.of(_pendingItems)) {
        if (_disposed) return;
        final current = _pendingItems.cast<core.PendingUpload?>().firstWhere(
          (item) => item?.id == u.id,
          orElse: () => null,
        );
        if (current == null ||
            current.job == null ||
            _deletedIds.contains(current.id) ||
            isDeleting(current) ||
            isUploading(current)) {
          continue;
        }
        batch ??= transfers.begin(upload: true);
        await resumeUpload(current);
      }
    } finally {
      if (batch != null) transfers.end(batch);
    }
  }

  Future<core.OdinFailure?> resumeUpload(core.PendingUpload u) async {
    final job = u.job;
    if (job == null ||
        isUploading(u) ||
        isDeleting(u) ||
        _deletedIds.contains(u.id)) {
      return null;
    }
    final cancel = CancelToken();
    final done = Completer<void>();
    _running[u.id] = cancel;
    _runFutures[u.id] = done.future;
    notifyListeners();
    final transfer = transfers.begin(upload: true);

    core.OdinRepository? repo;
    try {
      repo = await _createRepository();
      if (cancel.isCancelled || _deletedIds.contains(u.id)) {
        return null;
      }
      final result = await _run(
        repo,
        job,
        cancel,
        transfer: transfer,
        createdAt: u.createdAt,
        runFuture: done.future,
      );
      if (result case core.Failure(:final value)) {
        logger.d('[OdinNotifier]: resume ${u.id} stopped: ${value.reason}');
        return value;
      }
      if (!job.isTempZip) {
        unawaited(_dropCachedCopies([File(job.sourcePath)]));
      }
      return null;
    } on Object catch (e) {
      logger.d('[OdinNotifier]: resume ${u.id} failed: $e');
      return core.OdinFailure(core.OdinFailureReason.unknown, message: '$e');
    } finally {
      transfers.end(transfer);
      repo?.close();
      if (_running[u.id] == cancel) {
        _running.remove(u.id);
        _runningProgress.remove(u.id);
      }
      if (_runFutures[u.id] == done.future) {
        _runFutures.remove(u.id);
      }
      if (!done.isCompleted) done.complete();
      notifyListeners();
    }
  }

  /// The upload page's Cancel button: stops the upload and deletes it on the
  /// server and from "Your uploads", instead of leaving it paused.
  Future<void> cancelUpload() async {
    final fg = _foregroundUpload;
    if (fg == null) return;
    _foregroundUpload = null;

    final markedIds = <String>{};
    core.PendingUpload? capturedItem;

    Future<void> forgetLocally(String id) async {
      markedIds.add(id);
      _deletedIds.add(id);
      for (final item in _pendingItems) {
        if (item.id == id) {
          capturedItem = item;
          break;
        }
      }
      await _removePending(id);
    }

    // Forget locally before the server DELETE so killing the app (or being
    // offline) never resurrects and auto-resumes a cancelled upload at boot.
    final earlyId = fg.id ?? fg.job?.id;
    final earlyForget = earlyId != null ? forgetLocally(earlyId) : null;

    cancelCurrentRequest();
    // Let the run settle, so its last job update or late init id has landed.
    await fg.done.catchError((_) {});
    await earlyForget?.catchError((_) {});

    final id = fg.id ?? fg.job?.id ?? fg.completed?.code.id;
    if (id != null && !markedIds.contains(id)) {
      await forgetLocally(id);
    }

    try {
      final job = fg.job ?? capturedItem?.job;
      final completed = fg.completed;
      final secret =
          completed?.ownerSecret ??
          job?.ownerSecret ??
          capturedItem?.ownerSecret;
      final createdAt = job?.createdAt ?? capturedItem?.createdAt;
      if (id != null && !_deletingIds.contains(id)) {
        _deletingIds.add(id);
        core.OdinRepository? repo;
        try {
          final activeRepo = repo = await _createRepository();
          if (completed != null && secret != null) {
            await _withDeleteToken(
              (token) => activeRepo.delete(
                id,
                secret,
                createdAt: createdAt,
                cancelToken: token,
              ),
            );
          } else if (job != null) {
            await _withDeleteToken(
              (token) => activeRepo.abortUpload(job, cancelToken: token),
            );
          } else if (secret != null) {
            await _withDeleteToken(
              (token) => activeRepo.delete(
                id,
                secret,
                createdAt: createdAt,
                cancelToken: token,
              ),
            );
          }
        } on Object catch (e) {
          logger.d('[OdinNotifier]: cancel delete failed: $e');
        } finally {
          repo?.close();
          _deletingIds.remove(id);
        }
      }
      if (job != null && job.isTempZip) {
        await core.deleteTempZip(job.sourcePath);
      }
    } finally {
      _deletedIds.removeAll(markedIds);
    }
    await _dropCachedCopies(fg.files);
  }

  /// Moves a finished download with [_publishDownload] and removes the
  /// original. On any failure the download stays where it is.
  Future<core.DownloadResult> _publish(core.DownloadResult result) async {
    final publish = _publishDownload;
    if (publish == null) return result;
    try {
      final published = await publish(result.path);
      if (published == null ||
          published.isEmpty ||
          p.equals(p.normalize(published), p.normalize(result.path))) {
        return result;
      }
      await (result.extracted
              ? Directory(result.path).delete(recursive: true)
              : File(result.path).delete())
          .catchError((Object _) => File(result.path));
      return core.DownloadResult(
        path: published,
        extracted: result.extracted,
        extractionFailed: result.extractionFailed,
        info: result.info,
      );
    } on Object catch (e) {
      logger.w('[OdinNotifier]: could not move the download: $e');
      return result;
    }
  }

  Future<({List<String> recursive, List<String> direct})> _copyRoots() async {
    if (_cachedCopyRoots != null || _directCopyRoots != null) {
      return (
        recursive: _cachedCopyRoots ?? const <String>[],
        direct: _directCopyRoots ?? const <String>[],
      );
    }
    return defaultCopyRoots(
      isWeb: kIsWeb,
      isAndroid: !kIsWeb && Platform.isAndroid,
      isIOS: !kIsWeb && Platform.isIOS,
      temporaryDir: () async => (await getTemporaryDirectory()).path,
      systemTempPath: () => Directory.systemTemp.path,
    );
  }

  Future<Set<String>> _referencedUploadPaths() async {
    if (locator.isRegistered<core.OdinStorage>()) {
      await _ensurePendingLoaded();
    }
    final raw = <String>[
      for (final u in _pendingItems) ?u.job?.sourcePath,
      if (_foregroundUpload case final fg?) ...[
        for (final f in fg.files) f.path,
        ?fg.job?.sourcePath,
      ],
    ];
    final paths = <String>{};
    for (final path in raw) {
      paths.add(p.normalize(path));
      try {
        paths.add(p.normalize(await File(path).resolveSymbolicLinks()));
      } on FileSystemException {
        // File may not exist anymore.
      }
    }
    return paths;
  }

  Future<bool> _isKeptFile(File file, Set<String> keep) async {
    if (keep.isEmpty) return false;
    if (keep.contains(p.normalize(file.path))) return true;
    try {
      return keep.contains(p.normalize(await file.resolveSymbolicLinks()));
    } on FileSystemException {
      return false;
    }
  }

  /// Deletes app-made copies among [files]; user files and copies still needed
  /// by another unfinished upload are kept.
  Future<void> _dropCachedCopies(List<File> files) async {
    if (kIsWeb || files.isEmpty) return;
    final roots = await _copyRoots();
    if (roots.recursive.isEmpty && roots.direct.isEmpty) return;
    final Set<String> keep;
    try {
      keep = await _referencedUploadPaths();
    } on Object {
      return;
    }
    for (final file in files) {
      if (!isCachedCopy(
        file.path,
        roots.recursive,
        directRoots: roots.direct,
      )) {
        continue;
      }
      if (await _isKeptFile(file, keep)) continue;
      await file.delete().catchError((Object _) => file);
    }
  }

  /// Boot-time sweep: picked and shared copies, temp zips and abandoned
  /// partial downloads older than [cacheMaxAge].
  Future<void> sweepCaches({Directory? systemTemp}) async {
    if (kIsWeb) return;
    try {
      final keep = await _referencedUploadPaths();
      bool canDelete(File f) => !keep.contains(p.normalize(f.path));

      Future<Directory> resolveDir(Directory dir) async {
        try {
          return Directory(p.normalize(await dir.resolveSymbolicLinks()));
        } on FileSystemException {
          return Directory(p.normalize(dir.path));
        }
      }

      final seenDirs = <String>{};
      Future<Directory?> resolveOnce(Directory dir) async {
        final resolved = await resolveDir(dir);
        return seenDirs.add(resolved.path) ? resolved : null;
      }

      final roots = await _copyRoots();
      for (final root in roots.recursive) {
        final dir = await resolveOnce(Directory(root));
        if (dir != null) await sweepOldFiles(dir, where: canDelete);
      }
      for (final root in roots.direct) {
        final dir = await resolveOnce(Directory(root));
        if (dir != null) {
          await sweepOldFiles(dir, recursive: false, where: canDelete);
        }
      }
      final tmpDir = await resolveDir(systemTemp ?? Directory.systemTemp);
      await core.sweepTempZips(
        tmpDir,
        maxAge: cacheMaxAge,
        canDelete: canDelete,
      );
      await sweepOldFiles(
        Directory(await getSaveDirectory()),
        recursive: false,
        where: (f) => f.path.endsWith('.odin-part'),
      );
    } on Object catch (e) {
      logger.d('[OdinNotifier]: cache sweep failed: $e');
    }
  }

  /// Back from the upload screen. Contract for the UI: the upload keeps going
  /// in the background and shows under Your uploads.
  // TODO(WP-N): keep it running instead of stopping it.
  void leaveUpload() => cancelCurrentRequest();

  /// "Try again" on a failed foreground upload. Contract for the UI: drives the
  /// same fields as [upload] (apiStatus, progress, uploadResult/Failure).
  // TODO(WP-N): resume from the saved job instead of starting over.
  Future<void> retryUpload() => upload(selectedFiles);

  /// Stops the active foreground upload or download.
  void cancelCurrentRequest() {
    final op = _activeOp;
    _activeOp = _ForegroundOp.none;
    _foregroundUpload = null;
    _cancelToken.cancel();
    _cancelToken = CancelToken();
    switch (op) {
      case _ForegroundOp.upload:
        uploadFailure = const core.OdinFailure(
          core.OdinFailureReason.cancelled,
          message: 'Cancelled',
        );
        apiStatus = ApiStatus.failed;
      case _ForegroundOp.download:
        downloadFailure = const core.OdinFailure(
          core.OdinFailureReason.cancelled,
          message: 'Cancelled',
        );
        apiStatus = ApiStatus.init;
      case _ForegroundOp.none:
        break;
    }
  }

  // --- Download ---

  /// Parses [input] and fetches the share's decrypted manifest. While the
  /// input is still too short to be a code, it clears the lookup instead of
  /// showing an error.
  Future<void> lookUp(String input) async {
    _lookupToken.cancel();
    final token = _lookupToken = CancelToken();
    fileInfo = null;
    fileInfoFailure = null;
    downloadFailure = null;
    _code = null;

    try {
      core.ShareCode.check(input);
    } on FormatException catch (e) {
      if (!_looksFinished(input)) {
        miniApiStatus = ApiStatus.init;
        return;
      }
      fileInfoFailure = core.OdinFailure(
        core.OdinFailureReason.invalidRequest,
        message: e.message,
      );
      miniApiStatus = ApiStatus.failed;
      return;
    }

    miniApiStatus = ApiStatus.loading;
    core.OdinRepository? repo;
    final core.ShareCode code;
    final core.Result<core.FileInfo, core.OdinFailure> result;
    try {
      // A words code needs the slow key step (about a second) to find its id.
      code = await core.ShareCode.parse(input);
      if (token != _lookupToken) return;
      repo = await _createRepository();
      result = await repo.fetchInfo(code, cancelToken: token);
    } on Object catch (e) {
      if (token != _lookupToken) return;
      fileInfoFailure = core.OdinFailure(
        core.OdinFailureReason.unknown,
        message: '$e',
      );
      miniApiStatus = ApiStatus.failed;
      logger.d('[OdinNotifier]: lookup failed: $e');
      return;
    } finally {
      repo?.close();
    }
    if (token != _lookupToken) return; // The input changed meanwhile.
    switch (result) {
      case core.Success(:final value):
        _code = code;
        fileInfo = value;
        miniApiStatus = ApiStatus.success;
      case core.Failure(:final value):
        fileInfoFailure = value;
        miniApiStatus = ApiStatus.failed;
        logger.d('[OdinNotifier]: lookup failed: ${value.reason} $value');
    }
  }

  static bool _looksFinished(String input) {
    if (!input.contains(RegExp('[0-9]')) &&
        !RegExp('/d/', caseSensitive: false).hasMatch(input)) {
      // Words: done once the fifth word is a whole word or is followed by a
      // space, so the user isn't told "not a word" halfway through typing it.
      final words = input
          .toLowerCase()
          .split(RegExp('[^a-z]+'))
          .where((w) => w.isNotEmpty)
          .toList();
      return words.length > core.shareWordCount ||
          (words.length == core.shareWordCount &&
              (core.shareWords.contains(words.last) ||
                  RegExp(r'[^A-Za-z]$').hasMatch(input)));
    }
    final symbols = input.replaceAll(RegExp('[^0-9A-Za-z]'), '');
    return RegExp('/d/', caseSensitive: false).hasMatch(input) ||
        symbols.length >= 28 ||
        symbols.toUpperCase().contains('U');
  }

  /// Downloads the share found by [lookUp].
  Future<void> download() async {
    final code = _code;
    if (code == null) return;
    _cancelToken.cancel();
    final cancel = _cancelToken = CancelToken();
    final priorDownload = _activeDownload;
    final currentDone = Completer<void>();
    _activeDownload = currentDone.future;

    _activeOp = _ForegroundOp.download;
    _resetRate();
    _progress = 0;
    _progressPercentage = 0;
    downloadResult = null;
    downloadFailure = null;
    apiStatus = ApiStatus.loading;
    final transfer = transfers.begin(upload: false);

    core.OdinRepository? repo;
    core.Result<core.DownloadResult, core.OdinFailure> result;
    try {
      if (priorDownload != null) {
        await priorDownload.catchError((_) {});
      }
      if (cancel != _cancelToken || cancel.isCancelled) return;

      repo = await _createRepository();
      final saveDir = await getSaveDirectory();
      if (cancel != _cancelToken || cancel.isCancelled) return;

      result = await repo.download(
        code,
        saveDir,
        onProgress: (done, total) {
          transfers.progress(transfer, done, total);
          if (cancel == _cancelToken) _setProgress(done, total);
        },
        cancelToken: cancel,
      );
      if (result case core.Success(:final value) when cancel == _cancelToken) {
        result = core.Success(await _publish(value));
      }
    } on Object catch (e) {
      logger.d('[OdinNotifier]: download setup failed: $e');
      if (cancel != _cancelToken) return;
      result = core.Failure(
        core.OdinFailure(core.OdinFailureReason.unknown, message: '$e'),
      );
    } finally {
      transfers.end(transfer);
      repo?.close();
      if (cancel == _cancelToken && _activeOp == _ForegroundOp.download) {
        _activeOp = _ForegroundOp.none;
      }
      if (_activeDownload == currentDone.future) {
        _activeDownload = null;
      }
      if (!currentDone.isCompleted) currentDone.complete();
    }

    if (cancel != _cancelToken) return;
    switch (result) {
      case core.Success(:final value):
        downloadResult = value;
      case core.Failure(:final value):
        downloadFailure = value;
        logger.d('[OdinNotifier]: download failed: ${value.reason} $value');
    }
    // Download UI checks downloadResult/downloadFailure rather than apiStatus.
    apiStatus = ApiStatus.init;
  }

  /// The share opened by [lookUp], kept through a finished download so the
  /// receive flow can report it. Null until a valid code has been looked up.
  core.ShareCode? get reportableCode => _code;

  /// Reports the share from [reportableCode]. The full link (key included)
  /// goes along only when [includeKey] is set.
  Future<core.Result<void, core.OdinFailure>> reportFile({
    required core.ReportReason reason,
    String? details,
    String? contact,
    bool includeKey = false,
  }) async {
    final code = _code;
    if (code == null) {
      return const core.Failure(
        core.OdinFailure(core.OdinFailureReason.invalidRequest),
      );
    }
    core.OdinRepository? repo;
    try {
      repo = await _createRepository();
      return await repo.reportFile(
        id: code.id,
        reason: reason,
        details: details,
        contact: contact,
        link: includeKey ? code.link(linkBase).toString() : null,
      );
    } on Object catch (e) {
      return core.Failure(
        core.OdinFailure(core.OdinFailureReason.unknown, message: '$e'),
      );
    } finally {
      repo?.close();
    }
  }

  /// True once the server said this app version is too old. The app then
  /// shows a full-screen "Update Odin" page that cannot be dismissed.
  bool updateRequired = false;

  void requireUpdate() {
    if (updateRequired) return;
    updateRequired = true;
    notifyListeners();
  }

  /// Boot-time check against `MIN_APP_VERSION`. Never blocks and never throws:
  /// offline, a slow server or a bad value all mean "carry on".
  Future<void> checkMinVersion() async {
    core.OdinRepository? repo;
    try {
      repo = await _createRepository();
      final result = await repo.getConfig();
      if (result case core.Success(:final value)) {
        if (core.isVersionBelow(_appVersion(), value.minAppVersion)) {
          requireUpdate();
        }
      }
    } on Object catch (e) {
      logger.d('[OdinNotifier]: min version check skipped: $e');
    } finally {
      repo?.close();
    }
  }

  void resetDownload() {
    _lookupToken.cancel();
    _lookupToken = CancelToken();
    if (_activeOp == _ForegroundOp.download) {
      _activeOp = _ForegroundOp.none;
      _cancelToken.cancel();
      _cancelToken = CancelToken();
    }
    _code = null;
    fileInfo = null;
    fileInfoFailure = null;
    downloadResult = null;
    downloadFailure = null;
  }

  // --- Pending uploads ---

  Future<void> _ensurePendingLoaded() {
    if (_pendingLoaded) return Future<void>.value();
    return _loadFuture ??= _loadPendingFromStorage();
  }

  Future<void> _loadPendingFromStorage() async {
    try {
      final storage = locator<core.OdinStorage>();
      await storage.init();
      final stored = await storage.loadPendingUploads();
      final existingIds = {for (final u in _pendingItems) u.id};
      for (final u in stored) {
        if (!_deletedIds.contains(u.id) && !existingIds.contains(u.id)) {
          _pendingItems.add(u);
        }
      }
      _pendingLoaded = true;
    } catch (_) {
      _loadFuture = null;
      rethrow;
    }
  }

  Future<void> _enqueueSave() {
    final storage = locator<core.OdinStorage>();
    final next = _saveQueue.then((_) async {
      await storage.init();
      await storage.savePendingUploads(List.of(_pendingItems));
    });
    _saveQueue = next.catchError((_) {});
    return next;
  }

  Future<void> _abortStaleUploads(List<core.UploadJob> stale) async {
    core.OdinRepository? repo;
    try {
      final activeRepo = repo = await _createRepository();
      await _withDeleteToken((token) async {
        for (final job in stale) {
          if (token.isCancelled) break;
          await activeRepo.abortUpload(job, cancelToken: token);
        }
      });
    } on Object catch (e) {
      logger.d('[OdinNotifier]: stale upload cleanup failed: $e');
    } finally {
      repo?.close();
      for (final job in stale) {
        if (job.isTempZip) await core.deleteTempZip(job.sourcePath);
      }
    }
  }

  /// Loads the saved uploads once, then drops expired ones. After the first
  /// load the in-memory list is the source of truth: every change saves it.
  Future<void> refreshPendingUploads() async {
    await _ensurePendingLoaded();
    final now = DateTime.now();
    final expiredIds = <String>{};
    final stale = <core.UploadJob>[];
    for (final u in _pendingItems) {
      if (!u.expiresAt.isAfter(now)) {
        expiredIds.add(u.id);
        if (u.job != null) stale.add(u.job!);
      }
    }
    if (expiredIds.isNotEmpty) {
      _pendingItems.removeWhere((u) => expiredIds.contains(u.id));
      notifyListeners();
      await _enqueueSave();
      // An expired unfinished upload may still hold a temp zip.
      if (stale.isNotEmpty) {
        unawaited(_abortStaleUploads(stale));
      }
    } else {
      notifyListeners();
    }
  }

  Future<void> _upsertPending(core.PendingUpload upload) async {
    await _ensurePendingLoaded();
    if (_deletedIds.contains(upload.id)) return;
    final i = _pendingItems.indexWhere((u) => u.id == upload.id);
    if (i >= 0) {
      _pendingItems[i] = upload;
    } else {
      _pendingItems.insert(0, upload);
    }
    notifyListeners();
    await _enqueueSave();
  }

  Future<void> _removePending(String id) async {
    await _ensurePendingLoaded();
    _pendingItems.removeWhere((u) => u.id == id);
    notifyListeners();
    await _enqueueSave();
  }

  /// Deletes [upload] on the server (finished or not) and forgets it.
  Future<bool> deletePendingUpload(core.PendingUpload upload) async {
    if (_deletingIds.contains(upload.id)) return false;
    _deletingIds.add(upload.id);
    _deletedIds.add(upload.id);
    notifyListeners();

    _running[upload.id]?.cancel();
    final inFlight = _runFutures[upload.id];
    if (inFlight != null) {
      await inFlight.catchError((_) {});
    }

    final latest = _pendingItems.cast<core.PendingUpload?>().firstWhere(
      (item) => item?.id == upload.id,
      orElse: () => upload,
    )!;

    core.OdinRepository? repo;
    try {
      final activeRepo = repo = await _createRepository();
      final job = latest.job;
      final secret = latest.ownerSecret;
      final result = job != null
          ? await _withDeleteToken(
              (token) => activeRepo.abortUpload(job, cancelToken: token),
            )
          : secret != null
          ? await _withDeleteToken(
              (token) => activeRepo.delete(
                latest.id,
                secret,
                createdAt: latest.createdAt,
                cancelToken: token,
              ),
            )
          : const core.Success<void, core.OdinFailure>(null);
      if (result case core.Failure(:final value)) {
        _deletingIds.remove(upload.id);
        _deletedIds.remove(upload.id);
        logger.d('[OdinNotifier]: delete failed: $value');
        notifyListeners();
        return false;
      }
      await _removePending(upload.id);
      _deletingIds.remove(upload.id);
      _deletedIds.remove(upload.id);
      notifyListeners();
      if (job != null && !job.isTempZip) {
        unawaited(_dropCachedCopies([File(job.sourcePath)]));
      }
      return true;
    } on Object catch (e) {
      _deletingIds.remove(upload.id);
      _deletedIds.remove(upload.id);
      logger.d('[OdinNotifier]: delete failed: $e');
      notifyListeners();
      return false;
    } finally {
      repo?.close();
    }
  }

  static String timeRemainingLabel(core.PendingUpload u) {
    final d = u.expiresAt.difference(DateTime.now());
    if (d.isNegative) return 'Expired';
    final days = d.inDays;
    final h = d.inHours.remainder(24);
    final m = d.inMinutes.remainder(60);
    if (days > 0) return '${days}d ${h}h left';
    if (h > 0) return '${h}h ${m}m left';
    if (m > 0) return '${m}m left';
    return 'Soon';
  }
}
