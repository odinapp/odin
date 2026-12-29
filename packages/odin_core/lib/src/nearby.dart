import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart' show CancelToken;

import 'crypto_pool.dart';
import 'end_points.dart';
import 'models/upload_job.dart';
import 'odin_repository.dart';
import 'odin_v3.dart';
import 'responses.dart';
import 'share_code.dart';
import 'upload_preparation.dart';
import 'words.dart';

// Sharing between two phones without a server. The sending phone answers the
// same two GETs as the worker, so the receiver downloads with the ordinary
// [OdinRepository]. The code reaches it through this pairing instead of a link:
//
//   receiver -> hello   {commit: SHA-256(label, its key, its nonce, its name)}
//   sender   -> its key, nonce and name
//   receiver -> reveal  {its key, nonce and name}
//   both show two words made from the X25519 secret and everything above
//   sender's user says they match -> {id, secret}, sealed with the same secret
//
// The commitment stops someone in the middle from trying keys until the words
// match. It covers the name too, because the words depend on the name: a name
// left free could be changed until they match. Each pairing is one guess in
// 1,679,616, and [_maxHellos] caps them.

const _label = 'odin/nearby/v1';
const _path = '/nearby/v1';
const _maxBody = 4096;

/// Pairings one sender starts before it stops answering, so nobody can go
/// through millions of sender keys looking for matching words.
const _maxHellos = 20;

const _changed = OdinFailure(
  OdinFailureReason.sourceChanged,
  message: 'The file changed while it was being sent.',
);

/// Size of the largest share the receiving side accepts.
const nearbyMaxBytes = maxExtractedBytes;

enum NearbyPhase { waiting, confirming, sending, done, failed }

/// Text to show the user.
final class NearbyException implements Exception {
  const NearbyException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Offers files to one nearby phone, over HTTP on this device's loopback. The
/// app carries that to the other phone.
final class NearbySender {
  NearbySender._(this.name, this._pool, this._job, this._code, this._info);

  /// Reads what [paths] hold. Throws [TooManyFilesException] or
  /// [EmptyFolderException] (both have text for the user), [NearbyException],
  /// or a [FileSystemException].
  static Future<NearbySender> prepare(
    List<String> paths, {
    required String name,
    CancelToken? cancelToken,
  }) async {
    final pool = CryptoPool();
    try {
      final src = await prepareVirtualSource(
        paths,
        pool: pool,
        cancelToken: cancelToken,
      );
      if (src.size > nearbyMaxBytes) {
        throw const NearbyException('Nearby sends up to 5 GB at a time.');
      }
      final code = ShareCode.random();
      final salt = _randomBytes(16);
      final ctSize = ctLen(src.size);
      final job = UploadJob(
        sourcePath: src.path,
        isTempZip: false,
        sourceSize: src.size,
        sourceMtimeMs: src.mtimeMs,
        secret: code.secret,
        salt: salt,
        expiryDays: 1,
        ctSize: ctSize,
        partCount: partCountFor(ctSize),
        manifest: src.manifest,
        fileSummary: src.summary,
        virtualZip: src.virtualZip,
      );
      final keys = await V3Keys.derive(code.secret, salt);
      final info = jsonEncode({
        'v': 3,
        'salt': base64Url.encode(salt),
        'manifest': base64Url.encode(await sealManifest(keys, src.manifest)),
        'ctSize': ctSize,
        'expiresAt': DateTime.now()
            .toUtc()
            .add(const Duration(days: 1))
            .toIso8601String(),
      });
      return NearbySender._(name, pool, job, code, info)
        .._key = Uint8List.fromList(keys.payload.bytes);
    } on Object {
      await pool.close();
      rethrow;
    }
  }

  final String name;
  final CryptoPool _pool;
  final UploadJob _job;
  final ShareCode _code;
  final String _info;
  late final Uint8List _key;

  HttpServer? _server;
  _Session? _session;
  int _hellos = 0;
  bool _closed = false;
  Timer? _silence;

  /// How long after the yes the other phone may take to ask for the files.
  Duration answerWait = const Duration(seconds: 30);
  late final _sent = List.filled(_chunks, false);

  /// The tag of every chunk sealed so far: what its nonce is used up for.
  late final _tags = List<List<int>?>.filled(_chunks, null);
  int get _chunks => (_job.ctSize + chunkCt - 1) ~/ chunkCt;

