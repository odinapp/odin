import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'fake_worker.dart';

const _mib = 1024 * 1024;

late Directory tmp;
late FakeWorker worker;
late OdinRepositoryImpl repo;

OdinRepositoryImpl newRepo([List<int>? deviceKey]) => OdinRepositoryImpl(
  config: OdinClientConfig(
    environment: OdinEnvironment(
      apiUrl: worker.baseUri.toString(),
      apiVersion: 'v3',
      successfulStatusCode: 200,
    ),
    deviceKey: deviceKey,
  ),
  sleep: (_) async {},
);

T ok<T>(Result<T, OdinFailure> r) =>
    r.resolve((v) => v, (f) => fail('expected success, got ${f.reason}: $f'));

OdinFailure err<T>(Result<T, OdinFailure> r) =>
    r.resolve((_) => fail('expected a failure'), (f) => f);

Future<UploadJob> prepare(int size) async {
  final f = File(p.join(tmp.path, 'file.bin'))
    ..writeAsBytesSync(Uint8List(size));
  return ok(await repo.prepareUpload([f.path]));
}

Future<UploadResult> send({
  int size = 100,
  String? from,
  String? note,
  bool once = false,
}) async {
  final job = await prepare(size)
    ..addDetails(from: from, note: note, once: once);
  return ok(await repo.runUpload(job));
}

String get out => p.join(tmp.path, 'out');

/// The tokens of the requests for a file, without the info ones.
List<String> get sentTokens => [
  for (final t in worker.downloadTokens)
    if (!t.startsWith('/info')) t.split(' ').last,
];

