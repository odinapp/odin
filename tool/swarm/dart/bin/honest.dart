// Honest swarm bots: real odin_core upload + download against a LOCAL worker, verified byte for byte.
// dart run bin/honest.dart --base http://127.0.0.1:8787/ --work /tmp/x [--shard 0/4] [--conc 8] [--plan full|smoke]
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;

const kib = 1024, mib = 1024 * 1024;

/// One upload: a list of (relative path, size). kind decides how the inputs are handed to prepareUpload.
class Job {
  Job(this.idx, this.kind, this.files, {this.expectFail = false});
  final int idx;
  final String kind; // single | multi | folder
  final List<(String, int)> files;
  final bool expectFail;
  int get bytes => files.fold(0, (a, f) => a + f.$2);
}

List<Job> buildPlan(String plan) {
  final jobs = <Job>[];
  var i = 0;
  void single(String name, int size, {bool fail = false}) =>
      jobs.add(Job(i++, 'single', [(name, size)], expectFail: fail));
  // Size boundaries: chunk = 1 MiB plaintext, part = 8 chunks.
  for (final s in [
    0,
    1,
    2,
    15,
    16,
    17,
    4095,
    4096,
    mib - 1,
    mib,
    mib + 1,
    2 * mib - 1,
    2 * mib,
    2 * mib + 1,
    8 * mib - 1,
    8 * mib,
    8 * mib + 1,
    16 * mib - 1,
    16 * mib,
    16 * mib + 1,
    24 * mib + 5,
  ]) {
    single('b_$s.bin', s);
  }
  final r = _Rng(42);
  if (plan == 'smoke') {
    jobs.add(
      Job(i++, 'folder', [
        for (var k = 0; k < 20; k++) ('d${k % 3}/f$k.txt', r.next(5000)),
      ]),
    );
    jobs.add(
      Job(i++, 'multi', [
        for (var k = 0; k < 5; k++) ('m$k.dat', r.next(3000)),
      ]),
    );
    return jobs;
  }
  // Tier edge: exactly 100 MiB plaintext fits, one more byte must be rejected at init.
  single('max.bin', 100 * mib);
  single('over.bin', 100 * mib + 1, fail: true);
  for (final s in [33 * mib + 7, 57 * mib]) {
    single('multi_part_$s.bin', s);
  }
  // Odd names (legal on Linux and macOS).
  for (final n in [
    'ünïcødé ✓.txt',
    '日本語のファイル.md',
    '🦀🔥.bin',
    ' leading space.txt',
    '.hidden',
    'a..b',
    'semi;colon\$&.txt',
    '${'L' * 200}.txt',
    'quote\'"`.txt',
    '<img src=x onerror=alert(1)>.html',
    'CON.txt',
    'tab\tname.txt',
    'new\nline.txt',
  ]) {
    single(n, r.next(2000));
  }
  // Many small singles.
  for (var k = 0; k < 1400; k++) {
    single('s$k.bin', r.next(k % 50 == 0 ? 3 * mib : 64 * kib));
  }
  // Multi-file uploads (several inputs -> one STORE zip).
  for (var k = 0; k < 260; k++) {
    final n = 2 + r.next(8);
    jobs.add(
      Job(i++, 'multi', [
        for (var j = 0; j < n; j++)
          ('m${k}_$j${j == 0 ? '.txt' : '.bin'}', r.next(40 * kib)),
      ]),
    );
  }
  // Folders with nesting and many entries.
  for (var k = 0; k < 75; k++) {
    final n = 40 + r.next(120);
    jobs.add(
      Job(i++, 'folder', [
        for (var j = 0; j < n; j++)
          (
            '${['', 'sub/', 'sub/deep/x/', 'ü/', 'a b/'][j % 5]}f$j.${j % 3 == 0 ? 'txt' : 'bin'}',
            r.next(16 * kib),
          ),
      ]),
    );
  }
  // One folder with a large file crossing part boundaries plus small ones, and empty files.
  jobs.add(
    Job(i++, 'folder', [
      ('big/one.bin', 9 * mib + 3),
      ('big/zero.bin', 0),
      ('z.txt', 1),
      ('empty/also0', 0),
    ]),
  );
  return jobs;
}

class _Rng {
  _Rng(this.s);
  int s;
  int next(int max) {
    s ^= (s << 13) & 0xFFFFFFFF;
    s ^= s >> 17;
    s ^= (s << 5) & 0xFFFFFFFF;
    return max <= 0 ? 0 : s % max;
  }
}

Future<void> writeRandom(File f, int size, int seed) async {
  await f.parent.create(recursive: true);
  final sink = f.openWrite();
  var x = seed * 2654435761 + 1 & 0xFFFFFFFF;
  if (x == 0) x = 1;
  var left = size;
  while (left > 0) {
    final n = left < mib ? left : mib;
    final buf = Uint32List((n + 3) ~/ 4);
    for (var k = 0; k < buf.length; k++) {
      x ^= (x << 13) & 0xFFFFFFFF;
      x ^= x >> 17;
      x ^= (x << 5) & 0xFFFFFFFF;
      buf[k] = x;
    }
    sink.add(buf.buffer.asUint8List(0, n));
    left -= n;
  }
  await sink.close();
}

Future<Map<String, String>> treeHashes(String root) async {
  final out = <String, String>{};
  final t = await FileSystemEntity.type(root);
  if (t == FileSystemEntityType.file) {
    out[p.basename(root)] = (await sha256.bind(File(root).openRead()).first)
        .toString();
    return out;
  }
  await for (final e in Directory(
    root,
  ).list(recursive: true, followLinks: false)) {
    if (e is File)
      out[p.relative(e.path, from: root)] =
          (await sha256.bind(e.openRead()).first).toString();
  }
  return out;
}

