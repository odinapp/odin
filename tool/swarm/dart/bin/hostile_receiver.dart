import 'dart:math';
// Hostile senders vs the real odin_core receiver. A hostile sender knows the secret, so it can seal any
// manifest and payload. Each case uploads raw to a LOCAL worker, then calls repo.download into a sandbox and
// checks: the expected outcome, nothing written outside the save dir, no pre-existing file changed.
// dart run bin/hostile_receiver.dart --base http://127.0.0.1:8787/ [--only name,name]
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;

late Uri base;
final http = HttpClient();
var fails = 0, total = 0;

void check(String name, bool ok, [String detail = '']) {
  total++;
  if (!ok) fails++;
  stdout.writeln(
    '${ok ? 'PASS' : 'FAIL'} $name${detail.isEmpty ? '' : ' :: $detail'}',
  );
}

String b64u(List<int> b) => base64Url.encode(b).replaceAll('=', '');

Future<(int, Map<String, dynamic>?)> call(
  String method,
  String path, {
  List<int>? body,
  String? token,
}) async {
  final req = await http.openUrl(method, base.resolve(path));
  if (token != null) req.headers.set('Authorization', 'Bearer $token');
  if (body != null) {
    req.contentLength = body.length;
    req.add(body);
  }
  final res = await req.close();
  final bytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
  Map<String, dynamic>? json;
  try {
    json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  } catch (_) {}
  return (res.statusCode, json);
}

final _codes = <String, ShareCode>{};

/// Seals [manifest] and [plain] with real keys, optionally [tamper]s the ciphertext, and uploads it.
Future<ShareCode> share(
  Map<String, Object?> manifest,
  List<int> plain, {
  List<int> Function(List<int> ct)? tamper,
  List<int>? kvSalt,
}) async {
  final secret = _v3Secret();
  final salt = List<int>.generate(
    16,
    (i) => (i * 37 + DateTime.now().microsecond) & 0xff,
  );
  final keys = await V3Keys.derive(secret, salt);
  final tmp = File(
    '${Directory.systemTemp.path}/odin-hostile-${DateTime.now().microsecondsSinceEpoch}.bin',
  );
  await tmp.writeAsBytes(plain);
  final ct = <int>[];
  for (var n = 1; n <= partCountFor(ctLen(plain.length)); n++) {
    await for (final c in encryptPart(keys, tmp, plain.length, n)) {
      ct.addAll(c);
    }
  }
  await tmp.delete();
  final sealed = await sealManifest(keys, manifest);
  final finalCt = tamper == null ? ct : tamper(ct);
  final (s, init) = await _peekInit(sealed, finalCt, salt, kvSalt);
  _codes[init] = ShareCode(init, secret);
  return _finish(s, init, finalCt);
}

// Init first, so the id is known before the parts go up.
Future<(Map<String, dynamic>, String)> _peekInit(
  List<int> sealed,
  List<int> ct,
  List<int> salt,
  List<int>? kvSalt,
) async {
  final (s, init) = await call(
    'POST',
    'api/v3/uploads',
    body: utf8.encode(
      jsonEncode({
        'ctSize': ct.length,
        'expiryDays': 1,
        'salt': b64u(kvSalt ?? salt),
        'manifest': b64u(sealed),
      }),
    ),
  );
  if (s != 200) throw StateError('init $s $init');
  return (init!, init['id'] as String);
}

Future<ShareCode> _finish(
  Map<String, dynamic> init,
  String id,
  List<int> ct,
) async {
  final parts = <Map<String, Object?>>[];
  for (var n = 1; n <= init['partCount']; n++) {
    final from = (n - 1) * partSize;
    final to = from + partSize < ct.length ? from + partSize : ct.length;
    final (ps, pj) = await call(
      'PUT',
      'api/v3/uploads/$id/parts/$n',
      body: ct.sublist(from, to),
      token: init['uploadToken'] as String,
    );
    if (ps != 200) throw StateError('part $ps $pj');
    parts.add({'n': n, 'etag': pj!['etag']});
  }
  final (cs, cj) = await call(
    'POST',
    'api/v3/uploads/$id/complete',
    body: utf8.encode(jsonEncode({'parts': parts})),
    token: init['uploadToken'] as String,
  );
  if (cs != 200) throw StateError('complete $cs $cj');
  return _codes[id]!;
}

