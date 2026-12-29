import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_tui/dart_tui.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:odin_cli/src/cli.dart';
import 'package:odin_cli/src/tui.dart';
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const String _osc = '\x1b]52;c;Zm9v\x07';
const String _sanitizedOsc = '\uFFFD]52;c;Zm9v\uFFFD';

KeyPressMsg _key(KeyCode code) => KeyPressMsg(TeaKey(code: code));

String _stripSgr(String s) => s.replaceAll(RegExp(r'\x1b\[[0-9;]*m'), '');

bool _containsBytes(Uint8List haystack, List<int> needle) {
  if (needle.isEmpty || needle.length > haystack.length) return false;
  outer:
  for (var i = 0; i <= haystack.length - needle.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) continue outer;
    }
    return true;
  }
  return false;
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
  Future<Result<void, OdinFailure>> Function(
    UploadJob job, {
    CancelToken? cancelToken,
  })?
  onAbortUpload;

  int runUploadCalls = 0;
  int abortCalls = 0;

  @override
  Future<Result<UploadJob, OdinFailure>> prepareUpload(
    List<String> inputPaths, {
    CancelToken? cancelToken,
    int expiryDays = 1,
    Directory? tempDirectory,
  }) async {
    if (onPrepareUpload != null) return onPrepareUpload!(inputPaths);
    return const Failure(
      OdinFailure(OdinFailureReason.unknown, message: 'unimplemented'),
    );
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
    return const Failure(
      OdinFailure(OdinFailureReason.unknown, message: 'unimplemented'),
    );
  }

  @override
  Future<Result<void, OdinFailure>> abortUpload(
    UploadJob job, {
    CancelToken? cancelToken,
  }) async {
    abortCalls++;
    if (onAbortUpload != null) {
      return onAbortUpload!(job, cancelToken: cancelToken);
    }
    return const Success(null);
  }

  @override
  Future<Result<FileInfo, OdinFailure>> fetchInfo(
    ShareCode code, {
    CancelToken? cancelToken,
  }) async => const Failure(
    OdinFailure(OdinFailureReason.notFound, message: 'not found'),
  );

  @override
  Future<Result<DownloadResult, OdinFailure>> download(
    ShareCode code,
    String saveDir, {
    OdinProgress? onProgress,
    CancelToken? cancelToken,
    bool autoExtract = true,
  }) async => const Failure(
    OdinFailure(OdinFailureReason.unknown, message: 'unimplemented'),
  );

  @override
  Future<Result<void, OdinFailure>> delete(
    String id,
    String ownerSecret, {
    DateTime? createdAt,
    CancelToken? cancelToken,
  }) async => const Success(null);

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
  void close() {}
}