  /// Called whenever something below changes.
  void Function()? onChanged;

  NearbyPhase phase = NearbyPhase.waiting;
  OdinFailure? failure;

  /// The other phone and the two words, from [NearbyPhase.confirming] on.
  String? peerName;
  List<String> words = const [];

  /// Encrypted bytes handed over, each counted once.
  int done = 0;
  int get total => _job.ctSize;

  /// Starts (or, after iOS took the socket away, restarts) the server and
  /// returns its port.
  Future<int> listen() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      await server.close(force: true);
      throw StateError('closed');
    }
    // Swapped in one step, so two calls at once leave no server behind.
    final old = _server;
    final port = server.port;
    _server = server;
    server.listen((r) => unawaited(_handle(r)));
    if (old != null) {
      // The phone that asked hangs on the old server and never gets the code.
      if (phase == NearbyPhase.confirming) _decide(false);
      await old.close(force: true);
    }
    return port;
  }

  /// The user saw the same words on both phones.
  void accept() => _decide(true);
  void decline() => _decide(false);

  void _decide(bool yes) {
    final decision = _session?.decision;
    if (decision != null && !decision.isCompleted) decision.complete(yes);
  }

  Future<void> close() async {
    _closed = true;
    _silence?.cancel();
    onChanged = null;
    _decide(false);
    await _server?.close(force: true);
    await _pool.close();
  }

  void _set(NearbyPhase value) {
    phase = value;
    onChanged?.call();
  }

  void _fail(OdinFailure problem) {
    _silence?.cancel();
    failure = problem;
    _set(NearbyPhase.failed);
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    final file = '/api/v3/${OdinEndPoint.info(_code.id)}';
    try {
      switch ((req.method, req.uri.path)) {
        case ('POST', '$_path/hello'):
          await _hello(req);
        case ('POST', '$_path/reveal'):
          await _reveal(req);
        case ('POST', '$_path/cancel'):
          final body = await _readJson(req);
          if (_session != null && body['session'] == _session!.id) decline();
        // Nothing about the files leaves before the user said yes, or after
        // they arrived.
        case _
            when phase.index < NearbyPhase.sending.index ||
                phase == NearbyPhase.done:
          res.statusCode = HttpStatus.notFound;
        case ('GET', final path) when path == file:
          if (phase == NearbyPhase.failed) {
            res.statusCode = HttpStatus.gone;
          } else {
            _silence?.cancel();
            res.write(_info);
          }
        case ('GET', final path) when path == '$file/payload':
          await _payload(req);
        case ('POST', final path) when path == '$file/done':
          if (phase == NearbyPhase.failed) {
            res.statusCode = HttpStatus.gone;
          } else {
            final proof = _bytes(await _readJson(req), 'proof', 32);
            if (_same(proof, await _doneProof(_code))) {
              if (_closed || phase != NearbyPhase.sending) {
                res.statusCode = phase == NearbyPhase.failed
                    ? HttpStatus.gone
                    : HttpStatus.notFound;
              } else {
                _silence?.cancel();
                _set(NearbyPhase.done);
              }
            } else {
              res.statusCode = HttpStatus.forbidden;
            }
          }
        default:
          res.statusCode = HttpStatus.notFound;
      }
    } on FormatException {
      _status(res, HttpStatus.badRequest);
    } on TypeError {
      _status(res, HttpStatus.badRequest); // JSON of another shape.
    } on Object {
      _status(res, HttpStatus.internalServerError);
    }
    // The other phone may have hung up; it asks again if it wants more.
    await res.close().then<void>((_) {}, onError: (Object _) {});
  }

  /// Does nothing once the headers are out.
  static void _status(HttpResponse res, int status) {
    try {
      res.statusCode = status;
    } on StateError {
      // The receiver sees a short body and retries.
    }
  }

  Future<void> _hello(HttpRequest req) async {
    final commit = _bytes(await _readJson(req), 'commit', 32);
    if (phase != NearbyPhase.waiting) {
      req.response.statusCode = HttpStatus.conflict;
      return;
    }
    if (++_hellos > _maxHellos) {
      req.response.statusCode = HttpStatus.tooManyRequests;
      return;
    }
    // Fresh for every pairing, so an abandoned one teaches nothing.
    final me = await _Identity.create(name);
    if (phase != NearbyPhase.waiting || _closed) {
      req.response.statusCode = HttpStatus.conflict;
      return;
    }
    final session = _Session(me, commit);
    _session = session;
    req.response.write(
      jsonEncode({'session': session.id, ...session.me.toJson()}),
    );
  }

  Future<void> _reveal(HttpRequest req) async {
    final body = await _readJson(req);
    final session = _session;
    final peer = _Peer.fromJson(body);
    if (session == null ||
        phase != NearbyPhase.waiting ||
        body['session'] != session.id ||
        session.decision.isCompleted ||
        !_same(await _commitment(peer), session.commit)) {
      req.response.statusCode = HttpStatus.forbidden;
      return;
    }
    final secrets = await _Secrets.derive(
      mine: session.me,
      theirs: peer,
      commit: session.commit,
      sender: session.me,
      receiver: peer,
    );
    // Another request may have got here first, or the receiver cancelled.
    if (phase != NearbyPhase.waiting ||
        !identical(session, _session) ||
        session.decision.isCompleted) {
      req.response.statusCode = session.decision.isCompleted
          ? HttpStatus.forbidden
          : HttpStatus.conflict;
      return;
    }
    peerName = peer.name;
    words = secrets.words;
    _set(NearbyPhase.confirming);
    final yes = await session.decision.future.timeout(
      const Duration(minutes: 2),
      onTimeout: () => false,
    );
    _session = null;
    if (!yes) {
      if (!_closed) _wait();
      req.response.statusCode = HttpStatus.forbidden;
      return;
    }
    _set(NearbyPhase.sending);
    // Nothing tells this side that the other one hung up before the yes.
    _silence?.cancel();
    _silence = Timer(answerWait, () {
      if (!_closed && phase == NearbyPhase.sending) _wait();
    });
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(jsonEncode({'id': _code.id, 'secret': _code.secret})),
      secretKey: secrets.key,
    );
    req.response.write(
      jsonEncode({'code': base64.encode(box.concatenation())}),
    );
  }

  void _wait() {
    peerName = null;
    words = const [];
    _set(NearbyPhase.waiting);
  }

  Future<void> _payload(HttpRequest req) async {
    final res = req.response;
    _silence?.cancel();
    // Sealing other bytes under the same key and nonce would break AES-GCM.
    // Once it has failed it stays failed: some chunks are of the old bytes.
    if (failure ?? await sourceProblem(_job) case final problem?) {
      _fail(problem);
      res.statusCode = HttpStatus.gone;
      return;
    }
    var start = 0, end = total - 1;
    final range = req.headers.value(HttpHeaders.rangeHeader);
    if (range != null) {
      final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
      if (m == null) throw const FormatException('range');
      start = int.parse(m[1]!);
      if (m[2]!.isNotEmpty) end = min(end, int.parse(m[2]!));
      // Odin only ever asks for whole chunks.
      if (start > end ||
          start % chunkCt != 0 ||
          (end != total - 1 && (end + 1) % chunkCt != 0)) {
        res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        return;
      }
      res
        ..statusCode = HttpStatus.partialContent
        ..headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/$total',
        );
    }
    res
      ..contentLength = end - start + 1
      ..headers.contentType = ContentType.binary
      ..bufferOutput = false;
    var gone = false;
    unawaited(
      res.done.then<void>(
        (_) => gone = true,
        onError: (Object _) => gone = true,
      ),
    );

    final zip = _job.virtualZip?.openReader();
    RandomAccessFile? raf;
    try {
      if (zip == null) raf = await File(_job.sourcePath).open();
      for (var i = start ~/ chunkCt; i <= end ~/ chunkCt; i++) {
        if (gone || _closed || phase != NearbyPhase.sending) return;
        final offset = i * chunkPt;
        final length = min(chunkPt, _job.sourceSize - offset);
        final Uint8List plain;
        if (zip != null) {
          plain = await zip.readRange(offset, length);
        } else {
          await raf!.setPosition(offset);
          plain = await raf.read(length);
        }
        if (plain.length != length) throw StateError('source changed');
        final ct = await _pool.sealChunk(_key, plain, i, i == _chunks - 1);
        if (gone || _closed || phase != NearbyPhase.sending) return;
        // The source can change after the check above, and anyone in reach
        // can ask for a chunk again. So a chunk that differs from the one
        // sealed before is never sent, and a request ends short when its
        // source changed on the way.
        final tag = Uint8List.sublistView(ct, ct.length - 16);
        final problem = !_same(_tags[i] ??= tag, tag)
            ? _changed
            : i == end ~/ chunkCt
            ? await sourceProblem(_job)
            : null;
        if (problem != null) return _fail(problem);
        res.add(ct);
        await res.flush();
        if (gone || _closed || phase != NearbyPhase.sending) return;
        if (!_sent[i]) {
          _sent[i] = true;
          done += ct.length;
          onChanged?.call();
        }
      }
    } on FileSystemException {
      _fail(await sourceProblem(_job) ?? _changed);
      _status(res, HttpStatus.gone);
    } on StateError {
      if (!_closed) {
        _fail(await sourceProblem(_job) ?? _changed);
        _status(res, HttpStatus.gone);
      }
    } finally {
      await zip?.close();
      await raf?.close();
    }
  }
}

