import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:odin_core/odin_core.dart';

/// An in-memory stand-in for `odin-worker`'s v3 routes, with the same paths,
/// bearer auth, status codes and JSON. Every request is logged as
/// `METHOD path` in [log]; payload `Range` headers go to [ranges].
final class FakeWorker {
  FakeWorker._(this._server) {
    _server.listen(_handle);
  }

  static Future<FakeWorker> start() async =>
      FakeWorker._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  final records = <String, _Record>{};
  final _issuedTokens = <String, _IssuedToken>{};
  final expiredTokens = <String>{};
  final infoOverrides = <String, Object>{};
  final log = <String>[];
  final reports = <Map<String, Object?>>[];

  /// `X-Odin-Customer` of each upload init, null when absent.
  final initCustomers = <String?>[];

  /// Whether the config offers one-download links.
  bool oneDownload = false;

  /// `X-Odin-Download` of every request for a file, as `<what> <token>`.
  final downloadTokens = <String>[];

  /// Links whose only download went to the client with this token.
  final usedBy = <String, String>{};

  /// Links someone else is downloading right now.
  final inUse = <String>{};

  /// Links currently held by this token (others get 429 in_use on info & payload).
  final heldBy = <String, String>{};

  /// The body of GET /uploads/:id.
  Map<String, Object?> activity = {};

  /// Like the worker's `MIN_APP_VERSION`.
  /// `tiers` in the config, when set.
  Object? configTiers;
  String? minAppVersion;
  final ranges = <String?>[];
  final partBodies = <(int, Uint8List)>[];

  int failCompleteNotFoundCount = 0;

  /// Next N part PUTs / completes / single-shot uploads answer 503 with `Retry-After: 2`.
  int failPart503Count = 0;
  int failComplete503Count = 0;
  int failSingle503Count = 0;

  /// When true, all JSON responses are sent with `Content-Encoding: gzip`
  /// (mirroring real Cloudflare Edge / `wrangler dev` behavior).
  bool gzipJson = false;

  /// Next N part PUTs lose their connection before any response.
  int dropPartCount = 0;

  /// Next N payload GETs end cleanly (chunked, no error) after
  /// [truncatePayloadAt] bytes, as a proxy that cuts a stream short would.
  int truncatePayloadCount = 0;
  int truncatePayloadAt = 0;
  int failDeleteNotFoundCount = 0;
  int failPayloadNotFoundCount = 0;
  int dropSingleReplyAfterCommitCount = 0;
  bool supportSingleUpload = true;
  bool ignoreRange = false;
  bool force416 = false;
  String? overrideContentRange;
  bool omitContentRange = false;
  int? forceNextStatus;
  String? forceNextError;
  Map<String, String>? forceNextHeaders;
  int? overrideInitPartSize;
  Future<void> Function(String id, int partNumber)? onPartComplete;
  Duration payloadChunkDelay = Duration.zero;
  Duration configDelay = Duration.zero;
  bool lastPayloadAborted = false;
  int lastPayloadBytesSent = 0;

  static const _maxManifestB64 = 87382;
  static const _maxSingleMetaHeader = 12 * 1024;

  bool get _multipartFaultHookActive =>
      failPart503Count > 0 ||
      dropPartCount > 0 ||
      failCompleteNotFoundCount > 0 ||
      failComplete503Count > 0 ||
      overrideInitPartSize != null ||
      onPartComplete != null;

  Uri get baseUri => Uri.parse('http://127.0.0.1:${_server.port}/');

  Future<void> close() => _server.close(force: true);

  void expireToken(String id) => expiredTokens.add(id);

  void corruptPayloadByte(String id, int index) {
    final blob = records[id]!.blob!;
    blob[index] ^= 0xff;
  }

  void expireRecord(String id) {
    records[id]!.expiresAt = DateTime.now().toUtc().subtract(
      const Duration(seconds: 1),
    );
  }

  List<int> partsPut(String id) => [
    for (final l in log)
      if (RegExp('^PUT /api/v3/uploads/$id/parts/(\\d+)\$').firstMatch(l)
          case final m?)
        int.parse(m[1]!),
  ];

  static const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  final _random = Random();

