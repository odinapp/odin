import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
    this.maxResponseBytes = defaultMaxResponseBytes,
  }) : _baseUri = baseUri,
       _clientProvider = clientProvider,
       _appVersion = appVersion,
       _defaultTimeout = defaultTimeout;

  /// Hard upper bound on decompressed control-plane JSON response bytes.
  /// Accommodates 64 KiB base64-encoded manifests (~88 KiB JSON) plus presigned
  /// URLs while preventing memory exhaustion or gzip-bomb OOMs.
  static const int defaultMaxResponseBytes = 256 * 1024;

  final Uri _baseUri;
  final HttpClient Function() _clientProvider;
  final String _appVersion;
  final Duration _defaultTimeout;
  final int maxResponseBytes;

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
    StreamSubscription<List<int>>? activeSub;
    Completer<Uint8List>? bodyCompleter;
    var abandoned = false;

    void abortInFlight() {
      abandoned = true;
      try {
        req?.abort();
      } catch (_) {}
      final sub = activeSub;
      if (sub != null) {
        activeSub = null;
        unawaited(sub.cancel().catchError((_) {}));
      }
      final completer = bodyCompleter;
      if (completer != null && !completer.isCompleted) {
        completer.completeError(
          cancelToken?.cancelError ?? const HttpException('Request aborted'),
        );
      }
    }

    unawaited(cancelToken?.whenCancel.then((_) => abortInFlight()));

    try {
      // Attach late-cleanup listener so a timed-out or cancelled openUrl()
      // never leaks an unclosed HttpClientRequest in the shared pool.
      final openFuture = _clientProvider().openUrl(method, uri);
      unawaited(
        openFuture.then((lateReq) {
          if (abandoned) {
            try {
              lateReq.abort();
            } catch (_) {}
          }
        }, onError: (_) {}),
      );
      req = await openFuture.timeout(budget);
      if (abandoned || (cancelToken?.isCancelled ?? false)) {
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
      var responseConsumed = false;
      void detachResponse(HttpClientResponse r) {
        if (responseConsumed) return;
        responseConsumed = true;
        // Immediately cancel subscription instead of draining an unbounded/stalled response body.
        unawaited(
          r
              .listen((_) {}, onError: (_) {}, cancelOnError: true)
              .cancel()
              .catchError((_) {}),
        );
      }

      final closeFuture = req.close();
      unawaited(
        closeFuture.then((lateResp) {
          if (abandoned) detachResponse(lateResp);
        }, onError: (_) {}),
      );
      final resp = await closeFuture.timeout(budget);
      if (abandoned || (cancelToken?.isCancelled ?? false)) {
        detachResponse(resp);
        throw cancelToken!.cancelError!;
      }

      responseConsumed = true;
      final completer = Completer<Uint8List>();
      bodyCompleter = completer;
      final builder = BytesBuilder(copy: false);
      var total = 0;
      late final StreamSubscription<List<int>> sub;
      sub = resp.listen(
        (chunk) {
          if (abandoned || (cancelToken?.isCancelled ?? false)) {
            unawaited(sub.cancel().catchError((_) {}));
            if (!completer.isCompleted) {
              completer.completeError(
                cancelToken?.cancelError ??
                    const HttpException('Request cancelled'),
              );
            }
            return;
          }
          total += chunk.length;
          if (total > maxResponseBytes) {
            abandoned = true;
            unawaited(sub.cancel().catchError((_) {}));
            if (!completer.isCompleted) {
              completer.completeError(
                HttpException(
                  'Response body exceeded $maxResponseBytes byte limit',
                  uri: uri,
                ),
              );
            }
            return;
          }
          builder.add(chunk);
        },
        onDone: () {
          activeSub = null;
          if (!completer.isCompleted) {
            completer.complete(builder.takeBytes());
          }
        },
        onError: (Object e, StackTrace st) {
          activeSub = null;
          if (!completer.isCompleted) completer.completeError(e, st);
        },
        cancelOnError: true,
      );
      activeSub = sub;

      final Uint8List rawBytes;
      try {
        rawBytes = await completer.future.timeout(budget);
      } on TimeoutException {
        abandoned = true;
        activeSub = null;
        await sub.cancel().catchError((_) {});
        rethrow;
      } finally {
        bodyCompleter = null;
      }

      if (abandoned || (cancelToken?.isCancelled ?? false)) {
        throw cancelToken!.cancelError!;
      }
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
      abortInFlight();
      rethrow;
    } on Object {
      if (cancelToken?.isCancelled ?? false) {
        abortInFlight();
        throw cancelToken!.cancelError!;
      }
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