/// The receiving side of a pairing. [base] is where the sender answers, e.g.
/// `http://127.0.0.1:50000/`.
final class NearbyPairing {
  NearbyPairing._(this._http, this._base, this._session, this.peerName);

  static Future<NearbyPairing> start(Uri base, {required String name}) async {
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final me = await _Identity.create(name);
      final commit = await _commitment(me);
      final hello = await _post(http, base, '$_path/hello', {
        'commit': base64.encode(commit),
      }).timeout(const Duration(seconds: 20));
      final sender = _Peer.fromJson(hello);
      final secrets = await _Secrets.derive(
        mine: me,
        theirs: sender,
        commit: commit,
        sender: sender,
        receiver: me,
      );
      final pairing = NearbyPairing._(
        http,
        base,
        hello['session'] as String,
        sender.name,
      )..words = secrets.words;
      pairing.code = pairing._finish(me, secrets.key);
      // Cancelled before anyone waits for it: not an unhandled error.
      pairing.code.ignore();
      return pairing;
    } on NearbyException {
      http.close(force: true);
      rethrow;
    } on Object {
      http.close(force: true);
      throw const NearbyException('Couldn’t reach that phone. Try again.');
    }
  }

  /// Tells the sender that everything arrived. Best effort.
  static Future<void> finished(Uri base, ShareCode code) async {
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      await _post(http, base, '/api/v3/${OdinEndPoint.info(code.id)}/done', {
        'proof': base64.encode(await _doneProof(code)),
      }).timeout(const Duration(seconds: 5));
    } on Object {
      // The sender still shows 100%.
    } finally {
      http.close(force: true);
    }
  }

  final HttpClient _http;
  final Uri _base;
  final String _session;
  final String peerName;

  /// Both phones show these.
  late final List<String> words;

  /// Completes once the sender said yes; a [NearbyException] otherwise.
  late final Future<ShareCode> code;

  Future<ShareCode> _finish(_Identity me, SecretKey key) async {
    try {
      final body = await _post(_http, _base, '$_path/reveal', {
        'session': _session,
        ...me.toJson(),
      }).timeout(const Duration(minutes: 3));
      final clear = await AesGcm.with256bits().decrypt(
        SecretBox.fromConcatenation(
          base64.decode(body['code'] as String),
          nonceLength: 12,
          macLength: 16,
        ),
        secretKey: key,
      );
      final json = jsonDecode(utf8.decode(clear)) as Map<String, dynamic>;
      return ShareCode(json['id'] as String, json['secret'] as String);
    } on NearbyException {
      rethrow;
    } on Object {
      throw const NearbyException('Lost the other phone. Try again.');
    } finally {
      _http.close(force: true);
    }
  }

  /// The user went away: takes the question off the sender's screen.
  Future<void> cancel() async {
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      await _post(http, _base, '$_path/cancel', {
        'session': _session,
      }).timeout(const Duration(seconds: 3));
    } on Object {
      // It times out over there.
    } finally {
      http.close(force: true);
      _http.close(force: true);
    }
  }
}