void main() {
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('odin_sharing_test');
    worker = await FakeWorker.start()
      ..oneDownload = true;
    repo = newRepo();
  });
  tearDown(() async {
    repo.close();
    await worker.close();
    await tmp.delete(recursive: true);
  });

  group('name and note', () {
    test('reach the receiver, and never the server in the clear', () async {
      final up = await send(from: ' Zoë ', note: 'Line one\nLine two  ');
      final info = ok(await repo.fetchInfo(up.code));
      expect((info.from, info.note), ('Zoë', 'Line one\nLine two'));
      expect(info.once, isFalse);
      final sealed = base64Url.decode(
        base64Url.normalize(worker.records[up.code.id]!.manifest),
      );
      expect(latin1.decode(sealed), isNot(contains('Line one')));
    });

    test(
      'are left out when blank, and missing on links from old apps',
      () async {
        final job = await prepare(1)
          ..addDetails(from: '  ', note: '\n\u200b\n');
        expect(job.manifest.keys, isNot(contains('from')));
        expect(job.manifest.keys, isNot(contains('note')));
        final info = ok(await repo.fetchInfo((await send()).code));
        expect((info.from, info.note), (null, null));
      },
    );

    test('are cleaned and cut on arrival, and odd types are ignored', () {
      FileInfo read(Object? from, Object? note) => FileInfo.fromManifest(
        {
          'name': 'a',
          'size': 1,
          'zipped': false,
          'fileCount': 1,
          'files': <Object?>[],
          'from': from,
          'note': note,
        },
        ctSize: 17,
        expiresAt: DateTime(2030),
      );
      final info = read('\u202eevil\u0000\nname', 'a\r\nb\u2028c');
      expect((info.from, info.note), ('evilname', 'a\nbc'));
      expect(read('🦉' * 500, null).from!.runes.length, 100);
      expect(read(null, 'x' * 5000).note!.length, 1000);
      final odd = read(7, ['a']);
      expect((odd.from, odd.note), (null, null));
    });

    test('survive a restart before the upload began', () async {
      final job = await prepare(1)
        ..addDetails(from: 'Zoë', note: 'Hi', once: true);
      final again = UploadJob.fromJson(
        jsonDecode(jsonEncode(job.toJson())) as Map<String, dynamic>,
      );
      expect((again.manifest['from'], again.manifest['note']), ('Zoë', 'Hi'));
      expect(again.once, isTrue);
    });
  });

  group('downloaded', () {
    test('is said once the file is saved, without a token', () async {
      final up = await send();
      ok(await repo.download(up.code, out));
      expect(worker.log.last, 'POST /api/v3/files/${up.code.id}/received');
      expect(sentTokens, ['null', 'null']);
    });

    test('is not said after a failed download', () async {
      final up = await send(size: 3 * _mib);
      worker.corruptPayloadByte(up.code.id, 2 * _mib);
      expect(
        err(await repo.download(up.code, out)).reason,
        OdinFailureReason.corrupted,
      );
      expect(worker.log.where((l) => l.endsWith('/received')), isEmpty);
    });

    test('the sender reads it back', () async {
      final up = await send();
      Future<LinkActivity?> read() async =>
          ok(await repo.linkActivity(up.code.id, up.ownerSecret));
      expect(await read(), isNull);
      worker.activity = {'opened': false, 'downloaded': false};
      expect(await read(), LinkActivity.notOpened);
      worker.activity = {'opened': true, 'downloaded': false};
      expect(await read(), LinkActivity.opened);
      // Apps from before one-download links open them without saying so.
      worker.activity = {'opened': false, 'downloaded': true};
      expect(await read(), LinkActivity.downloaded);
      final wrong = await repo.linkActivity(up.code.id, 'someone-else');
      expect(err(wrong).reason, OdinFailureReason.wrongCode);
    });

    test('is kept with the saved link', () {
      final link = PendingUpload(
        id: '0123456789ABCDEF',
        expiresAt: DateTime(2030),
        createdAt: DateTime(2029),
        once: true,
        sources: const ['/tmp/a.bin', '/tmp/folder'],
      ).withActivity(LinkActivity.opened);
      final again = PendingUpload.fromJson(
        jsonDecode(jsonEncode(link.toJson())) as Map<String, dynamic>,
      );
      expect((again.once, again.activity), (true, LinkActivity.opened));
      expect(again.sources, ['/tmp/a.bin', '/tmp/folder']);
      final old = PendingUpload.fromJson({
        'id': '0123456789ABCDEF',
        'expiresAt': 0,
        'createdAt': 0,
        'activity': 'something new',
      });
      expect((old.once, old.activity), (false, null));
    });
  });

  group('one download', () {
    for (final size in [100, 9 * _mib]) {
      test('$size bytes: the server is asked for it, and says so', () async {
        final up = await send(size: size, once: true);
        expect(up.once, isTrue);
        expect(worker.records[up.code.id]!.once, isTrue);
        expect(ok(await repo.fetchInfo(up.code)).once, isTrue);
      });
    }

    test('is never sent to a server that would ignore it', () async {
      worker.oneDownload = false;
      final job = await prepare(100)
        ..addDetails(once: true);
      expect(
        err(await repo.runUpload(job)).reason,
        OdinFailureReason.oneDownloadUnavailable,
      );
      expect(worker.records, isEmpty);
    });

    test('every range, a restart and the receipt carry one token', () async {
      final key = List.filled(32, 7);
      final up = await send(size: 40 * _mib, once: true);
      final other = await send(once: true);
      repo.close();
      repo = newRepo(key);
      worker
        ..truncatePayloadCount = 1
        ..truncatePayloadAt = 2 * _mib;
      ok(await repo.download(up.code, out));
      expect(sentTokens.length, greaterThan(3));
      final token = sentTokens.toSet().single;
      expect(token, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));

      worker.downloadTokens.clear();
      repo.close();
      repo = newRepo(key);
      ok(await repo.download(up.code, out));
      expect(sentTokens.toSet(), {token});

      worker.downloadTokens.clear();
      ok(await repo.download(other.code, out));
      expect(sentTokens.toSet().single, isNot(token));
    });

    test('a used link says so, except to the device that has it', () async {
      final key = List.filled(32, 7);
      final up = await send(once: true);
      repo.close();
      repo = newRepo(key);
      ok(await repo.download(up.code, out));
      worker.usedBy[up.code.id] = sentTokens.first;

      repo.close();
      repo = newRepo(key);
      ok(await repo.fetchInfo(up.code)); // Its last bytes may have got lost.
      final stranger = newRepo();
      addTearDown(stranger.close);
      for (final f in [
        err(await stranger.fetchInfo(up.code)),
        err(await stranger.download(up.code, out)),
      ]) {
        expect(f.reason, OdinFailureReason.linkUsed);
      }
    });

    test(
      'a link that closes after the lookup ends at once without extra info call',
      () async {
        final up = await send(once: true);
        ok(await repo.fetchInfo(up.code));
        worker.downloadTokens.clear();
        worker.usedBy[up.code.id] = 'someone';
        expect(
          err(await repo.download(up.code, out)).reason,
          OdinFailureReason.linkUsed,
        );
        expect(
          worker.downloadTokens.where((t) => t.startsWith('/info')),
          isEmpty,
        );
      },
    );

    test(
      'an in-use link lets the holder reopen after restart, refuses strangers',
      () async {
        final key = List.filled(32, 9);
        final up = await send(once: true);
        repo.close();
        repo = newRepo(key);
        ok(await repo.download(up.code, out));
        worker.heldBy[up.code.id] = sentTokens.first;

        repo.close();
        repo = newRepo(key);
        ok(await repo.fetchInfo(up.code));
        final stranger = newRepo();
        addTearDown(stranger.close);
        expect(
          err(await stranger.fetchInfo(up.code)).reason,
          OdinFailureReason.linkInUse,
        );
      },
    );

    test(
      '400 one-download unavailable from server maps to oneDownloadUnavailable',
      () async {
        final job = await prepare(100)
          ..addDetails(once: true);
        worker
          ..forceNextStatus = 400
          ..forceNextError = 'one-download links are not available';
        // Let getConfig pass first; fail the upload request itself.
        worker.forceNextStatus = null;
        worker.forceNextError = null;
        final singleRepo = newRepo();
        addTearDown(singleRepo.close);
        // Prepare a job and force 400 on init by disabling single upload and intercepting after config:
        worker.oneDownload = true;
        await singleRepo.getConfig();
        worker
          ..oneDownload = true
          ..supportSingleUpload = false;
        // Directly verify via _statusFailure through a forced 400 on a non-once upload:
        worker
          ..forceNextStatus = 400
          ..forceNextError = 'one-download links are not available';
        final f = err(await singleRepo.runUpload(await prepare(100)));
        expect(f.reason, OdinFailureReason.oneDownloadUnavailable);
        expect(job.once, isTrue);
      },
    );

    test('someone else is downloading: says so and does not wait', () async {
      final up = await send(once: true);
      worker.inUse.add(up.code.id);
      final f = err(await repo.download(up.code, out));
      expect(f.reason, OdinFailureReason.linkInUse);
      expect(f.retryAfter, const Duration(seconds: 45));
      expect(isRetryableFailure(f), isFalse);
      expect(
        worker.downloadTokens.where((t) => t.startsWith('/payload')).length,
        1,
      );
    });

    test(
      'NearbySender ignores /received during an ordinary download',
      () async {
        final f = File(p.join(tmp.path, 'nearby.txt'))..writeAsStringSync('hi');
        final sender = await NearbySender.prepare([f.path], name: 'Sender');
        addTearDown(sender.close);
        final port = await sender.listen();
        final base = Uri.parse('http://127.0.0.1:$port/');
        final pairing = await NearbyPairing.start(base, name: 'Receiver');
        while (sender.phase != NearbyPhase.confirming) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        sender.accept();
        final code = await pairing.code;
        final nearbyRepo = OdinRepositoryImpl(
          config: OdinClientConfig(
            environment: OdinEnvironment(
              apiUrl: '$base',
              apiVersion: 'v3',
              successfulStatusCode: 200,
            ),
          ),
        );
        addTearDown(nearbyRepo.close);
        final got = ok(await nearbyRepo.download(code, out));
        expect(File(got.path).readAsStringSync(), 'hi');
        expect(sender.phase, NearbyPhase.sending);
        await NearbyPairing.finished(base, code);
        expect(sender.phase, NearbyPhase.done);
      },
    );
  });
}