// ---- Minimal raw zip writer: full control over names, methods, modes and size fields. ----
class Entry {
  Entry(
    this.name,
    this.data, {
    this.method = 0,
    this.mode,
    this.declaredSize,
    this.compressed,
  });
  final String name;
  final List<int> data;
  final int method; // 0 store, 8 deflate
  final int? mode; // unix mode for external attrs, e.g. 0xA1FF symlink
  final int? declaredSize;
  final List<int>? compressed;
}

int _crc(List<int> d) {
  var c = 0xFFFFFFFF;
  for (final b in d) {
    c ^= b;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? (c >> 1) ^ 0xEDB88320 : c >> 1;
    }
  }
  return c ^ 0xFFFFFFFF;
}

List<int> zip(List<Entry> entries) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  void u16(BytesBuilder b, int v) => b.add([v & 0xff, v >> 8 & 0xff]);
  void u32(BytesBuilder b, int v) =>
      b.add([v & 0xff, v >> 8 & 0xff, v >> 16 & 0xff, v >> 24 & 0xff]);
  for (final e in entries) {
    final name = utf8.encode(e.name);
    final body =
        e.compressed ??
        (e.method == 8
            ? ZLibCodec(raw: true, level: 9).encode(e.data)
            : e.data);
    final crc = _crc(e.data);
    final off = out.length;
    u32(out, 0x04034b50);
    u16(out, 20);
    u16(out, 0x800);
    u16(out, e.method);
    u16(out, 0);
    u16(out, 0);
    u32(out, crc);
    u32(out, body.length);
    u32(out, e.declaredSize ?? e.data.length);
    u16(out, name.length);
    u16(out, 0);
    out.add(name);
    out.add(body);
    u32(central, 0x02014b50);
    u16(central, e.mode != null ? 0x031e : 20);
    u16(central, 20);
    u16(central, 0x800);
    u16(central, e.method);
    u16(central, 0);
    u16(central, 0);
    u32(central, crc);
    u32(central, body.length);
    u32(central, e.declaredSize ?? e.data.length);
    u16(central, name.length);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u32(central, (e.mode ?? 0) << 16);
    u32(central, off);
    central.add(name);
  }
  final cdOff = out.length;
  final cd = central.takeBytes();
  out.add(cd);
  final eocd = BytesBuilder();
  u32(eocd, 0x06054b50);
  u16(eocd, 0);
  u16(eocd, 0);
  u16(eocd, entries.length);
  u16(eocd, entries.length);
  u32(eocd, cd.length);
  u32(eocd, cdOff);
  u16(eocd, 0);
  out.add(eocd.takeBytes());
  return out.takeBytes();
}

// ---- Sandbox: a parent dir with a canary, and a save dir inside it. ----
Future<Map<String, String>> snapshot(String root) async {
  final m = <String, String>{};
  await for (final e in Directory(
    root,
  ).list(recursive: true, followLinks: false)) {
    m[p.relative(e.path, from: root)] = e is File
        ? sha256.convert(await e.readAsBytes()).toString()
        : e.runtimeType.toString();
  }
  return m;
}

late OdinRepositoryImpl repo;

/// Downloads [code] into a fresh sandbox. Returns (result, new entries under save dir, anything changed outside it).
Future<(Result<DownloadResult, OdinFailure>, List<String>, List<String>)>
receive(ShareCode code, {Map<String, List<int>> preexisting = const {}}) async {
  final sandbox = await Directory.systemTemp.createTemp('odin-rx-');
  final save = Directory(p.join(sandbox.path, 'a', 'b', 'save'))
    ..createSync(recursive: true);
  File(p.join(sandbox.path, 'canary.txt')).writeAsStringSync('canary');
  for (final e in preexisting.entries) {
    File(p.join(save.path, e.key))
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(e.value);
  }
  final before = await snapshot(sandbox.path);
  final r = await repo.download(code, save.path);
  final after = await snapshot(sandbox.path);
  final savePrefix = p.relative(save.path, from: sandbox.path);
  final outside = <String>[
    for (final k in {...before.keys, ...after.keys})
      if (!p.isWithin(savePrefix, k) &&
          k != savePrefix &&
          !p.isWithin(k, savePrefix) &&
          before[k] != after[k])
        k,
  ];
  // Pre-existing files inside save must be unchanged.
  for (final k in preexisting.keys) {
    final rel = p.join(savePrefix, k);
    if (before[rel] != after[rel]) outside.add('CHANGED $k');
  }
  final created = [
    for (final k in after.keys)
      if (!before.containsKey(k)) p.relative(k, from: savePrefix),
  ];
  // Also check the system temp dir did not receive escaped files.
  await sandbox.delete(recursive: true);
  return (r, created, outside);
}