void main() {
  test('safeText replaces escapes, C1 and bidi overrides', () {
    final dirty = 'a\x1b]52;c;Zm9v\x07b\x7f\u0085\u202E\u2066c';
    expect(
      safeText(dirty),
      'a\uFFFD]52;c;Zm9v\uFFFDb\uFFFD\uFFFD\uFFFD\uFFFDc',
    );
    expect(safeText('plain ok.txt'), 'plain ok.txt');
  });

  test(
    'safeText replaces bidi marks and Unicode line/paragraph separators',
    () {
      const dirty = 'x\u061C\u200E\u200F\u2028\u2029y';
      expect(safeText(dirty), 'x\uFFFD\uFFFD\uFFFD\uFFFD\uFFFDy');
      expect(safeText(dirty), isNot(contains('\u061C')));
      expect(safeText(dirty), isNot(contains('\u200E')));
      expect(safeText(dirty), isNot(contains('\u200F')));
      expect(safeText(dirty), isNot(contains('\u2028')));
      expect(safeText(dirty), isNot(contains('\u2029')));
    },
  );

  test(
    'a failure message with escape bytes never reaches the terminal',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        await req.drain<void>();
        req.response
          ..statusCode = 400
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'error': 'bad\x1b]52;c;Zm9v\x07end'}));
        await req.response.close();
      });
      final err = StringBuffer();
      final code = await runCli(
        [
          '--no-tui',
          '--api-url',
          'http://127.0.0.1:${server.port}/',
          'download',
          'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV',
        ],
        out: StringBuffer(),
        err: err,
      );
      expect(code, 1);
      expect(err.toString(), contains('end'));
      expect(err.toString(), isNot(contains('\x1b')));
      expect(err.toString(), isNot(contains('\x07')));
    },
  );

  test('upload of more than 10,000 files fails with the zip advice', () async {
    final dir = await Directory.systemTemp.createTemp('odin_cli_many');
    addTearDown(() => dir.delete(recursive: true));
    for (var i = 0; i <= maxShareEntries; i++) {
      File(p.join(dir.path, 'f$i')).createSync();
    }
    final err = StringBuffer();
    final code = await runCli(
      ['--no-tui', '--api-url', 'http://127.0.0.1:9/', 'upload', dir.path],
      storage: _MemoryStorage(),
      out: StringBuffer(),
      err: err,
    );
    expect(code, 66);
    expect(err.toString(), contains(tooManyFilesMessage));
  });

  test('downloadDone says when the .zip was kept', () {
    final model =
        OdinTuiModel.initial(
          repo: _FakeRepo(),
          linkBase: Uri.parse('https://odin.prismwalls.com/'),
          send: (_) {},
          storage: _MemoryStorage(),
          pendingUploads: const <PendingUpload>[],
          plainUi: true,
        ).copyWith(
          screen: TuiScreen.downloadDone,
          lastPath: '/tmp/a.zip',
          keptArchive: true,
        );
    expect(
      _stripSgr(model.view().content),
      contains("Couldn't unpack the folder, so Odin saved the .zip instead."),
    );
  });

  group('OdinTuiModel sanitization', () {
    OdinTuiModel createModel({
      List<PendingUpload> pending = const <PendingUpload>[],
    }) {
      return OdinTuiModel.initial(
        repo: _FakeRepo(),
        linkBase: Uri.parse('https://odin.prismwalls.com/'),
        send: (_) {},
        storage: _MemoryStorage(),
        pendingUploads: pending,
        plainUi: true,
      );
    }

    test('downloadDone sanitizes lastPath', () {
      final model = createModel().copyWith(
        screen: TuiScreen.downloadDone,
        lastPath: '/tmp/dir/a${_osc}b.txt',
      );
      final rendered = model.view().content;
      final stripped = _stripSgr(rendered);
      expect(rendered, contains('Saved to: /tmp/dir/a${_sanitizedOsc}b.txt'));
      expect(rendered, isNot(contains('\x1b]')));
      expect(stripped, isNot(contains('\x1b')));
      expect(stripped, isNot(contains('\x07')));
    });

    test('uploadPick sanitizes selectedInputs basename', () {
      final model = createModel().copyWith(
        screen: TuiScreen.uploadPick,
        selectedInputs: <String>['/tmp/a${_osc}b.txt'],
      );
      final rendered = model.view().content;
      final stripped = _stripSgr(rendered);
      expect(rendered, contains('a${_sanitizedOsc}b.txt'));
      expect(rendered, isNot(contains('\x1b]')));
      expect(stripped, isNot(contains('\x1b')));
      expect(stripped, isNot(contains('\x07')));
    });

    test('pendingPick sanitizes unfinished PendingUpload.id', () {
      final unfinished = PendingUpload(
        id: 'bad${_osc}id',
        expiresAt: DateTime.now().add(const Duration(hours: 2)),
        createdAt: DateTime.now(),
      );
      var model = createModel(pending: <PendingUpload>[unfinished]);
      // Menu: 0 Upload, 1 Download, 2 Pending uploads, 3 Quit.
      model = model.update(_key(KeyCode.down)).$1 as OdinTuiModel;
      model = model.update(_key(KeyCode.down)).$1 as OdinTuiModel;
      model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
      expect(model.screen, TuiScreen.pendingPick);

      final rendered = model.view().content;
      final stripped = _stripSgr(rendered);
      expect(rendered, contains('bad${_sanitizedOsc}id (unfinished)'));
      expect(rendered, isNot(contains('\x1b]')));
      expect(stripped, isNot(contains('\x1b')));
      expect(stripped, isNot(contains('\x07')));
    });

    test('downloadToken sanitizes clipboard paste', () {
      var model = createModel();
      // Menu: 0 Upload, 1 Download.
      model = model.update(_key(KeyCode.down)).$1 as OdinTuiModel;
      model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
      expect(model.screen, TuiScreen.downloadToken);

      final (afterRight, clipCmd) = model.update(_key(KeyCode.right));
      model = afterRight as OdinTuiModel;
      expect(clipCmd, isNotNull);
      expect(clipCmd!(), isA<ReadClipboardMsg>());

      model =
          model
                  .update(
                    ClipboardMsg(
                      content: 'tok${_osc}end\nsecond-line',
                      selection: 0,
                    ),
                  )
                  .$1
              as OdinTuiModel;
      expect(model.tokenInput!.value, 'tok${_sanitizedOsc}end');
      expect(model.tokenInput!.value, isNot(contains('\x1b')));
      expect(model.tokenInput!.value, isNot(contains('\x07')));

      final rendered = model.view().content;
      final stripped = _stripSgr(rendered);
      expect(rendered, contains('tok${_sanitizedOsc}end'));
      expect(rendered, isNot(contains('\x1b]')));
      expect(stripped, isNot(contains('\x1b')));
      expect(stripped, isNot(contains('\x07')));
    });

    test('uploadDone sanitizes statusBanner', () {
      final model = createModel().copyWith(
        screen: TuiScreen.uploadDone,
        lastCode: ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'),
        statusBanner: 'copied${_osc}ok',
      );
      final rendered = model.view().content;
      final stripped = _stripSgr(rendered);
      expect(rendered, contains('copied${_sanitizedOsc}ok'));
      expect(rendered, isNot(contains('\x1b]')));
      expect(stripped, isNot(contains('\x1b')));
      expect(stripped, isNot(contains('\x07')));
    });
  });

  group('temp zip cleanup on abort failure', () {
    test(
      'headless multi-file upload deletes temp zip and private dir when PUT and DELETE return 500',
      () async {
        final workDir = Directory.systemTemp.createTempSync(
          'odin_swarm_cli_zip_',
        );
        addTearDown(() {
          if (workDir.existsSync()) workDir.deleteSync(recursive: true);
        });

        final marker =
            'odin-swarm-zip-marker-${DateTime.now().microsecondsSinceEpoch}';
        final fileA = File(p.join(workDir.path, 'a.txt'))
          ..writeAsStringSync('$marker-a');
        final fileB = File(p.join(workDir.path, 'b.txt'))
          ..writeAsStringSync('$marker-b');
        final markerBytes = utf8.encode('$marker-a');

        File? capturedZip;
        Directory? capturedDir;
        var existedDuringInit = false;
        var serverId = 'K7QM3XPA';
        var initCalls = 0;
        var putCalls = 0;
        var deleteCalls = 0;

        addTearDown(() {
          if (capturedDir != null && capturedDir!.existsSync()) {
            capturedDir!.deleteSync(recursive: true);
          }
        });

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          final path = req.uri.path;
          final res = req.response;
          try {
            if (path == '/api/v3/uploads' && req.method == 'POST') {
              initCalls++;
              final body =
                  jsonDecode(await utf8.decodeStream(req))
                      as Map<String, dynamic>;
              final ctSize = body['ctSize'] as int;
              serverId = body['id'] as String? ?? serverId;

              for (final entity in Directory.systemTemp.listSync()) {
                if (entity is! Directory) continue;
                if (!p.basename(entity.path).startsWith('odin-')) continue;
                try {
                  for (final child in entity.listSync()) {
                    if (child is! File) continue;
                    final name = p.basename(child.path);
                    if (!name.startsWith('odin_upload_') ||
                        !name.endsWith('.zip')) {
                      continue;
                    }
                    if (ctLen(child.lengthSync()) != ctSize) continue;
                    final bytes = child.readAsBytesSync();
                    if (_containsBytes(bytes, markerBytes)) {
                      capturedZip = child;
                      capturedDir = entity;
                      existedDuringInit = true;
                      break;
                    }
                  }
                } on FileSystemException {
                  continue;
                }
                if (capturedZip != null) break;
              }

              res
                ..statusCode = 200
                ..headers.contentType = ContentType.json
                ..write(
                  jsonEncode(<String, Object>{
                    'id': serverId,
                    'ownerSecret': 'OWNERSECRET1234567890ABCDEFGHJKL',
                    'uploadToken': 'UPLOADTOKEN1234567890ABCDEFGHJKL',
                    'partSize': partSize,
                    'partCount': partCountFor(ctSize),
                  }),
                );
              await res.close();
              return;
            }

            if (path.startsWith('/api/v3/uploads/$serverId/parts/') &&
                req.method == 'PUT') {
              putCalls++;
              await req.drain<void>();
              res
                ..statusCode = 500
                ..headers.contentType = ContentType.json
                ..write(
                  jsonEncode(const <String, String>{'error': 'part failed'}),
                );
              await res.close();
              return;
            }

            if (path == '/api/v3/uploads/$serverId' && req.method == 'DELETE') {
              deleteCalls++;
              await req.drain<void>();
              res
                ..statusCode = 500
                ..headers.contentType = ContentType.json
                ..write(
                  jsonEncode(const <String, String>{'error': 'delete failed'}),
                );
              await res.close();
              return;
            }

            await req.drain<void>();
            res
              ..statusCode = 404
              ..headers.contentType = ContentType.json
              ..write(jsonEncode(const <String, String>{'error': 'not found'}));
            await res.close();
          } on Object {
            // Ignore closed client sockets.
          }
        });

        final err = StringBuffer();
        final exit = await runCli(
          <String>[
            '--no-tui',
            '--api-url',
            'http://127.0.0.1:${server.port}/',
            'upload',
            fileA.path,
            fileB.path,
            '--json',
          ],
          storage: _MemoryStorage(),
          out: StringBuffer(),
          err: err,
        );

        expect(exit, 1);
        expect(err.toString(), contains('part failed'));
        expect(initCalls, 1);
        // A 5xx part is retried (5 tries in all) before the upload gives up.
        expect(putCalls, 5);
        expect(deleteCalls, 1);
        // Multi-file uploads use a zero-copy virtual STORE ZIP, so no temp zip
        // file or private dir is written to systemTemp at all.
        expect(existedDuringInit, isFalse);
        expect(capturedZip, isNull);
        expect(capturedDir, isNull);
      },
    );

    test(
      'OdinTuiModel deletes temp zip and private dir when runUpload and abortUpload both fail',
      () async {
        final testRoot = Directory.systemTemp.createTempSync(
          'odin_swarm_tui_zip_',
        );
        addTearDown(() {
          if (testRoot.existsSync()) testRoot.deleteSync(recursive: true);
        });
        final fileA = File(p.join(testRoot.path, 'a.txt'))
          ..writeAsStringSync('alpha');
        final fileB = File(p.join(testRoot.path, 'b.txt'))
          ..writeAsStringSync('beta');
        final zipRoot = Directory(p.join(testRoot.path, 'zips'))..createSync();

        UploadJob? preparedJob;
        final repo = _FakeRepo();
        repo.onPrepareUpload = (paths) async {
          final src = await prepareSource(paths, tempDirectory: zipRoot);
          final ctSize = ctLen(src.size);
          final job = UploadJob(
            sourcePath: src.path,
            isTempZip: src.isTempZip,
            sourceSize: src.size,
            sourceMtimeMs: src.mtimeMs,
            secret: '7XK2QF9MPR4TW8ZDH3NV',
            salt: List<int>.filled(16, 1),
            expiryDays: 1,
            ctSize: ctSize,
            partCount: partCountFor(ctSize),
            manifest: src.manifest,
            fileSummary: src.summary,
          );
          preparedJob = job;
          return Success(job);
        };
        repo.onRunUpload = (_, {onProgress, cancelToken}) async =>
            const Failure(
              OdinFailure(OdinFailureReason.unknown, message: 'part boom'),
            );
        repo.onAbortUpload = (_, {cancelToken}) async => const Failure(
          OdinFailure(OdinFailureReason.unknown, message: 'delete boom'),
        );

        final done = Completer<Msg>();
        var model =
            OdinTuiModel.initial(
              repo: repo,
              linkBase: Uri.parse('https://odin.prismwalls.com/'),
              send: (msg) {
                if (!done.isCompleted) done.complete(msg);
              },
              storage: _MemoryStorage(),
              plainUi: true,
            ).copyWith(
              screen: TuiScreen.uploadConfirm,
              selectedInputs: <String>[fileA.path, fileB.path],
            );

        model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
        expect(model.screen, TuiScreen.uploadRunning);
        await done.future;

        expect(repo.abortCalls, 1);
        expect(preparedJob, isNotNull);
        expect(preparedJob!.isTempZip, isTrue);
        expect(File(preparedJob!.sourcePath).existsSync(), isFalse);
        expect(
          Directory(p.dirname(preparedJob!.sourcePath)).existsSync(),
          isFalse,
        );
      },
    );

    test(
      'OdinTuiModel deletes temp zip and private dir when cancelled during prepareUpload and abortUpload fails',
      () async {
        final testRoot = Directory.systemTemp.createTempSync(
          'odin_swarm_tui_cancel_zip_',
        );
        addTearDown(() {
          if (testRoot.existsSync()) testRoot.deleteSync(recursive: true);
        });
        final fileA = File(p.join(testRoot.path, 'a.txt'))
          ..writeAsStringSync('alpha');
        final fileB = File(p.join(testRoot.path, 'b.txt'))
          ..writeAsStringSync('beta');
        final zipRoot = Directory(p.join(testRoot.path, 'zips'))..createSync();

        final src = await prepareSource(<String>[
          fileA.path,
          fileB.path,
        ], tempDirectory: zipRoot);
        final ctSize = ctLen(src.size);
        final job = UploadJob(
          sourcePath: src.path,
          isTempZip: src.isTempZip,
          sourceSize: src.size,
          sourceMtimeMs: src.mtimeMs,
          secret: '7XK2QF9MPR4TW8ZDH3NV',
          salt: List<int>.filled(16, 1),
          expiryDays: 1,
          ctSize: ctSize,
          partCount: partCountFor(ctSize),
          manifest: src.manifest,
          fileSummary: src.summary,
        );
        expect(File(job.sourcePath).existsSync(), isTrue);

        final prepCompleter = Completer<Result<UploadJob, OdinFailure>>();
        final repo = _FakeRepo();
        repo.onPrepareUpload = (_) => prepCompleter.future;
        repo.onAbortUpload = (_, {cancelToken}) async => const Failure(
          OdinFailure(OdinFailureReason.cancelled, message: 'Shutdown'),
        );

        final done = Completer<Msg>();
        var model =
            OdinTuiModel.initial(
              repo: repo,
              linkBase: Uri.parse('https://odin.prismwalls.com/'),
              send: (msg) {
                if (!done.isCompleted) done.complete(msg);
              },
              storage: _MemoryStorage(),
              plainUi: true,
            ).copyWith(
              screen: TuiScreen.uploadConfirm,
              selectedInputs: <String>[fileA.path, fileB.path],
            );

        model = model.update(_key(KeyCode.enter)).$1 as OdinTuiModel;
        expect(model.screen, TuiScreen.uploadRunning);
        model = model.update(_key(KeyCode.escape)).$1 as OdinTuiModel;
        expect(model.screen, TuiScreen.menu);

        prepCompleter.complete(Success(job));
        await done.future;

        expect(repo.runUploadCalls, 0);
        expect(repo.abortCalls, 1);
        expect(File(job.sourcePath).existsSync(), isFalse);
        expect(Directory(p.dirname(job.sourcePath)).existsSync(), isFalse);
      },
    );
  });
}
