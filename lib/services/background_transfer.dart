import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Progress snapshot reported by iOS `nsurlsessiond` for a background part upload.
final class BackgroundTransferProgress {
  const BackgroundTransferProgress({
    required this.taskId,
    required this.sent,
    required this.total,
  });

  final String taskId;
  final int sent;
  final int total;
}

/// Terminal outcome reported by iOS `nsurlsessiond` for a background part upload.
final class BackgroundTransferCompletion {
  const BackgroundTransferCompletion({
    required this.taskId,
    required this.statusCode,
    required this.body,
    this.error,
  });

  final String taskId;
  final int statusCode;
  final String body;
  final String? error;

  bool get isSuccess => error == null && statusCode >= 200 && statusCode < 300;
}

/// Dart interface to iOS `BackgroundTransferHost` (`NSURLSessionConfiguration.background`).
///
/// Allows encrypted part files staged under [stagingDirectory] to be handed off
/// to iOS's `nsurlsessiond` daemon so uploads continue across app suspension on
/// all iOS versions (15+). Terminal completions are persisted natively until
/// acknowledged via [acknowledgeCompletion] and buffered locally if they arrive
/// before a [completions] listener subscribes. On non-iOS platforms this is a
/// safe no-op (`isSupported == false`).
class BackgroundTransferService {
  BackgroundTransferService({MethodChannel? channel, bool? isSupportedOverride})
    : _channel = channel ?? const MethodChannel('com.odin.odin/bg_transfer'),
      isSupported = isSupportedOverride ?? (!kIsWeb && Platform.isIOS) {
    _completionController =
        StreamController<BackgroundTransferCompletion>.broadcast(
          onListen: _flushBufferedCompletions,
        );
    if (isSupported) {
      _channel.setMethodCallHandler(_onNativeCall);
    }
  }

  static final _taskIdPattern = RegExp(r'^[A-Za-z0-9:_-]{1,64}$');

  final MethodChannel _channel;
  final bool isSupported;

  final _progressController =
      StreamController<BackgroundTransferProgress>.broadcast();
  late final StreamController<BackgroundTransferCompletion>
  _completionController;
  final Map<String, BackgroundTransferCompletion> _bufferedCompletions = {};

  Stream<BackgroundTransferProgress> get progress => _progressController.stream;
  Stream<BackgroundTransferCompletion> get completions =>
      _completionController.stream;

  void _flushBufferedCompletions() {
    if (_bufferedCompletions.isEmpty || _completionController.isClosed) return;
    final items = _bufferedCompletions.values.toList(growable: false);
    _bufferedCompletions.clear();
    for (final item in items) {
      _completionController.add(item);
    }
  }

  static BackgroundTransferCompletion? _parseCompletion(
    Map<String, Object?> args,
  ) {
    final taskId = args['taskId'];
    if (taskId is! String || taskId.isEmpty) return null;
    final statusCode = (args['statusCode'] as num?)?.toInt() ?? 0;
    final body = args['body'] as String? ?? '';
    final error = args['error'] as String?;
    return BackgroundTransferCompletion(
      taskId: taskId,
      statusCode: statusCode,
      body: body,
      error: error,
    );
  }

  Future<void> _onNativeCall(MethodCall call) async {
    final args = (call.arguments as Map?)?.cast<String, Object?>();
    if (args == null) return;
    final taskId = args['taskId'];
    if (taskId is! String || taskId.isEmpty) return;

    switch (call.method) {
      case 'progress':
        final sent = (args['sent'] as num?)?.toInt() ?? 0;
        final total = (args['total'] as num?)?.toInt() ?? 0;
        if (!_progressController.isClosed) {
          _progressController.add(
            BackgroundTransferProgress(
              taskId: taskId,
              sent: sent,
              total: total,
            ),
          );
        }
      case 'completed':
        final completion = _parseCompletion(args);
        if (completion == null || _completionController.isClosed) return;
        if (_completionController.hasListener) {
          _completionController.add(completion);
        } else {
          _bufferedCompletions[completion.taskId] = completion;
        }
    }
  }

  /// Returns the owned native staging directory where encrypted part files
  /// must be written when using `deleteFileAfter: true`.
  Future<String?> stagingDirectory() async {
    if (!isSupported) return null;
    return _channel.invokeMethod<String>('stagingDirectory');
  }

  /// Enqueues an already-encrypted part file for out-of-process upload by `nsurlsessiond`.
  ///
  /// [taskId] must be an opaque ASCII identifier (`^[A-Za-z0-9:_-]{1,64}$`) with
  /// no filenames or share secrets. When [deleteFileAfter] is true, [filePath]
  /// must reside inside [stagingDirectory].
  Future<bool> enqueueUpload({
    required String taskId,
    required Uri url,
    required String filePath,
    String method = 'PUT',
    Map<String, String> headers = const {},
    bool deleteFileAfter = true,
  }) async {
    if (!isSupported) return false;
    if (!_taskIdPattern.hasMatch(taskId)) {
      throw ArgumentError.value(
        taskId,
        'taskId',
        'must match ^[A-Za-z0-9:_-]{1,64}\$',
      );
    }
    final ok = await _channel.invokeMethod<bool>('enqueueUpload', {
      'taskId': taskId,
      'url': url.toString(),
      'filePath': filePath,
      'method': method,
      'headers': headers,
      'deleteFileAfter': deleteFileAfter,
    });
    return ok == true;
  }

  /// Fetches all persisted unacknowledged terminal completions from native
  /// storage (survives app termination and relaunch).
  Future<List<BackgroundTransferCompletion>> drainCompleted() async {
    if (!isSupported) return const [];
    final raw = await _channel.invokeMethod<List<Object?>>('drainCompleted');
    final out = <String, BackgroundTransferCompletion>{..._bufferedCompletions};
    _bufferedCompletions.clear();
    for (final item in raw ?? const []) {
      if (item is Map) {
        final parsed = _parseCompletion(item.cast<String, Object?>());
        if (parsed != null) out[parsed.taskId] = parsed;
      }
    }
    return out.values.toList(growable: false);
  }

  /// Removes a persisted completion record once Dart has durably handled its result.
  Future<bool> acknowledgeCompletion(String taskId) async {
    if (!isSupported) return false;
    _bufferedCompletions.remove(taskId);
    final ok = await _channel.invokeMethod<bool>('acknowledgeCompletion', {
      'taskId': taskId,
    });
    return ok == true;
  }

  Future<bool> cancel(String taskId) async {
    if (!isSupported) return false;
    final ok = await _channel.invokeMethod<bool>('cancel', {'taskId': taskId});
    return ok == true;
  }

  Future<List<String>> activeTasks() async {
    if (!isSupported) return const [];
    final raw = await _channel.invokeMethod<List<Object?>>('activeTasks');
    return [
      for (final item in raw ?? const [])
        if (item is String) item,
    ];
  }

  void dispose() {
    if (isSupported) {
      _channel.setMethodCallHandler(null);
    }
    _bufferedCompletions.clear();
    _progressController.close();
    _completionController.close();
  }
}