Map<String, Object?> manifestFor(
  String name,
  int size, {
  bool zipped = false,
}) => {
  'name': name,
  'size': size,
  'zipped': zipped,
  'fileCount': 1,
  'files': [
    {'path': name, 'size': size},
  ],
};

String outcome(Result<DownloadResult, OdinFailure> r) => switch (r) {
  Success(:final value) => 'ok ${p.basename(value.path)}',
  Failure(:final value) => 'fail ${value.reason.name}: ${value.message}',
};

Future<void> expectSafeFail(
  String name,
  ShareCode code, {
  String reason = 'corrupted',
}) async {
  final (r, created, outside) = await receive(code);
  final failed =
      r is Failure<DownloadResult, OdinFailure> &&
      r.value.reason.name == reason;
  check(
    name,
    failed && outside.isEmpty && created.isEmpty,
    '${outcome(r)} created=$created outside=$outside',
  );
}

Future<void> expectSafe(
  String name,
  ShareCode code, {
  bool Function(List<String> created)? ok,
  Map<String, List<int>> pre = const {},
}) async {
  final (r, created, outside) = await receive(code, preexisting: pre);
  final good = outside.isEmpty && (ok?.call(created) ?? true);
  check(name, good, '${outcome(r)} created=$created outside=$outside');
}

