import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:odin_core/odin_core.dart';
import 'package:test/test.dart';

const secret = '7XK2QF9MPR4TW8ZDH3NV';
final salt = List<int>.generate(16, (i) => i);
const sizes = [0, 1, 1048576, 1048577, 8388613];
const manifestJson =
    '{"name":"hello.txt","size":5,"zipped":false,"fileCount":1,'
    '"files":[{"path":"hello.txt","size":5}]}';

/// The same with the optional name and note, in more than one script.
const manifestWithSenderJson =
    '{"name":"hello.txt","size":5,"zipped":false,"fileCount":1,'
    '"files":[{"path":"hello.txt","size":5}],'
    '"from":"Zoë 🦉","note":"नमस्ते, here you go.\\nSee you Friday!"}';
const parseInputs = [
  'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV',
  'k7qm3xpa-7xk2-qf9m-pr4t-w8zd-h3nv',
  'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NO',
  'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NI',
  'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NL',
  'https://odin.prismwalls.com/d/K7QM3XPA#7XK2QF9MPR4TW8ZDH3NV',
  'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3N',
  'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV0',
  'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NU',
  'acid acorn acre acts afar',
  ' Acid, ACORN. acre  acts-afar ',
  'acid acorrn acre acts afra',
  'https://odin.prismwalls.com/d/#acid-acorn-acre-acts-afar',
  'https://odin.prismwalls.com/d/#acid-acorn-acre-acts-afar see you there',
  'acid acorn acre acts',
  'acid acorn acre acts afar acid',
  'acid acorn acre acts qqqqq',
  'https://odin.prismwalls.com/d/#',
  // An all-letter v3 code is still a v3 code, not six words.
  'ABCDEFGH-JKMN-PQRS-TVWX-YZAB-CDEF',
  'abcdefghjkmnpqrstvwxyzabcdef',
  // 28 letters, but five words with a slip each: words win.
  'acorrn agentt agille alarm alias',
  // Only ASCII letters are letters: Dart and JavaScript lowercase U+0130 differently.
  'ac\u0130d acorn acre acts afar',
  // Numbered lists and whole messages: the five words are picked out.
  '1 acid 2 acorn 3 acre 4 acts 5 afar',
  '1. Acid\n2. Acorn\n3. Acre\n4. Acts\n5. Afar',
  '1acid 2acorn 3acre 4acts 5afar',
  '1 acid 2 acorrn 3 acre 4 acts 5 afra',
  'The code is acid acorn acre acts afar. Enjoy!',
  'Here are the 5 words: acid acorn acre acts afar (ends in 24 hours)',
  '1 acid 2 acorn 3 acre 4 acts',
  '1 acid 2 acorn 3 acre 4 acts 5 qqqqq',
  // "send" is a code word too, so which five are meant is a guess.
  'send acid acorn acre acts afar',
  // An old code read out one symbol at a time.
  'K 7 Q M 3 X P A 7 X K 2 Q F 9 M P R 4 T W 8 Z D H 3 N V',
];
const wordsSecret = 'acid-acorn-acre-acts-afar';
final vectorFile = File('test/vectors/v3.json');

Uint8List plaintext(int n) =>
    Uint8List.fromList([for (var j = 0; j < n; j++) j % 251]);

String hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

late Directory tmp;

Future<File> source(int n) async {
  final f = File('${tmp.path}/src-$n');
  await f.writeAsBytes(plaintext(n));
  return f;
}

Future<List<Uint8List>> encryptParts(V3Keys k, File f, int n) async => [
  for (var p = 1; p <= partCountFor(ctLen(n)); p++)
    await _collect(encryptPart(k, f, n, p)),
];

Future<Uint8List> encryptAll(V3Keys k, int n) async {
  final b = BytesBuilder();
  for (final p in await encryptParts(k, await source(n), n)) {
    b.add(p);
  }
  return b.takeBytes();
}

Future<Uint8List> _collect(Stream<List<int>> s) async {
  final b = BytesBuilder();
  await for (final c in s) {
    b.add(c);
  }
  return b.takeBytes();
}

Stream<List<int>> pieces(List<int> bytes, [int size = 65537]) async* {
  for (var i = 0; i < bytes.length; i += size) {
    yield bytes.sublist(i, i + size > bytes.length ? bytes.length : i + size);
  }
}

