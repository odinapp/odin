import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';

/// Lightweight response returned by [OdinHttpTransport].
final class OdinHttpResponse {
  const OdinHttpResponse({
    required this.statusCode,
    required this.body,
    required this.headers,
  });

  final int statusCode;
  final String body;
  final Map<String, String> headers;

  String? header(String name) => headers[name.toLowerCase()];
}

/// Unified HTTP transport interface for JSON control-plane calls in [OdinRepositoryImpl].
///
/// The default implementation ([IoHttpTransport]) uses `dart:io`'s [HttpClient]
/// directly—eliminating `Dio` overhead and dual client state on production
/// paths—while [DioHttpTransport] preserves compatibility for tests that inject
/// a custom `Dio` mock adapter.
abstract class OdinHttpTransport {
  Future<OdinHttpResponse> send({
    required String method,
    required String path,
    Map<String, String>? headers,
    Object? jsonBody,
    Duration? timeout,
    CancelToken? cancelToken,
  });
}

/// Native `dart:io` [HttpClient] transport: single pooled connection manager
/// shared across both control-plane JSON and data-plane binary transfers.
final class IoHttpTransport implements OdinHttpTransport {
  IoHttpTransport({
    required Uri baseUri,
    required HttpClient Function() clientProvider,
    required String appVersion,
    required Duration defaultTimeout,
  }) : _baseUri = baseUri,
       _clientProvider = clientProvider,
       _appVersion = appVersion,
       _defaultTimeout = defaultTimeout;

  final Uri _baseUri;
  final HttpClient Function() _clientProvider;
  final String _appVersion;
  final Duration _defaultTimeout;

  @override
  Future<OdinHttpResponse> send({
    required String method,
    required String path,
    Map<String, String>? headers,
    Object? jsonBody,
    Duration? timeout,
    CancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled ?? false) {
      throw cancelToken!.cancelError!;
    }
    final uri = _baseUri.resolve(path);
    final budget = timeout ?? _defaultTimeout;
    HttpClientRequest? req;
    var aborted = false;

    void onCancel() {
      aborted = true;
      req?.abort();
    }

    unawaited(cancelToken?.whenCancel.then((_) => onCancel()));

    try {
      req = await _clientProvider().openUrl(method, uri).timeout(budget);
      if (aborted || (cancelToken?.isCancelled ?? false)) {
        req.abort();
        throw cancelToken!.cancelError!;
      }
      req.headers.set('X-App-Version', _appVersion);
      if (headers != null) {
        headers.forEach((k, v) => req!.headers.set(k, v));
      }
      if (jsonBody != null) {
        final encoded = utf8.encode(jsonEncode(jsonBody));
        req.headers.contentType = ContentType.json;
        req.contentLength = encoded.length;
        req.add(encoded);
      }
      final resp = await req.close().timeout(budget);
      if (aborted || (cancelToken?.isCancelled ?? false)) {
        unawaited(resp.drain<void>().catchError((_) {}));
        throw cancelToken!.cancelError!;
      }
      final rawBytes = await _collectBytes(resp, budget);
      final body = utf8.decode(rawBytes, allowMalformed: true);
      final respHeaders = <String, String>{};
      resp.headers.forEach((name, values) {
        if (values.isNotEmpty) {
          respHeaders[name.toLowerCase()] = values.join(', ');
        }
      });
      return OdinHttpResponse(
        statusCode: resp.statusCode,
        body: body,
        headers: respHeaders,
      );
    } on TimeoutException {
      req?.abort();
      rethrow;
    } on Object {
      if (aborted || (cancelToken?.isCancelled ?? false)) {
        throw cancelToken!.cancelError!;
      }
      rethrow;
    }
  }

  static Future<List<int>> _collectBytes(
    HttpClientResponse resp,
    Duration budget,
  ) async {
    final chunks = <int>[];
    final completer = Completer<List<int>>();
    final sub = resp.listen(
      chunks.addAll,
      onDone: () {
        if (!completer.isCompleted) completer.complete(chunks);
      },
      onError: (Object e, StackTrace st) {
        if (!completer.isCompleted) completer.completeError(e, st);
      },
      cancelOnError: true,
    );
    try {
      return await completer.future.timeout(budget);
    } on TimeoutException {
      await sub.cancel();
      rethrow;
    }
  }
}

/// Thin adapter for legacy tests injecting a mocked [Dio] instance.
final class DioHttpTransport implements OdinHttpTransport {
  const DioHttpTransport(this._dio);

  final Dio _dio;

  @override
  Future<OdinHttpResponse> send({
    required String method,
    required String path,
    Map<String, String>? headers,
    Object? jsonBody,
    Duration? timeout,
    CancelToken? cancelToken,
  }) async {
    final r = await _dio.request<dynamic>(
      path,
      data: jsonBody,
      options: Options(
        method: method,
        contentType: jsonBody != null ? Headers.jsonContentType : null,
        responseType: ResponseType.plain,
        validateStatus: (_) => true,
        sendTimeout: jsonBody != null
            ? (timeout ?? _dio.options.sendTimeout)
            : null,
        receiveTimeout: timeout ?? _dio.options.receiveTimeout,
        headers: headers,
      ),
      cancelToken: cancelToken,
    );
    final respHeaders = <String, String>{};
    r.headers.forEach((name, values) {
      if (values.isNotEmpty) {
        respHeaders[name.toLowerCase()] = values.join(', ');
      }
    });
    final raw = r.data;
    final body = raw is String ? raw : (raw == null ? '' : jsonEncode(raw));
    return OdinHttpResponse(
      statusCode: r.statusCode ?? 0,
      body: body,
      headers: respHeaders,
    );
  }
}
