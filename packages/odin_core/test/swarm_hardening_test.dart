import 'dart:io';

import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('ShareCode.parse accepts an upper-cased link', () async {
    const id = 'K7QM3XPA';
    const secret = '7XK2QF9MPR4TW8ZDH3NV';
    final lower = await ShareCode.parse(
      'https://odin.prismwalls.com/d/$id#$secret',
    );
    final upper = await ShareCode.parse(
      'HTTPS://ODIN.PRISMWALLS.COM/D/$id#$secret',
    );
    expect(upper, lower);
    expect(upper.id, id);
  });

  test('multi-file temp zip lives in a private 0700 directory', () async {
    final root = await Directory.systemTemp.createTemp('odin_swarm_test');
    addTearDown(() => root.delete(recursive: true));
    final a = File(p.join(root.path, 'a.txt'))..writeAsStringSync('a');
    final b = File(p.join(root.path, 'b.txt'))..writeAsStringSync('b');
    final tmp = Directory(p.join(root.path, 'tmp'));

    final src = await prepareSource([a.path, b.path], tempDirectory: tmp);

    final dir = File(src.path).parent;
    expect(dir.path, isNot(tmp.path));
    expect(p.dirname(dir.path), tmp.path);
    expect(dir.statSync().mode & 0x1ff, 0x1c0);
  }, skip: Platform.isWindows ? 'POSIX permissions' : false);

  test(
    'deleteTempZip removes the private folder, never a shared one',
    () async {
      final root = await Directory.systemTemp.createTemp('odin_swarm_test');
      addTearDown(() => root.delete(recursive: true));
      final a = File(p.join(root.path, 'a.txt'))..writeAsStringSync('a');
      final tmp = Directory(p.join(root.path, 'tmp'));
      final src = await prepareSource([a.path, a.path], tempDirectory: tmp);
      expect(
        p.basename(p.dirname(src.path)).startsWith(tempZipDirPrefix),
        isTrue,
      );
      await deleteTempZip(src.path);
      expect(File(src.path).existsSync(), isFalse);
      expect(Directory(p.dirname(src.path)).existsSync(), isFalse);
      expect(tmp.existsSync(), isTrue);

      // A legacy zip that is the ONLY file in an otherwise-empty temp root:
      // only the zip goes; the temp root directory must stay.
      final emptyRoot = Directory(p.join(root.path, 'empty_tmp'))..createSync();
      final loneLegacy = File(p.join(emptyRoot.path, 'odin_upload_legacy.zip'))
        ..writeAsStringSync('z');
      await deleteTempZip(loneLegacy.path);
      expect(loneLegacy.existsSync(), isFalse);
      expect(emptyRoot.existsSync(), isTrue);

      // A zip from an older version sits next to other files: only it goes.
      final legacy = File(p.join(tmp.path, 'old.zip'))..writeAsStringSync('z');
      File(p.join(tmp.path, 'other')).writeAsStringSync('keep');
      await deleteTempZip(legacy.path);
      expect(legacy.existsSync(), isFalse);
      expect(File(p.join(tmp.path, 'other')).existsSync(), isTrue);

      // A symlink named odin-upload-* must never be deleted as a directory.
      if (!Platform.isWindows) {
        final targetDir = Directory(p.join(root.path, 'real_target'))
          ..createSync();
        final linkDir = Link(p.join(root.path, '${tempZipDirPrefix}link'))
          ..createSync(targetDir.path);
        final zipInside = File(p.join(linkDir.path, 'odin_upload_x.zip'))
          ..writeAsStringSync('z');
        await deleteTempZip(zipInside.path);
        expect(zipInside.existsSync(), isFalse);
        expect(
          FileSystemEntity.typeSync(linkDir.path, followLinks: false),
          FileSystemEntityType.link,
        );
        expect(targetDir.existsSync(), isTrue);
      }
    },
  );

  test(
    'sweepTempZips removes old empty odin-upload-* subdirs and keeps fresh empty ones',
    () async {
      final root = await Directory.systemTemp.createTemp('odin_empty_sweep');
      addTearDown(() => root.delete(recursive: true));
      final sub = Directory(p.join(root.path, '${tempZipDirPrefix}empty'))
        ..createSync();

      // Fresh empty subdir stays.
      expect(await sweepTempZips(root, maxAge: const Duration(days: 2)), 0);
      expect(sub.existsSync(), isTrue);

      // Once older than maxAge (simulated via `now`), the empty subdir goes.
      expect(
        await sweepTempZips(
          root,
          maxAge: const Duration(days: 2),
          now: DateTime.now().add(const Duration(days: 3)),
        ),
        0,
      );
      expect(sub.existsSync(), isFalse);
    },
  );

  test('sweepTempZips cleans old temp zips and subdirs while protecting fresh, '
      'referenced, unrelated, and symlinked entries', () async {
    final root = await Directory.systemTemp.createTemp('odin_sweep_test');
    addTearDown(() => root.delete(recursive: true));
    final now = DateTime.now();
    final oldTime = now.subtract(const Duration(days: 5));
    final freshTime = now.subtract(const Duration(hours: 2));

    // 1. Old zip inside an odin-upload-* subdir -> both zip and subdir go.
    final oldSubdir = Directory(p.join(root.path, '${tempZipDirPrefix}old'))
      ..createSync();
    final oldSubZip = File(p.join(oldSubdir.path, 'odin_upload_1.zip'))
      ..writeAsStringSync('old')
      ..setLastModifiedSync(oldTime);

    // 2. Legacy top-level old odin_upload_*.zip -> deleted.
    final oldLegacy = File(p.join(root.path, 'odin_upload_legacy.zip'))
      ..writeAsStringSync('legacy')
      ..setLastModifiedSync(oldTime);

    // 3. Old zip referenced by an active/pending upload (canDelete == false)
    //    -> protected, and its odin-upload-* subdir stays.
    final refSubdir = Directory(p.join(root.path, '${tempZipDirPrefix}ref'))
      ..createSync();
    final refZip = File(p.join(refSubdir.path, 'odin_upload_ref.zip'))
      ..writeAsStringSync('keep')
      ..setLastModifiedSync(oldTime);

    // 4. Fresh zip inside an odin-upload-* subdir and fresh top-level zip
    //    -> both protected.
    final freshSubdir = Directory(p.join(root.path, '${tempZipDirPrefix}fresh'))
      ..createSync();
    final freshSubZip = File(p.join(freshSubdir.path, 'odin_upload_2.zip'))
      ..writeAsStringSync('fresh')
      ..setLastModifiedSync(freshTime);
    final freshTop = File(p.join(root.path, 'odin_upload_fresh.zip'))
      ..writeAsStringSync('fresh')
      ..setLastModifiedSync(freshTime);

    // 5. Unrelated directories (never descended into or deleted).
    final sysDir = Directory(p.join(root.path, 'com.apple.sys'))..createSync();
    final sysState = File(p.join(sysDir.path, 'state.db'))
      ..writeAsStringSync('sys')
      ..setLastModifiedSync(oldTime);
    final swarmDir = Directory(p.join(root.path, 'odin-swarm-0'))..createSync();
    final swarmZip = File(p.join(swarmDir.path, 'x.zip'))
      ..writeAsStringSync('swarm')
      ..setLastModifiedSync(oldTime);
    final swarmOdinZip = File(p.join(swarmDir.path, 'odin_upload_9.zip'))
      ..writeAsStringSync('swarm')
      ..setLastModifiedSync(oldTime);

    // 6. Symlinked odin-upload-* directory -> never followed or deleted.
    Directory? linkTarget;
    File? linkTargetZip;
    Link? symlinkSubdir;
    if (!Platform.isWindows) {
      linkTarget = Directory(p.join(root.path, 'external_target'))
        ..createSync();
      linkTargetZip = File(p.join(linkTarget.path, 'odin_upload_ext.zip'))
        ..writeAsStringSync('target')
        ..setLastModifiedSync(oldTime);
      symlinkSubdir = Link(p.join(root.path, '${tempZipDirPrefix}symlink'))
        ..createSync(linkTarget.path);
    }

    final deleted = await sweepTempZips(
      root,
      maxAge: const Duration(days: 2),
      canDelete: (f) => p.normalize(f.path) != p.normalize(refZip.path),
      now: now,
    );

    expect(deleted, 2);
    expect(oldSubZip.existsSync(), isFalse);
    expect(oldSubdir.existsSync(), isFalse);
    expect(oldLegacy.existsSync(), isFalse);

    expect(refZip.existsSync(), isTrue);
    expect(refSubdir.existsSync(), isTrue);
    expect(freshSubZip.existsSync(), isTrue);
    expect(freshSubdir.existsSync(), isTrue);
    expect(freshTop.existsSync(), isTrue);

    expect(sysState.existsSync(), isTrue);
    expect(swarmZip.existsSync(), isTrue);
    expect(swarmOdinZip.existsSync(), isTrue);

    if (!Platform.isWindows) {
      expect(
        FileSystemEntity.typeSync(symlinkSubdir!.path, followLinks: false),
        FileSystemEntityType.link,
      );
      expect(linkTargetZip!.existsSync(), isTrue);
    }
  });
}