String diff(Map<String, String> a, Map<String, String> b) {
  final missing = a.keys.where((k) => !b.containsKey(k)).take(3).toList();
  final extra = b.keys.where((k) => !a.containsKey(k)).take(3).toList();
  final changed = a.keys
      .where((k) => b.containsKey(k) && a[k] != b[k])
      .take(3)
      .toList();
  return 'missing=$missing extra=$extra changed=$changed (want ${a.length} got ${b.length})';
}

Future<void> main(List<String> argv) async {
  final args = <String, String>{};
  for (var k = 0; k + 1 < argv.length; k += 2) {
    args[argv[k].replaceFirst('--', '')] = argv[k + 1];
  }
  final base = args['base'] ?? 'http://127.0.0.1:8787/';
  final host = Uri.parse(base).host;
  if (host != '127.0.0.1' && host != 'localhost') {
    stderr.writeln('refusing non-local base $base');
    exit(2);
  }
  final work = Directory(args['work'] ?? '/tmp/odin-swarm-honest');
  final shard = (args['shard'] ?? '0/1').split('/').map(int.parse).toList();
  final conc = int.parse(args['conc'] ?? '8');
  final plan = buildPlan(
    args['plan'] ?? 'full',
  ).where((j) => j.idx % shard[1] == shard[0]).toList();

  final repo = OdinRepositoryImpl(
    config: OdinClientConfig(
      environment: OdinEnvironment(
        apiUrl: base,
        apiVersion: 'v3',
        successfulStatusCode: 200,
      ),
      appVersion: 'odin-swarm',
      connectTimeout: const Duration(seconds: 30),
    ),
  );

  var files = 0, bytes = 0, ok = 0;
  final failures = <String>[];
  final renamed = <String>[];
  final t0 = DateTime.now();
  var next = 0;

  Future<void> runJob(Job job) async {
    final dir = Directory(p.join(work.path, 'j${job.idx}'));
    if (await dir.exists()) await dir.delete(recursive: true);
    final src = p.join(dir.path, 'src');
    final staged = job.kind == 'folder' ? p.join(src, 'folder${job.idx}') : src;
    for (final (k, f) in job.files.indexed) {
      await writeRandom(
        File(p.join(staged, f.$1)),
        f.$2,
        job.idx * 1000 + k + 1,
      );
    }
    final inputs = switch (job.kind) {
      'folder' => [staged],
      _ => [for (final f in job.files) p.join(src, f.$1)],
    };
    final prep = await repo.prepareUpload(
      inputs,
      tempDirectory: Directory(p.join(dir.path, 'tmp'))..createSync(),
    );
    final up = await switch (prep) {
      Success(:final value) => repo.runUpload(value),
      Failure(:final value) => Future.value(
        Failure<UploadResult, OdinFailure>(value),
      ),
    };
    switch (up) {
      case Failure(:final value):
        if (job.expectFail) {
          ok++;
        } else {
          failures.add('job ${job.idx} ${job.kind} upload failed: $value');
        }
        return;
      case Success(:final value):
        if (job.expectFail) {
          failures.add(
            'job ${job.idx} upload should have been rejected but got ${value.code.id}',
          );
          return;
        }
        final code = await ShareCode.parse(
          job.idx.isEven
              ? value.code.typed
              : 'http://127.0.0.1/d/${value.code.id}#${value.code.secret}',
        );
        final outDir = p.join(dir.path, 'out');
        await Directory(outDir).create();
        final dl = await repo.download(code, outDir);
        switch (dl) {
          case Failure(value: final f):
            failures.add('job ${job.idx} ${job.kind} download failed: $f');
          case Success(value: final d):
            final want = await treeHashes(
              job.kind == 'single' ? inputs.single : staged,
            );
            final got = await treeHashes(d.path);
            // A single file keeps its name; the extracted folder's own name is not compared.
            // The receiver sanitizes single-file names by design (control chars, <>:"|?*, CON, 200-byte cap),
            // so a single file is compared by content and a rename is only noted.
            final same = job.kind == 'single'
                ? got.length == 1 && got.values.single == want.values.single
                : want.length == got.length &&
                      want.entries.every((e) => got[e.key] == e.value);
            if (same &&
                job.kind == 'single' &&
                got.keys.single != want.keys.single) {
              renamed.add(
                '${jsonEncode(want.keys.single)} -> ${jsonEncode(got.keys.single)}',
              );
            }
            if (!same) {
              failures.add(
                'job ${job.idx} ${job.kind} MISMATCH at ${d.path}: ${diff(want, got)}',
              );
            } else {
              ok++;
              files += job.files.length;
              bytes += job.bytes;
            }
            final strays = (await Directory(
              outDir,
            ).list().toList()).map((e) => p.basename(e.path)).toList();
            if (strays.length != 1)
              failures.add(
                'job ${job.idx} unexpected entries in out dir: $strays',
              );
        }
        await dir.delete(recursive: true);
    }
  }

  Future<void> worker() async {
    while (next < plan.length) {
      final job = plan[next++];
      try {
        await runJob(job);
      } catch (e, st) {
        failures.add(
          'job ${job.idx} threw $e ${st.toString().split('\n').take(3).join(' | ')}',
        );
      }
    }
  }

  await Future.wait([for (var k = 0; k < conc; k++) worker()]);
  repo.close();
  final secs = DateTime.now().difference(t0).inMilliseconds / 1000;
  final report = {
    'shard': args['shard'] ?? '0/1',
    'jobs': plan.length,
    'ok': ok,
    'filesVerified': files,
    'bytesVerified': bytes,
    'seconds': secs,
    'renamedBySanitizer': renamed,
    'failures': failures,
  };
  stdout.writeln(jsonEncode(report));
  exit(failures.isEmpty ? 0 : 1);
}