final class _Session {
  _Session(this.me, this.commit);

  final String id = base64Url.encode(_randomBytes(16));
  final _Identity me;
  final List<int> commit;
  final decision = Completer<bool>();
}

/// One side of a pairing, as the other one sees it.
base class _Peer {
  _Peer(this.publicKey, this.nonce, this.name);

  factory _Peer.fromJson(Map<String, dynamic> j) =>
      _Peer(_bytes(j, 'key', 32), _bytes(j, 'nonce', 16), _name(j['name']));

  final List<int> publicKey;
  final List<int> nonce;
  final String name;

  Map<String, Object?> toJson() => {
    'key': base64.encode(publicKey),
    'nonce': base64.encode(nonce),
    'name': name,
  };
}

final class _Identity extends _Peer {
  _Identity._(this.keys, super.publicKey, super.nonce, super.name);

  static Future<_Identity> create(String name) async {
    final keys = await X25519().newKeyPair();
    final public = await keys.extractPublicKey();
    return _Identity._(keys, public.bytes, _randomBytes(16), _name(name));
  }

  final SimpleKeyPair keys;
}

final class _Secrets {
  _Secrets._(this.words, this.key);

  static Future<_Secrets> derive({
    required _Identity mine,
    required _Peer theirs,
    required List<int> commit,
    required _Peer sender,
    required _Peer receiver,
  }) async {
    final shared = await X25519().sharedSecretKey(
      keyPair: mine.keys,
      remotePublicKey: SimplePublicKey(
        theirs.publicKey,
        type: KeyPairType.x25519,
      ),
    );
    // Everything has a fixed length but the names, and a name has no newline.
    final transcript = await Sha256().hash([
      ...ascii.encode(_label),
      ...commit,
      for (final p in [sender, receiver]) ...[...p.publicKey, ...p.nonce],
      ...utf8.encode('${sender.name}\n${receiver.name}'),
    ]);
    Future<SecretKeyData> expand(String info, int length) =>
        Hkdf(hmac: Hmac.sha256(), outputLength: length).deriveKey(
          secretKey: shared,
          nonce: transcript.bytes,
          info: ascii.encode('$_label/$info'),
        );
    final raw = ByteData.sublistView(
      Uint8List.fromList((await expand('words', 8)).bytes),
    );
    return _Secrets._([
      for (final at in const [0, 4])
        shareWords[raw.getUint32(at) % shareWords.length],
    ], await expand('key', 32));
  }