  String _token(int n) => String.fromCharCodes(
    List.generate(n, (_) => _alphabet.codeUnitAt(_random.nextInt(32))),
  );

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    log.add('${req.method} $path');
    if (path == '/api/v3/uploads' && req.method == 'POST') {
      initCustomers.add(req.headers.value('X-Odin-Customer'));
    }
    final res = req.response;
    try {
      if (forceNextStatus != null) {
        final status = forceNextStatus!;
        final err = forceNextError ?? 'forced error';
        final headers = forceNextHeaders;
        forceNextStatus = null;
        forceNextError = null;
        forceNextHeaders = null;
        await req.drain<void>();
        headers?.forEach((k, v) => res.headers.set(k, v));
        return _error(res, status, err);
      }
      RegExpMatch? m;
      if (path == '/api/v3/config' && req.method == 'GET') {
        if (configDelay > Duration.zero) {
          await Future<void>.delayed(configDelay);
        }
        return _json(res, 200, {
          'minAppVersion': minAppVersion,
          'tiers': ?configTiers,
          'oneDownload': oneDownload,
        });
      }
      if (path == '/api/v3/reports' && req.method == 'POST') {
        return await _report(req);
      }
      if (path == '/api/v3/uploads/single' && req.method == 'POST') {
        if (!supportSingleUpload || _multipartFaultHookActive) {
          await req.drain<void>();
          return _error(res, 404, 'not found');
        }
        initCustomers.add(req.headers.value('X-Odin-Customer'));
        if (minAppVersion != null &&
            isVersionBelow(req.headers.value('X-App-Version'), minAppVersion)) {
          await req.drain<void>();
          return _json(res, 426, {
            'error': 'update_required',
            'minAppVersion': minAppVersion,
          });
        }
        return await _single(req);
      }
      if (path == '/api/v3/uploads' && req.method == 'POST') {
        if (minAppVersion != null &&
            isVersionBelow(req.headers.value('X-App-Version'), minAppVersion)) {
          await req.drain<void>();
          return _json(res, 426, {
            'error': 'update_required',
            'minAppVersion': minAppVersion,
          });
        }
        return await _init(req);
      }
      m = RegExp(
        r'^/api/v3/uploads/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)/parts/(\d+)$',
      ).firstMatch(path);
      if (m != null && req.method == 'PUT') {
        return await _part(req, m[1]!, int.parse(m[2]!));
      }
      m = RegExp(
        r'^/api/v3/uploads/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)/complete$',
      ).firstMatch(path);
      if (m != null && req.method == 'POST') return await _complete(req, m[1]!);
      m = RegExp(
        r'^/api/v3/uploads/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)$',
      ).firstMatch(path);
      if (m != null && req.method == 'DELETE') return _delete(req, m[1]!);
      if (m != null && req.method == 'GET') {
        if (_bearer(req) != records[m[1]!]?.ownerSecret) {
          return _error(res, 403, 'invalid owner secret');
        }
        return _json(res, 200, activity);
      }
      m = RegExp(
        r'^/api/v3/files/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)(/payload|/received)?$',
      ).firstMatch(path);
      if (m != null) {
        final token = req.headers.value('X-Odin-Download');
        downloadTokens.add('${m[2] ?? '/info'} $token');
        final holder = usedBy[m[1]!];
        if (holder != null && holder != token) return _error(res, 404, 'used');
        final activeHolder = heldBy[m[1]!];
        if (activeHolder != null && activeHolder != token) {
          res.headers.set(HttpHeaders.retryAfterHeader, '45');
          return _error(res, 429, 'in_use');
        }
        if (m[2] == '/payload' && inUse.contains(m[1]!)) {
          res.headers.set(HttpHeaders.retryAfterHeader, '45');
          return _error(res, 429, 'in_use');
        }
        if (m[2] == '/received') {
          res.statusCode = 204;
          return await res.close();
        }
      }
      m = RegExp(
        r'^/api/v3/files/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)$',
      ).firstMatch(path);
      if (m != null && req.method == 'GET') {
        if (infoOverrides.containsKey(m[1]!)) {
          return _json(res, 200, infoOverrides[m[1]!]!);
        }
        final rec = _complete_(m[1]!);
        if (rec == null) return _error(res, 404, 'not found');
        return _json(res, 200, {
          'v': 3,
          'salt': rec.salt,
          'manifest': rec.manifest,
          'ctSize': rec.ctSize,
          'expiresAt': rec.expiresAt!.toIso8601String(),
          if (rec.once) 'once': true,
        });
      }
      m = RegExp(
        r'^/api/v3/files/([0-9A-Z]{8}(?:[0-9A-Z]{8})?)/payload$',
      ).firstMatch(path);
      if (m != null && req.method == 'GET') return await _payload(req, m[1]!);
      return _error(res, 404, 'not found');
    } on Object catch (e) {
      try {
        _error(res, 500, '$e');
      } on Object {
        // The client went away.
      }
    }
  }

  _Record? _complete_(String id) {
    final rec = records[id];
    if (rec == null || rec.expiresAt == null) return null;
    if (!rec.expiresAt!.isAfter(DateTime.now().toUtc())) return null;
    return rec;
  }

  String _bearer(HttpRequest req) {
    final h = req.headers.value('authorization') ?? '';
    return h.startsWith('Bearer ') ? h.substring(7).trim() : '';
  }

  /// Mirrors the worker's 128 KiB JSON cap, checked before the body is read.
  Future<Map<String, dynamic>?> _jsonBody(HttpRequest req) async {
    if (req.contentLength < 0) {
      await req.drain<void>();
      _error(req.response, 411, 'Content-Length required');
      return null;
    }
    if (req.contentLength > 128 * 1024) {
      await req.drain<void>();
      _error(req.response, 413, 'request body too large');
      return null;
    }
    try {
      final text = await utf8.decodeStream(req);
      return jsonDecode(text) as Map<String, dynamic>;
    } on Object {
      _error(req.response, 400, 'invalid JSON');
      return null;
    }
  }

  Future<void> _report(HttpRequest req) async {
    final body = await _jsonBody(req);
    if (body == null) return;
    final id = body['id'];
    const reasons = ReportReason.values;
    if (id is! String || !RegExp(r'^[0-9A-Z]{8}([0-9A-Z]{8})?$').hasMatch(id)) {
      return _error(req.response, 400, 'invalid id');
    }
    if (!reasons.any((r) => r.name == body['reason'])) {
      return _error(req.response, 400, 'invalid reason');
    }
    if (!records.containsKey(id)) return _error(req.response, 404, 'not found');
    reports.add(body.cast<String, Object?>());
    _json(req.response, 202, {'ok': true});
  }

  Future<void> _init(HttpRequest req) async {
    final body = await _jsonBody(req);
    if (body == null) return;
    final ctSize = body['ctSize'];
    final salt = body['salt'];
    final manifest = body['manifest'];
    final b64 = RegExp(r'^[A-Za-z0-9_-]+$');
    if (ctSize is! int || ctSize < 16) {
      return _error(req.response, 400, 'invalid ctSize');
    }
    if (salt is! String || salt.length != 22 || !b64.hasMatch(salt)) {
      return _error(req.response, 400, 'invalid salt');
    }
    if (manifest is! String ||
        manifest.length > _maxManifestB64 ||
        !b64.hasMatch(manifest)) {
      return _error(req.response, 400, 'invalid manifest');
    }
    if (ctSize > ctLen(1024 * 1024 * 1024)) {
      return _error(req.response, 413, 'file too large for tier');
    }
    if (body['expiryDays'] != 1) {
      return _error(req.response, 400, 'expiryDays not allowed for tier');
    }
    final asked = body['id'];
    if (asked != null &&
        (asked is! String || !RegExp(r'^[0-9A-Z]{16}$').hasMatch(asked))) {
      return _error(req.response, 400, 'invalid id');
    }
    if (asked != null && records.containsKey(asked)) {
      return _error(req.response, 409, 'id taken');
    }
    final id = asked as String? ?? _token(8);
    final partCount = partCountFor(ctSize);
    final uploadToken = _token(40);
    final rec = records[id] = _Record(
      ctSize: ctSize,
      partCount: partCount,
      salt: salt,
      manifest: manifest,
      ownerSecret: _token(43),
      uploadToken: uploadToken,
      expiryDays: 1,
      once: body['once'] == true,
    );
    _issuedTokens[id] = _IssuedToken(
      uploadToken: uploadToken,
      ctSize: ctSize,
      partCount: partCount,
    );
    _json(req.response, 200, {
      'id': id,
      'ownerSecret': rec.ownerSecret,
      'uploadToken': rec.uploadToken,
      'partSize': overrideInitPartSize ?? partSize,
      'partCount': rec.partCount,
    });
  }

  Future<void> _single(HttpRequest req) async {
    final metaHeader = req.headers.value('X-Odin-Meta');
    if (metaHeader == null ||
        metaHeader.isEmpty ||
        metaHeader.length > _maxSingleMetaHeader ||
        !RegExp(r'^[A-Za-z0-9_-]+={0,2}$').hasMatch(metaHeader)) {
      await req.drain<void>();
      return _error(req.response, 400, 'invalid X-Odin-Meta');
    }
    final Map<String, dynamic> body;
    try {
      final decoded = utf8.decode(
        base64Url.decode(base64Url.normalize(metaHeader)),
      );
      final parsed = jsonDecode(decoded);
      if (parsed is! Map<String, dynamic>) {
        await req.drain<void>();
        return _error(req.response, 400, 'invalid X-Odin-Meta');
      }
      body = parsed;
    } on Object {
      await req.drain<void>();
      return _error(req.response, 400, 'invalid X-Odin-Meta');
    }

    final ctSize = body['ctSize'];
    final salt = body['salt'];
    final manifest = body['manifest'];
    final b64 = RegExp(r'^[A-Za-z0-9_-]+$');
    if (ctSize is! int || ctSize < 16) {
      await req.drain<void>();
      return _error(req.response, 400, 'invalid ctSize');
    }
    if (ctSize > partSize) {
      await req.drain<void>();
      return _error(
        req.response,
        413,
        'single upload exceeds maximum part size',
      );
    }
    if (salt is! String || salt.length != 22 || !b64.hasMatch(salt)) {
      await req.drain<void>();
      return _error(req.response, 400, 'invalid salt');
    }
    if (manifest is! String ||
        manifest.length > _maxManifestB64 ||
        !b64.hasMatch(manifest)) {
      await req.drain<void>();
      return _error(req.response, 400, 'invalid manifest');
    }
    if (ctSize > ctLen(1024 * 1024 * 1024)) {
      await req.drain<void>();
      return _error(req.response, 413, 'file too large for tier');
    }
    if (body['expiryDays'] != 1) {
      await req.drain<void>();
      return _error(req.response, 400, 'expiryDays not allowed for tier');
    }
    final asked = body['id'];
    if (asked != null &&
        (asked is! String || !RegExp(r'^[0-9A-Z]{16}$').hasMatch(asked))) {
      await req.drain<void>();
      return _error(req.response, 400, 'invalid id');
    }
    final clientOwnerSecret = body['ownerSecret'];
    if (clientOwnerSecret != null &&
        (clientOwnerSecret is! String ||
            clientOwnerSecret.length < 32 ||
            clientOwnerSecret.length > 128 ||
            !b64.hasMatch(clientOwnerSecret))) {
      await req.drain<void>();
      return _error(req.response, 400, 'invalid ownerSecret');
    }
    if (req.contentLength < 0) {
      await req.drain<void>();
      return _error(req.response, 411, 'Content-Length required');
    }
    if (req.contentLength != ctSize) {
      await req.drain<void>();
      return _error(req.response, 400, 'body must be exactly $ctSize bytes');
    }
    if (asked != null) {
      final taken = records[asked];
      if (taken != null &&
          taken.expiresAt != null &&
          taken.expiresAt!.isAfter(DateTime.now().toUtc()) &&
          taken.salt == salt &&
          taken.manifest == manifest &&
          taken.ctSize == ctSize &&
          clientOwnerSecret is String &&
          taken.ownerSecret == clientOwnerSecret) {
        await req.drain<void>();
        return _json(req.response, 200, {
          'id': asked,
          'ownerSecret': clientOwnerSecret,
          'expiresAt': taken.expiresAt!.toIso8601String(),
        });
      }
      final sameClient =
          taken != null &&
          taken.expiresAt == null &&
          taken.salt == salt &&
          taken.manifest == manifest;
      if (taken != null && !sameClient) {
        await req.drain<void>();
        return _error(req.response, 409, 'id taken');
      }
    }

    final builder = BytesBuilder(copy: false);
    await req.forEach(builder.add);
    final bytes = builder.takeBytes();
    if (failSingle503Count > 0) {
      failSingle503Count--;
      return _unavailable(req.response);
    }
    if (bytes.length != ctSize) {
      return _error(
        req.response,
        422,
        'stored ${bytes.length} bytes, expected $ctSize',
      );
    }

    final id = asked as String? ?? _token(8);
    final rec = records[id] =
        _Record(
            ctSize: ctSize,
            partCount: 1,
            salt: salt,
            manifest: manifest,
            ownerSecret: clientOwnerSecret as String? ?? _token(43),
            uploadToken: '',
            expiryDays: 1,
            once: body['once'] == true,
          )
          ..blob = bytes
          ..expiresAt = DateTime.now().toUtc().add(const Duration(days: 1));
    if (dropSingleReplyAfterCommitCount > 0) {
      dropSingleReplyAfterCommitCount--;
      final socket = await req.response.detachSocket(writeHeaders: false);
      socket.destroy();
      return;
    }
    _json(req.response, 200, {
      'id': id,
      'ownerSecret': rec.ownerSecret,
      'expiresAt': rec.expiresAt!.toIso8601String(),
    });
  }

  Future<void> _part(HttpRequest req, String id, int n) async {
    final token = _issuedTokens[id];
    if (token == null ||
        expiredTokens.contains(id) ||
        _bearer(req) != token.uploadToken) {
      await req.drain<void>();
      return _error(req.response, 401, 'invalid upload token');
    }
    if (dropPartCount > 0) {
      dropPartCount--;
      (await req.response.detachSocket(writeHeaders: false)).destroy();
      return;
    }
    if (n < 1 || n > token.partCount) {
      await req.drain<void>();
      return _error(req.response, 400, 'invalid part number');
    }
    if (req.contentLength < 0) {
      await req.drain<void>();
      return _error(req.response, 411, 'Content-Length required');
    }
    final expected = n < token.partCount
        ? partSize
        : token.ctSize - (token.partCount - 1) * partSize;
    final builder = BytesBuilder(copy: false);
    await req.forEach(builder.add);
    if (req.contentLength != expected || builder.length != expected) {
      return _error(
        req.response,
        400,
        'part $n must be exactly $expected bytes',
      );
    }
    final rec = records[id];
    if (rec == null) {
      return _error(req.response, 404, 'not found');
    }
    if (rec.expiresAt != null) {
      return _error(req.response, 400, 'upload already complete');
    }
    final bytes = builder.takeBytes();
    partBodies.add((n, bytes));
    if (failPart503Count > 0) {
      failPart503Count--;
      return _unavailable(req.response);
    }
    final etag =
        'etag-$n-${bytes.fold<int>(0, (a, b) => (a * 31 + b) & 0xffffff)}';
    rec.parts[n] = (bytes, etag);
    await onPartComplete?.call(id, n);
    _json(req.response, 200, {'n': n, 'etag': etag});
  }

  Future<void> _complete(HttpRequest req, String id) async {
    final token = _issuedTokens[id];
    if (token == null ||
        expiredTokens.contains(id) ||
        _bearer(req) != token.uploadToken) {
      await req.drain<void>();
      return _error(req.response, 401, 'invalid upload token');
    }
    final body = await _jsonBody(req);
    if (body == null) return;
    final parts = body['parts'];
    if (parts is! List || parts.isEmpty) {
      return _error(req.response, 400, 'invalid parts');
    }
    if (failCompleteNotFoundCount > 0) {
      failCompleteNotFoundCount--;
      return _error(req.response, 404, 'not found');
    }
    final rec = records[id];
    if (rec == null) {
      return _error(req.response, 404, 'not found');
    }
    if (rec.expiresAt != null) {
      return _json(req.response, 200, {
        'id': id,
        'expiresAt': rec.expiresAt!.toIso8601String(),
      });
    }
    if (failComplete503Count > 0) {
      failComplete503Count--;
      return _unavailable(req.response);
    }
    final blob = BytesBuilder(copy: false);
    for (final p in parts.cast<Map<String, dynamic>>()) {
      final stored = rec.parts[p['n']];
      if (stored == null || stored.$2 != p['etag']) {
        return _error(req.response, 400, 'could not complete upload');
      }
      blob.add(stored.$1);
    }
    if (blob.length != rec.ctSize) {
      records.remove(id);
      return _error(req.response, 422, 'stored ${blob.length} bytes');
    }
    rec
      ..blob = blob.takeBytes()
      ..parts.clear()
      ..expiresAt = DateTime.now().toUtc().add(Duration(days: rec.expiryDays));
    _json(req.response, 200, {
      'id': id,
      'expiresAt': rec.expiresAt!.toIso8601String(),
    });
  }

  void _delete(HttpRequest req, String id) {
    if (failDeleteNotFoundCount > 0) {
      failDeleteNotFoundCount--;
      return _error(req.response, 404, 'not found');
    }
    final rec = records[id];
    if (rec == null) return _error(req.response, 404, 'not found');
    if (_bearer(req) != rec.ownerSecret) {
      return _error(req.response, 403, 'invalid owner secret');
    }
    records.remove(id);
    req.response
      ..statusCode = 204
      ..close();
  }

  Future<void> _payload(HttpRequest req, String id) async {
    if (failPayloadNotFoundCount > 0) {
      failPayloadNotFoundCount--;
      return _error(req.response, 404, 'not found');
    }
    final rec = _complete_(id);
    if (rec == null) return _error(req.response, 404, 'not found');
    final range = req.headers.value('range');
    ranges.add(range);
    final blob = rec.blob!;
    final res = req.response
      ..headers.contentType = ContentType.binary
      ..headers.set('Accept-Ranges', 'bytes');
    var start = 0;
    var rangeStop = blob.length;
    final m = ignoreRange || range == null
        ? null
        : RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
    if (m != null) {
      start = int.parse(m[1]!);
      final endRaw = m[2]!;
      final end = endRaw.isEmpty
          ? blob.length - 1
          : min(int.parse(endRaw), blob.length - 1);
      if (force416 || start >= blob.length || end < start) {
        res
          ..statusCode = 416
          ..headers.set('Content-Range', 'bytes */${blob.length}');
        return res.close();
      }
      rangeStop = end + 1;
      res.statusCode = 206;
      if (!omitContentRange) {
        res.headers.set(
          'Content-Range',
          overrideContentRange ?? 'bytes $start-$end/${blob.length}',
        );
      }
    }
    var stop = rangeStop;
    if (truncatePayloadCount > 0) {
      truncatePayloadCount--;
      stop = min(start + truncatePayloadAt, rangeStop);
    } else {
      res.contentLength = rangeStop - start;
    }
    lastPayloadAborted = false;
    lastPayloadBytesSent = 0;
    try {
      for (var at = start; at < stop; at += 256 * 1024) {
        final end = min(at + 256 * 1024, stop);
        res.add(Uint8List.sublistView(blob, at, end));
        await res.flush();
        lastPayloadBytesSent += end - at;
        if (payloadChunkDelay > Duration.zero) {
          await Future<void>.delayed(payloadChunkDelay);
        }
      }
      await res.close();
    } on Object {
      lastPayloadAborted = true;
    }
  }

  void _json(HttpResponse res, int status, Object body) {
    final encoded = utf8.encode(jsonEncode(body));
    res
      ..statusCode = status
      ..headers.contentType = ContentType.json;
    if (gzipJson) {
      final gz = gzip.encode(encoded);
      res.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
      res.contentLength = gz.length;
      res.add(gz);
    } else {
      res.contentLength = encoded.length;
      res.add(encoded);
    }
    res.close();
  }

  void _unavailable(HttpResponse res) {
    res.headers.set(HttpHeaders.retryAfterHeader, '2');
    _error(res, 503, 'try again');
  }

  void _error(HttpResponse res, int status, String message) =>
      _json(res, status, {'error': message});
}

final class _IssuedToken {
  const _IssuedToken({
    required this.uploadToken,
    required this.ctSize,
    required this.partCount,
  });

  final String uploadToken;
  final int ctSize;
  final int partCount;
}

final class _Record {
  _Record({
    required this.ctSize,
    required this.partCount,
    required this.salt,
    required this.manifest,
    required this.ownerSecret,
    required this.uploadToken,
    required this.expiryDays,
    required this.once,
  });

  final bool once;
  final int ctSize;
  final int partCount;
  final String salt;
  final String manifest;
  final String ownerSecret;
  final String uploadToken;
  final int expiryDays;
  final parts = <int, (Uint8List, String)>{};
  Uint8List? blob;

  /// Set at complete; null while uploading.
  DateTime? expiresAt;
}
