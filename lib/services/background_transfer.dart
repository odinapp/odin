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
/// Allows encrypted part files to be handed off to iOS's `nsurlsessiond` daemon
/// so uploads continue across app suspension on all iOS versions (15+). On
/// non-iOS platforms this is a safe no-op (`isSupported == false`).
class BackgroundTransferService {
  BackgroundTransferService({MethodChannel? channel, bool? isSupportedOverride})
    : _channel = channel ?? const MethodChannel('com.odin.odin/bg_transfer'),
      isSupported = isSupportedOverride ?? (!kIsWeb && Platform.isIOS) {
    if (isSupported) {
      _channel.setMethodCallHandler(_onNativeCall);
    }
  }

  final MethodChannel _channel;
  final bool isSupported;

  final _progressController =
      StreamController<BackgroundTransferProgress>.broadcast();
  final _completionController =
      StreamController<BackgroundTransferCompletion>.broadcast();

  Stream<BackgroundTransferProgress> get progress => _progressController.stream;
  Stream<BackgroundTransferCompletion> get completions =>
      _completionController.stream;

  Future<void> _onNativeCall(MethodCall call) async {
    final args = (call.arguments as Map?)?.cast<String, Object?>();
    if (args == null) return;
    final taskId = args['taskId'];
    if (taskId is! String || taskId.isEmpty) return;

    switch (call.method) {
      case 'progress':
        final sent = (args['sent'] as num?)?.toInt() ?? 0;
        final total = (args['total'] as num?)?.toInt() ?? 0;
        _progressController.add(
          BackgroundTransferProgress(taskId: taskId, sent: sent, total: total),
        );
      case 'completed':
        final statusCode = (args['statusCode'] as num?)?.toInt() ?? 0;
        final body = args['body'] as String? ?? '';
        final error = args['error'] as String?;
        _completionController.add(
          BackgroundTransferCompletion(
            taskId: taskId,
            statusCode: statusCode,
            body: body,
            error: error,
          ),
        );
    }
  }

  /// Enqueues an already-encrypted part file for out-of-process upload by `nsurlsessiond`.
  Future<bool> enqueueUpload({
    required String taskId,
    required Uri url,
    required String filePath,
    String method = 'PUT',
    Map<String, String> headers = const {},
    bool deleteFileAfter = true,
  }) async {
    if (!isSupported) return false;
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
    _progressController.close();
    _completionController.close();
  }
}