  final List<String> words;
  final SecretKey key;
}

Future<List<int>> _commitment(_Peer p) async => (await Sha256().hash([
  ...ascii.encode(_label),
  ...p.publicKey,
  ...p.nonce,
  ...utf8.encode(p.name),
])).bytes;

/// The id travels in the clear, so it doesn't prove that the files arrived.
Future<List<int>> _doneProof(ShareCode code) async =>
    (await Sha256().hash(ascii.encode('$_label/done/${code.secret}'))).bytes;

bool _same(List<int> a, List<int> b) {
  var diff = a.length ^ b.length;
  for (var i = 0; i < min(a.length, b.length); i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

List<int> _bytes(Map<String, dynamic> j, String key, int length) {
  final bytes = base64.decode(j[key] as String);
  if (bytes.length != length) throw FormatException(key);
  return bytes;
}

/// Names come from the other phone and go on screen: printable and short.
String _name(Object? raw) {
  final clean = (raw as String)
      .replaceAll(RegExp(r'[\p{C}\p{Z}]+', unicode: true), ' ')
      .trim();
  if (clean.isEmpty) return 'Phone';
  // Trimmed again, so both phones get the same name from it.
  return String.fromCharCodes(clean.runes.take(40)).trim();
}

Uint8List _randomBytes(int n) {
  final r = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

Future<Map<String, dynamic>> _readJson(Stream<List<int>> body) async {
  final out = BytesBuilder(copy: false);
  await for (final piece in body) {
    out.add(piece);
    if (out.length > _maxBody) throw const FormatException('too long');
  }
  return jsonDecode(utf8.decode(out.takeBytes())) as Map<String, dynamic>;
}

Future<Map<String, dynamic>> _post(
  HttpClient http,
  Uri base,
  String path,
  Map<String, Object?> body,
) async {
  final req = await http.postUrl(base.resolve(path));
  req.write(jsonEncode(body));
  final res = await req.close();
  switch (res.statusCode) {
    case HttpStatus.ok:
      if (path.startsWith(_path) && !path.endsWith('/cancel')) {
        return _readJson(res);
      }
      await res.drain<void>();
      return const {};
    case HttpStatus.conflict:
      throw const NearbyException('That phone is busy with another transfer.');
    case HttpStatus.forbidden:
      throw const NearbyException('The other phone said no.');
    case HttpStatus.tooManyRequests:
      throw const NearbyException(
        'Too many tries. Ask them to tap Send nearby again.',
      );
    default:
      throw const NearbyException('Couldn’t reach that phone. Try again.');
  }
}
