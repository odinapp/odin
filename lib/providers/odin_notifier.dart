import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:odin/amenities/app_info/amenity.dart';
import 'package:odin/model/config.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/logger.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:path_provider/path_provider.dart';
import 'package:rxdart/rxdart.dart';

/// How long the worker keeps an unfinished upload (its KV TTL).
const _uploadingLifetime = Duration(hours: 24);

class OdinNotifier with ChangeNotifier {
  double _progress = 0;
  int _progressPercentage = 0;

  List<File> selectedFiles = [];
  int selectedFilesSize = 0;

  // A cancelled token stays cancelled, so each operation gets a new one.
  CancelToken _cancelToken = CancelToken();
  CancelToken _lookupToken = CancelToken();

  double get progress => _progress;
  int get progressPercentage => _progressPercentage;

  // Upload
  core.UploadResult? uploadResult;
  core.OdinFailure? uploadFailure;

  // Lookup (the decrypted manifest)
  core.ShareCode? _code;
  core.FileInfo? fileInfo;
  core.OdinFailure? fileInfoFailure;

  // Config
  Config? fetchedConfig;
  core.OdinFailure? fetchConfigFailure;

  // Download
  core.DownloadResult? downloadResult;
  core.OdinFailure? downloadFailure;

  // Pending uploads
  List<core.PendingUpload> _pendingItems = [];
  bool _pendingLoaded = false;
  final _deletedIds = <String>{};
  List<core.PendingUpload> get pendingItems => List.unmodifiable(_pendingItems);

  /// Server id to the cancel token of an upload running now.
  final _running = <String, CancelToken>{};
  final _runningProgress = <String, double>{};