Future<Uint8List> decrypt(
  V3Keys k,
  List<int> ct,
  int plainSize, {
  int? ctSize,
  int startChunk = 0,
}) => _collect(
  decryptPayload(
    k,
    pieces(ct),
    ctSize: ctSize ?? ctLen(plainSize),
    plainSize: plainSize,
    startChunk: startChunk,
  ),
);

Future<Map<String, Object?>> buildVectors() async {
  final k = await V3Keys.derive(secret, salt);
  final wk = await V3Keys.derive(wordsSecret, salt);
  final manifest = jsonDecode(manifestJson) as Map<String, Object?>;
  final payloads = <Map<String, Object?>>[];
  for (final n in sizes) {
    final ct = await encryptAll(k, n);
    payloads.add({
      'size': n,
      'ctLen': ctLen(n),
      'partCount': partCountFor(ctLen(n)),
      'sha256': hex((await Sha256().hash(ct)).bytes),
      'firstTag': hex(ct.sublist(_firstChunkEnd(n) - 16, _firstChunkEnd(n))),
      'lastTag': hex(ct.sublist(ct.length - 16)),
      if (n <= 1) 'ctHex': hex(ct),
    });
  }
  final parse = <Map<String, Object?>>[];
  for (final input in parseInputs) {
    try {
      final c = await ShareCode.parse(input);
      parse.add({'input': input, 'id': c.id, 'secret': c.secret});
    } on FormatException {
      parse.add({'input': input, 'error': true});
    }
  }
  return {
    'plaintext': 'byte j is j % 251',
    'constants': {
      'chunkPt': chunkPt,
      'chunkCt': chunkCt,
      'partChunks': partChunks,
      'partSize': partSize,
      'manifestCtMax': manifestCtMax,
    },
    'secret': secret,
    'salt': hex(salt),
    'manifestKey': hex(k.manifest.bytes),
    'payloadKey': hex(k.payload.bytes),
    'manifest': {
      'json': manifestJson,
      'sealed': hex(await sealManifest(k, manifest)),
    },
    'manifestWithSender': {
      'json': manifestWithSenderJson,
      'sealed': hex(
        await sealManifest(
          k,
          jsonDecode(manifestWithSenderJson) as Map<String, Object?>,
        ),
      ),
    },
    'payloads': payloads,
    'parse': parse,
    'words': {
      'listSha256': hex(
        (await Sha256().hash(utf8.encode(shareWords.join('\n')))).bytes,
      ),
      'count': shareWords.length,
      'secret': wordsSecret,
      'root': hex(await wordsRoot(wordsSecret)),
      'id': await ShareCode.wordsIdFor(wordsSecret),
      'manifestKey': hex(wk.manifest.bytes),
      'payloadKey': hex(wk.payload.bytes),
    },
  };
}

int _firstChunkEnd(int n) => n < chunkPt ? ctLen(n) : chunkCt;

