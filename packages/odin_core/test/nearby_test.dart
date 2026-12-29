import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory tmp;
  late NearbySender sender;
  late Uri base;

  File write(String name, int size) =>
      File(p.join(tmp.path, name))
        ..writeAsBytesSync(List.generate(size, (i) => (i * 31 + size) % 251));

  Future<void> offer(List<File> files) async {
    sender = await NearbySender.prepare([
      for (final f in files) f.path,
    ], name: 'iPhone 17 Pro');
    base = Uri.parse('http://127.0.0.1:${await sender.listen()}/');
  }

  Future<void> until(bool Function() test) async {
    for (var i = 0; !test(); i++) {
      if (i > 500) fail('timed out in ${sender.phase}');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<ShareCode> pair() async {
    final pairing = await NearbyPairing.start(base, name: 'iPhone Air');
    await until(() => sender.phase == NearbyPhase.confirming);
    expect(sender.words, pairing.words);
    sender.accept();
    return pairing.code;
  }

  OdinRepositoryImpl repo() => OdinRepositoryImpl(
    config: OdinClientConfig(
      environment: OdinEnvironment(
        apiUrl: '$base',
        apiVersion: 'v3',
        successfulStatusCode: 200,
      ),
    ),
    sleep: (_) async {},
  );

  Future<(int, Map<String, dynamic>)> post(String path, Object body) async {
    final http = HttpClient();
    final req = await http.postUrl(base.resolve(path));
    req.write(jsonEncode(body));
    final res = await req.close();
    final text = await utf8.decodeStream(res);
    http.close();
    return (
      res.statusCode,
      text.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(text) as Map<String, dynamic>,
    );
  }

  /// The encrypted bytes [range] gives, or as many as came.
  Future<(int, List<int>)> payload(ShareCode code, [String? range]) async {
    final http = HttpClient();
    final req = await http.getUrl(
      base.resolve('/api/v3/files/${code.id}/payload'),
    );
    if (range != null) req.headers.set(HttpHeaders.rangeHeader, range);
    final bytes = <int>[];
    var status = 0;
    try {
      final res = await req.close();
      status = res.statusCode;
      await res.forEach(bytes.addAll);
    } on HttpException {
      // Ended before the length it promised.
    }
    http.close(force: true);
    return (status, bytes);
  }

  Future<bool> answers(int port) async {
    try {
      (await Socket.connect('127.0.0.1', port)).destroy();
      return true;
    } on SocketException {
      return false;
    }
  }

  setUp(() async => tmp = await Directory.systemTemp.createTemp('odin_nearby'));
  tearDown(() async {
    await sender.close();
    await tmp.delete(recursive: true);
  });

  test('several files arrive byte for byte, over parallel ranges', () async {
    final files = [write('a.bin', 25 * 1024 * 1024 + 7), write('b.txt', 11)];
    await offer(files);
    final pairing = await NearbyPairing.start(base, name: 'iPhone\n Air');
    expect(pairing.peerName, 'iPhone 17 Pro');
    await until(() => sender.phase == NearbyPhase.confirming);
    expect(sender.peerName, 'iPhone Air');
    expect(sender.words, pairing.words);
    expect(sender.words, hasLength(2));
    sender.accept();
    final code = await pairing.code;

    final client = repo();
    addTearDown(client.close);
    final out = p.join(tmp.path, 'out');
    final result = await client.download(code, out);
    final got = result.resolve((v) => v, (f) => fail('${f.reason}: $f'));
    expect(got.extracted, isTrue);
    for (final f in files) {
      expect(
        File(p.join(got.path, p.basename(f.path))).readAsBytesSync(),
        f.readAsBytesSync(),
      );
    }
    expect(sender.done, sender.total);

    // The id alone is no proof: anyone near can see it go by.
    final done = '/api/v3/files/${code.id}/done';
    final (forged, _) = await post(done, {
      'proof': base64.encode(List.filled(32, 0)),
    });
    expect(forged, 403);
    expect(sender.phase, NearbyPhase.sending);
    await NearbyPairing.finished(base, code);
    expect(sender.phase, NearbyPhase.done);
    // It has what it came for: nothing more is served.
    expect((await payload(code)).$1, 404);
  });

  test('one empty file arrives', () async {
    await offer([write('empty.txt', 0)]);
    final client = repo();
    addTearDown(client.close);
    final result = await client.download(await pair(), p.join(tmp.path, 'out'));
    final got = result.resolve((v) => v, (f) => fail('${f.reason}: $f'));
    expect(File(got.path).lengthSync(), 0);
  });

  test('a no sends nothing and the next phone can ask', () async {
    await offer([write('a.bin', 100)]);
    final pairing = await NearbyPairing.start(base, name: 'Stranger');
    await until(() => sender.phase == NearbyPhase.confirming);
    // Busy with the first one.
    await expectLater(
      NearbyPairing.start(base, name: 'Other'),
      throwsA(isA<NearbyException>()),
    );
    sender.decline();
    await expectLater(pairing.code, throwsA(isA<NearbyException>()));
    expect(sender.phase, NearbyPhase.waiting);
    await pair();
    expect(sender.phase, NearbyPhase.sending);
  });

  test('a receiver that leaves takes its question back', () async {
    await offer([write('a.bin', 100)]);
    final pairing = await NearbyPairing.start(base, name: 'iPhone Air');
    await until(() => sender.phase == NearbyPhase.confirming);
    await pairing.cancel();
    await until(() => sender.phase == NearbyPhase.waiting);
  });

  test('a receiver that vanished before the yes frees the sender', () async {
    await offer([write('a.bin', 100)]);
    sender.answerWait = const Duration(milliseconds: 50);
    await pair(); // Never asks for the files.
    await until(() => sender.phase == NearbyPhase.waiting);
    final code = await pair();
    final client = repo();
    addTearDown(client.close);
    expect((await client.fetchInfo(code)).isSuccess(), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(sender.phase, NearbyPhase.sending);
  });

  test('a key that was not committed to is refused', () async {
    await offer([write('a.bin', 100)]);
    String b64(int n) =>
        base64.encode(List.generate(n, (_) => Random().nextInt(256)));
    final (status, hello) = await post('/nearby/v1/hello', {'commit': b64(32)});
    expect(status, 200);
    final (refused, _) = await post('/nearby/v1/reveal', {
      'session': hello['session'],
      'key': b64(32),
      'nonce': b64(16),
      'name': 'Mallory',
    });
    expect(refused, 403);
    expect(sender.phase, NearbyPhase.waiting);
  });

  test('pairings are limited, so words cannot be searched for', () async {
    await offer([write('a.bin', 100)]);
    final body = {'commit': base64.encode(List.filled(32, 1))};
    for (var i = 0; i < 20; i++) {
      expect((await post('/nearby/v1/hello', body)).$1, 200);
    }
    expect((await post('/nearby/v1/hello', body)).$1, 429);
  });

  test('bad requests do not reach the user', () async {
    await offer([write('a.bin', 100)]);
    expect((await post('/nearby/v1/hello', {'commit': 'AA=='})).$1, 400);
    expect((await post('/nearby/v1/hello', [1])).$1, 400);
    expect((await post('/nearby/v1/hello', {'x': 'y' * 9000})).$1, 400);
    expect((await post('/nearby/v1/reveal', <String, Object>{})).$1, 400);
    expect(sender.phase, NearbyPhase.waiting);
  });

  test('a file that changed is not sent under the same key', () async {
    final file = write('a.bin', 100);
    await offer([file]);
    final code = await pair();
    file.writeAsBytesSync(List.filled(101, 1));
    final client = repo();
    addTearDown(client.close);
    final result = await client.download(code, p.join(tmp.path, 'out'));
    expect(result.isSuccess(), isFalse);
    expect(sender.phase, NearbyPhase.failed);
    expect(sender.failure!.reason, OdinFailureReason.sourceChanged);
  });

  test(
    'the name is committed to, so it cannot be changed to fit the words',
    () async {
      await offer([write('a.bin', 100)]);
      final key =
          (await (await X25519().newKeyPair()).extractPublicKey()).bytes;
      final nonce = List.filled(16, 7);
      // What a phone in the middle would send: a commitment that leaves the
      // name open until it has seen the sender's key.
      final commit = await Sha256().hash([
        ...ascii.encode('odin/nearby/v1'),
        ...key,
        ...nonce,
      ]);
      final (status, hello) = await post('/nearby/v1/hello', {
        'commit': base64.encode(commit.bytes),
      });
      expect(status, 200);
      final reveal = post('/nearby/v1/reveal', {
        'session': hello['session'],
        'key': base64.encode(key),
        'nonce': base64.encode(nonce),
        'name': 'iPhone Air',
      });
      // Answered at once, or the sender's user is being asked.
      var answered = false, asked = false;
      unawaited(reveal.whenComplete(() => answered = true));
      while (!answered && !asked) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        asked = sender.phase == NearbyPhase.confirming;
      }
      sender.decline();
      expect(asked, isFalse, reason: 'the user was asked about a free name');
      expect((await reveal).$1, 403);
    },
  );

  test('a long name is the same on both phones', () async {
    await offer([write('a.bin', 100)]);
    final pairing = await NearbyPairing.start(
      base,
      name: '${'a' * 39} and more',
    );
    await until(() => sender.phase == NearbyPhase.confirming);
    expect(sender.peerName, 'a' * 39);
    expect(sender.words, pairing.words);
    sender.accept();
    await pairing.code;
  });

  test('two listens at once leave one server', () async {
    await offer([write('a.bin', 100)]);
    final ports = await Future.wait([sender.listen(), sender.listen()]);
    final open = [for (final port in ports) await answers(port)];
    expect(open.where((yes) => yes), hasLength(1));
  });

  test('a restart takes back a question nobody waits for any more', () async {
    await offer([write('a.bin', 100)]);
    final pairing = await NearbyPairing.start(base, name: 'iPhone Air');
    await until(() => sender.phase == NearbyPhase.confirming);
    base = Uri.parse('http://127.0.0.1:${await sender.listen()}/');
    await expectLater(pairing.code, throwsA(isA<NearbyException>()));
    await until(() => sender.phase == NearbyPhase.waiting);
    await pair();
  });

  test('a chunk is never sealed twice with different bytes', () async {
    final file = write('a.bin', 3 << 20);
    final mtime = file.lastModifiedSync();
    await offer([file]);
    final code = await pair();
    const first = 'bytes=0-${(1 << 20) + 15}';
    final (status, before) = await payload(code, first);
    expect(status, 206);
    // Same size and time, other bytes: the check before a request misses it.
    file.writeAsBytesSync(Uint8List(3 << 20));
    file.setLastModifiedSync(mtime);
    final (_, after) = await payload(code, first);
    expect(after, anyOf(isEmpty, before));
    expect(sender.phase, NearbyPhase.failed);
    expect(sender.failure!.reason, OdinFailureReason.sourceChanged);
    // And it stays that way.
    expect((await payload(code, 'bytes=${(1 << 20) + 16}-')).$1, 410);
  });

  test('a request ends short when its file changes on the way', () async {
    const size = 48 << 20;
    final file = File(p.join(tmp.path, 'a.bin'))
      ..writeAsBytesSync(Uint8List(size));
    await offer([file]);
    final code = await pair();
    // Reads a little and then nothing, so the sender stops part of the way
    // through. Not nothing at first: the system may buffer less than a chunk.
    final socket = await Socket.connect('127.0.0.1', base.port);
    var got = 0;
    var paused = false;
    final ended = Completer<void>();
    void finish([Object? _]) {
      if (!ended.isCompleted) ended.complete();
    }

    addTearDown(socket.destroy);
    late final StreamSubscription<Uint8List> reading;
    reading = socket.listen(
      (piece) {
        got += piece.length;
        if (paused || got < 2 << 20) return;
        paused = true;
        reading.pause();
      },
      onDone: finish,
      onError: finish,
    );
    socket.write(
      'GET /api/v3/files/${code.id}/payload HTTP/1.1\r\n'
      'host: odin\r\nconnection: close\r\n\r\n',
    );
    await socket.flush();
    await until(() => paused && sender.done > 0);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(sender.done, lessThan(sender.total));
    file.setLastModifiedSync(DateTime(2001));
    reading.resume();
    await ended.future;
    socket.destroy();
    expect(got, lessThan(sender.total));
    expect(sender.phase, NearbyPhase.failed);
  });

  test('a payload or done request cancels the silence timer', () async {
    await offer([write('a.bin', 100)]);
    sender.answerWait = const Duration(milliseconds: 50);
    final code = await pair();
    expect((await payload(code)).$1, 200);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(sender.phase, NearbyPhase.sending);

    await sender.close();
    await offer([write('b.bin', 100)]);
    sender.answerWait = const Duration(milliseconds: 50);
    final second = await pair();
    await NearbyPairing.finished(base, second);
    expect(sender.phase, NearbyPhase.done);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(sender.phase, NearbyPhase.done);
  });

  test('done and info are rejected once the sender has failed', () async {
    final file = write('a.bin', 100);
    await offer([file]);
    final code = await pair();
    file.writeAsBytesSync(List.filled(101, 1));
    expect((await payload(code)).$1, 410);
    expect(sender.phase, NearbyPhase.failed);

    await NearbyPairing.finished(base, code);
    expect(sender.phase, NearbyPhase.failed);

    final http = HttpClient();
    addTearDown(() => http.close(force: true));
    final req = await http.getUrl(base.resolve('/api/v3/files/${code.id}'));
    final res = await req.close();
    await res.drain<void>();
    expect(res.statusCode, 410);
  });

  test('truncating the file mid-stream marks the sender as failed', () async {
    const size = 48 << 20;
    final file = File(p.join(tmp.path, 'a.bin'))
      ..writeAsBytesSync(Uint8List(size));
    await offer([file]);
    final code = await pair();
    final socket = await Socket.connect('127.0.0.1', base.port);
    addTearDown(socket.destroy);
    var got = 0;
    var paused = false;
    final ended = Completer<void>();
    void finish([Object? _]) {
      if (!ended.isCompleted) ended.complete();
    }

    late final StreamSubscription<Uint8List> reading;
    reading = socket.listen(
      (piece) {
        got += piece.length;
        if (paused || got < 2 << 20) return;
        paused = true;
        reading.pause();
      },
      onDone: finish,
      onError: finish,
    );
    socket.write(
      'GET /api/v3/files/${code.id}/payload HTTP/1.1\r\n'
      'host: odin\r\nconnection: close\r\n\r\n',
    );
    await socket.flush();
    await until(() => paused && sender.done > 0);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    file.writeAsBytesSync(Uint8List(1024));
    reading.resume();
    await ended.future;
    expect(sender.phase, NearbyPhase.failed);
    expect(sender.failure?.reason, OdinFailureReason.sourceChanged);
  });

  test('a cancel before reveal never asks the user', () async {
    await offer([write('a.bin', 100)]);
    final phases = <NearbyPhase>[];
    sender.onChanged = () => phases.add(sender.phase);

    final key = (await (await X25519().newKeyPair()).extractPublicKey()).bytes;
    final nonce = List.filled(16, 3);
    const name = 'iPhone Air';
    final commit = await Sha256().hash([
      ...ascii.encode('odin/nearby/v1'),
      ...key,
      ...nonce,
      ...utf8.encode(name),
    ]);
    final (status, hello) = await post('/nearby/v1/hello', {
      'commit': base64.encode(commit.bytes),
    });
    expect(status, 200);
    expect(
      (await post('/nearby/v1/cancel', {'session': hello['session']})).$1,
      200,
    );
    final (refused, _) = await post('/nearby/v1/reveal', {
      'session': hello['session'],
      'key': base64.encode(key),
      'nonce': base64.encode(nonce),
      'name': name,
    });
    expect(refused, 403);
    expect(phases, isNot(contains(NearbyPhase.confirming)));
    expect(sender.phase, NearbyPhase.waiting);
  });

  test('a concurrent hello does not strand a confirming session', () async {
    await offer([write('a.bin', 100)]);
    final key = (await (await X25519().newKeyPair()).extractPublicKey()).bytes;
    final nonce = List.filled(16, 5);
    const name = 'iPhone Air';
    final commit = await Sha256().hash([
      ...ascii.encode('odin/nearby/v1'),
      ...key,
      ...nonce,
      ...utf8.encode(name),
    ]);

    Future<String> rawPost(Socket s, String path, Object body) async {
      final bytes = utf8.encode(jsonEncode(body));
      s.write(
        'POST $path HTTP/1.1\r\n'
        'host: odin\r\n'
        'content-length: ${bytes.length}\r\n'
        'connection: close\r\n\r\n',
      );
      s.add(bytes);
      await s.flush();
      return utf8.decodeStream(s);
    }

    var confirmed = false;
    for (var attempt = 0; attempt < 6 && !confirmed; attempt++) {
      final (status, hello) = await post('/nearby/v1/hello', {
        'commit': base64.encode(commit.bytes),
      });
      expect(status, 200);
      final revealSock = await Socket.connect('127.0.0.1', base.port);
      final helloSock = await Socket.connect('127.0.0.1', base.port);
      addTearDown(revealSock.destroy);
      addTearDown(helloSock.destroy);
      final revealRes = rawPost(revealSock, '/nearby/v1/reveal', {
        'session': hello['session'],
        'key': base64.encode(key),
        'nonce': base64.encode(nonce),
        'name': name,
      });
      // Send hello right behind reveal so it can enter _Identity.create while
      // reveal is finishing _Secrets.derive.
      final helloRes = rawPost(helloSock, '/nearby/v1/hello', {
        'commit': base64.encode(List.filled(32, attempt)),
      });
      final helloText = await helloRes;
      if (sender.phase == NearbyPhase.confirming) {
        confirmed = true;
        sender.accept();
        final revealText = await revealRes.timeout(const Duration(seconds: 2));
        expect(revealText, startsWith('HTTP/1.1 200'));
        expect(sender.phase, NearbyPhase.sending);
        expect(helloText, startsWith('HTTP/1.1 409'));
      } else {
        // Hello won the race before reveal entered confirming: reveal gets 409.
        expect(await revealRes, startsWith('HTTP/1.1 409'));
      }
    }
  });

  test('a lost connection or a restart does not end the offer', () async {
    final file = File(p.join(tmp.path, 'a.bin'))
      ..writeAsBytesSync(Uint8List(48 << 20));
    await offer([file]);
    final code = await pair();

    /// Asks for everything, takes a little and then nothing.
    Future<Socket> stalled() async {
      final socket = await Socket.connect('127.0.0.1', base.port);
      addTearDown(socket.destroy);
      final stuck = Completer<void>();
      var got = 0;
      late final StreamSubscription<Uint8List> reading;
      reading = socket.listen((piece) {
        got += piece.length;
        if (stuck.isCompleted || got < 2 << 20) return;
        stuck.complete();
        reading.pause();
      }, onError: (Object _) {});
      socket.write(
        'GET /api/v3/files/${code.id}/payload HTTP/1.1\r\n'
        'host: odin\r\nconnection: close\r\n\r\n',
      );
      await stuck.future;
      return socket;
    }

    (await stalled()).destroy();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(sender.phase, NearbyPhase.sending);

    await stalled();
    base = Uri.parse('http://127.0.0.1:${await sender.listen()}/');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(sender.phase, NearbyPhase.sending);
    expect((await payload(code, 'bytes=0-${(1 << 20) + 15}')).$1, 206);
  });
}