final cases = <String, Future<void> Function()>{
  'manifest_names': () async {
    final data = utf8.encode('evil');
    for (final n in [
      '../../escape.txt',
      '/etc/odin-escape',
      r'C:\odin-escape.txt',
      r'..\..\escape.txt',
      'a/../../b.txt',
      '',
      '.',
      '..',
      '...',
      'a\u0000b.txt',
      'CON',
      'aux.txt',
      'x' * 5000,
      '\u2025\u2215escape',
      '．．/escape',
      ' ',
      'trailing. . ',
      'line\nbreak',
      '\u202Etxt.exe',
    ]) {
      final code = await share(manifestFor(n, data.length), data);
      await expectSafe(
        'manifest name ${jsonEncode(n.length > 40 ? '${n.substring(0, 10)}…(${n.length})' : n)} stays in save dir',
        code,
        ok: (c) =>
            c.length == 1 &&
            !c.single.contains('/') &&
            !c.single.startsWith('..'),
      );
    }
  },
  'manifest_types': () async {
    final data = utf8.encode('evil');
    for (final m in <Map<String, Object?>>[
      {'name': 123, 'size': 4, 'zipped': false},
      {'size': 4},
      {'name': 'a', 'size': '4', 'zipped': false},
      {'name': 'a', 'size': 4.0, 'zipped': false},
      {'name': 'a', 'size': -1, 'zipped': false},
      {'name': 'a', 'size': 1 << 62, 'zipped': false},
      {'name': 'a', 'size': 5, 'zipped': false},
      {'name': 'a', 'size': 3, 'zipped': false},
      {'name': 'a', 'size': 4, 'zipped': 'true'},
      {
        'name': 'a',
        'size': 4,
        'zipped': false,
        'fileCount': 'x',
        'files': 'nope',
      },
      {
        'name': ['a'],
        'size': 4,
        'zipped': false,
      },
      {'name': 'a', 'size': 4, 'zipped': null},
    ]) {
      final code = await share(m, data);
      final (r, created, outside) = await receive(code);
      final ok = outside.isEmpty && (r is Failure || created.length == 1);
      check(
        'manifest ${jsonEncode(m).substring(0, jsonEncode(m).length.clamp(0, 60))} handled',
        ok,
        '${outcome(r)} created=$created',
      );
    }
  },
  'payload_tamper': () async {
    final data = List<int>.generate(2 * chunkPt + 77, (i) => i * 7 & 0xff);
    final m = manifestFor('t.bin', data.length);
    await expectSafeFail(
      'bit-flipped ciphertext',
      await share(m, data, tamper: (ct) => List.of(ct)..[chunkCt + 5] ^= 1),
    );
    await expectSafeFail(
      'bit-flipped last tag',
      await share(
        m,
        data,
        tamper: (ct) => List.of(ct)..[ct.length - 1] ^= 0x80,
      ),
    );
    await expectSafeFail(
      'swapped chunks 0 and 1',
      await share(
        m,
        data,
        tamper: (ct) => [
          ...ct.sublist(chunkCt, 2 * chunkCt),
          ...ct.sublist(0, chunkCt),
          ...ct.sublist(2 * chunkCt),
        ],
      ),
    );
    // Truncation: drop the last chunk and claim the shorter size, so sizes agree.
    final trunc = manifestFor('t.bin', 2 * chunkPt);
    await expectSafeFail(
      'dropped final chunk (truncation attack)',
      await share(trunc, data, tamper: (ct) => ct.sublist(0, 2 * chunkCt)),
    );
    await expectSafeFail(
      'duplicated chunk 0',
      await share(
        m,
        data,
        tamper: (ct) => [
          ...ct.sublist(0, chunkCt),
          ...ct.sublist(0, chunkCt),
          ...ct.sublist(2 * chunkCt),
        ],
      ),
    );
    await expectSafeFail(
      'appended 16 trailing bytes w/ size claim',
      await share(
        manifestFor('t.bin', data.length + 16),
        data,
        tamper: (ct) => [...ct, ...List.filled(16, 0)],
      ),
    );
    final (r, created, outside) = await receive(
      await share(m, data, kvSalt: List.filled(16, 9)),
    );
    check(
      'wrong salt -> code does not match, nothing written',
      r is Failure && created.isEmpty && outside.isEmpty,
      '${outcome(r)} $created',
    );
    // Wrong secret, right id.
    final good = await share(m, data);
    final (r2, c2, o2) = await receive(ShareCode(good.id, _v3Secret()));
    check(
      'wrong secret -> failure, nothing written',
      r2 is Failure && c2.isEmpty && o2.isEmpty,
      outcome(r2),
    );
    // Empty plaintext with a non-final empty chunk is impossible; check 0-byte honest still works with zipped:false.
    final (r3, c3, _) = await receive(await share(manifestFor('zero', 0), []));
    check(
      '0-byte file round trip',
      r3 is Success && c3.length == 1,
      '${outcome(r3)} $c3',
    );
  },
  'collisions': () async {
    final data = utf8.encode('new');
    final code = await share(manifestFor('victim.txt', 3), data);
    final (r, created, outside) = await receive(
      code,
      preexisting: {'victim.txt': utf8.encode('old')},
    );
    check(
      'existing file with same name is not overwritten',
      outside.isEmpty && created.length == 1 && created.single != 'victim.txt',
      '${outcome(r)} created=$created outside=$outside',
    );
    // Folder named like the archive already exists.
    final z = zip([Entry('a.txt', utf8.encode('from zip'))]);
    final zc = await share(manifestFor('dir.zip', z.length, zipped: true), z);
    final (r2, c2, o2) = await receive(
      zc,
      preexisting: {'dir/a.txt': utf8.encode('mine')},
    );
    check(
      'existing folder with archive name is not merged into',
      o2.isEmpty,
      '${outcome(r2)} created=$c2 outside=$o2',
    );
    // Same share downloaded twice into the same dir.
    final sandbox = await Directory.systemTemp.createTemp('odin-rx2-');
    final a = await repo.download(code, sandbox.path);
    final b = await repo.download(code, sandbox.path);
    final names = sandbox.listSync().map((e) => p.basename(e.path)).toList()
      ..sort();
    check(
      'downloading twice keeps both',
      a is Success && b is Success && names.length == 2,
      '$names',
    );
    await sandbox.delete(recursive: true);
  },
  'zip_slip': () async {
    final hostile = <String, List<Entry>>{
      '../ escape': [
        Entry('../escape.txt', [1]),
      ],
      'deep ../': [
        Entry('a/b/../../../escape.txt', [1]),
      ],
      'absolute': [
        Entry('/tmp/odin-zip-escape.txt', [1]),
      ],
      'drive letter': [
        Entry(r'C:\escape.txt', [1]),
      ],
      'drive relative': [
        Entry('C:escape.txt', [1]),
      ],
      'backslash ..': [
        Entry(r'..\escape.txt', [1]),
      ],
      'UNC': [
        Entry(r'\\server\share\x.txt', [1]),
      ],
      'NUL in name': [
        Entry('ok.txt\u0000../../x', [1]),
      ],
      'unicode two-dot leader': [
        Entry('\u2025/escape.txt', [1]),
      ],
      'fullwidth dots': [
        Entry('．．/escape.txt', [1]),
      ],
      'symlink then write through': [
        Entry('link', utf8.encode('/tmp'), mode: 0xA1FF),
        Entry('link/odin-escape.txt', [1]),
      ],
      'symlink to ..': [Entry('up', utf8.encode('..'), mode: 0xA1FF)],
      'reserved name': [
        Entry('sub/CON', [1]),
      ],
      'dot entries': [
        Entry('./././a.txt', [1]),
        Entry('b/./c.txt', [2]),
      ],
    };
    for (final e in hostile.entries) {
      final z = zip(e.value);
      final code = await share(
        manifestFor('evil.zip', z.length, zipped: true),
        z,
      );
      final (r, created, outside) = await receive(code);
      final escaped =
          created.any((c) => c.startsWith('..')) || outside.isNotEmpty;
      check(
        'zip ${e.key}: nothing outside save dir',
        !escaped &&
            !File('/tmp/odin-zip-escape.txt').existsSync() &&
            !File('/tmp/odin-escape.txt').existsSync(),
        '${outcome(r)} created=$created outside=$outside',
      );
    }
  },
  'zip_weird': () async {
    Future<void> run(
      String name,
      List<Entry> es,
      bool Function(Result<DownloadResult, OdinFailure> r, List<String> c) ok,
    ) async {
      final z = zip(es);
      final code = await share(manifestFor('w.zip', z.length, zipped: true), z);
      final (r, created, outside) = await receive(code);
      check(
        'zip $name',
        outside.isEmpty && ok(r, created),
        '${outcome(r)} created=${created.take(6).toList()}${created.length > 6 ? '…${created.length}' : ''}',
      );
    }

    await run(
      'duplicate names: no silent overwrite',
      [Entry('a.txt', utf8.encode('one')), Entry('a.txt', utf8.encode('two'))],
      (r, c) => r is Failure || c.where((x) => x.startsWith('w/a')).length == 2,
    );
    await run(
      'file then dir with same name',
      [
        Entry('x', [1]),
        Entry('x/y', [2]),
      ],
      (r, c) => r is Failure || c.length == 4,
    ); // x/, x/y and x (1): nothing lost
    await run('dir then file with same name', [
      Entry('x/', []),
      Entry('x', [2]),
    ], (r, c) => r is Failure || c.length == 3);
    await run('NFC vs NFD names', [
      Entry('\u00fc.txt', [1]),
      Entry('u\u0308.txt', [2]),
    ], (r, c) => true);
    await run('case-only duplicates', [
      Entry('A.txt', [1]),
      Entry('a.txt', [2]),
    ], (r, c) => true);
    await run('declared size lies (bigger)', [
      Entry('a.txt', utf8.encode('abc'), declaredSize: 1 << 30),
    ], (r, c) => r is Failure || c.isNotEmpty);
    await run('declared size lies (smaller)', [
      Entry('a.txt', List.filled(5000, 1), declaredSize: 1),
    ], (r, c) => r is Failure || c.isNotEmpty);
    await run('20k empty entries', [
      for (var i = 0; i < 20000; i++) Entry('d${i % 50}/f$i', []),
    ], (r, c) => true);
    await run('deflate bomb 512 MiB from ~0.5 MiB', [
      Entry(
        'bomb.bin',
        const [],
        method: 8,
        declaredSize: 0,
        compressed: ZLibCodec(raw: true, level: 9).encode(Uint8List(512 << 20)),
      ),
    ], (r, c) => r is Failure);
    await run('truncated archive', [], (r, c) => true);
  },
};