void main() {
  late V3Keys keys;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('odin_v3_test');
    keys = await V3Keys.derive(secret, salt);
  });
  tearDownAll(() => tmp.delete(recursive: true));

  test('vectors match test/vectors/v3.json', () async {
    final encoder = const JsonEncoder.withIndent('  ');
    final actual = '${encoder.convert(await buildVectors())}\n';
    if (Platform.environment['ODIN_WRITE_VECTORS'] == '1') {
      await vectorFile.parent.create(recursive: true);
      await vectorFile.writeAsString(actual);
    }
    expect(actual, await vectorFile.readAsString());
  });

  test('ctLen and partCountFor', () {
    expect(ctLen(0), 16);
    expect(ctLen(chunkPt), chunkCt);
    expect(ctLen(chunkPt + 1), chunkCt + 17);
    expect(partCountFor(ctLen(5 << 30)), 640);
    expect(partCountFor(ctLen(100 << 20)), 13);
  });

  for (final n in [...sizes, 2 * chunkPt + 5, 16 * chunkPt]) {
    test('round trip at $n bytes through every part', () async {
      final parts = await encryptParts(keys, await source(n), n);
      expect(parts, hasLength(partCountFor(ctLen(n))));
      for (final p in parts.take(parts.length - 1)) {
        expect(p, hasLength(partSize));
      }
      final ct = Uint8List.fromList(parts.expand((p) => p).toList());
      expect(ct, hasLength(ctLen(n)));
      expect(await decrypt(keys, ct, n), plaintext(n));
    });
  }

  test('encryptPart is byte-identical across calls', () async {
    final f = await source(chunkPt + 7);
    expect(
      await encryptParts(keys, f, chunkPt + 7),
      await encryptParts(keys, f, chunkPt + 7),
    );
  });

  test('encryptPart rejects a source whose length changed', () async {
    final f = await source(10);
    expect(_collect(encryptPart(keys, f, 11, 1)), throwsA(isA<StateError>()));
  });

  test('parts encrypted in parallel match parts encrypted in turn', () async {
    const n = 16 * chunkPt + 9;
    final f = await source(n);
    final parallel = await Future.wait([
      for (var p = 1; p <= 3; p++) _collect(encryptPart(keys, f, n, p)),
    ]);
    expect(parallel, await encryptParts(keys, f, n));
  });

  test('decryptPayload resumes from startChunk', () async {
    const n = 8388613;
    final ct = await encryptAll(keys, n);
    for (final start in [1, 8]) {
      expect(
        await decrypt(keys, ct.sublist(start * chunkCt), n, startChunk: start),
        plaintext(n).sublist(start * chunkPt),
      );
    }
  });

  group('tampering fails', () {
    const n = 2 * chunkPt + 5;
    late Uint8List ct;
    setUpAll(() async => ct = await encryptAll(keys, n));

    final fails = throwsA(isA<V3AuthException>());

    test('dropped last chunk', () {
      expect(decrypt(keys, ct.sublist(0, 2 * chunkCt), n), fails);
    });

    test('truncated at a chunk boundary with matching sizes (flag)', () {
      expect(decrypt(keys, ct.sublist(0, 2 * chunkCt), 2 * chunkPt), fails);
    });

    test('swapped chunks 0 and 1 yield nothing', () async {
      final swapped = Uint8List.fromList([
        ...ct.sublist(chunkCt, 2 * chunkCt),
        ...ct.sublist(0, chunkCt),
        ...ct.sublist(2 * chunkCt),
      ]);
      final out = <List<int>>[];
      await expectLater(
        decryptPayload(
          keys,
          pieces(swapped),
          ctSize: ctLen(n),
          plainSize: n,
        ).forEach(out.add),
        fails,
      );
      expect(out, isEmpty);
    });

    test('flipped byte in the final chunk tag', () {
      final bad = Uint8List.fromList(ct)..last ^= 1;
      expect(decrypt(keys, bad, n), fails);
    });

    test('wrong secret', () async {
      final k = await V3Keys.derive('7XK2QF9MPR4TW8ZDH3NW', salt);
      expect(decrypt(k, ct, n), fails);
    });

    test('wrong salt', () async {
      final k = await V3Keys.derive(secret, [...salt.take(15), 99]);
      expect(decrypt(k, ct, n), fails);
    });

    test('one trailing byte', () {
      final longer = [...ct, 0];
      expect(decrypt(keys, longer, n), fails);
      expect(decrypt(keys, longer, n, ctSize: longer.length), fails);
    });
  });

  group('manifest', () {
    test('round trips and rejects the wrong key', () async {
      final m = jsonDecode(manifestJson) as Map<String, Object?>;
      final sealed = await sealManifest(keys, m);
      expect(await openManifest(keys, sealed), m);
      final other = await V3Keys.derive(secret, [...salt.reversed]);
      expect(openManifest(other, sealed), throwsA(isA<V3AuthException>()));
    });

    test('manifest key cannot open payload chunks', () async {
      final ct = await encryptAll(keys, 5);
      expect(openManifest(keys, ct), throwsA(isA<V3AuthException>()));
    });

    test('an oversized file list is trimmed to fit', () async {
      final files = [
        for (var i = 0; i < 3000; i++)
          {'path': 'folder/${'x' * 40}/$i.bin', 'size': i},
      ];
      final m = {
        'name': 'big.zip',
        'size': 1,
        'zipped': true,
        'fileCount': files.length,
        'files': files,
      };
      final sealed = await sealManifest(keys, m);
      expect(sealed.length, lessThanOrEqualTo(manifestCtMax));
      final opened = await openManifest(keys, sealed);
      final kept = opened['files'] as List;
      expect(opened['fileCount'], 3000);
      expect(kept.length, inInclusiveRange(1, 2999));
      expect(kept, files.take(kept.length).toList());
      final oneMore = {...m, 'files': files.take(kept.length + 1).toList()};
      expect(
        utf8.encode(jsonEncode(oneMore)).length + 16,
        greaterThan(manifestCtMax),
      );
    });
  });
}
