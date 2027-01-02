import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:odin/amenities/app_info/amenity.dart';
import 'package:flutter/services.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/pages/pro/paywall_sheet.dart' show knownUploadBytes;
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/cache_sweeper.dart';
import 'package:odin/services/environment_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/logger.dart';
import 'package:odin/services/transfer_tracker.dart';
import 'package:odin/services/upload_activity.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:rxdart/rxdart.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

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

  /// The user stopped it (not Back): never auto-resume it.
  bool stopped = false;

  /// Wall-clock time when a rate-limit wait ends, or null when not waiting.
  DateTime? turnAt;
}

/// Returns the folders holding app-made copies of picked or shared files.
///
/// Only Android (`<cache>` top-level, `<cache>/file_picker` and
/// `<cache>/shared` recursively) and iOS (`Directory.systemTemp` top-level, its
/// `picked` and `shared` folders recursively) make copies; desktop platforms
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
        // The camera's photos and videos (image_picker).
        await addWithResolved(direct, cache);
      }
    } on Object {
      // No path_provider (tests, unsupported platform).
    }
  }
  if (isIOS) {
    final temp = systemTempPath();
    await addWithResolved(direct, temp);
    await addWithResolved(recursive, p.join(temp, 'picked'));
    await addWithResolved(recursive, p.join(temp, 'shared'));
  }
  return (recursive: recursive, direct: direct);
}

/// The app's transfer state. What the UI reads and calls:
///
/// Upload page: [upload], [retryUpload] (Try again: resumes the saved job when
/// the server already has it), [leaveUpload] (Back: keeps sending in the
/// background, under Your uploads), [cancelUpload] (deletes it). It reads
/// [apiStatus], [uploadPhase], [uploadTurnIn], [progress], [transferStats],
/// [transferDone], [transferTotal], [uploadResult] and [uploadFailure].
///
/// Your links: [yourLinks] ([pendingItems], then the ended ones), [isUploading], [uploadProgressOf],
/// [resumeUpload], [pauseUpload], [deletePendingUpload], and
/// [expiredUploads] for rows that were dropped because they expired. A paused
/// upload is never resumed on its own; [autoResume] resumes the rest when the
/// app comes back to the foreground or the network returns.
///
/// Receive page: [lookUp], [download] (checks free space first; see
/// [downloadSpaceNeeded]), [publishFailed], [isDownloadingCode]. A running
/// download survives a new page that looks up the same code.
///
/// Shares that arrive during a transfer wait in [queuedShares]; take them
/// with [takeQueuedShares] once [hasForegroundTransfer] is false.
///
/// The screen stays on while [hasForegroundTransfer] is true.
class OdinNotifier with ChangeNotifier {
  OdinNotifier({
    core.OdinRepository Function(core.OdinClientConfig config)?
    repositoryFactory,
    Future<String> Function()? saveDirProvider,
    TransferHost? transferHost,
    UploadActivity? uploadActivity,
    Duration backgroundRetryWait = const Duration(seconds: 5),
    Future<String?> Function(String path)? publishDownload,
    List<String>? cachedCopyRoots,
    List<String>? directCopyRoots,
    String Function()? appVersion,
    BillingService? billing,
    Future<void> Function(bool on)? keepScreenOn,
    Future<int?> Function(String dir)? freeSpace,
    Duration progressThrottle = const Duration(milliseconds: 60),
    Duration pendingSaveDebounce = const Duration(seconds: 2),
    DateTime Function()? clock,
  }) : _repositoryFactory = repositoryFactory,
       _keepScreenOnImpl = keepScreenOn ?? _wakelock,
       _freeSpace = freeSpace ?? _defaultFreeSpace,
       _billingOverride = billing,
       _saveDirProvider = saveDirProvider,
       _publishDownload =
           publishDownload ??
           (!kIsWeb && Platform.isAndroid ? _publishToDownloads : null),
       _cachedCopyRoots = cachedCopyRoots,
       _directCopyRoots = directCopyRoots,
       _appVersion = appVersion ?? _defaultAppVersion,
       _progressThrottle = progressThrottle,
       _pendingSaveDebounce = pendingSaveDebounce,
       _backgroundRetryWait = backgroundRetryWait,
       _now = clock ?? DateTime.now,
       transfers = TransferTracker(
         transferHost ?? TransferTracker.platformHost(),
         activity: uploadActivity ?? UploadActivity.platform(),
         clock: clock,
       ) {
    transfers.activity?.onChanged = notifyListeners;
  }

  final core.OdinRepository Function(core.OdinClientConfig config)?
  _repositoryFactory;
  final Future<String> Function()? _saveDirProvider;
  final String Function() _appVersion;
  final Duration _progressThrottle;
  final Duration _pendingSaveDebounce;
  final Duration _backgroundRetryWait;
  final DateTime Function() _now;

  static String _defaultAppVersion() => AppInfoAmenity.instance.info.version;

  final Future<void> Function(bool on) _keepScreenOnImpl;
  static Future<void> _wakelock(bool on) => WakelockPlus.toggle(enable: on);

  /// Never throws: a missing wakelock plugin must not break a transfer.
  void _keepScreenOn(bool on) {
    try {
      unawaited(_keepScreenOnImpl(on).catchError((Object _) {}));
    } on Object {
      // No plugin (tests, unsupported platform).
    }
  }

  /// Free bytes at a folder, or null when unknown (then the download skips
  /// the check).
  final Future<int?> Function(String dir) _freeSpace;

