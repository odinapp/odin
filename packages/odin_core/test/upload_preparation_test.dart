import 'dart:io';

import 'package:archive/archive.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('prepareSource', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('odin_prepare_test');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test('rejects more than $maxShareEntries files', () async {
      final dir = Directory(p.join(tempDir.path, 'many'))..createSync();
      for (var i = 0; i <= maxShareEntries; i++) {
        File(p.join(dir.path, 'f$i')).createSync();
      }
      await expectLater(
        prepareSource([dir.path], tempDirectory: tempDir),
        throwsA(isA<TooManyFilesException>()),
      );
      expect(
        tempDir.listSync().whereType<Directory>().where(
          (d) => p.basename(d.path).startsWith(tempZipDirPrefix),
        ),
        isEmpty,
      );
    });

    test('exactly $maxShareEntries files is allowed', () async {
      final dir = Directory(p.join(tempDir.path, 'cap'))..createSync();
      for (var i = 0; i < maxShareEntries; i++) {
        File(p.join(dir.path, 'f$i')).createSync();
      }
      final src = await prepareSource([dir.path], tempDirectory: tempDir);
      expect(src.manifest['fileCount'], maxShareEntries);
    });

    test('uses a single file in place', () async {
      final file = File(p.join(tempDir.path, 'a.txt'))..writeAsStringSync('ab');

      final src = await prepareSource([file.path]);

      expect(src.path, file.path);
      expect(src.isTempZip, isFalse);
      expect(src.manifest, {
        'name': 'a.txt',
        'size': 2,
        'zipped': false,
        'fileCount': 1,
        'files': [
          {'path': 'a.txt', 'size': 2},
        ],
      });
    });

    test('zips a lone folder with STORE, relative to the folder', () async {
      final root = Directory(p.join(tempDir.path, 'folder'));
      File(p.join(root.path, 'nested', 'file.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('hello hello hello hello');

      final src = await prepareSource([root.path], tempDirectory: tempDir);

      expect(src.isTempZip, isTrue);
      final archive = ZipDecoder().decodeBytes(
        File(src.path).readAsBytesSync(),
      );
      final entry = archive.files.single;
      expect(entry.name, 'nested/file.txt');
      expect(entry.compression, CompressionType.none);
      expect(String.fromCharCodes(entry.content), 'hello hello hello hello');
      expect(src.manifest['name'], 'folder.zip');
      expect(src.manifest['size'], File(src.path).lengthSync());
      expect(src.manifest['zipped'], isTrue);
      expect(src.manifest['files'], [
        {'path': 'nested/file.txt', 'size': 23},
      ]);
    });

    test('zips several files into Odin files.zip', () async {
      final a = File(p.join(tempDir.path, 'top.txt'))..writeAsStringSync('t');
      final b = File(p.join(tempDir.path, 'two.txt'))..writeAsStringSync('tw');

      final src = await prepareSource([a.path, b.path], tempDirectory: tempDir);

      final archive = ZipDecoder().decodeBytes(
        File(src.path).readAsBytesSync(),
      );
      expect(archive.files.map((f) => f.name), ['top.txt', 'two.txt']);
      expect(src.manifest['name'], 'Odin files.zip');
      expect(src.manifest['fileCount'], 2);
      expect(src.summary, '2 files');
    });

    test('a missing path throws', () async {
      expect(
        () => prepareSource([p.join(tempDir.path, 'nope')]),
        throwsA(isA<FileSystemException>()),
      );
    });

    test(
      'deduplicates duplicate file and folder basenames across inputs',
      () async {
        final f1 = File(p.join(tempDir.path, 'a', 'photo.jpg'))
          ..createSync(recursive: true)
          ..writeAsStringSync('first');
        final f2 = File(p.join(tempDir.path, 'b', 'photo.jpg'))
          ..createSync(recursive: true)
          ..writeAsStringSync('second');

        final filesSrc = await prepareSource([
          f1.path,
          f2.path,
        ], tempDirectory: tempDir);
        final filesArchive = ZipDecoder().decodeBytes(
          File(filesSrc.path).readAsBytesSync(),
        );
        expect(filesArchive.files.map((f) => f.name), [
          'photo.jpg',
          'photo (1).jpg',
        ]);
        expect(String.fromCharCodes(filesArchive.files[0].content), 'first');
        expect(String.fromCharCodes(filesArchive.files[1].content), 'second');

        final d1 = Directory(p.join(tempDir.path, 'x', 'docs'));
        final d2 = Directory(p.join(tempDir.path, 'y', 'docs'));
        File(p.join(d1.path, 'note.txt'))
          ..createSync(recursive: true)
          ..writeAsStringSync('from-x');
        File(p.join(d2.path, 'note.txt'))
          ..createSync(recursive: true)
          ..writeAsStringSync('from-y');

        final dirsSrc = await prepareSource([
          d1.path,
          d2.path,
        ], tempDirectory: tempDir);
        final dirsArchive = ZipDecoder().decodeBytes(
          File(dirsSrc.path).readAsBytesSync(),
        );
        expect(dirsArchive.files.map((f) => f.name), [
          'docs/note.txt',
          'docs (1)/note.txt',
        ]);
        expect(String.fromCharCodes(dirsArchive.files[0].content), 'from-x');
        expect(String.fromCharCodes(dirsArchive.files[1].content), 'from-y');
      },
    );

    test('prepareSource(["."]) resolves folder name instead of .zip', () async {
      final work = Directory(p.join(tempDir.path, 'my_project'))..createSync();
      File(p.join(work.path, 'a.txt')).writeAsStringSync('hi');
      final zipOut = Directory(p.join(tempDir.path, 'zips'))..createSync();

      final prev = Directory.current;
      Directory.current = work;
      try {
        final src = await prepareSource(['.'], tempDirectory: zipOut);
        expect(src.manifest['name'], 'my_project.zip');
        expect(src.manifest['name'], isNot('.zip'));
        expect(src.summary, 'my_project');
      } finally {
        Directory.current = prev;
      }
    });

    test('symlinks inside a directory are not followed', () async {
      final outside = File(p.join(tempDir.path, 'secret.txt'))
        ..writeAsStringSync('secret');
      final folder = Directory(p.join(tempDir.path, 'folder'))..createSync();
      File(p.join(folder.path, 'real.txt')).writeAsStringSync('ok');
      Link(p.join(folder.path, 'escape.txt')).createSync(outside.path);
      Link(p.join(folder.path, 'loop')).createSync(folder.path);

      final src = await prepareSource([folder.path], tempDirectory: tempDir);
      final archive = ZipDecoder().decodeBytes(
        File(src.path).readAsBytesSync(),
      );
      expect(archive.files.map((f) => f.name), ['real.txt']);
      expect(src.manifest['fileCount'], 1);
    });

    test(
      'error during zip creation closes handle and deletes partial zip',
      () async {
        final okFile = File(p.join(tempDir.path, 'ok.txt'))
          ..writeAsStringSync('ok');
        final locked = File(p.join(tempDir.path, 'locked.txt'))
          ..writeAsStringSync('nope');
        final zipOut = Directory(p.join(tempDir.path, 'zip_out'))..createSync();

        Process.runSync('chmod', ['000', locked.path]);
        addTearDown(() => Process.runSync('chmod', ['644', locked.path]));

        // Skip only if running as root where chmod 000 remains readable.
        var readable = false;
        try {
          locked.readAsBytesSync();
          readable = true;
        } on FileSystemException {
          readable = false;
        }
        if (readable) return;

        await expectLater(
          () =>
              prepareSource([okFile.path, locked.path], tempDirectory: zipOut),
          throwsA(isA<FileSystemException>()),
        );
        expect(zipOut.listSync(), isEmpty);
      },
      onPlatform: const {'windows': Skip('POSIX chmod permissions test')},
    );

    test('captures single-file size and mtimeMs consistently', () async {
      final file = File(p.join(tempDir.path, 'snap.bin'))
        ..writeAsBytesSync([1, 2, 3, 4]);
      final stat = file.statSync();

      final src = await prepareSource([file.path]);
      expect(src.size, 4);
      expect(src.manifest['size'], src.size);
      expect(src.mtimeMs, stat.modified.millisecondsSinceEpoch);
    });
  });

  group('prepareVirtualSource', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('odin_vprepare_test');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test('uses a single file in place with virtualZip == null', () async {
      final file = File(p.join(tempDir.path, 'a.txt'))..writeAsStringSync('ab');
      final stat = file.statSync();

      final src = await prepareVirtualSource([file.path]);

      expect(src.path, file.path);
      expect(src.virtualZip, isNull);
      expect(src.size, 2);
      expect(src.mtimeMs, stat.modified.millisecondsSinceEpoch);
      expect(src.summary, 'a.txt');
      expect(src.manifest, {
        'name': 'a.txt',
        'size': 2,
        'zipped': false,
        'fileCount': 1,
        'files': [
          {'path': 'a.txt', 'size': 2},
        ],
      });
    });

    test(
      'builds virtual STORE ZIP for a folder with zero temp files',
      () async {
        final root = Directory(p.join(tempDir.path, 'folder'));
        File(p.join(root.path, 'nested', 'file.txt'))
          ..createSync(recursive: true)
          ..writeAsStringSync('hello hello hello hello');

        final src = await prepareVirtualSource([root.path]);

        expect(src.path, isEmpty);
        expect(src.virtualZip, isNotNull);
        final layout = src.virtualZip!;
        expect(src.size, layout.totalSize);
        expect(src.mtimeMs, 0);
        expect(src.summary, 'folder');
        expect(src.manifest['name'], 'folder.zip');
        expect(src.manifest['size'], layout.totalSize);
        expect(src.manifest['zipped'], isTrue);
        expect(src.manifest['fileCount'], 1);
        expect(src.manifest['files'], [
          {'path': 'nested/file.txt', 'size': 23},
        ]);

        final reader = layout.openReader();
        try {
          final zipBytes = await reader.readRange(0, layout.totalSize);
          final archive = ZipDecoder().decodeBytes(zipBytes);
          final entry = archive.files.single;
          expect(entry.name, 'nested/file.txt');
          expect(entry.compression, CompressionType.none);
          expect(
            String.fromCharCodes(entry.content),
            'hello hello hello hello',
          );
        } finally {
          await reader.close();
        }
      },
    );

    test('deduplicates inputs and ignores symlinks inside folder', () async {
      final outside = File(p.join(tempDir.path, 'secret.txt'))
        ..writeAsStringSync('secret');
      final d1 = Directory(p.join(tempDir.path, 'x', 'docs'));
      final d2 = Directory(p.join(tempDir.path, 'y', 'docs'));
      File(p.join(d1.path, 'note.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('from-x');
      Link(p.join(d1.path, 'escape.txt')).createSync(outside.path);
      File(p.join(d2.path, 'note.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('from-y');

      final pool = CryptoPool(workers: 2);
      try {
        final src = await prepareVirtualSource([d1.path, d2.path], pool: pool);
        expect(src.manifest['name'], 'Odin files.zip');
        expect(src.manifest['fileCount'], 2);
        expect(src.summary, '2 files');
        expect(src.virtualZip!.entries.map((e) => e.archiveName), [
          'docs/note.txt',
          'docs (1)/note.txt',
        ]);
      } finally {
        await pool.close();
      }
    });

    test(
      'enforces EmptyFolderException, TooManyFilesException, and CancelToken',
      () async {
        final emptyDir = Directory(p.join(tempDir.path, 'empty'))..createSync();
        await expectLater(
          prepareVirtualSource([emptyDir.path]),
          throwsA(isA<EmptyFolderException>()),
        );

        final manyDir = Directory(p.join(tempDir.path, 'many'))..createSync();
        for (var i = 0; i <= maxShareEntries; i++) {
          File(p.join(manyDir.path, 'f$i')).createSync();
        }
        await expectLater(
          prepareVirtualSource([manyDir.path]),
          throwsA(isA<TooManyFilesException>()),
        );

        final f1 = File(p.join(tempDir.path, 'c1.txt'))..writeAsStringSync('1');
        final f2 = File(p.join(tempDir.path, 'c2.txt'))..writeAsStringSync('2');
        final token = CancelToken()..cancel('stopped');
        await expectLater(
          prepareVirtualSource([f1.path, f2.path], cancelToken: token),
          throwsA(isA<Object>()),
        );
      },
    );
  });
}
