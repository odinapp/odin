// Resume-after-kill bot: SIGKILLs real odin_core uploads/downloads mid-flight (child processes), then resumes.
// cd tool/swarm/dart && fvm dart run bin/resume_bot.dart [--base http://127.0.0.1:8787/] [--work /tmp/x] [--reps 5]
// Internal modes (spawned by the parent): child-up <src> <state> <delayMs> | child-resume <state> | child-down <code> <dir>
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;

const mib = 1024 * 1024;
const fileSize = 40 * mib;
final rng = Random();

String base = 'http://127.0.0.1:8787/';

OdinRepositoryImpl newRepo() => OdinRepositoryImpl(
  config: OdinClientConfig(
    environment: OdinEnvironment(
      apiUrl: base,
      apiVersion: 'v3',
      successfulStatusCode: 200,
    ),
    appVersion: 'odin-swarm-resume',
    connectTimeout: const Duration(seconds: 30),
  ),
);

Future<String> sha(String path) async =>
    (await sha256.bind(File(path).openRead()).first).toString();

Future<void> writeRandom(File f, int size) async {
  await f.parent.create(recursive: true);
  final sink = f.openWrite();
  final r = Random.secure();
  for (var left = size; left > 0;) {
    final n = min(left, mib);
    final b = Uint8List(n);
    for (var i = 0; i < n; i += 4) {
      final v = r.nextInt(1 << 32);
      for (var k = 0; k < 4 && i + k < n; k++) {
        b[i + k] = (v >> (8 * k)) & 0xFF;
      }
    }
    sink.add(b);
    left -= n;
  }
  await sink.close();
}

void saveState(String path, UploadJob job) {
  File('$path.tmp').writeAsStringSync(jsonEncode(job.toJson()));
  File('$path.tmp').renameSync(path);
}

Map<String, dynamic>? readState(String path) {
  try {
    return jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
  } on Object {
    return null;
  }
}

// ---- children ----

Future<void> childUp(List<String> a) async {
  final repo = newRepo();
  final prep = await repo.prepareUpload([a[0]]);
  final job = (prep as Success<UploadJob, OdinFailure>).value;
  saveState(a[1], job);
  final delay = Duration(milliseconds: int.parse(a[2]));
  final res = await repo.runUpload(
    job,
    onJobUpdate: (j) async {
      saveState(a[1], j);
      await Future<void>.delayed(
        delay,
      ); // widens the kill window; the product code is untouched
    },
  );
  stdout.writeln(jsonEncode(_resultJson(res, job)));
  repo.close();
}

Future<void> childResume(List<String> a) async {
  final repo = newRepo();
  final job = UploadJob.fromJson(readState(a[0])!);
  final res = await repo.runUpload(job, onJobUpdate: (j) => saveState(a[0], j));
  stdout.writeln(jsonEncode(_resultJson(res, job)));
  repo.close();
}

Map<String, Object?> _resultJson(
  Result<UploadResult, OdinFailure> res,
  UploadJob job,
) => switch (res) {
  Success(:final value) => {
    'ok': true,
    'code': value.code.typed,
    'id': value.code.id,
    'jobId': job.id,
  },
  Failure(:final value) => {
    'ok': false,
    'reason': value.reason.name,
    'message': '$value',
    'jobId': job.id,
  },
};

Future<void> childDown(List<String> a) async {
  final repo = newRepo();
  final res = await repo.download(await ShareCode.parse(a[0]), a[1]);
  stdout.writeln(
    jsonEncode(switch (res) {
      Success(:final value) => {'ok': true, 'path': value.path},
      Failure(:final value) => {
        'ok': false,
        'reason': value.reason.name,
        'message': '$value',
      },
    }),
  );
  repo.close();
}

// ---- parent ----

int passes = 0, fails = 0, raced = 0;
final failLines = <String>[];
void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    passes++;
  } else {
    fails++;
    failLines.add('$name :: $detail');
  }
  stdout.writeln(
    '${ok ? 'PASS' : 'FAIL'} $name${detail.isEmpty ? '' : ' :: $detail'}',
  );
}

Future<Process> spawn(List<String> args) => Process.start(
  Platform.resolvedExecutable,
  [Platform.script.toFilePath(), ...args, '--base', base],
);

Future<Map<String, dynamic>> collect(Process c) async {
  final out = await utf8.decodeStream(c.stdout);
  final err = await utf8.decodeStream(c.stderr);
  await c.exitCode;
  final line = out
      .trim()
      .split('\n')
      .where((l) => l.startsWith('{'))
      .lastOrNull;
  if (line == null)
    return {
      'ok': false,
      'reason': 'noOutput',
      'message': 'stdout=$out stderr=${err.split('\n').take(4).join(' | ')}',
    };
  return jsonDecode(line) as Map<String, dynamic>;
}