  static Future<int?> _defaultFreeSpace(String dir) async {
    // ponytail: Android only (OdinActivity `freeSpace`); add iOS and desktop
    // when big downloads there hit full disks.
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      return await _downloadsChannel.invokeMethod<int>('freeSpace', {
        'path': dir,
      });
    } on Object {
      return null;
    }
  }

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
    // Free users send nothing; a subscriber whose plan couldn't be checked
    // (offline at launch, "Send anyway") lets the server check it.
    return billing != null && (billing.tier.isPaid || !billing.tierConfirmed)
        ? billing.appUserId
        : null;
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

  /// Foreground uploads the user left with [leaveUpload], still running.
  final _leftUploads = <_ForegroundUpload>{};

  /// The link duration picked for the current upload, kept for [retryUpload].
  int? _chosenExpiryDays;
  String? _chosenFrom;
  String? _chosenNote;
  bool _chosenOnce = false;

  static const _senderNameKey = 'sender_name_v1';
  String? _senderName;
  bool _senderNameLoaded = false;

  /// The last sender name used on this device, once loaded.
  String? get savedSenderName => _senderName;

  /// Loads the remembered sender name once from SharedPreferences.
  Future<String?> loadSenderName() async {
    if (_senderNameLoaded) return _senderName;
    try {
      final prefs = await SharedPreferences.getInstance();
      _senderName = prefs.getString(_senderNameKey);
    } on Object {
      // Preferences unavailable.
    }
    _senderNameLoaded = true;
    return _senderName;
  }

  Future<void> _saveSenderName(String? raw) async {
    final cleaned = core.senderText(raw, core.maxSenderName);
    _senderName = cleaned;
    _senderNameLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (cleaned == null) {
        await prefs.remove(_senderNameKey);
      } else {
        await prefs.setString(_senderNameKey, cleaned);
      }
    } on Object catch (e) {
      logger.d('[OdinNotifier]: could not save sender name: $e');
    }
  }

  static const _deviceKeyPref = 'download_device_key_v1';
  List<int>? _deviceKey;
  bool _deviceKeyLoaded = false;
  Future<List<int>?>? _deviceKeyFuture;

  Future<List<int>?> _loadDeviceKey() {
    if (_deviceKeyLoaded) return Future<List<int>?>.value(_deviceKey);
    return _deviceKeyFuture ??= _readOrCreateDeviceKey();
  }

  Future<List<int>?> _readOrCreateDeviceKey() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getString(_deviceKeyPref);
      if (stored != null) {
        final decoded = base64Decode(stored);
        if (decoded.length == 32) {
          _deviceKey = decoded;
          return decoded;
        }
      }
      final rng = Random.secure();
      final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
      await prefs.setString(_deviceKeyPref, base64Encode(bytes));
      _deviceKey = bytes;
      return bytes;
    } on Object {
      _deviceKey = null;
      return null;
    } finally {
      _deviceKeyLoaded = true;
      _deviceKeyFuture = null;
    }
  }

  /// True when the server supports links that close after one download.
  bool oneDownloadAvailable = false;

  static const activityRefreshInterval = Duration(seconds: 15);
  DateTime? _lastActivityRefresh;
  Future<void>? _activityRefresh;

  /// The server id of the last failed foreground upload, for [retryUpload].
  String? _retryId;

  /// Whether the upload that stopped is in Your uploads, to be resumed.
  bool get uploadSaved => _retryId != null;

  /// Uploads the user paused or stopped. Saved, so a restart never resumes
  /// them on its own; resuming one by hand clears it.
  final _userPaused = <String>{};
  static const _userPausedKey = 'user_paused_uploads_v1';

  /// Files shared into Odin while a transfer ran, waiting their turn.
  final _queuedShares = <File>[];

  /// Keeps Android's foreground service, or iOS's Live Activity, up while
  /// anything transfers.
  final TransferTracker transfers;

  double _progress = 0;
  int _progressPercentage = 0;

  List<File> selectedFiles = [];
  int selectedFilesSize = 0;

  // A cancelled token stays cancelled, so each operation gets a new one.
  CancelToken _cancelToken = CancelToken();
  CancelToken _lookupToken = CancelToken();
  _ForegroundOp _op = _ForegroundOp.none;
  Future<void>? _activeDownload;
  bool _disposed = false;

  // Every change goes through here, so the screen stays on exactly while a
  // foreground transfer runs, whichever way it ends.
  _ForegroundOp get _activeOp => _op;
  set _activeOp(_ForegroundOp value) {
    final was = _op != _ForegroundOp.none;
    _op = value;
    final now = value != _ForegroundOp.none;
    if (was != now) _keepScreenOn(now);
  }

  AppLifecycleListener? _lifecycle;
  StreamSubscription<Object?>? _onlineSub;
  Future<void>? _resumingAll;
  bool _resumeAgain = false;

  /// iOS: whether the upload goes on after the user leaves Odin.
  bool get keepsSending => transfers.activity?.keepsSending ?? false;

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

  /// Time left while waiting for a turn after a rate limit, or null when not
  /// waiting.
  Duration? get uploadTurnIn {
    final at = _foregroundUpload?.turnAt;
    if (at == null) return null;
    final left = at.difference(_now());
    return left.isNegative ? Duration.zero : left;
  }

  DateTime? _lastProgressNotifyAt;
  Timer? _progressNotifyTimer;

  void _resetRate() {
    _rate = core.TransferRate();
    transferDone = 0;
    transferTotal = 0;
    _lastProgressNotifyAt = null;
    _progressNotifyTimer?.cancel();
    _progressNotifyTimer = null;
  }

  void _notifyProgress({required bool immediate}) {
    if (_disposed) return;
    final now = _now();
    final last = _lastProgressNotifyAt;
    if (immediate ||
        last == null ||
        now.difference(last) >= _progressThrottle) {
      _lastProgressNotifyAt = now;
      notifyListeners();
      return;
    }
    if (_progressNotifyTimer != null) return;
    final remaining = _progressThrottle - now.difference(last);
    _progressNotifyTimer = Timer(remaining, () {
      _progressNotifyTimer = null;
      if (_disposed) return;
      _lastProgressNotifyAt = _now();
      notifyListeners();
    });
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

  /// The share the running download is fetching.
  core.ShareCode? _downloadingCode;

  /// Leads to the nearby phone the share comes from. Null: Odin's server.
  Future<Uri> Function()? _nearby;

  /// The last download finished but could not be moved to the public
  /// Downloads folder (Android), so it is saved inside Odin only.
  bool publishFailed = false;

  /// Bytes of free space the last download needed when it stopped because
  /// the disk is full (before it started, or part way). Null otherwise.
  int? downloadSpaceNeeded;

  /// The room to ask for when a download did not fit.
  int? get roomNeeded => switch ((downloadSpaceNeeded, fileInfo)) {
    (final needed?, _) => needed,
    (_, final info?) => _spaceNeeded(info),
    _ => null,
  };

  final _expiredController =
      StreamController<List<core.PendingUpload>>.broadcast();

  /// Uploads dropped from [pendingItems] because they expired (on refresh,
  /// or the server no longer had one being resumed). For a "link expired"
  /// message.
  Stream<List<core.PendingUpload>> get expiredUploads =>
      _expiredController.stream;

  /// Files shared into Odin while a transfer ran (see [queueShare]).
  List<File> get queuedShares => List.unmodifiable(_queuedShares);

  /// Holds shared files until the foreground transfer ends, instead of
  /// dropping them. The app opens them with [takeQueuedShares].
  void queueShare(List<File> files) {
    _queuedShares.addAll(files);
    notifyListeners();
  }

  /// Returns the queued shared files and empties the queue.
  List<File> takeQueuedShares() {
    final files = List.of(_queuedShares);
    _queuedShares.clear();
    return files;
  }

  // Pending uploads
  final List<core.PendingUpload> _pendingItems = [];
  bool _pendingLoaded = false;
  Future<void>? _loadFuture;
  Future<void> _saveQueue = Future<void>.value();
  Timer? _pendingSaveTimer;
  bool _pendingSaveDirty = false;
  final _deletedIds = <String>{};
  final _deletingIds = <String>{};
  List<core.PendingUpload> get pendingItems => List.unmodifiable(_pendingItems);

  /// Links that ended, newest first. They keep the name but not the code or
  /// the owner secret: nothing is left on the server to open or delete.
  final List<core.PendingUpload> _endedItems = [];

  /// How long an ended link stays in [yourLinks].
  static const endedKept = Duration(days: 14);

  /// [pendingItems], then the links that ended lately.
  List<core.PendingUpload> get yourLinks =>
      List.unmodifiable([..._pendingItems, ..._endedItems]);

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
    _progressNotifyTimer?.cancel();
    _progressNotifyTimer = null;
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _progressNotifyTimer?.cancel();
    _progressNotifyTimer = null;
    _pendingSaveTimer?.cancel();
    _pendingSaveTimer = null;
    if (_pendingSaveDirty && locator.isRegistered<core.OdinStorage>()) {
      unawaited(_flushPendingSave());
    }
    _activeOp = _ForegroundOp.none;
    _lifecycle?.dispose();
    unawaited(_onlineSub?.cancel());
    unawaited(_expiredController.close());
    _cancelToken.cancel();
    _lookupToken.cancel();
    for (final token in List.of(_running.values)) {
      token.cancel();
    }
    // One the server doesn't have yet is not in [_running].
    for (final left in _leftUploads) {
      left.token.cancel();
    }
    for (final token in List.of(_deleteTokens)) {
      token.cancel();
    }
    _deleteTokens.clear();
    _repository?.close();
    _repository = null;
    _repositoryKey = null;
    transfers.dispose();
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

  core.OdinRepository? _repository;
  ({String apiUrl, String apiVersion, String appVersion})? _repositoryKey;

  Future<core.OdinRepository> _getRepository() async {
    final envService = locator<EnvironmentService>();
    if (!envService.isInitialized) {
      await envService.init();
    }
    final deviceKey = await _loadDeviceKey();
    // No await below: two calls at once would each make a repository.
    final env = envService.environment;
    final version = _appVersion();
    final key = (
      apiUrl: env.apiUrl,
      apiVersion: env.apiVersion,
      appVersion: version,
    );
    final existing = _repository;
    if (existing != null && _repositoryKey == key) {
      return existing;
    }
    // Never force-close a repository while active transfers or deletes may
    // still be using its HttpClient/CryptoPool; only close it when idle.
    final isIdle =
        _activeOp == _ForegroundOp.none &&
        _running.isEmpty &&
        _leftUploads.isEmpty &&
        _activeDownload == null &&
        _deleteTokens.isEmpty;
    if (isIdle) {
      existing?.close();
    }
    final config = core.OdinClientConfig(
      environment: env,
      appVersion: version,
      deviceKey: deviceKey,
      waitOutRateLimit: false,
    );
    final created =
        _repositoryFactory?.call(config) ??
        core.OdinRepositoryImpl(config: config);
    if (_disposed) {
      created.close();
      return created;
    }
    _repository = created;
    _repositoryKey = key;
    return created;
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
    _notifyProgress(immediate: done == 0 || done >= total);
  }

  // --- Upload ---

  /// Clears stale upload fields before starting a new upload (no notification,
  /// safe to call from `initState`).
  void resetUpload(List<File> files) {
    // A running upload carries on in the background.
    if (_activeOp == _ForegroundOp.upload) {
      _activeOp = _ForegroundOp.none;
      if (_foregroundUpload case final fg?) _leftUploads.add(fg);
      _cancelToken = CancelToken();
    }
    _foregroundUpload = null;
    _retryId = null;
    selectedFiles = files;
    selectedFilesSize = 0;
    _resetRate();
    _progress = 0;
    _progressPercentage = 0;
    uploadResult = null;
    uploadFailure = null;
  }

  /// Sends [files] from the upload page. A foreground upload already running
  /// is never stopped: it carries on in the background ([leaveUpload]).
  /// The link lasts [expiryDays]; null uses the user's default.
  Future<void> upload(
    List<File> files, {
    int? expiryDays,
    String? from,
    String? note,
    bool once = false,
  }) {
    _chosenExpiryDays = expiryDays;
    _chosenFrom = from;
    _chosenNote = note;
    _chosenOnce = once;
    unawaited(_saveSenderName(from));
    return _uploadInForeground(files);
  }

  /// Runs an upload the upload page shows: a new one from [files], or the
  /// saved [resume] job (which already holds [files]).
  Future<void> _uploadInForeground(
    List<File> files, {
    core.PendingUpload? resume,
  }) async {
    if (_activeOp == _ForegroundOp.upload) {
      leaveUpload();
    } else {
      _cancelToken.cancel();
    }
    final cancel = _cancelToken = CancelToken();
    final done = Completer<void>();
    final fg = _ForegroundUpload(
      token: cancel,
      files: List.of(files),
      done: done.future,
    );
    fg
      ..job = resume?.job
      ..id = resume?.id;
    _foregroundUpload = fg;
    _retryId = null;
    _activeOp = _ForegroundOp.upload;
    selectedFiles = files;
    if (resume == null) selectedFilesSize = 0;
    _resetRate();
    _progress = 0;
    _progressPercentage = 0;
    uploadResult = null;
    uploadFailure = null;
    apiStatus = ApiStatus.loading;
    final transfer = transfers.begin(
      upload: true,
      name: files.length == 1
          ? p.basename(files.single.path)
          : transfers.activity == null
          ? null // Android's notification has no count.
          : '${files.length} files',
      onCancel: () {
        if (_cancelToken == cancel) {
          cancelCurrentRequest();
        } else {
          // Left with Back and still running: stop it and keep it paused.
          fg.stopped = true;
          cancel.cancel();
        }
      },
      // Android ran out of foreground time: stop without marking it paused by
      // the user, so it resumes when the app is back.
      onPause: cancel.cancel,
    );

    core.UploadJob? preparedJob;
    core.Result<core.UploadResult, core.OdinFailure> result;
    var gone = false; // Failed for good: nothing is left to resume.
    try {
      if (resume == null) {
        final cachedSize = knownUploadBytes[files];
        final int totalSize;
        if (cachedSize != null) {
          totalSize = cachedSize;
        } else {
          var sum = 0;
          for (final file in files) {
            if (!kIsWeb && FileSystemEntity.isDirectorySync(file.path)) {
              continue;
            }
            sum += await file.length();
          }
          totalSize = sum;
          knownUploadBytes[files] = totalSize;
        }
        if (cancel.isCancelled) return;
        selectedFilesSize = totalSize;
        notifyListeners();
      }

      final activeRepo = await _getRepository();
      if (cancel.isCancelled) return;

      final prepared = resume != null
          ? core.Success<core.UploadJob, core.OdinFailure>(resume.job!)
          : await activeRepo.prepareUpload(
              [for (final f in files) f.path],
              expiryDays: _chosenExpiryDays ?? _billing?.defaultExpiryDays ?? 1,
              cancelToken: cancel,
            );
      switch (prepared) {
        case core.Success(:final value):
          if (resume == null) {
            value.addDetails(
              from: _chosenFrom,
              note: _chosenNote,
              once: _chosenOnce,
            );
          }
          preparedJob = value;
          fg.job = value;
          notifyListeners(); // uploadPhase: preparing -> uploading.
          if (cancel.isCancelled) {
            if (resume == null) {
              await _withDeleteToken(
                (token) => activeRepo.abortUpload(value, cancelToken: token),
              ); // Removes a temp zip.
            }
            return;
          }
          result = await _run(
            activeRepo,
            value,
            cancel,
            transfer: transfer,
            createdAt: resume?.createdAt,
            runFuture: done.future,
            sources: files,
            onUploadId: (id) => fg.id = id,
            onTurnAt: (at) => fg.turnAt = at,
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
      if (result case core.Failure(:final value)) {
        gone = _isPermanentUploadFailure(value.reason);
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
      final link = fg.completed?.code.link(linkBase).toString();
      transfers.end(
        transfer,
        outcome: link != null
            ? TransferOutcome.done
            : gone
            ? TransferOutcome.failed
            : TransferOutcome.paused,
        onCopyLink: link == null
            ? null
            : () => Clipboard.setData(ClipboardData(text: link)),
      );
      final id = fg.id ?? preparedJob?.id;
      if (id != null && _runFutures[id] == done.future) {
        _runFutures.remove(id);
      }
      if (fg.stopped && id != null && !_deletedIds.contains(id)) {
        unawaited(_setUserPaused(id, true));
      }
      _leftUploads.remove(fg);
      if (identical(_foregroundUpload, fg)) {
        _foregroundUpload = null;
      }
      if (!done.isCompleted) done.complete();
      if (cancel == _cancelToken && _activeOp == _ForegroundOp.upload) {
        _activeOp = _ForegroundOp.none;
      }
    }

    if (result case core.Success()) unawaited(_dropCachedCopies(files));

    // The user left this upload; it lives on in "Your uploads".
    if (cancel != _cancelToken) return;

    switch (result) {
      case core.Success(:final value):
        uploadResult = value;
        apiStatus = ApiStatus.success;
      case core.Failure(:final value):
        uploadFailure = value;
        _retryId = fg.id ?? preparedJob?.id;
        apiStatus = ApiStatus.failed;
        logger.d('[OdinNotifier]: upload failed: ${value.reason} $value');
        if (value.reason == core.OdinFailureReason.updateRequired) {
          requireUpdate();
        }
        // The server may have a lower free limit than the one read at boot
        // (or boot was offline): read it again so the message is right.
        if (value.reason == core.OdinFailureReason.tooLarge) {
          unawaited(checkMinVersion());
        }
    }
  }

  static bool _isPermanentUploadFailure(core.OdinFailureReason reason) =>
      switch (reason) {
        core.OdinFailureReason.notFound ||
        core.OdinFailureReason.sourceChanged ||
        core.OdinFailureReason.sourceMissing ||
        core.OdinFailureReason.tooLarge ||
        core.OdinFailureReason.invalidRequest ||
        core.OdinFailureReason.tooManyFiles ||
        core.OdinFailureReason.corrupted ||
        core.OdinFailureReason.oneDownloadUnavailable => true,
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
    List<File> sources = const [],
    List<String>? savedSources,
    void Function(String id)? onUploadId,
    void Function(DateTime? at)? onTurnAt,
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
    final ownSources = savedSources ?? await _ownPaths(sources);
    final stopwatch = Stopwatch()..start();
    int? firstDone;

    try {
      Future<core.Result<core.UploadResult, core.OdinFailure>> attempt() =>
          repo.runUpload(
            job,
            cancelToken: cancel,
            customerId: _customerId,
            onProgress: (done, total) {
              final isFirst = firstDone == null;
              firstDone ??= done;
              final id = job.id;
              if (id != null && total > 0) {
                _runningProgress[id] = (done / total).clamp(0.0, 1.0);
              }
              transfers.progress(transfer, done, total);
              final prevPhase = uploadPhase;
              onProgress?.call(done, total);
              final completed = total > 0 && done >= total;
              final phaseChanged = uploadPhase != prevPhase;
              _notifyProgress(
                immediate: isFirst || done == 0 || completed || phaseChanged,
              );
            },
            onJobUpdate: (j) {
              final id = j.id!;
              onUploadId?.call(id);
              if (_deletedIds.contains(id)) return null;
              trackedId = id;
              _running[id] = cancel;
              _runFutures[id] = trackedFuture;
              final itemCreated = j.createdAt ?? created;
              final item = core.PendingUpload(
                id: id,
                code: core.ShareCode(id, j.secret),
                ownerSecret: j.ownerSecret,
                expiresAt: itemCreated.add(_uploadingLifetime),
                createdAt: itemCreated,
                fileSummary: j.fileSummary,
                job: j,
                once: j.once,
                sources: ownSources,
              );
              if (_pendingLoaded && _pendingById(id) != null) {
                _upsertPendingDebounced(item);
                return null;
              }
              return _upsertPending(item);
            },
          );
      var result = await attempt();
      while (!_disposed) {
        final failure = switch (result) {
          core.Failure(:final value) => value,
          core.Success() => null,
        };
        if (failure == null) break;
        if (failure.reason == core.OdinFailureReason.rateLimited) {
          if (cancel.isCancelled) break;
          if (job.id == null) {
            // The refused body was sent, but nothing of it was kept.
            transfers.progress(transfer, 0, job.ctSize);
            onProgress?.call(0, job.ctSize);
          }
          await _waitForTurn(
            failure.retryAfter ?? const Duration(seconds: 60),
            cancel,
            onTurnAt: onTurnAt,
          );
          if (cancel.isCancelled || _disposed) {
            result = const core.Failure(
              core.OdinFailure(
                core.OdinFailureReason.cancelled,
                message: 'Cancelled',
              ),
            );
            break;
          }
          result = await attempt();
          continue;
        }
        // The network dropped while iOS keeps Odin running in the background.
        // Ending here would let iOS stop Odin, and nothing could resume the
        // upload until the user opens it, so keep trying as long as iOS allows.
        if (!transfers.keepsSendingInBackground ||
            !core.isRetryableFailure(failure)) {
          break;
        }
        final asked = failure.retryAfter ?? Duration.zero;
        await _waitInBackground(
          asked > _backgroundRetryWait ? asked : _backgroundRetryWait,
          cancel,
        );
        // Also after a cancel or when Odin was opened meanwhile: this attempt
        // then ends as cancelled, or carries on in the app.
        result = await attempt();
      }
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
              size: job.sourceSize,
              once: job.once,
              sources: ownSources,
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
          } else {
            // Retryable failures (cancelled, paused, unknown, rateLimited)
            // keep the job saved; flush any debounced part progress now.
            await _flushPendingSave();
          }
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

  /// Waits [delay] against the wall clock (so iOS suspension counts toward
  /// it), ticking once a second for the countdown until [cancel] or dispose.
  /// At least a second, so a zero `Retry-After` never becomes a tight loop.
  Future<void> _waitForTurn(
    Duration delay,
    CancelToken cancel, {
    void Function(DateTime? at)? onTurnAt,
  }) async {
    final wait = delay < const Duration(seconds: 1)
        ? const Duration(seconds: 1)
        : delay;
    var until = _now().add(wait);
    onTurnAt?.call(until);
    notifyListeners();
    final over = Completer<void>();
    void end() {
      if (!over.isCompleted) over.complete();
    }

    Timer? timer;
    void schedule() {
      var left = until.difference(_now());
      if (left > wait) {
        // The clock was set back: never wait longer than asked.
        left = wait;
        until = _now().add(wait);
        onTurnAt?.call(until);
      }
      if (left <= Duration.zero || cancel.isCancelled || _disposed) {
        end();
        return;
      }
      final step = left < const Duration(seconds: 1)
          ? left
          : const Duration(seconds: 1);
      timer = Timer(step, () {
        if (cancel.isCancelled || _disposed || !_now().isBefore(until)) {
          end();
          return;
        }
        schedule();
        notifyListeners();
      });
    }

    unawaited(cancel.whenCancel.then((_) => end()));
    schedule();
    try {
      await over.future;
    } finally {
      timer?.cancel();
      onTurnAt?.call(null);
      notifyListeners();
    }
  }

  /// Waits [delay], but no longer once [cancel] fires or the user opens Odin.
  Future<void> _waitInBackground(Duration delay, CancelToken cancel) async {
    final over = Completer<void>();
    void end() {
      if (!over.isCompleted) over.complete();
    }

    final timer = Timer(delay, end);
    final opened = AppLifecycleListener(onResume: end);
    unawaited(cancel.whenCancel.then((_) => end()));
    await over.future;
    timer.cancel();
    opened.dispose();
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
      if (job.sourcePath.isEmpty || job.virtualZip != null) return;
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

  /// Resumes every unfinished upload the user hasn't paused, one at a time.
  /// A call while a pass runs makes it go round once more when done.
  Future<void> resumePendingUploads() {
    if (_resumingAll case final running?) {
      _resumeAgain = true;
      return running;
    }
    return _resumingAll = () async {
      Object? batch;
      try {
        do {
          _resumeAgain = false;
          // One handle for all passes, so the card and the background time
          // don't end between them.
          await _resumePendingOnce(
            () => batch ??= transfers.begin(upload: true),
          );
          // Android's service starts again only after every transfer ended.
          if (batch case final ended? when transfers.timedOut) {
            batch = null;
            transfers.end(ended);
          }
        } while (_resumeAgain && !_disposed);
      } finally {
        if (batch case final batch?) transfers.end(batch);
        _resumingAll = null;
      }
    }();
  }

  Future<void> _resumePendingOnce(void Function() beginBatch) async {
    await _ensurePendingLoaded();
    for (final u in List.of(_pendingItems)) {
      if (_disposed) return;
      final current = _pendingById(u.id);
      if (current == null ||
          current.job == null ||
          _userPaused.contains(current.id) ||
          _deletedIds.contains(current.id) ||
          isDeleting(current) ||
          isUploading(current)) {
        continue;
      }
      beginBatch();
      final failure = await resumeUpload(current);
      if (failure?.reason == core.OdinFailureReason.notFound && !_disposed) {
        _expiredController.add([current]);
      }
    }
  }

  /// Resumes unfinished uploads when the app comes back to the foreground and
  /// each time [online] fires (the network came back). Call once, after boot.
  void autoResume(Stream<Object?> online) {
    _lifecycle ??= AppLifecycleListener(
      onResume: _resumeSoon,
      onPause: _flushPendingOnBackground,
      onInactive: _flushPendingOnBackground,
      onHide: _flushPendingOnBackground,
    );
    _onlineSub ??= online.listen((_) => _resumeSoon());
  }

  void _flushPendingOnBackground() {
    if (_pendingSaveDirty && locator.isRegistered<core.OdinStorage>()) {
      unawaited(_flushPendingSave());
    }
  }

  void _resumeSoon() {
    if (_disposed) return;
    unawaited(
      refreshPendingUploads()
          .then((_) => resumePendingUploads())
          .catchError((Object e) => logger.d('[OdinNotifier]: resume: $e')),
    );
  }

  /// Pause on a running upload: stops it and keeps it saved. It is never
  /// resumed on its own, only by [resumeUpload].
  Future<void> pauseUpload(core.PendingUpload u) async {
    await _setUserPaused(u.id, true);
    if (_pendingSaveDirty && locator.isRegistered<core.OdinStorage>()) {
      unawaited(_flushPendingSave());
    }
    final fg = _foregroundUpload;
    if (fg != null && (fg.id ?? fg.job?.id) == u.id) {
      cancelCurrentRequest();
    } else {
      _running[u.id]?.cancel();
    }
  }

  core.PendingUpload? _pendingById(String id) {
    for (final u in _pendingItems) {
      if (u.id == id) return u;
    }
    return null;
  }

  Future<void> _setUserPaused(String id, bool paused) async {
    final changed = paused ? _userPaused.add(id) : _userPaused.remove(id);
    if (!changed) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_userPausedKey, _userPaused.toList());
    } on Object catch (e) {
      logger.d('[OdinNotifier]: could not save paused uploads: $e');
    }
  }

  /// Resumes [u] now; clears a pause the user set.
  Future<core.OdinFailure?> resumeUpload(core.PendingUpload u) async {
    final job = u.job;
    if (job == null ||
        isUploading(u) ||
        isDeleting(u) ||
        _deletedIds.contains(u.id)) {
      return null;
    }
    unawaited(_setUserPaused(u.id, false));
    final cancel = CancelToken();
    final done = Completer<void>();
    _running[u.id] = cancel;
    _runFutures[u.id] = done.future;
    notifyListeners();
    final transfer = transfers.begin(
      upload: true,
      name: u.fileSummary ?? (transfers.activity == null ? null : 'Your files'),
      onCancel: () => unawaited(pauseUpload(u)),
      onPause: cancel.cancel,
    );
    var outcome = TransferOutcome.paused;

    try {
      final repo = await _getRepository();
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
        savedSources: u.sources,
      );
      if (result case core.Failure(:final value)) {
        logger.d('[OdinNotifier]: resume ${u.id} stopped: ${value.reason}');
        if (_isPermanentUploadFailure(value.reason)) {
          outcome = TransferOutcome.failed;
        }
        return value;
      }
      if (!job.isTempZip) {
        final paths = job.referencedSourcePaths;
        if (paths.isNotEmpty) {
          unawaited(_dropCachedCopies([for (final path in paths) File(path)]));
        }
      }
      outcome = TransferOutcome.done;
      return null;
    } on Object catch (e) {
      logger.d('[OdinNotifier]: resume ${u.id} failed: $e');
      return core.OdinFailure(core.OdinFailureReason.unknown, message: '$e');
    } finally {
      transfers.end(transfer, outcome: outcome);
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
    if (fg == null) {
      // It failed while the confirm was open: don't leave it to resume on
      // its own. (A finished share is kept; delete it from Your uploads.)
      final id = _retryId;
      final left = id == null ? null : _pendingById(id);
      if (left != null) await deletePendingUpload(left);
      return;
    }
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
        try {
          final activeRepo = await _getRepository();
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
        publishFailed = true;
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
      publishFailed = true;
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

  /// The paths of [files] when all are the user's own, not Odin's copies.
  Future<List<String>?> _ownPaths(List<File> files) async {
    if (kIsWeb || Platform.isAndroid || Platform.isIOS || files.isEmpty) {
      return null;
    }
    final roots = await _copyRoots();
    // Phones hand out copies, wherever those are.
    if (roots.recursive.isNotEmpty || roots.direct.isNotEmpty) return null;
    return [for (final f in files) f.path];
  }

  Future<Set<String>> _referencedUploadPaths() async {
    if (locator.isRegistered<core.OdinStorage>()) {
      await _ensurePendingLoaded();
    }
    final raw = <String>[
      for (final u in _pendingItems) ...?u.job?.referencedSourcePaths,
      for (final fg in [?_foregroundUpload, ..._leftUploads]) ...[
        for (final f in fg.files) f.path,
        ...?fg.job?.referencedSourcePaths,
      ],
      for (final f in _queuedShares) f.path,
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

  Future<bool> _isKeptDir(Directory dir, Set<String> keep) async {
    if (keep.isEmpty) return false;
    final candidates = <String>[p.normalize(dir.path)];
    try {
      final resolved = p.normalize(await dir.resolveSymbolicLinks());
      if (resolved != candidates.first) candidates.add(resolved);
    } on FileSystemException {
      // Directory may not exist anymore.
    }
    for (final c in candidates) {
      if (keep.any((k) => p.equals(k, c) || p.isWithin(c, k))) {
        return true;
      }
    }
    return false;
  }

  /// Deletes app-made copies among [files]; user files and copies still needed
  /// by another unfinished upload are kept.
  /// Deletes Odin's cached copies of shared [files] (for example after the
  /// user declines the paywall). Files outside Odin's caches are untouched.
  Future<void> discardSharedCopies(List<File> files) =>
      _dropCachedCopies(files);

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
      if (await FileSystemEntity.isDirectory(file.path)) {
        final dir = Directory(file.path);
        if (await _isKeptDir(dir, keep)) continue;
        await dir.delete(recursive: true).catchError((Object _) => dir);
      } else {
        if (await _isKeptFile(file, keep)) continue;
        await file.delete().catchError((Object _) => file);
      }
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
        where: _isPartSidecarFile,
      );
    } on Object catch (e) {
      logger.d('[OdinNotifier]: cache sweep failed: $e');
    }
  }

  /// Back from the upload screen: the upload keeps going in the background
  /// and shows under Your uploads (once the server has it, a second or so
  /// after it starts). The upload page's fields stop following it.
  void leaveUpload() {
    if (_activeOp != _ForegroundOp.upload) return;
    final fg = _foregroundUpload;
    if (fg != null) _leftUploads.add(fg);
    _foregroundUpload = null;
    // A new token without cancelling the old one: the run keeps it.
    _cancelToken = CancelToken();
    _activeOp = _ForegroundOp.none;
    notifyListeners();
  }

  /// "Try again" on a failed foreground upload. Resumes its saved job when the
  /// server already has it, otherwise sends [selectedFiles] again. Drives the
  /// same fields as [upload] (apiStatus, progress, transferStats,
  /// uploadResult, uploadFailure).
  Future<void> retryUpload() async {
    // A second tap while the first is still getting ready must not start a
    // second run of the same upload.
    if (_retrying) return;
    final id = _retryId;
    var item = id == null ? null : _pendingById(id);
    if (item != null && _showIfFinished(item)) return;
    if (id == null ||
        item?.job == null ||
        _deletedIds.contains(id) ||
        isDeleting(item!)) {
      return upload(
        selectedFiles,
        expiryDays: _chosenExpiryDays,
        from: _chosenFrom,
        note: _chosenNote,
        once: _chosenOnce,
      );
    }
    _retrying = true;
    try {
      await _setUserPaused(id, false);
      // An automatic resume may have picked it up meanwhile: take it over.
      _running[id]?.cancel();
      await _runFutures[id]?.catchError((_) {});
    } finally {
      _retrying = false;
    }
    item = _pendingById(id);
    if (item != null && _showIfFinished(item)) return;
    if (item?.job == null || _deletedIds.contains(id)) {
      return upload(
        selectedFiles,
        expiryDays: _chosenExpiryDays,
        from: _chosenFrom,
        note: _chosenNote,
        once: _chosenOnce,
      );
    }
    return _uploadInForeground(selectedFiles, resume: item);
  }

  bool _retrying = false;

  /// An automatic resume finished the failed upload meanwhile: show its link
  /// instead of sending the files a second time.
  bool _showIfFinished(core.PendingUpload item) {
    final code = item.code;
    if (item.job != null || code == null || _deletedIds.contains(item.id)) {
      return false;
    }
    _retryId = null;
    uploadFailure = null;
    uploadResult = core.UploadResult(
      code: code,
      ownerSecret: item.ownerSecret ?? '',
      expiresAt: item.expiresAt,
      once: item.once,
    );
    apiStatus = ApiStatus.success;
    return true;
  }

  /// Stops the active foreground upload or download. A stopped upload stays
  /// saved but paused: it is never resumed on its own.
  void cancelCurrentRequest() {
    final op = _activeOp;
    _activeOp = _ForegroundOp.none;
    if (_foregroundUpload case final fg?) {
      fg.stopped = true;
      _retryId = fg.id ?? fg.job?.id;
    }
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
  /// showing an error, unless the user says it is [done].
  Future<void> lookUp(String input, {bool done = false}) async {
    if (isDownloadingCode(input)) {
      // A new page for the share being downloaded: follow it.
      _code = _downloadingCode;
      miniApiStatus = ApiStatus.success;
      apiStatus = ApiStatus.loading;
      return;
    }
    // Only a new page looks up while a download runs (the field is locked).
    if (_activeOp == _ForegroundOp.download) cancelCurrentRequest();
    _lookupToken.cancel();
    final token = _lookupToken = CancelToken();
    fileInfo = null;
    fileInfoFailure = null;
    downloadFailure = null;
    _code = null;
    _nearby = null;

    try {
      core.ShareCode.check(input);
    } on FormatException catch (e) {
      if (!done && !_looksFinished(input)) {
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
    final core.ShareCode code;
    final core.Result<core.FileInfo, core.OdinFailure> result;
    try {
      // A words code needs the slow key step (about a second) to find its id.
      code = await core.ShareCode.parse(input);
      if (token != _lookupToken) return;
      final repo = await _getRepository();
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
    if (core.ShareCode.typedWords(input) case final words?) {
      // Words: done once the fifth word is a whole word, can't become one, or
      // is followed by a space, so the user isn't told "not a word" halfway
      // through typing it.
      return words.length > core.shareWordCount ||
          (words.length == core.shareWordCount &&
              // A whole word, or something no code word starts with.
              (core.shareWords.contains(words.last) ||
                  !core.shareWords.any((w) => w.startsWith(words.last)) ||
                  RegExp(r'[^A-Za-z]$').hasMatch(input)));
    }
    final symbols = input.replaceAll(RegExp('[^0-9A-Za-z]'), '');
    return RegExp('/d/', caseSensitive: false).hasMatch(input) ||
        symbols.length >= 28 ||
        symbols.toUpperCase().contains('U');
  }

  /// True while a download of the share in [input] (a link or code) runs.
  bool isDownloadingCode(String input) {
    final running = _downloadingCode;
    if (_activeOp != _ForegroundOp.download || running == null) return false;
    try {
      return core.ShareCode.check(input).secret == running.secret;
    } on FormatException {
      return false;
    }
  }

  static bool _isDiskFull(core.OdinFailure f) =>
      f.reason == core.OdinFailureReason.diskFull ||
      RegExp(
        r'errno = (28|112)\b|No space left|not enough space',
        caseSensitive: false,
      ).hasMatch(f.message ?? '');

  static const _diskFullReason = core.OdinFailureReason.diskFull;

  /// Room a download of [info] needs: twice its size on Android (it is copied
  /// to Downloads) and for a zip (it is unpacked next to itself).
  static int _spaceNeeded(core.FileInfo info) =>
      info.size * (info.zipped || (!kIsWeb && Platform.isAndroid) ? 2 : 1);

  static bool _isPartSidecarFile(File f) {
    final path = f.path;
    return path.endsWith('.odin-part') ||
        path.endsWith('.odin-part.map') ||
        path.endsWith('.odin-part.map.tmp');
  }

  static bool _isPartSidecarForId(String path, String id) =>
      path.endsWith('.$id.odin-part') ||
      path.endsWith('.$id.odin-part.map') ||
      path.endsWith('.$id.odin-part.map.tmp');

  static Future<void> _deletePartFiles(String saveDir, String id) async {
    try {
      await for (final e in Directory(saveDir).list(followLinks: false)) {
        if (e is File && _isPartSidecarForId(e.path, id)) {
          await e.delete().catchError((Object _) => e);
        }
      }
    } on FileSystemException {
      // Nothing to clean.
    }
  }

  /// Gets a share straight from a nearby phone. [connect] opens the way to it
  /// and runs again for every retry with [download].
  Future<void> downloadNearby(
    core.ShareCode code,
    Future<Uri> Function() connect,
  ) {
    resetDownload();
    _code = code;
    _nearby = connect;
    return download();
  }

  /// The nearby screen closed, and the way to the phone with it: stops that
  /// download and forgets the share, so no other screen shows or retries it.
  void leaveNearby() {
    if (_disposed || _nearby == null) return;
    if (_activeOp == _ForegroundOp.download) cancelCurrentRequest();
    resetDownload();
    notifyListeners();
  }

  /// Downloads the share found by [lookUp] or given to [downloadNearby].
  Future<void> download() async {
    final code = _code;
    if (code == null) return;
    _lastSingleFileIndex = null;
    final nearby = _nearby;
    core.OdinRepository? nearbyRepo;
    var info = fileInfo;
    if (_activeOp == _ForegroundOp.upload) {
      leaveUpload(); // e.g. a share link opened over the upload page.
    } else {
      _cancelToken.cancel();
    }
    final cancel = _cancelToken = CancelToken();
    final priorDownload = _activeDownload;
    final currentDone = Completer<void>();
    _activeDownload = currentDone.future;

    _activeOp = _ForegroundOp.download;
    _downloadingCode = code;
    _resetRate();
    _progress = 0;
    _progressPercentage = 0;
    downloadResult = null;
    downloadFailure = null;
    downloadSpaceNeeded = null;
    publishFailed = false;
    apiStatus = ApiStatus.loading;
    final transfer = transfers.begin(
      upload: false,
      name: fileInfo?.name,
      onCancel: () {
        if (_cancelToken == cancel) cancelCurrentRequest();
      },
      onPause: cancel.cancel,
    );
    var saved = false;

    core.Result<core.DownloadResult, core.OdinFailure> result;
    try {
      if (priorDownload != null) {
        await priorDownload.catchError((_) {});
      }
      if (cancel != _cancelToken || cancel.isCancelled) return;

      final Uri? phone = await nearby?.call();
      if (cancel != _cancelToken || cancel.isCancelled) return;
      final core.OdinRepository repo;
      core.OdinFailure? unreachable;
      if (phone == null) {
        repo = await _getRepository();
      } else {
        repo = nearbyRepo = _nearbyRepository(phone);
        switch (await repo.fetchInfo(code, cancelToken: cancel)) {
          case core.Success(:final value):
            info = value;
          case core.Failure(:final value):
            unreachable = value;
        }
      }
      final saveDir = await getSaveDirectory();
      if (cancel != _cancelToken || cancel.isCancelled) return;
      if (phone != null && info != null) {
        fileInfo = info;
        notifyListeners();
      }

      // ponytail: counts the whole size even when a part file is resumed.
      final needed = info == null ? null : _spaceNeeded(info);
      final free = needed == null ? null : await _freeSpace(saveDir);
      if (cancel != _cancelToken || cancel.isCancelled) return;
      if (unreachable != null) {
        result = core.Failure(unreachable);
      } else if (needed != null && free != null && free < needed) {
        downloadSpaceNeeded = needed;
        result = core.Failure(
          core.OdinFailure(_diskFullReason, message: 'Not enough free space.'),
        );
      } else {
        result = await repo.download(
          code,
          saveDir,
          onProgress: (done, total) {
            transfers.progress(transfer, done, total);
            if (cancel == _cancelToken) _setProgress(done, total);
          },
          cancelToken: cancel,
        );
        if (result case core.Failure(:final value) when _isDiskFull(value)) {
          // A part file can't be resumed until there's room; free it now.
          await _deletePartFiles(saveDir, code.id);
          downloadSpaceNeeded = needed;
          result = core.Failure(
            core.OdinFailure(
              _diskFullReason,
              message: 'Not enough free space.',
            ),
          );
        }
      }
      if (result case core.Success(:final value) when cancel == _cancelToken) {
        if (phone != null) {
          unawaited(core.NearbyPairing.finished(phone, code));
        }
        result = core.Success(await _publish(value));
        saved = true;
      }
    } on Object catch (e) {
      logger.d('[OdinNotifier]: download setup failed: $e');
      if (cancel != _cancelToken) return;
      result = core.Failure(
        core.OdinFailure(core.OdinFailureReason.unknown, message: '$e'),
      );
    } finally {
      nearbyRepo?.close();
      transfers.end(
        transfer,
        outcome: saved ? TransferOutcome.done : TransferOutcome.paused,
      );
      if (cancel == _cancelToken && _activeOp == _ForegroundOp.download) {
        _activeOp = _ForegroundOp.none;
      }
      if (_activeOp != _ForegroundOp.download) _downloadingCode = null;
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

  int? _lastSingleFileIndex;

  /// Retries the most recent download (full share or selective single file).
  Future<void> retryDownload() => _lastSingleFileIndex != null
      ? downloadSingleFile(_lastSingleFileIndex!)
      : download();

  /// Downloads a single file ([fileIndex]) from a multi-file v4 raw-extent share
  /// using O(fileSize) selective chunk fetching.
  Future<void> downloadSingleFile(int fileIndex) async {
    final code = _code;
    final info = fileInfo;
    if (code == null || info == null || !info.supportsSelectiveDownload) return;
    if (fileIndex < 0 || fileIndex >= info.files.length) return;
    _lastSingleFileIndex = fileIndex;
    if (_activeOp == _ForegroundOp.upload) {
      leaveUpload();
    } else {
      _cancelToken.cancel();
    }
    final cancel = _cancelToken = CancelToken();
    final priorDownload = _activeDownload;
    final currentDone = Completer<void>();
    _activeDownload = currentDone.future;

    _activeOp = _ForegroundOp.download;
    _downloadingCode = code;
    _resetRate();
    _progress = 0;
    _progressPercentage = 0;
    downloadResult = null;
    downloadFailure = null;
    downloadSpaceNeeded = null;
    publishFailed = false;
    apiStatus = ApiStatus.loading;
    final target = info.files[fileIndex];
    final targetName = p.basename(target.path);
    final transfer = transfers.begin(
      upload: false,
      name: targetName,
      onCancel: () {
        if (_cancelToken == cancel) cancelCurrentRequest();
      },
      onPause: cancel.cancel,
    );
    var saved = false;

    core.Result<core.DownloadResult, core.OdinFailure> result;
    try {
      if (priorDownload != null) {
        await priorDownload.catchError((_) {});
      }
      if (cancel != _cancelToken || cancel.isCancelled) return;
      final repo = await _getRepository();
      if (repo is! core.OdinV4Repository) {
        result = const core.Failure(
          core.OdinFailure(
            core.OdinFailureReason.invalidRequest,
            message: 'Selective download is not supported by this repository.',
          ),
        );
      } else {
        final saveDir = await getSaveDirectory();
        if (cancel != _cancelToken || cancel.isCancelled) return;
        final free = await _freeSpace(saveDir);
        if (cancel != _cancelToken || cancel.isCancelled) return;
        if (free != null && free < target.size) {
          downloadSpaceNeeded = target.size;
          result = core.Failure(
            core.OdinFailure(
              _diskFullReason,
              message: 'Not enough free space.',
            ),
          );
        } else {
          result = await (repo as core.OdinV4Repository).downloadSingleFile(
            code,
            fileIndex,
            saveDir,
            onProgress: (done, total) {
              transfers.progress(transfer, done, total);
              if (cancel == _cancelToken) _setProgress(done, total);
            },
            cancelToken: cancel,
          );
          if (result case core.Failure(:final value) when _isDiskFull(value)) {
            downloadSpaceNeeded = target.size;
            result = core.Failure(
              core.OdinFailure(
                _diskFullReason,
                message: 'Not enough free space.',
              ),
            );
          }
        }
      }
      if (result case core.Success(:final value) when cancel == _cancelToken) {
        result = core.Success(await _publish(value));
        saved = true;
      }
    } on Object catch (e) {
      logger.d('[OdinNotifier]: selective download failed: $e');
      if (cancel != _cancelToken) return;
      result = core.Failure(
        core.OdinFailure(core.OdinFailureReason.unknown, message: '$e'),
      );
    } finally {
      transfers.end(
        transfer,
        outcome: saved ? TransferOutcome.done : TransferOutcome.paused,
      );
      if (cancel == _cancelToken && _activeOp == _ForegroundOp.download) {
        _activeOp = _ForegroundOp.none;
      }
      if (_activeOp != _ForegroundOp.download) _downloadingCode = null;
      if (_activeDownload == currentDone.future) {
        _activeDownload = null;
      }
      if (cancel == _cancelToken && apiStatus == ApiStatus.loading && !saved) {
        apiStatus = ApiStatus.init;
      }
      if (!currentDone.isCompleted) currentDone.complete();
    }

    if (cancel != _cancelToken) return;
    switch (result) {
      case core.Success(:final value):
        _lastSingleFileIndex = null;
        downloadResult = value;
      case core.Failure(:final value):
        downloadFailure = value;
        logger.d('[OdinNotifier]: selective download failed: ${value.reason}');
    }
    apiStatus = ApiStatus.init;
  }

  core.OdinRepository _nearbyRepository(Uri phone) {
    final config = core.OdinClientConfig(
      environment: core.OdinEnvironment(
        apiUrl: '$phone',
        apiVersion: 'v3',
        successfulStatusCode: 200,
      ),
      appVersion: _appVersion(),
    );
    return _repositoryFactory?.call(config) ??
        core.OdinRepositoryImpl(config: config);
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
    try {
      final repo = await _getRepository();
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

  /// Boot-time look at the server's config: `MIN_APP_VERSION` and the free
  /// limit. Never blocks and never throws: offline, a slow server or a bad
  /// value all mean "carry on".
  Future<void> checkMinVersion() async {
    try {
      final repo = await _getRepository();
      final result = await repo.getConfig();
      if (result case core.Success(:final value)) {
        var changed = SharingPolicy.useServerFreeLimit(value.freeMaxBytes);
        if (value.oneDownload != oneDownloadAvailable) {
          oneDownloadAvailable = value.oneDownload;
          changed = true;
        }
        if (changed) notifyListeners();
        if (core.isVersionBelow(_appVersion(), value.minAppVersion)) {
          requireUpdate();
        }
      }
    } on Object catch (e) {
      logger.d('[OdinNotifier]: min version check skipped: $e');
    }
  }

  /// Clears the receive state for a new receive page. A running download
  /// keeps going: the page's [lookUp] follows it when it is the same share,
  /// and stops it otherwise.
  void resetDownload() {
    _lookupToken.cancel();
    _lookupToken = CancelToken();
    if (_activeOp == _ForegroundOp.download) return;
    _code = null;
    _nearby = null;
    fileInfo = null;
    fileInfoFailure = null;
    downloadResult = null;
    downloadFailure = null;
    downloadSpaceNeeded = null;
    _lastSingleFileIndex = null;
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
      try {
        final prefs = await SharedPreferences.getInstance();
        _userPaused.addAll(prefs.getStringList(_userPausedKey) ?? const []);
      } on Object {
        // No saved pauses.
      }
      final existingIds = {for (final u in _pendingItems) u.id};
      for (final u in stored) {
        if (u.isFinished && u.code == null && u.ownerSecret == null) {
          if (!_deletedIds.contains(u.id) &&
              !existingIds.contains(u.id) &&
              !_endedItems.any((e) => e.id == u.id)) {
            _endedItems.add(u);
          }
          continue;
        }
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
    _pendingSaveTimer?.cancel();
    _pendingSaveTimer = null;
    _pendingSaveDirty = false;
    final storage = locator<core.OdinStorage>();
    final next = _saveQueue.then((_) async {
      await storage.init();
      await storage.savePendingUploads(yourLinks);
    });
    _saveQueue = next.catchError((_) {});
    return next;
  }

  Future<void> _flushPendingSave() {
    _pendingSaveTimer?.cancel();
    _pendingSaveTimer = null;
    if (!_pendingSaveDirty) return _saveQueue;
    return _enqueueSave();
  }

  void _upsertPendingDebounced(core.PendingUpload upload) {
    if (_deletedIds.contains(upload.id)) return;
    final i = _pendingItems.indexWhere((u) => u.id == upload.id);
    if (i >= 0) {
      _pendingItems[i] = upload;
    } else {
      _pendingItems.insert(0, upload);
    }
    notifyListeners();
    _pendingSaveDirty = true;
    _pendingSaveTimer ??= Timer(_pendingSaveDebounce, () {
      _pendingSaveTimer = null;
      if (_pendingSaveDirty && locator.isRegistered<core.OdinStorage>()) {
        unawaited(_flushPendingSave());
      }
    });
  }

  Future<void> _abortStaleUploads(List<core.UploadJob> stale) async {
    try {
      final activeRepo = await _getRepository();
      await _withDeleteToken((token) async {
        for (final job in stale) {
          if (token.isCancelled) break;
          await activeRepo.abortUpload(job, cancelToken: token);
        }
      });
    } on Object catch (e) {
      logger.d('[OdinNotifier]: stale upload cleanup failed: $e');
    } finally {
      for (final job in stale) {
        if (job.isTempZip) await core.deleteTempZip(job.sourcePath);
      }
    }
  }

  /// Loads the saved uploads once, then ends expired links and drops expired
  /// unfinished uploads. After the first
  /// load the in-memory list is the source of truth: every change saves it.
  Future<void> refreshPendingUploads() async {
    await _ensurePendingLoaded();
    final now = DateTime.now();
    final expired = <core.PendingUpload>[];
    final stale = <core.UploadJob>[];
    final kept = _endedItems.length;
    _endedItems.removeWhere((u) => now.difference(u.expiresAt) > endedKept);
    final forgot = _endedItems.length < kept;
    for (final u in _pendingItems) {
      if (!u.expiresAt.isAfter(now)) {
        expired.add(u);
        if (u.job != null) stale.add(u.job!);
      }
    }
    if (expired.isNotEmpty) {
      _pendingItems.removeWhere(expired.contains);
      _endedItems
        ..addAll([
          for (final u in expired)
            if (u.isFinished &&
                !_deletedIds.contains(u.id) &&
                now.difference(u.expiresAt) <= endedKept &&
                !_endedItems.any((e) => e.id == u.id))
              core.PendingUpload(
                id: u.id,
                expiresAt: u.expiresAt,
                createdAt: u.createdAt,
                fileSummary: u.fileSummary,
                size: u.size,
                sources: u.sources,
              ),
        ])
        ..sort((a, b) => b.expiresAt.compareTo(a.expiresAt));
      for (final u in expired) {
        unawaited(_setUserPaused(u.id, false));
      }
      if (!_disposed) _expiredController.add(expired);
      notifyListeners();
      await _enqueueSave();
      // An expired unfinished upload may still hold a temp zip.
      if (stale.isNotEmpty) {
        unawaited(_abortStaleUploads(stale));
      }
    } else {
      notifyListeners();
      if (forgot) await _enqueueSave();
    }
    unawaited(refreshActivity());
  }

  /// Checks whether finished links have been opened or downloaded. Failures
  /// and nulls are silently ignored. Without [onlyId], runs at most once every
  /// 15 s and concurrent calls share one run.
  Future<void> refreshActivity([String? onlyId]) {
    if (onlyId == null) {
      if (_activityRefresh case final running?) return running;
      final last = _lastActivityRefresh;
      if (last != null && _now().difference(last) < activityRefreshInterval) {
        return Future<void>.value();
      }
      final run = _refreshActivityRun(null);
      _activityRefresh = run;
      unawaited(
        run.whenComplete(() {
          if (identical(_activityRefresh, run)) _activityRefresh = null;
        }),
      );
      return run;
    }
    return _refreshActivityRun(onlyId);
  }

  Future<void> _refreshActivityRun(String? onlyId) async {
    try {
      if (_disposed) return;
      await _ensurePendingLoaded();
      if (_disposed) return;
      final now = _now();
      final targets = [
        for (final u in _pendingItems)
          if ((onlyId == null || u.id == onlyId) &&
              u.isFinished &&
              u.ownerSecret != null &&
              u.ownerSecret!.isNotEmpty &&
              u.expiresAt.isAfter(now) &&
              u.activity != core.LinkActivity.downloaded &&
              !_deletedIds.contains(u.id))
            (id: u.id, ownerSecret: u.ownerSecret!),
      ];
      if (targets.isEmpty) return;
      if (onlyId == null) _lastActivityRefresh = now;
      final repo = await _getRepository();
      if (_disposed) return;
      var changed = false;
      var next = 0;
      Future<void> worker() async {
        while (!_disposed) {
          final i = next++;
          if (i >= targets.length) return;
          final target = targets[i];
          try {
            final res = await repo.linkActivity(target.id, target.ownerSecret);
            if (_disposed || _deletedIds.contains(target.id)) return;
            if (res case core.Success(:final value) when value != null) {
              final idx = _pendingItems.indexWhere((u) => u.id == target.id);
              if (idx >= 0 && _pendingItems[idx].isFinished) {
                final current = _pendingItems[idx].activity;
                if (current == null || value.index > current.index) {
                  _pendingItems[idx] = _pendingItems[idx].withActivity(value);
                  changed = true;
                }
              }
            }
          } on Object {
            // Failures change nothing and are never shown.
          }
        }
      }

      final count = targets.length < 4 ? targets.length : 4;
      await Future.wait([for (var w = 0; w < count; w++) worker()]);
      if (changed && !_disposed) {
        notifyListeners();
        await _enqueueSave();
      }
    } on Object catch (e) {
      logger.d('[OdinNotifier]: activity refresh skipped: $e');
    }
  }

  /// Takes an ended link off the list.
  Future<void> forgetEndedLink(core.PendingUpload u) async {
    await _ensurePendingLoaded();
    final now = _now();
    final before = _endedItems.length + _pendingItems.length;
    _endedItems.removeWhere((e) => e.id == u.id);
    _pendingItems.removeWhere(
      (e) => e.id == u.id && e.isFinished && !e.expiresAt.isAfter(now),
    );
    if (_endedItems.length + _pendingItems.length == before) return;
    notifyListeners();
    await _enqueueSave();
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
    unawaited(_setUserPaused(id, false));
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

    try {
      final activeRepo = await _getRepository();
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
        final paths = job.referencedSourcePaths;
        if (paths.isNotEmpty) {
          unawaited(_dropCachedCopies([for (final path in paths) File(path)]));
        }
      }
      return true;
    } on Object catch (e) {
      _deletingIds.remove(upload.id);
      _deletedIds.remove(upload.id);
      logger.d('[OdinNotifier]: delete failed: $e');
      notifyListeners();
      return false;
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