  bool isUploading(core.PendingUpload u) => _running.containsKey(u.id);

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
    _apiStatusSubject.add(value ?? ApiStatus.init);
    notifyListeners();
  }

  set miniApiStatus(ApiStatus? value) {
    _miniApiStatusSubject.add(value ?? ApiStatus.init);
    notifyListeners();
  }

  /// The site that serves `/d/<id>` links: the worker itself.
  Uri get linkBase =>
      Uri.parse(locator<EnvironmentService>().environment.apiUrl);

  Future<core.OdinRepository> _createRepository() async {
    final config = core.OdinClientConfig(
      environment: locator<EnvironmentService>().environment,
      appVersion: AppInfoAmenity.instance.info.version,
    );
    return core.OdinRepositoryImpl(config: config);
  }

  Future<String> getSaveDirectory() async {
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

  void _setProgress(int done, int total) {
    if (total <= 0) return;
    _progress = (done / total).clamp(0, 1).toDouble();
    _progressPercentage = (_progress * 100).toInt();
    notifyListeners();
  }

  // --- Upload ---

  Future<void> upload(List<File> files) async {
    selectedFiles = files;
    selectedFilesSize = 0;
    _progress = 0;
    _progressPercentage = 0;
    uploadResult = null;
    uploadFailure = null;
    final cancel = _cancelToken = CancelToken();
    apiStatus = ApiStatus.loading;

    for (final file in files) {
      selectedFilesSize += await file.length();
    }
    notifyListeners();

    final repo = await _createRepository();
    final prepared = await repo.prepareUpload([for (final f in files) f.path]);
    final core.Result<core.UploadResult, core.OdinFailure> result;
    switch (prepared) {
      case core.Success(:final value):
        if (cancel.isCancelled) {
          await repo.abortUpload(value); // Removes a temp zip.
          return;
        }
        result = await _run(repo, value, cancel, onProgress: _setProgress);
      case core.Failure(:final value):
        result = core.Failure(value);
    }
    // The user left this upload; it lives on in "Your uploads".
    if (cancel != _cancelToken) return;

    switch (result) {
      case core.Success(:final value):
        uploadResult = value;
        apiStatus = ApiStatus.success;
      case core.Failure(:final value):
        uploadFailure = value;
        apiStatus = ApiStatus.failed;
        logger.d('[OdinNotifier]: upload failed: ${value.reason} $value');
    }
  }

  /// Runs [job] to the end, persisting it after every step so a killed app
  /// can resume it.
  Future<core.Result<core.UploadResult, core.OdinFailure>> _run(
    core.OdinRepository repo,
    core.UploadJob job,
    CancelToken cancel, {
    DateTime? createdAt,
    void Function(int done, int total)? onProgress,
  }) async {
    final created = createdAt ?? DateTime.now();
    if (job.id != null) _running[job.id!] = cancel;
    final stopwatch = Stopwatch()..start();
    int? firstDone;

    final result = await repo.runUpload(
      job,
      cancelToken: cancel,
      onProgress: (done, total) {
        firstDone ??= done;
        if (job.id != null && total > 0) {
          _runningProgress[job.id!] = done / total;
        }
        onProgress?.call(done, total);
        notifyListeners();
      },
      onJobUpdate: (j) {
        if (_deletedIds.contains(j.id)) return null;
        _running[j.id!] = cancel;
        return _upsertPending(
          core.PendingUpload(
            id: j.id!,
            code: core.ShareCode(j.id!, j.secret),
            ownerSecret: j.ownerSecret,
            expiresAt: created.add(_uploadingLifetime),
            createdAt: created,
            fileSummary: j.fileSummary,
            job: j,
          ),
        );
      },
    );
    stopwatch.stop();
    if (job.id != null) {
      _running.remove(job.id);
      _runningProgress.remove(job.id);
    }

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
            createdAt: created,
            fileSummary: job.fileSummary,
          ),
        );
      case core.Failure(:final value):
        if (job.id == null) {
          // It never reached the server, so there is nothing to resume.
          await repo.abortUpload(job);
        } else if (value.reason == core.OdinFailureReason.notFound ||
            value.reason == core.OdinFailureReason.sourceChanged) {
          // The upload is gone on the server, or the repository aborted it.
          await repo.abortUpload(job);
          await _removePending(job.id!);
        }
      // Anything else (cancelled, network) stays saved and resumes later.
    }
    notifyListeners();
    return result;
  }

  void _logThroughput(core.UploadJob job, int bytes, Duration elapsed) {
    final seconds = elapsed.inMicroseconds / 1e6;
    if (bytes <= 0 || seconds <= 0) return;
    logger.i(
      '[upload] encrypt+send: ${_mibPerSecond(bytes, seconds)} MiB/s '
      '($bytes bytes in ${seconds.toStringAsFixed(2)} s)',
    );
    unawaited(_logEncryptThroughput(job));
  }

  /// Encrypts the first part of the source again with a throwaway key, off the
  /// network, to log the cipher speed alone. A temp zip is already deleted.
  Future<void> _logEncryptThroughput(core.UploadJob job) async {
    try {
      final source = File(job.sourcePath);
      if (!await source.exists() || job.sourceSize == 0) return;
      final random = Random.secure();
      final keys = await core.V3Keys.derive(
        core.ShareCode.newSecret(),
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
    for (final u in List.of(_pendingItems)) {
      if (u.job != null && !isUploading(u)) await resumeUpload(u);
    }
  }

  Future<void> resumeUpload(core.PendingUpload u) async {
    final job = u.job;
    if (job == null || isUploading(u)) return;
    final repo = await _createRepository();
    final result = await _run(repo, job, CancelToken(), createdAt: u.createdAt);
    if (result case core.Failure(:final value)) {
      logger.d('[OdinNotifier]: resume ${u.id} stopped: ${value.reason}');
    }
  }

  /// Stops the upload on this screen. It stays in "Your uploads" and resumes.
  void cancelCurrentRequest() {
    _cancelToken.cancel();
    _cancelToken = CancelToken();
    apiStatus = ApiStatus.failed;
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

    final core.ShareCode code;
    try {
      code = core.ShareCode.parse(input);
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
    final result = await (await _createRepository()).fetchInfo(
      code,
      cancelToken: token,
    );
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
    final symbols = input.replaceAll(RegExp('[^0-9A-Za-z]'), '');
    return input.contains('/d/') ||
        symbols.length >= 28 ||
        symbols.toUpperCase().contains('U');
  }

  /// Downloads the share found by [lookUp].
  Future<void> download() async {
    final code = _code;
    if (code == null) return;
    _progress = 0;
    _progressPercentage = 0;
    downloadResult = null;
    downloadFailure = null;
    final cancel = _cancelToken = CancelToken();
    apiStatus = ApiStatus.loading;

    final repo = await _createRepository();
    final result = await repo.download(
      code,
      await getSaveDirectory(),
      onProgress: _setProgress,
      cancelToken: cancel,
    );
    switch (result) {
      case core.Success(:final value):
        downloadResult = value;
      case core.Failure(:final value):
        downloadFailure = value;
        logger.d('[OdinNotifier]: download failed: ${value.reason} $value');
    }
    // Never success here: that would swap desktop into another layout.
    apiStatus = ApiStatus.init;
  }

  void resetDownload() {
    _lookupToken.cancel();
    _code = null;
    fileInfo = null;
    fileInfoFailure = null;
    downloadResult = null;
    downloadFailure = null;
  }

  // --- Config ---

  Future<void> fetchConfig() async {
    final result = await (await _createRepository()).fetchConfig();
    switch (result) {
      case core.Success(:final value):
        try {
          fetchedConfig = Config.fromJson(value);
          fetchConfigFailure = null;
        } on Object catch (e) {
          fetchedConfig = null;
          logger.d('[OdinNotifier]: config has an unexpected shape: $e');
        }
      case core.Failure(:final value):
        fetchedConfig = null;
        fetchConfigFailure = value;
        logger.d('[OdinNotifier]: FetchConfigFailure $value');
    }
    notifyListeners();
  }

  // --- Pending uploads ---

  /// Loads the saved uploads once, then drops expired ones. After the first
  /// load the in-memory list is the source of truth: every change saves it.
  Future<void> refreshPendingUploads() async {
    final storage = locator<core.OdinStorage>();
    await storage.init();
    final list = _pendingLoaded
        ? List.of(_pendingItems)
        : await storage.loadPendingUploads();
    _pendingLoaded = true;
    final now = DateTime.now();
    final fresh = list.where((u) => u.expiresAt.isAfter(now)).toList();
    if (fresh.length != list.length) {
      await storage.savePendingUploads(fresh);
      // An expired unfinished upload may still hold a temp zip.
      final stale = [
        for (final u in list)
          if (u.job != null && !u.expiresAt.isAfter(now)) u.job!,
      ];
      if (stale.isNotEmpty) {
        final repo = await _createRepository();
        for (final job in stale) {
          unawaited(repo.abortUpload(job));
        }
      }
    }
    _pendingItems = fresh;
    notifyListeners();
  }

  Future<void> _upsertPending(core.PendingUpload upload) async {
    final i = _pendingItems.indexWhere((u) => u.id == upload.id);
    if (i >= 0) {
      _pendingItems[i] = upload;
    } else {
      _pendingItems.insert(0, upload);
    }
    notifyListeners();
    await locator<core.OdinStorage>().savePendingUploads(
      List.of(_pendingItems),
    );
  }

  Future<void> _removePending(String id) async {
    _pendingItems.removeWhere((u) => u.id == id);
    notifyListeners();
    await locator<core.OdinStorage>().savePendingUploads(
      List.of(_pendingItems),
    );
  }

  /// Deletes [upload] on the server (finished or not) and forgets it.
  Future<bool> deletePendingUpload(core.PendingUpload upload) async {
    _deletedIds.add(upload.id);
    _running.remove(upload.id)?.cancel();
    final repo = await _createRepository();
    final job = upload.job;
    final secret = upload.ownerSecret;
    final result = job != null
        ? await repo.abortUpload(job)
        : secret != null
        ? await repo.delete(upload.id, secret)
        : const core.Success<void, core.OdinFailure>(null);
    if (result case core.Failure(:final value)) {
      _deletedIds.remove(upload.id);
      logger.d('[OdinNotifier]: delete failed: $value');
      return false;
    }
    await _removePending(upload.id);
    return true;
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