/// Runs a child that uploads [src], and SIGKILLs it once the state file has >= [minEtags] etags.
/// Returns the state at kill time, or null if the child finished first (raced).
Future<Map<String, dynamic>?> uploadAndKill(
  String src,
  String state,
  int minEtags,
  int delayMs,
) async {
  for (final f in [state, '$state.tmp']) {
    if (File(f).existsSync()) File(f).deleteSync();
  }
  final c = await spawn(['child-up', src, state, '$delayMs']);
  c.stderr.drain<void>();
  var done = false;
  final out = utf8.decodeStream(c.stdout);
  unawaited(c.exitCode.then((_) => done = true));
  final deadline = DateTime.now().add(const Duration(seconds: 120));
  while (!done && DateTime.now().isBefore(deadline)) {
    final s = readState(state);
    if (s != null && (s['etags'] as Map).length >= minEtags) {
      c.kill(ProcessSignal.sigkill);
      await c.exitCode;
      await out;
      return readState(
        state,
      ); // may hold a later etag than the one that triggered the kill
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  await out;
  return null;
}

Future<void> upResume(
  Directory dir,
  int rep, {
  required bool modify,
  bool preserveMtime = false,
}) async {
  final tag =
      'up-resume#$rep${modify ? (preserveMtime ? '-sameMtimeEdit' : '-modified') : ''}';
  final src = File(p.join(dir.path, 'src.bin'));
  await writeRandom(src, fileSize);
  final state = p.join(dir.path, 'state.json');
  final minEtags = 2 + rng.nextInt(3); // 2..4 of 6
  Map<String, dynamic>? killed;
  for (var attempt = 0; attempt < 6 && killed == null; attempt++) {
    killed = await uploadAndKill(
      src.path,
      state,
      minEtags,
      150 + rng.nextInt(250),
    );
    if (killed != null &&
        (killed['etags'] as Map).length >= (killed['partCount'] as int)) {
      raced++;
      killed = null;
    }
  }
  if (killed == null)
    return check(tag, false, 'child always finished before the kill (harness)');
  final etagsAtKill = (killed['etags'] as Map).length;
  stdout.writeln(
    '  $tag killed with $etagsAtKill/${killed['partCount']} etags, id=${killed['id']}',
  );
  final oldHash = await sha(src.path);
  final oldSecret = killed['secret'];
  final repo = newRepo();
  try {
    if (modify) {
      final mtime = src.lastModifiedSync();
      if (preserveMtime) {
        // Same size, same mtime, different bytes in the first part (already uploaded).
        final raf = src.openSync(mode: FileMode.append);
        raf.setPositionSync(5);
        raf.writeByteSync(src.readAsBytesSync()[5] ^ 0xFF);
        raf.closeSync();
        src.setLastModifiedSync(mtime);
      } else {
        src.writeAsBytesSync([0x42], mode: FileMode.append);
      }
    }
    final r = await collect(await spawn(['child-resume', state]));
    if (!modify) {
      check('$tag resume completes', r['ok'] == true, '$r');
      if (r['ok'] != true) return;
      check(
        '$tag resumed the same upload id',
        r['id'] == killed['id'],
        'id ${r['id']} vs ${killed['id']}',
      );
      await verifyDownload(repo, r['code'] as String, oldHash, tag, dir);
      return;
    }
    if (preserveMtime) {
      // INFO only: size+mtime is the change detector, so a same-size same-mtime edit is undetectable by design.
      if (r['ok'] == true) {
        final got = await downloadHash(repo, r['code'] as String, dir);
        final newHash = await sha(src.path);
        stdout.writeln(
          'INFO $tag resume succeeded; share decrypts to ${got == newHash
              ? 'NEW bytes'
              : got == oldHash
              ? 'OLD bytes'
              : got == null
              ? 'FAILED download'
              : 'a MIX of old and new bytes'}',
        );
      } else {
        stdout.writeln('INFO $tag resume failed cleanly: ${r['reason']}');
      }
      return;
    }
    // Size changed: the client must refuse to reuse the old key and clean up the old upload.
    check(
      '$tag resume refuses changed source',
      r['ok'] == false && r['reason'] == 'sourceChanged',
      '$r',
    );
    final info = await repo.fetchInfo(
      ShareCode(
        killed['id'] as String,
        oldSecretAsCodeSecret(oldSecret as String),
      ),
    );
    check(
      '$tag old upload aborted on server',
      info is Failure,
      'fetchInfo on old id returned $info',
    );
    // The app would now start again: fresh prepare must use a new secret and decrypt to the NEW bytes.
    final prep = await repo.prepareUpload([src.path]);
    final job = (prep as Success<UploadJob, OdinFailure>).value;
    check('$tag new job has a new secret', job.secret != oldSecret);
    final up = await repo.runUpload(job);
    if (up is Success<UploadResult, OdinFailure>) {
      await verifyDownload(
        repo,
        up.value.code.typed,
        await sha(src.path),
        '$tag restart',
        dir,
      );
    } else {
      check('$tag restart upload', false, '$up');
    }
  } finally {
    repo.close();
  }
}

String oldSecretAsCodeSecret(String s) => s;

Future<String?> downloadHash(
  OdinRepositoryImpl repo,
  String code,
  Directory dir,
) async {
  final out = Directory(p.join(dir.path, 'dl${rng.nextInt(1 << 30)}'))
    ..createSync();
  final r = await repo.download(await ShareCode.parse(code), out.path);
  if (r is! Success<DownloadResult, OdinFailure>) return null;
  return sha(r.value.path);
}

Future<void> verifyDownload(
  OdinRepositoryImpl repo,
  String code,
  String wantHash,
  String tag,
  Directory dir,
) async {
  final got = await downloadHash(repo, code, dir);
  check(
    '$tag download matches bytes',
    got == wantHash,
    'got=$got want=$wantHash',
  );
}

Future<void> downResume(Directory dir, int rep) async {
  final tag = 'down-resume#$rep';
  final repo = newRepo();
  try {
    final src = File(p.join(dir.path, 'src.bin'));
    await writeRandom(src, fileSize);
    final want = await sha(src.path);
    final prep = await repo.prepareUpload([src.path]);
    final up = await repo.runUpload(
      (prep as Success<UploadJob, OdinFailure>).value,
    );
    if (up is! Success<UploadResult, OdinFailure>)
      return check('$tag setup upload', false, '$up');
    final code = up.value.code.typed;
    final thresholdMiB = 8.2 + rng.nextDouble() * 24;
    String? killedPart;
    int killedSize = 0;
    Directory? out;
    for (var attempt = 0; attempt < 8 && killedPart == null; attempt++) {
      out = Directory(p.join(dir.path, 'out$attempt'))..createSync();
      final c = await spawn(['child-down', code, out.path]);
      c.stderr.drain<void>();
      var done = false;
      final so = utf8.decodeStream(c.stdout);
      unawaited(c.exitCode.then((_) => done = true));
      while (!done) {
        final parts = out
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.odin-part'))
            .toList();
        if (parts.isNotEmpty) {
          final len = parts.first.lengthSync();
          if (len > thresholdMiB * mib) {
            c.kill(ProcessSignal.sigkill);
            await c.exitCode;
            killedPart = parts.first.path;
            killedSize = parts.first.lengthSync();
            break;
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await so;
      if (killedPart == null) raced++;
    }
    if (killedPart == null)
      return check(
        tag,
        false,
        'child always finished before the kill (harness)',
      );
    stdout.writeln(
      '  $tag killed at ${(killedSize / mib).toStringAsFixed(1)} MiB of $fileSize',
    );
    final r = await repo.download(await ShareCode.parse(code), out!.path);
    if (r is! Success<DownloadResult, OdinFailure>)
      return check('$tag resume completes', false, '$r');
    check('$tag bytes match', await sha(r.value.path) == want, r.value.path);
    final left = out.listSync().map((e) => p.basename(e.path)).toList();
    check(
      '$tag no .odin-part left, single output',
      left.length == 1 && !left.any((n) => n.endsWith('.odin-part')),
      '$left',
    );
  } finally {
    repo.close();
  }
}

Future<void> main(List<String> argv) async {
  final args = <String, String>{};
  final pos = <String>[];
  for (var k = 0; k < argv.length; k++) {
    if (argv[k].startsWith('--') && k + 1 < argv.length) {
      args[argv[k].substring(2)] = argv[++k];
    } else {
      pos.add(argv[k]);
    }
  }
  base = args['base'] ?? base;
  final host = Uri.parse(base).host;
  if (host != '127.0.0.1' && host != 'localhost') {
    stderr.writeln('refusing non-local base $base');
    exit(2);
  }
  if (pos.isNotEmpty) {
    switch (pos.first) {
      case 'child-up':
        return childUp(pos.sublist(1));
      case 'child-resume':
        return childResume(pos.sublist(1));
      case 'child-down':
        return childDown(pos.sublist(1));
    }
  }

  final work = Directory(
    args['work'] ?? p.join(Directory.systemTemp.path, 'odin-resume-bot'),
  );
  if (work.existsSync()) work.deleteSync(recursive: true);
  final reps = int.parse(args['reps'] ?? '5');
  final t0 = DateTime.now();
  Directory sub(String n) =>
      Directory(p.join(work.path, n))..createSync(recursive: true);

  await upResume(sub('b'), 0, modify: true);
  await upResume(sub('b2'), 0, modify: true, preserveMtime: true);
  for (var i = 0; i < reps; i++) {
    await upResume(sub('a$i'), i, modify: false);
    await downResume(sub('c$i'), i);
    work
        .listSync()
        .whereType<Directory>()
        .where((d) => p.basename(d.path).startsWith(RegExp('[ac]$i')))
        .forEach((d) => d.deleteSync(recursive: true));
  }
  stdout.writeln(
    jsonEncode({
      'passes': passes,
      'fails': fails,
      'racedKillRetries': raced,
      'seconds': DateTime.now().difference(t0).inSeconds,
      'failures': failLines,
    }),
  );
  exit(fails == 0 ? 0 : 1);
}
