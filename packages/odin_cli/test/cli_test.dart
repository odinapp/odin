import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_tui/dart_tui.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:odin_cli/src/cli.dart';
import 'package:odin_cli/src/cli_storage.dart';
import 'package:odin_cli/src/tui.dart';
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

KeyPressMsg _key(
  KeyCode code, {
  String text = '',
  Set<KeyMod> mods = const <KeyMod>{},
}) {
  return KeyPressMsg(TeaKey(code: code, text: text, modifiers: mods));
}

KeyPressMsg _char(String ch, {Set<KeyMod> mods = const <KeyMod>{}}) {
  return _key(KeyCode.rune, text: ch, mods: mods);
}

Future<void> _pumpEvents([int rounds = 5]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

UploadJob _fakeJob(String idSuffix) {
  return UploadJob(
    sourcePath: '/tmp/fake_$idSuffix.zip',
    isTempZip: true,
    sourceSize: 12,
    sourceMtimeMs: 1,
    secret: '7XK2QF9MPR4TW8ZDH3NV',
    salt: List<int>.filled(16, 1),
    expiryDays: 1,
    ctSize: ctLen(12),
    partCount: 1,
    manifest: const <String, Object?>{
      'name': 'file.txt',
      'size': 12,
      'zipped': false,
      'fileCount': 1,
      'files': <Map<String, Object?>>[
        <String, Object?>{'path': 'file.txt', 'size': 12},
      ],
    },
    fileSummary: 'file.txt',
  );
}

final class _MemoryStorage implements OdinStorage {
  List<PendingUpload> items = <PendingUpload>[];

  @override
  Future<void> init() async {}

  @override
  Future<List<PendingUpload>> loadPendingUploads() async =>
      List<PendingUpload>.of(items);

  @override
  Future<void> savePendingUploads(List<PendingUpload> list) async {
    items = List<PendingUpload>.of(list);
  }
}

final class _FakeRepo implements OdinRepository {
  Future<Result<UploadJob, OdinFailure>> Function(List<String> paths)?
  onPrepareUpload;
  Future<Result<UploadResult, OdinFailure>> Function(
    UploadJob job, {
    OdinProgress? onProgress,
    CancelToken? cancelToken,
  })?
  onRunUpload;
  Future<Result<FileInfo, OdinFailure>> Function(ShareCode code)? onFetchInfo;
  Future<Result<DownloadResult, OdinFailure>> Function(
    ShareCode code,
    String saveDir, {
    OdinProgress? onProgress,
    CancelToken? cancelToken,
  })?
  onDownload;
  Future<Result<void, OdinFailure>> Function(String id, String ownerSecret)?
  onDelete;

  final List<UploadJob> abortedJobs = <UploadJob>[];
  int runUploadCalls = 0;
  int deleteCalls = 0;
  DateTime? lastDeleteCreatedAt;
  CancelToken? lastAbortCancelToken;
  CancelToken? lastDeleteCancelToken;
  String? lastDownloadDir;
  bool closed = false;

  @override
  Future<Result<UploadJob, OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    CancelToken? cancelToken,
    int expiryDays = 1,
    Directory? tempDirectory,
  }) async {
    if (onPrepareUpload != null) return onPrepareUpload!(inputPaths);
    return Success(_fakeJob('default'));
  }

  @override
  Future<Result<UploadResult, OdinFailure>> runUpload(
    UploadJob job, {
    OdinProgress? onProgress,
    CancelToken? cancelToken,
    FutureOr<void> Function(UploadJob job)? onJobUpdate,
    String? customerId,
  }) async {
    runUploadCalls++;
    if (onRunUpload != null) {
      return onRunUpload!(
        job,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
    }
    return Success(
      UploadResult(
        code: ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'),
        ownerSecret: 'owner-secret',
        expiresAt: DateTime.now().add(const Duration(days: 1)),
      ),
    );
  }

  @override
  Future<Result<void, OdinFailure>> abortUpload(
    UploadJob job, {
    CancelToken? cancelToken,
  }) async {
    abortedJobs.add(job);
    lastAbortCancelToken = cancelToken;
    return const Success(null);
  }

  @override
  Future<Result<FileInfo, OdinFailure>> fetchInfo(
    ShareCode code, {
    CancelToken? cancelToken,
  }) async {
    if (onFetchInfo != null) return onFetchInfo!(code);
    return const Failure(
      OdinFailure(OdinFailureReason.notFound, message: 'not found'),
    );
  }

  @override
  Future<Result<DownloadResult, OdinFailure>> download(
    ShareCode code,
    String saveDir, {
    OdinProgress? onProgress,
    CancelToken? cancelToken,
    bool autoExtract = true,
  }) async {
    lastDownloadDir = saveDir;
    if (onDownload != null) {
      return onDownload!(
        code,
        saveDir,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
    }
    return Success(
      DownloadResult(
        path: p.join(saveDir, 'file.txt'),
        extracted: false,
        info: FileInfo(
          name: 'file.txt',
          size: 4,
          zipped: false,
          fileCount: 1,
          files: const <FileEntry>[FileEntry(path: 'file.txt', size: 4)],
          ctSize: ctLen(4),
          expiresAt: DateTime.now().add(const Duration(days: 1)),
        ),
      ),
    );
  }

  @override
  Future<Result<void, OdinFailure>> delete(
    String id,
    String ownerSecret, {
    DateTime? createdAt,
    CancelToken? cancelToken,
  }) async {
    deleteCalls++;
    lastDeleteCreatedAt = createdAt;
    lastDeleteCancelToken = cancelToken;
    if (onDelete != null) return onDelete!(id, ownerSecret);
    return const Success(null);
  }

  @override
  Future<Result<void, OdinFailure>> reportFile({
    required String id,
    required ReportReason reason,
    String? details,
    String? contact,
    String? link,
    CancelToken? cancelToken,
  }) async => const Success(null);

  @override
  Future<Result<LinkActivity?, OdinFailure>> linkActivity(
    String id,
    String ownerSecret, {
    CancelToken? cancelToken,
  }) async => const Success(null);

  @override
  Future<Result<RemoteConfig, OdinFailure>> getConfig({
    Duration timeout = const Duration(seconds: 5),
    CancelToken? cancelToken,
  }) async => const Success(RemoteConfig());

  @override
  void close() {
    closed = true;
  }
}

final class _LoopbackRecord {
  _LoopbackRecord({
    required this.ctSize,
    required this.partCount,
    required this.salt,
    required this.manifest,
    required this.ownerSecret,
    required this.uploadToken,
  });

  final int ctSize;
  final int partCount;
  final String salt;
  final String manifest;
  final String ownerSecret;
  final String uploadToken;
  final Map<int, (Uint8List, String)> parts = <int, (Uint8List, String)>{};
  Uint8List? blob;
  DateTime? expiresAt;
}

final class _LoopbackWorker {
  _LoopbackWorker._(this._server) {
    _server.listen(_handle);
  }

  static Future<_LoopbackWorker> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _LoopbackWorker._(server);
  }

  final HttpServer _server;
  final Map<String, _LoopbackRecord> records = <String, _LoopbackRecord>{};
  final Random _random = Random(42);
  static const String _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  int deleteCalls = 0;
  void Function(String id)? onUploadInit;
  void Function(String id)? onComplete;

  String get apiUrl => 'http://127.0.0.1:${_server.port}/';

  Future<void> close() => _server.close(force: true);

  String _token(int length) => String.fromCharCodes(
    List<int>.generate(
      length,
      (_) => _alphabet.codeUnitAt(_random.nextInt(32)),
    ),
  );

  String _bearer(HttpRequest req) {
    final h = req.headers.value('authorization') ?? '';
    return h.startsWith('Bearer ') ? h.substring(7).trim() : '';
  }

  Future<void> _json(HttpResponse res, int status, Object body) async {
    res
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    try {
      await res.close();
    } on Object {
      // Ignore closed client sockets.
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final res = req.response;
    if (path == '/api/v3/uploads' && req.method == 'POST') {
      final body =
          jsonDecode(await utf8.decodeStream(req)) as Map<String, dynamic>;
      final ctSize = body['ctSize'] as int;
      final id = (body['id'] as String?) ?? _token(8);
      final rec = records[id] = _LoopbackRecord(
        ctSize: ctSize,
        partCount: partCountFor(ctSize),
        salt: body['salt'] as String,
        manifest: body['manifest'] as String,
        ownerSecret: _token(32),
        uploadToken: _token(32),
      );
      onUploadInit?.call(id);
      await _json(res, 200, <String, Object>{
        'id': id,
        'ownerSecret': rec.ownerSecret,
        'uploadToken': rec.uploadToken,
        'partSize': partSize,
        'partCount': rec.partCount,
      });
      return;
    }

    final partMatch = RegExp(
      r'^/api/v3/uploads/([0-9A-Z]{8,16})/parts/(\d+)$',
    ).firstMatch(path);
    if (partMatch != null && req.method == 'PUT') {
      final id = partMatch[1]!;
      final n = int.parse(partMatch[2]!);
      final rec = records[id];
      if (rec == null || _bearer(req) != rec.uploadToken) {
        await req.drain<void>();
        await _json(res, 401, const <String, String>{'error': 'unauthorized'});
        return;
      }
      final builder = BytesBuilder(copy: false);
      await req.forEach(builder.add);
      final etag = 'etag-$n';
      rec.parts[n] = (builder.takeBytes(), etag);
      await _json(res, 200, <String, Object>{'n': n, 'etag': etag});
      return;
    }

    final completeMatch = RegExp(
      r'^/api/v3/uploads/([0-9A-Z]{8,16})/complete$',
    ).firstMatch(path);
    if (completeMatch != null && req.method == 'POST') {
      final id = completeMatch[1]!;
      final rec = records[id];
      if (rec == null || _bearer(req) != rec.uploadToken) {
        await req.drain<void>();
        await _json(res, 401, const <String, String>{'error': 'unauthorized'});
        return;
      }
      if (onComplete != null) {
        await req.drain<void>();
        await _json(res, 404, const <String, String>{'error': 'not found'});
        onComplete!(id);
        return;
      }
      final body =
          jsonDecode(await utf8.decodeStream(req)) as Map<String, dynamic>;
      final parts = (body['parts'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final blob = BytesBuilder(copy: false);
      for (final part in parts) {
        final stored = rec.parts[part['n'] as int];
        if (stored == null || stored.$2 != part['etag']) {
          await _json(res, 400, const <String, String>{'error': 'bad parts'});
          return;
        }
        blob.add(stored.$1);
      }
      rec
        ..blob = blob.takeBytes()
        ..parts.clear()
        ..expiresAt = DateTime.now().toUtc().add(const Duration(days: 1));
      await _json(res, 200, <String, Object>{
        'id': id,
        'expiresAt': rec.expiresAt!.toIso8601String(),
      });
      return;
    }

    final deleteMatch = RegExp(
      r'^/api/v3/uploads/([0-9A-Z]{8,16})$',
    ).firstMatch(path);
    if (deleteMatch != null && req.method == 'DELETE') {
      deleteCalls++;
      final id = deleteMatch[1]!;
      final rec = records[id];
      if (rec == null) {
        await _json(res, 404, const <String, String>{'error': 'not found'});
        return;
      }
      if (_bearer(req) != rec.ownerSecret) {
        await _json(res, 403, const <String, String>{
          'error': 'invalid owner secret',
        });
        return;
      }
      records.remove(id);
      res.statusCode = 204;
      await res.close();
      return;
    }

    final infoMatch = RegExp(
      r'^/api/v3/files/([0-9A-Z]{8,16})$',
    ).firstMatch(path);
    if (infoMatch != null && req.method == 'GET') {
      final rec = records[infoMatch[1]!];
      if (rec == null || rec.expiresAt == null) {
        await _json(res, 404, const <String, String>{'error': 'not found'});
        return;
      }
      await _json(res, 200, <String, Object>{
        'v': 3,
        'salt': rec.salt,
        'manifest': rec.manifest,
        'ctSize': rec.ctSize,
        'expiresAt': rec.expiresAt!.toIso8601String(),
      });
      return;
    }

    final payloadMatch = RegExp(
      r'^/api/v3/files/([0-9A-Z]{8,16})/payload$',
    ).firstMatch(path);
    if (payloadMatch != null && req.method == 'GET') {
      final rec = records[payloadMatch[1]!];
      if (rec == null || rec.blob == null) {
        await _json(res, 404, const <String, String>{'error': 'not found'});
        return;
      }
      res
        ..statusCode = 200
        ..headers.contentType = ContentType.binary
        ..contentLength = rec.blob!.length
        ..add(rec.blob!);
      await res.close();
      return;
    }

    await _json(res, 404, const <String, String>{'error': 'not found'});
  }
}

void main() {
  group('CliOdinStorage', () {
    late Directory tempHome;

    setUp(() {
      tempHome = Directory.systemTemp.createTempSync('odin_cli_storage_test_');
    });

    tearDown(() {
      if (tempHome.existsSync()) {
        tempHome.deleteSync(recursive: true);
      }
    });

    test(
      'preserves valid v3 entries when legacy v1 or corrupt entries exist',
      () async {
        final odinDir = Directory(p.join(tempHome.path, '.odin'))
          ..createSync(recursive: true);
        final valid = PendingUpload(
          id: 'K7QM3XPA',
          code: ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'),
          ownerSecret: 'secret-owner-token',
          expiresAt: DateTime.utc(2030, 1, 1),
          createdAt: DateTime.utc(2029, 12, 31),
          fileSummary: 'report.pdf',
        );
        final file = File(p.join(odinDir.path, 'pending_uploads.json'));
        file.writeAsStringSync(
          jsonEncode(<Object?>[
            <String, Object?>{
              'token': 'legacy-v1-token',
              'expiresAt': '2030-01-01T00:00:00Z',
            },
            'corrupted-non-map',
            valid.toJson(),
            <String, Object?>{
              'id': 'BADCODE1',
              'code': 'invalid-code',
              'expiresAt': 1893456000000,
              'createdAt': 1893369600000,
            },
          ]),
        );

        final storage = CliOdinStorage(homeDir: tempHome);
        final loaded = await storage.loadPendingUploads();

        expect(loaded, hasLength(1));
        expect(loaded.single.id, 'K7QM3XPA');
        expect(loaded.single.code, valid.code);
        expect(loaded.single.ownerSecret, 'secret-owner-token');
        expect(loaded.single.fileSummary, 'report.pdf');
      },
    );

    test(
      'recordPendingUpload keeps once flag for one-download shares',
      () async {
        final storage = CliOdinStorage(homeDir: tempHome);
        await recordPendingUpload(
          storage,
          UploadResult(
            code: ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'),
            ownerSecret: 'owner-1',
            expiresAt: DateTime.utc(2030, 1, 1),
            once: true,
          ),
          'secret.txt',
        );
        final loaded = await storage.loadPendingUploads();
        expect(loaded.single.once, isTrue);
      },
    );

    test(
      'writes pending uploads atomically without leaving temp files',
      () async {
        final storage = CliOdinStorage(homeDir: tempHome);
        final first = PendingUpload(
          id: 'K7QM3XPA',
          code: ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'),
          ownerSecret: 'owner-1',
          expiresAt: DateTime.utc(2030, 1, 1),
          createdAt: DateTime.utc(2029, 12, 31),
          fileSummary: 'one.txt',
        );
        final second = PendingUpload(
          id: 'M9WN4YRB',
          code: ShareCode('M9WN4YRB', '9ZM4SG2NQT5VX8AEJ4PW'),
          ownerSecret: 'owner-2',
          expiresAt: DateTime.utc(2030, 1, 2),
          createdAt: DateTime.utc(2029, 12, 31),
          fileSummary: 'two.txt',
        );

        await storage.savePendingUploads(<PendingUpload>[first]);
        await storage.savePendingUploads(<PendingUpload>[second]);

        final loaded = await storage.loadPendingUploads();
        expect(loaded, hasLength(1));
        expect(loaded.single.id, 'M9WN4YRB');

        final odinDir = Directory(p.join(tempHome.path, '.odin'));
        final names = odinDir
            .listSync()
            .map((e) => p.basename(e.path))
            .toList();
        expect(names, <String>['pending_uploads.json']);
      },
    );

    test(
      'sets POSIX 0700 on .odin directory and 0600 on pending_uploads.json',
      () async {
        final storage = CliOdinStorage(homeDir: tempHome);
        await storage.savePendingUploads(<PendingUpload>[
          PendingUpload(
            id: 'K7QM3XPA',
            code: ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'),
            ownerSecret: 'owner-1',
            expiresAt: DateTime.utc(2030, 1, 1),
            createdAt: DateTime.utc(2029, 12, 31),
          ),
        ]);

        final dir = Directory(p.join(tempHome.path, '.odin'));
        final file = File(p.join(dir.path, 'pending_uploads.json'));
        expect(dir.statSync().mode & 0x1ff, 0x1c0);
        expect(file.statSync().mode & 0x1ff, 0x180);
      },
      skip: Platform.isWindows ? 'POSIX file modes only' : null,
    );

    test(
      'throws FileSystemException when HOME and USERPROFILE are missing',
      () async {
        final storageMissing = CliOdinStorage(
          environment: const <String, String>{},
        );
        await expectLater(
          storageMissing.init(),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              contains('Cannot determine home directory'),
            ),
          ),
        );

        final storageBlank = CliOdinStorage(
          environment: const <String, String>{'HOME': '', 'USERPROFILE': '   '},
        );
        await expectLater(
          storageBlank.loadPendingUploads(),
          throwsA(isA<FileSystemException>()),
        );
      },
    );
  });

  group('runCli', () {
    late Directory workDir;

    setUp(() {
      workDir = Directory.systemTemp.createTempSync('odin_cli_run_test_');
    });

    tearDown(() {
      if (workDir.existsSync()) {
        workDir.deleteSync(recursive: true);
      }
    });

    test('upload --help and download -h print usage and return 0', () async {
      final out1 = StringBuffer();
      final err1 = StringBuffer();
      final code1 = await runCli(
        const <String>['upload', '--help'],
        out: out1,
        err: err1,
      );
      expect(code1, 0);
      expect(out1.toString(), contains('Usage:'));
      expect(err1.toString(), isEmpty);

      final out2 = StringBuffer();
      final err2 = StringBuffer();
      final code2 = await runCli(
        const <String>['download', '-h'],
        out: out2,
        err: err2,
      );
      expect(code2, 0);
      expect(out2.toString(), contains('Usage:'));
      expect(err2.toString(), isEmpty);
    });

    test(
      'rejects malformed or schemeless --api-url with exit code 64',
      () async {
        final sample = File(p.join(workDir.path, 'a.txt'))
          ..writeAsStringSync('hello');

        final err1 = StringBuffer();
        final code1 = await runCli(
          <String>[
            '--no-tui',
            '--api-url',
            'http://[::1',
            'upload',
            sample.path,
          ],
          out: StringBuffer(),
          err: err1,
        );
        expect(code1, 64);
        expect(err1.toString(), contains('Invalid API URL'));

        final err2 = StringBuffer();
        final code2 = await runCli(
          <String>[
            '--no-tui',
            '--api-url',
            'not-a-url',
            'upload',
            sample.path,
            '--json',
          ],
          out: StringBuffer(),
          err: err2,
        );
        expect(code2, 64);
        final parsed2 = jsonDecode(err2.toString()) as Map<String, dynamic>;
        expect(parsed2['error'], 'invalidRequest');
        expect(parsed2['message'], contains('Invalid API URL'));

        final err3 = StringBuffer();
        final code3 = await runCli(
          <String>[
            '--no-tui',
            '--api-url',
            'https://',
            'upload',
            sample.path,
            '--json',
          ],
          out: StringBuffer(),
          err: err3,
        );
        expect(code3, 64);
        final parsed3 = jsonDecode(err3.toString()) as Map<String, dynamic>;
        expect(parsed3['error'], 'invalidRequest');
      },
    );

    test(
      'rejects non-positive --expiry-days with JSON error and exit code 64',
      () async {
        final sample = File(p.join(workDir.path, 'a.txt'))
          ..writeAsStringSync('hello');

        for (final bad in const <String>['0', '-3', 'abc']) {
          final err = StringBuffer();
          final code = await runCli(
            <String>[
              '--no-tui',
              'upload',
              sample.path,
              '--expiry-days',
              bad,
              '--json',
            ],
            out: StringBuffer(),
            err: err,
          );
          expect(code, 64, reason: 'expiry-days=$bad');
          final parsed = jsonDecode(err.toString()) as Map<String, dynamic>;
          expect(parsed['error'], 'invalidRequest');
          expect(parsed['message'], contains('--expiry-days'));
        }
      },
    );

    test(
      'routes missing args and bad download code to JSON error on stderr',
      () async {
        final errUpload = StringBuffer();
        final codeUpload = await runCli(
          const <String>['--no-tui', 'upload', '--json'],
          out: StringBuffer(),
          err: errUpload,
        );
        expect(codeUpload, 64);
        expect(
          (jsonDecode(errUpload.toString()) as Map<String, dynamic>)['error'],
          'invalidRequest',
        );

        final errDownloadMissing = StringBuffer();
        final codeDownloadMissing = await runCli(
          const <String>['--no-tui', 'download', '--json'],
          out: StringBuffer(),
          err: errDownloadMissing,
        );
        expect(codeDownloadMissing, 64);
        expect(
          (jsonDecode(errDownloadMissing.toString())
              as Map<String, dynamic>)['error'],
          'invalidRequest',
        );

        final errBadCode = StringBuffer();
        final codeBadCode = await runCli(
          const <String>['--no-tui', 'download', 'not-a-code', '--json'],
          out: StringBuffer(),
          err: errBadCode,
        );
        expect(codeBadCode, 64);
        final parsed =
            jsonDecode(errBadCode.toString()) as Map<String, dynamic>;
        expect(parsed['error'], 'invalidRequest');
        expect(parsed['message'], isNotEmpty);
      },
    );

    test(
      'uploads and downloads with subcommand-trailing --json against loopback server',
      () async {
        final worker = await _LoopbackWorker.start();
        addTearDown(worker.close);

        final source = File(p.join(workDir.path, 'hello.txt'))
          ..writeAsStringSync('hello encrypted odin cli');
        final downloadDir = Directory(p.join(workDir.path, 'downloads'))
          ..createSync();
        final storage = _MemoryStorage();

        final uploadOut = StringBuffer();
        final uploadErr = StringBuffer();
        final uploadExit = await runCli(
          <String>[
            '--no-tui',
            '--api-url',
            worker.apiUrl,
            'upload',
            source.path,
            '--json',
          ],
          storage: storage,
          out: uploadOut,
          err: uploadErr,
        );
        expect(uploadExit, 0, reason: uploadErr.toString());
        expect(uploadErr.toString(), isEmpty);

        final uploaded =
            jsonDecode(uploadOut.toString()) as Map<String, dynamic>;
        expect(uploaded['link'], isA<String>());
        expect(uploaded['code'], isA<String>());
        expect(uploaded['id'], isA<String>());
        expect(uploaded['ownerSecret'], isA<String>());
        expect(uploaded['expiresAt'], isA<String>());
        expect(storage.items, hasLength(1));
        expect(storage.items.single.id, uploaded['id']);

        final downloadOut = StringBuffer();
        final downloadErr = StringBuffer();
        final downloadExit = await runCli(
          <String>[
            '--no-tui',
            '--api-url',
            worker.apiUrl,
            'download',
            uploaded['code'] as String,
            '-o',
            downloadDir.path,
            '--json',
          ],
          out: downloadOut,
          err: downloadErr,
        );
        expect(downloadExit, 0, reason: downloadErr.toString());
        expect(downloadErr.toString(), isEmpty);

        final downloaded =
            jsonDecode(downloadOut.toString()) as Map<String, dynamic>;
        expect(downloaded['name'], 'hello.txt');
        expect(downloaded['extracted'], isFalse);
        expect(downloaded['fileCount'], 1);
        final saved = File(downloaded['path'] as String);
        expect(saved.existsSync(), isTrue);
        expect(saved.readAsStringSync(), 'hello encrypted odin cli');
      },
    );

    test(
      'aborts headless upload cleanly when cancelToken is cancelled',
      () async {
        final worker = await _LoopbackWorker.start();
        addTearDown(worker.close);

        final folder = Directory(p.join(workDir.path, 'bundle'))..createSync();
        File(
          p.join(folder.path, 'note.txt'),
        ).writeAsStringSync('temp zip test');

        final token = CancelToken()..cancel('Interrupted');
        final err = StringBuffer();
        final exit = await runCli(
          <String>[
            '--no-tui',
            '--api-url',
            worker.apiUrl,
            'upload',
            folder.path,
            '--json',
          ],
          storage: _MemoryStorage(),
          out: StringBuffer(),
          err: err,
          cancelToken: token,
        );
        expect(exit, 130);
        final parsed = jsonDecode(err.toString()) as Map<String, dynamic>;
        expect(parsed['error'], 'cancelled');
        expect(worker.records, isEmpty);
      },
    );

    test(
      'aborts headless upload cleanly on sourceChanged after init without hanging',
      () async {
        final worker = await _LoopbackWorker.start();
        addTearDown(worker.close);

        final source = File(p.join(workDir.path, 'mutable.txt'))
          ..writeAsStringSync('initial');
        worker.onUploadInit = (_) {
          source.writeAsStringSync('modified-during-upload');
        };

        final err = StringBuffer();
        final exit = await runCli(
          <String>[
            '--no-tui',
            '--api-url',
            worker.apiUrl,
            'upload',
            source.path,
            '--json',
          ],
          storage: _MemoryStorage(),
          out: StringBuffer(),
          err: err,
        );

        expect(exit, 1);
        final parsed = jsonDecode(err.toString()) as Map<String, dynamic>;
        expect(parsed['error'], 'sourceChanged');
        expect(worker.records, isEmpty);
        expect(worker.deleteCalls, 1);
      },
    );

    test(
      'aborts headless upload cleanly on mid-upload cancellation after init',
      () async {
        final worker = await _LoopbackWorker.start();
        addTearDown(worker.close);

        final source = File(p.join(workDir.path, 'mid_cancel.txt'))
          ..writeAsStringSync('cancel after init');
        final token = CancelToken();
        worker.onComplete = (_) {
          if (!token.isCancelled) token.cancel('Interrupted');
        };

        final err = StringBuffer();
        final exit = await runCli(
          <String>[
            '--no-tui',
            '--api-url',
            worker.apiUrl,
            'upload',
            source.path,
            '--json',
          ],
          storage: _MemoryStorage(),
          out: StringBuffer(),
          err: err,
          cancelToken: token,
        );

        expect(exit, 130);
        final parsed = jsonDecode(err.toString()) as Map<String, dynamic>;
        expect(parsed['error'], 'cancelled');
        expect(worker.records, isEmpty);
        expect(worker.deleteCalls, 1);
      },
    );

    test(
      'CliProgress clamps 0..100, emits single newline, and breaks mid-line',
      () {
        final midBuf = StringBuffer();
        final mid = CliProgress('Uploading', midBuf);
        mid.update(-10, 100);
        expect(midBuf.toString(), contains('0%'));
        expect(mid.isMidLine, isTrue);

        mid.update(42, 100);
        expect(midBuf.toString(), contains('42%'));
        expect(midBuf.toString().contains('\n'), isFalse);

        mid.ensureNewline();
        mid.ensureNewline();
        expect(mid.isMidLine, isFalse);
        expect('\n'.allMatches(midBuf.toString()).length, 1);

        final overBuf = StringBuffer();
        final over = CliProgress('Uploading', overBuf);
        over.update(150, 100);
        over.update(200, 100);
        expect(overBuf.toString(), contains('100%'));
        expect(overBuf.toString(), isNot(contains('150%')));
        expect(overBuf.toString(), isNot(contains('200%')));
        expect('\n'.allMatches(overBuf.toString()).length, 1);
      },
    );
  });

  group('OdinTuiModel', () {
    late _FakeRepo repo;
    late _MemoryStorage storage;
    late List<Msg> sent;
    final linkBase = Uri.parse('https://odin.prismwalls.com/');

    OdinTuiModel createModel({
      List<PendingUpload> pending = const <PendingUpload>[],
    }) {
      return OdinTuiModel.initial(
        repo: repo,
        linkBase: linkBase,
        send: sent.add,
        storage: storage,
        pendingUploads: pending,
        plainUi: true,
      );
    }

    setUp(() {
      repo = _FakeRepo();
      storage = _MemoryStorage();
      sent = <Msg>[];
    });

    test(
      'typing q and ? in downloadToken inserts text instead of quitting or toggling help',
      () {
        var model = createModel();
        model = model.update(_key(KeyCode.down)).$1 as OdinTuiModel;
        model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
        expect(model.screen, TuiScreen.downloadToken);

        final (afterQ, cmdQ) = model.update(_char('q'));
        model = afterQ as OdinTuiModel;
        expect(cmdQ, isNull);
        expect(model.outcome, isNull);
        expect(model.tokenInput!.value, 'q');

        final (afterQuestion, cmdQuestion) = model.update(_char('?'));
        model = afterQuestion as OdinTuiModel;
        expect(cmdQuestion, isNull);
        expect(model.showHelp, isFalse);
        expect(model.tokenInput!.value, 'q?');

        final (afterCtrlC, cmdCtrlC) = model.update(
          _char('c', mods: const <KeyMod>{KeyMod.ctrl}),
        );
        final quitModel = afterCtrlC as OdinTuiModel;
        expect(quitModel.outcome, 0);
        expect(cmdCtrlC, isNotNull);
        expect(cmdCtrlC!(), isA<QuitMsg>());
      },
    );

    test(
      'pressing q on uploadRunning cancels active CancelToken before quit',
      () {
        final uploadCompleter = Completer<Result<UploadResult, OdinFailure>>();
        repo.onRunUpload = (_, {onProgress, cancelToken}) =>
            uploadCompleter.future;

        var model = createModel().copyWith(
          screen: TuiScreen.uploadConfirm,
          selectedInputs: const <String>['/tmp/a.txt'],
        );
        model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
        expect(model.screen, TuiScreen.uploadRunning);
        final token = model.cancelToken!;
        expect(token.isCancelled, isFalse);

        final (afterQuit, quitCmd) = model.update(_char('q'));
        expect(token.isCancelled, isTrue);
        expect((afterQuit as OdinTuiModel).outcome, 0);
        expect(quitCmd!(), isA<QuitMsg>());
      },
    );

    test('metadata failure preserves metadataError and renders it', () async {
      repo.onFetchInfo = (_) async => const Failure(
        OdinFailure(OdinFailureReason.notFound, message: 'Share expired'),
      );

      var model = createModel();
      model = model.update(_key(KeyCode.down)).$1 as OdinTuiModel;
      model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
      final code = ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV').typed;
      model = model.copyWith(
        tokenInput: model.tokenInput!.copyWith(
          value: code,
          cursorPos: code.length,
        ),
      );
      final (afterEnter, pickerCmd) = model.update(_key(KeyCode.enter));
      model = afterEnter as OdinTuiModel;
      expect(model.screen, TuiScreen.downloadPickDir);
      final dirLoaded = await pickerCmd!();
      model = model.update(dirLoaded!).$1 as OdinTuiModel;

      await _pumpEvents();
      expect(sent, hasLength(1));
      model = model.update(sent.removeAt(0)).$1 as OdinTuiModel;

      expect(model.metadataError, 'Share expired');
      expect(model.metadataTable, isNull);
      final rendered = model.view().content;
      expect(rendered, contains('Share expired'));
      expect(rendered, isNot(contains('Loading...')));
    });

    test(
      'cancelling upload calls abortUpload and ignores stale messages on new upload',
      () async {
        final job1 = _fakeJob('1');
        final job2 = _fakeJob('2');
        var prepareCount = 0;
        repo.onPrepareUpload = (_) async {
          prepareCount++;
          return Success(prepareCount == 1 ? job1 : job2);
        };

        final run1 = Completer<Result<UploadResult, OdinFailure>>();
        final run2 = Completer<Result<UploadResult, OdinFailure>>();
        OdinProgress? progress1;
        repo.onRunUpload = (job, {onProgress, cancelToken}) {
          if (identical(job, job1)) {
            progress1 = onProgress;
            return run1.future;
          }
          return run2.future;
        };

        var model = createModel().copyWith(
          screen: TuiScreen.uploadConfirm,
          selectedInputs: const <String>['/tmp/a.txt'],
        );

        // Start upload #1.
        model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
        expect(model.screen, TuiScreen.uploadRunning);
        final token1 = model.cancelToken!;
        await _pumpEvents();

        // Cancel upload #1 with esc.
        model = model.update(_key(KeyCode.escape)).$1 as OdinTuiModel;
        expect(model.screen, TuiScreen.menu);
        expect(token1.isCancelled, isTrue);

        // Start upload #2 before upload #1 finishes cleaning up.
        model = model.copyWith(
          screen: TuiScreen.uploadConfirm,
          selectedInputs: const <String>['/tmp/b.txt'],
        );
        model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
        expect(model.screen, TuiScreen.uploadRunning);
        await _pumpEvents();

        // Upload #1 emits stale progress and fails with cancelled.
        progress1?.call(50, 100);
        run1.complete(
          const Failure(
            OdinFailure(OdinFailureReason.cancelled, message: 'Cancelled'),
          ),
        );
        await _pumpEvents();

        expect(repo.abortedJobs, contains(job1));
        expect(sent, isNotEmpty);
        while (sent.isNotEmpty) {
          model = model.update(sent.removeAt(0)).$1 as OdinTuiModel;
        }
        // Upload #2 must remain running and untouched by upload #1 messages.
        expect(model.screen, TuiScreen.uploadRunning);
        expect(model.uploadFraction, 0);
        expect(model.errorMessage, isNull);

        // Complete upload #2.
        final code2 = ShareCode('M9WN4YRB', '9ZM4SG2NQT5VX8AEJ4PW');
        run2.complete(
          Success(
            UploadResult(
              code: code2,
              ownerSecret: 'owner-2',
              expiresAt: DateTime.now().add(const Duration(days: 1)),
            ),
          ),
        );
        await _pumpEvents();
        while (sent.isNotEmpty) {
          model = model.update(sent.removeAt(0)).$1 as OdinTuiModel;
        }
        expect(model.screen, TuiScreen.uploadDone);
        expect(model.lastCode, code2);
        await _pumpEvents();
      },
    );

    test(
      'cancelling during prepareUpload calls abortUpload and skips runUpload',
      () async {
        final job1 = _fakeJob('prep');
        final prepCompleter = Completer<Result<UploadJob, OdinFailure>>();
        repo.onPrepareUpload = (_) => prepCompleter.future;

        var model = createModel().copyWith(
          screen: TuiScreen.uploadConfirm,
          selectedInputs: const <String>['/tmp/a.txt'],
        );
        model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
        await _pumpEvents();

        model = model.update(_key(KeyCode.escape)).$1 as OdinTuiModel;
        expect(model.screen, TuiScreen.menu);

        prepCompleter.complete(Success(job1));
        await _pumpEvents();

        expect(repo.runUploadCalls, 0);
        expect(repo.abortedJobs, <UploadJob>[job1]);
      },
    );

    test(
      'downloadPickDir enters directories and starts download on first enter on a file',
      () async {
        final root = Directory.systemTemp.createTempSync('odin_tui_pick_test_');
        addTearDown(() {
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
        final sub = Directory(p.join(root.path, 'sub'))..createSync();
        File(p.join(sub.path, 'nested.txt')).writeAsStringSync('hi');

        final code = ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV').typed;
        final picker = FilePickerModel(
          currentDir: root.path,
          allowedExtensions: const <String>[],
          height: 10,
        );
        var model = createModel().copyWith(
          screen: TuiScreen.downloadPickDir,
          downloadToken: code,
          filePicker: picker,
        );

        final loadRootMsg = await picker.init()!();
        model = model.update(loadRootMsg!).$1 as OdinTuiModel;
        expect(model.filePicker!.entries, hasLength(1));

        // First enter opens the subdirectory.
        final (afterDirEnter, loadSubCmd) = model.update(_key(KeyCode.enter));
        model = afterDirEnter as OdinTuiModel;
        expect(model.screen, TuiScreen.downloadPickDir);
        expect(model.filePicker!.currentDir, sub.path);
        expect(loadSubCmd, isNotNull);

        final loadSubMsg = await loadSubCmd!();
        model = model.update(loadSubMsg!).$1 as OdinTuiModel;
        expect(model.filePicker!.entries, hasLength(1));

        // First enter on the file starts download into its parent directory.
        model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
        expect(model.screen, TuiScreen.downloadRunning);
        await _pumpEvents();
        expect(repo.lastDownloadDir, sub.path);
      },
    );

    test(
      'duplicate d presses on pendingPick do not fire concurrent deletes',
      () async {
        final deleteCompleter = Completer<Result<void, OdinFailure>>();
        repo.onDelete = (_, _) => deleteCompleter.future;

        final upload = PendingUpload(
          id: 'K7QM3XPA',
          code: ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'),
          ownerSecret: 'owner-secret',
          expiresAt: DateTime.now().add(const Duration(hours: 2)),
          createdAt: DateTime.now(),
          fileSummary: 'doc.txt',
        );
        var model = createModel(pending: <PendingUpload>[upload]);

        // Menu: 0 Upload, 1 Download, 2 Pending uploads, 3 Quit.
        model = model.update(_key(KeyCode.down)).$1 as OdinTuiModel;
        model = model.update(_key(KeyCode.down)).$1 as OdinTuiModel;
        model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
        expect(model.screen, TuiScreen.pendingPick);

        model = model.update(_char('d')).$1 as OdinTuiModel;
        model = model.update(_char('d')).$1 as OdinTuiModel;
        await _pumpEvents();
        expect(repo.deleteCalls, 1);
        expect(model.deletingIds, contains('K7QM3XPA'));

        // After failure completes, deletingIds clears so retry works.
        deleteCompleter.complete(
          const Failure(
            OdinFailure(OdinFailureReason.unknown, message: 'boom'),
          ),
        );
        await _pumpEvents();
        while (sent.isNotEmpty) {
          model = model.update(sent.removeAt(0)).$1 as OdinTuiModel;
        }
        expect(model.deletingIds, isEmpty);
        expect(model.pendingNotice, 'boom');

        repo.onDelete = (_, _) async => const Success(null);
        model = model.update(_char('d')).$1 as OdinTuiModel;
        await _pumpEvents();
        expect(repo.deleteCalls, 2);
        expect(repo.lastDeleteCreatedAt, upload.createdAt);
        while (sent.isNotEmpty) {
          model = model.update(sent.removeAt(0)).$1 as OdinTuiModel;
        }
        expect(model.screen, TuiScreen.menu);
        expect(model.deletingIds, isEmpty);
      },
    );

    test(
      'quitting with q cancels the CancelToken passed to an in-flight pending delete',
      () async {
        final deleteCompleter = Completer<Result<void, OdinFailure>>();
        repo.onDelete = (_, _) => deleteCompleter.future;

        final upload = PendingUpload(
          id: 'K7QM3XPA',
          code: ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'),
          ownerSecret: 'owner-secret',
          expiresAt: DateTime.now().add(const Duration(hours: 2)),
          createdAt: DateTime.now(),
          fileSummary: 'doc.txt',
        );
        var model = createModel(pending: <PendingUpload>[upload]);

        model = model.update(_key(KeyCode.down)).$1 as OdinTuiModel;
        model = model.update(_key(KeyCode.down)).$1 as OdinTuiModel;
        model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
        expect(model.screen, TuiScreen.pendingPick);

        model = model.update(_char('d')).$1 as OdinTuiModel;
        await _pumpEvents();
        expect(repo.deleteCalls, 1);
        final deleteToken = repo.lastDeleteCancelToken;
        expect(deleteToken, isNotNull);
        expect(deleteToken!.isCancelled, isFalse);

        final (afterQuit, quitCmd) = model.update(_char('q'));
        expect(deleteToken.isCancelled, isTrue);
        expect((afterQuit as OdinTuiModel).outcome, 0);
        expect(quitCmd!(), isA<QuitMsg>());

        deleteCompleter.complete(
          const Failure(
            OdinFailure(OdinFailureReason.cancelled, message: 'Cancelled'),
          ),
        );
        await _pumpEvents();
      },
    );

    test(
      'esc during upload passes uncancelled shutdownToken to abortUpload and menu Quit cancels it',
      () async {
        final job = _fakeJob('abort-cancel');
        repo.onPrepareUpload = (_) async => Success(job);
        final runCompleter = Completer<Result<UploadResult, OdinFailure>>();
        repo.onRunUpload = (_, {onProgress, cancelToken}) =>
            runCompleter.future;

        var model = createModel().copyWith(
          screen: TuiScreen.uploadConfirm,
          selectedInputs: const <String>['/tmp/a.txt'],
        );
        model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
        final uploadToken = model.cancelToken!;
        await _pumpEvents();

        model = model.update(_key(KeyCode.escape)).$1 as OdinTuiModel;
        expect(model.screen, TuiScreen.menu);
        expect(uploadToken.isCancelled, isTrue);

        runCompleter.complete(
          const Failure(
            OdinFailure(OdinFailureReason.cancelled, message: 'Cancelled'),
          ),
        );
        await _pumpEvents();

        final abortToken = repo.lastAbortCancelToken;
        expect(abortToken, isNotNull);
        expect(abortToken, isNot(same(uploadToken)));
        expect(abortToken!.isCancelled, isFalse);

        model = model.update(_key(KeyCode.down)).$1 as OdinTuiModel;
        model = model.update(_key(KeyCode.down)).$1 as OdinTuiModel;
        final (afterQuit, quitCmd) = model.update(_key(KeyCode.enter));
        expect(abortToken.isCancelled, isTrue);
        expect((afterQuit as OdinTuiModel).outcome, 0);
        expect(quitCmd!(), isA<QuitMsg>());
      },
    );

    test(
      'uploadConfirm renders accurate zip copy for folder vs multiple items',
      () {
        final tmp = Directory.systemTemp.createTempSync('odin_tui_copy_test_');
        addTearDown(() {
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        final fileA = File(p.join(tmp.path, 'a.txt'))..writeAsStringSync('a');
        final fileB = File(p.join(tmp.path, 'b.txt'))..writeAsStringSync('bb');

        final folderModel = createModel().copyWith(
          screen: TuiScreen.uploadConfirm,
          selectedInputs: <String>[tmp.path],
        );
        final folderView = folderModel.view().content;
        expect(folderView, contains('Folder → .zip'));
        expect(folderView, isNot(contains('roots preserved')));

        final multiModel = createModel().copyWith(
          screen: TuiScreen.uploadConfirm,
          selectedInputs: <String>[fileA.path, fileB.path],
        );
        final multiView = multiModel.view().content;
        expect(multiView, contains('Items → combined .zip'));
      },
    );
  });
}
