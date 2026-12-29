import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:odin/pages/download/received_page.dart';
import 'package:odin/services/received_files.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:shared_preferences/shared_preferences.dart';

const _storageKey = 'received_files_v1';

core.DownloadResult _download(
  String path, {
  bool extracted = false,
  int size = 2048,
  int fileCount = 1,
}) => core.DownloadResult(
  path: path,
  extracted: extracted,
  info: core.FileInfo(
    name: path.split(RegExp(r'[/\\]')).last,
    size: size,
    zipped: fileCount > 1,
    fileCount: fileCount,
    files: [core.FileEntry(path: 'item', size: size)],
    ctSize: size + 32,
    expiresAt: DateTime.utc(2026, 12, 20),
  ),
);

/// The shared list saves in real time, not the test's fake time.
Future<void> add(WidgetTester tester, core.DownloadResult r) =>
    tester.runAsync(() => ReceivedFiles.instance.add(r));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const limit = Timeout(Duration(seconds: 30));

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ReceivedFiles.instance = ReceivedFiles();
  });

  test('survives a reload', () async {
    final first = ReceivedFiles(baseDir: () async => null);
    await first.add(_download('/downloads/photo.jpg', size: 4096));

    final second = ReceivedFiles(baseDir: () async => null);
    await second.load();

    expect(second.value, hasLength(1));
    final entry = second.value.single;
    expect(entry.name, 'photo.jpg');
    expect(entry.path, '/downloads/photo.jpg');
    expect(entry.extracted, isFalse);
    expect(entry.size, 4096);
    expect(entry.fileCount, 1);
  });

  test('same path twice is one row and moves to the front', () async {
    final files = ReceivedFiles(baseDir: () async => null);
    await files.add(_download('/downloads/a.jpg', size: 100));
    await files.add(_download('/downloads/b.jpg', size: 200));
    await files.add(_download('/downloads/a.jpg', size: 300));

    expect(files.value.map((e) => e.path), [
      '/downloads/a.jpg',
      '/downloads/b.jpg',
    ]);
    expect(files.value.first.size, 300);
  });

  test('caps the list at 50 entries, newest first', () async {
    final files = ReceivedFiles(baseDir: () async => null);
    await Future.wait([
      for (var i = 0; i < 60; i++)
        files.add(_download('/downloads/file_$i.bin', size: i)),
    ]);

    expect(files.value, hasLength(50));
    expect(files.value.first.name, 'file_59.bin');
    expect(files.value.last.name, 'file_10.bin');
  });

  test('skips corrupted entries and tolerates bad stored JSON', () async {
    SharedPreferences.setMockInitialValues({
      _storageKey: jsonEncode([
        'not a map',
        {'name': 'broken.bin'},
        {
          'name': 'good.jpg',
          'path': '/downloads/good.jpg',
          'extracted': false,
          'size': 1024,
          'fileCount': 1,
          'at': DateTime.utc(2026, 12, 17, 10, 30).toIso8601String(),
        },
        {
          'name': 'bad-date.bin',
          'path': '/downloads/bad-date.bin',
          'extracted': false,
          'size': 1024,
          'fileCount': 1,
          'at': 'not-a-date',
        },
      ]),
    });

    final files = ReceivedFiles(baseDir: () async => null);
    await files.load();
    expect(files.value.map((e) => e.name), ['good.jpg']);

    SharedPreferences.setMockInitialValues({_storageKey: '{not valid json'});
    final broken = ReceivedFiles(baseDir: () async => null);
    await broken.load();
    expect(broken.value, isEmpty);
  });

  test('iOS path still resolves after the base directory changes', () async {
    const oldBase = '/var/mobile/Containers/Data/Application/OLD/Documents';
    const newBase = '/var/mobile/Containers/Data/Application/NEW/Documents';

    final before = ReceivedFiles(baseDir: () async => oldBase);
    await before.add(_download('$oldBase/Odin/holiday.mov', size: 8192));
    await before.add(_download('/outside/other.pdf', size: 512));

    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_storageKey)!;
    expect(raw, isNot(contains(oldBase)));
    expect(raw, contains('Odin/holiday.mov'));
    expect(raw, contains('/outside/other.pdf'));

    final after = ReceivedFiles(baseDir: () async => newBase);
    await after.load();

    final paths = after.value.map((e) => e.path).toSet();
    expect(paths, {'$newBase/Odin/holiday.mov', '/outside/other.pdf'});
  });

  test(
    'stored JSON contains no share words, link, code, or server id',
    () async {
      final files = ReceivedFiles(baseDir: () async => null);
      await files.add(_download('/downloads/photo.jpg'));

      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_storageKey)!;
      final decoded = jsonDecode(raw) as List<dynamic>;
      final map = decoded.single as Map<String, dynamic>;
      expect(map.keys.toSet(), {
        'name',
        'path',
        'extracted',
        'size',
        'fileCount',
        'at',
      });
      expect(raw, isNot(contains('tiger taco')));
      expect(raw, isNot(contains('/d/')));
      expect(raw, isNot(contains('code')));
      expect(raw, isNot(contains('link')));
      expect(raw, isNot(contains('"id"')));
    },
  );

  test('clear empties storage', () async {
    final files = ReceivedFiles(baseDir: () async => null);
    await files.add(_download('/downloads/a.jpg'));
    await files.clear();

    expect(files.value, isEmpty);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(_storageKey), isNull);

    final reloaded = ReceivedFiles(baseDir: () async => null);
    await reloaded.load();
    expect(reloaded.value, isEmpty);
  });

  testWidgets('shows a row, marks missing files, and Clear asks first', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844) * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);

    final tempDir = Directory.systemTemp.createTempSync('odin_received_test_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final existing = File('${tempDir.path}/beach.jpg')
      ..writeAsBytesSync([1, 2]);
    final missingPath = '${tempDir.path}/gone.pdf';

    await add(tester, _download(missingPath, size: 1024, fileCount: 1));
    await add(tester, _download(existing.path, size: 2048, fileCount: 1));

    await tester.pumpWidget(
      MaterialApp(theme: ThemeData.dark(), home: const ReceivedPage()),
    );
    await tester.pumpAndSettle();

    expect(find.text('beach.jpg'), findsOneWidget);
    expect(find.textContaining('2.0 KB · '), findsOneWidget);
    expect(find.text('gone.pdf'), findsOneWidget);
    expect(find.text('Moved or deleted'), findsOneWidget);

    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();

    expect(find.text('clear this list?'), findsOneWidget);
    expect(find.text("Your files aren't touched."), findsOneWidget);
    expect(ReceivedFiles.instance.value, hasLength(2));

    await tester.tap(find.text('Keep it'));
    await tester.pumpAndSettle();
    expect(ReceivedFiles.instance.value, hasLength(2));

    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clear the list'));
    await tester.pumpAndSettle();
    for (var i = 0; i < 50 && ReceivedFiles.instance.value.isNotEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(ReceivedFiles.instance.value, isEmpty);
    expect(find.text('nothing here yet'), findsOneWidget);
  }, timeout: limit);

  testWidgets('ReceivedPill is hidden when empty and shown with items', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: ReceivedPill())),
    );
    await tester.pumpAndSettle();
    expect(find.text('Received files'), findsNothing);

    ReceivedFiles.instance.value = [
      ReceivedFile(
        name: 'photo.jpg',
        path: '/downloads/photo.jpg',
        extracted: false,
        size: 2048,
        fileCount: 1,
        at: DateTime.utc(2026, 12, 17),
      ),
    ];
    await tester.pumpAndSettle();
    expect(find.text('Received files'), findsOneWidget);
  }, timeout: limit);

  testWidgets('fits small screen at 2x text scale without overflow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568) * 2;
    tester.view.devicePixelRatio = 2;
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);

    final tempDir = Directory.systemTemp.createTempSync('odin_received_fit_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final folder = Directory('${tempDir.path}/Very long holiday photos folder')
      ..createSync();
    await add(
      tester,
      _download(folder.path, extracted: true, size: 12 << 20, fileCount: 14),
    );

    await tester.pumpWidget(
      MaterialApp(theme: ThemeData.dark(), home: const ReceivedPage()),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(find.textContaining('14 files · '), 100);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }, timeout: limit);

  test('two quick changes do not lose data', () async {
    final files = ReceivedFiles(baseDir: () async => null);
    final a = _download('/downloads/a.jpg', size: 100);
    final b = _download('/downloads/b.jpg', size: 200);
    final c = _download('/downloads/c.jpg', size: 300);

    await Future.wait([files.add(a), files.add(b), files.add(c)]);
    await Future.wait([
      files.remove(files.value.firstWhere((e) => e.path == '/downloads/b.jpg')),
      files.add(_download('/downloads/d.jpg', size: 400)),
    ]);

    final reloaded = ReceivedFiles(baseDir: () async => null);
    await reloaded.load();
    expect(reloaded.value.map((e) => e.path), [
      '/downloads/d.jpg',
      '/downloads/c.jpg',
      '/downloads/a.jpg',
    ]);
  });

  testWidgets('clamps 3x text scale on small screen without overflow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568) * 2;
    tester.view.devicePixelRatio = 2;
    tester.platformDispatcher.textScaleFactorTestValue = 3.0;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);

    final tempDir = Directory.systemTemp.createTempSync('odin_received_3x_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final file = File('${tempDir.path}/vacation.jpg')..writeAsBytesSync([1]);
    await add(tester, _download(file.path, size: 2048));

    await tester.pumpWidget(
      MaterialApp(theme: ThemeData.dark(), home: const ReceivedPage()),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }, timeout: limit);
}
