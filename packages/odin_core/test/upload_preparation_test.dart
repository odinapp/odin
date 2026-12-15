import 'dart:io';

import 'package:archive/archive.dart';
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

    test('zips several files into files.zip', () async {
      final a = File(p.join(tempDir.path, 'top.txt'))..writeAsStringSync('t');
      final b = File(p.join(tempDir.path, 'two.txt'))..writeAsStringSync('tw');

      final src = await prepareSource([a.path, b.path], tempDirectory: tempDir);

      final archive = ZipDecoder().decodeBytes(
        File(src.path).readAsBytesSync(),
      );
      expect(archive.files.map((f) => f.name), ['top.txt', 'two.txt']);
      expect(src.manifest['name'], 'files.zip');
      expect(src.manifest['fileCount'], 2);
      expect(src.summary, '2 files');
    });

    test('a missing path throws', () async {
      expect(
        () => prepareSource([p.join(tempDir.path, 'nope')]),
        throwsA(isA<FileSystemException>()),
      );
    });
  });
}