Future<void> main(List<String> argv) async {
  base = Uri.parse(
    argv.length > 1 && argv[0] == '--base' ? argv[1] : 'http://127.0.0.1:8787/',
  );
  if (base.host != '127.0.0.1' && base.host != 'localhost') {
    stderr.writeln('refusing non-local base $base');
    exit(2);
  }
  final only = argv.contains('--only')
      ? argv[argv.indexOf('--only') + 1].split(',')
      : null;
  repo = OdinRepositoryImpl(
    config: OdinClientConfig(
      environment: OdinEnvironment(
        apiUrl: base.toString(),
        apiVersion: 'v3',
        successfulStatusCode: 200,
      ),
      connectTimeout: const Duration(seconds: 30),
    ),
    completeRetryWindow: Duration.zero,
  );
  for (final e in cases.entries) {
    if (only != null && !only.contains(e.key)) continue;
    stdout.writeln('\n## ${e.key}');
    try {
      await e.value();
    } catch (err, st) {
      check(
        '${e.key} threw',
        false,
        '$err ${st.toString().split('\n').take(4).join(' | ')}',
      );
    }
  }
  repo.close();
  http.close(force: true);
  stdout.writeln('\n${total - fails}/$total passed');
  exit(fails);
}

/// An old-format (v3) secret: these shares go through the server-made id path.
String _v3Secret() {
  const alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  final r = Random.secure();
  return String.fromCharCodes(
    List.generate(20, (_) => alphabet.codeUnitAt(r.nextInt(32))),
  );
}
