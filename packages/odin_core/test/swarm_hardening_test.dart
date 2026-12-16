import 'dart:io';

import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('ShareCode.parse accepts an upper-cased link', () {
    const id = 'K7QM3XPA';
    const secret = '7XK2QF9MPR4TW8ZDH3NV';
    final lower = ShareCode.parse('https://odin.prismwalls.com/d/$id#$secret');
    final upper = ShareCode.parse('HTTPS://ODIN.PRISMWALLS.COM/D/$id#$secret');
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
      await deleteTempZip(src.path);
      expect(Directory(p.dirname(src.path)).existsSync(), isFalse);
      expect(tmp.existsSync(), isTrue);

      // A zip from an older version sits next to other files: only it goes.
      final legacy = File(p.join(tmp.path, 'old.zip'))..writeAsStringSync('z');
      File(p.join(tmp.path, 'other')).writeAsStringSync('keep');
      await deleteTempZip(legacy.path);
      expect(legacy.existsSync(), isFalse);
      expect(File(p.join(tmp.path, 'other')).existsSync(), isTrue);
    },
  );
}
