import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:odin_core/odin_core.dart';
import 'package:test/test.dart';

Uint8List _fromHex(String hex) => Uint8List.fromList([
  for (var i = 0; i < hex.length; i += 2)
    int.parse(hex.substring(i, i + 2), radix: 16),
]);

String _toHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

void main() {
  final vectors =
      jsonDecode(File('test/vectors/v4_split_key.json').readAsStringSync())
          as Map<String, dynamic>;

  test(
    '128-bit #fragment split-key link matches cross-language vector with 0 ms KDF',
    () async {
      final v = vectors['splitKey'] as Map<String, dynamic>;
      final parsed = await ShareCode.parse(v['link'] as String);
      expect(parsed.id, v['id']);
      expect(parsed.secret, v['secret']);
      expect(parsed.isSplitLink, isTrue);
      expect(parsed.isWords, isFalse);
      expect(
        parsed.link(Uri.parse('https://odin.prismwalls.com')).toString(),
        v['link'],
      );

      final keys = await V3Keys.derive(
        parsed.secret,
        _fromHex(v['saltHex'] as String),
      );
      expect(_toHex(keys.manifest.bytes), v['manifestKeyHex']);
      expect(_toHex(keys.payload.bytes), v['payloadKeyHex']);

      // Generated random v4 split-key links always validate and round-trip through parse().
      for (var i = 0; i < 64; i++) {
        final code = ShareCode.randomV4Link();
        expect(code.isSplitLink, isTrue);
        expect(code.isWords, isFalse);
        final reparsed = await ShareCode.parse(
          code.link(Uri.parse('https://odin.prismwalls.com')).toString(),
        );
        expect(reparsed, code);
      }
    },
  );

  test(
    'P-256 OPRF matches cross-language vector bit-for-bit and rejects invalid curve points',
    () async {
      final v = vectors['oprf'] as Map<String, dynamic>;
      final words = v['words'] as String;
      final r = BigInt.parse(v['blindScalarHex'] as String, radix: 16);
      final k = BigInt.parse(v['serverScalarHex'] as String, radix: 16);

      final pt = oprfHashToPoint(words);
      expect(_toHex(compressP256Point(pt)), v['hashToPointHex']);

      final (:blindScalar, :blinded) = oprfBlind(words, scalar: r);
      expect(blindScalar, r);
      expect(_toHex(blinded), v['blindedHex']);

      final evaluated = oprfEvaluate(blinded, k);
      expect(_toHex(evaluated), v['evaluatedHex']);

      final output = oprfFinalize(words, r, evaluated);
      expect(_toHex(output), v['outputHex']);

      final keys = await V3Keys.deriveFromOprf(
        output,
        _fromHex(v['saltHex'] as String),
      );
      expect(_toHex(keys.manifest.bytes), v['manifestKeyHex']);
      expect(_toHex(keys.payload.bytes), v['payloadKeyHex']);

      // Random blinds of the same words with the same server scalar always yield identical output.
      final b2 = oprfBlind(words);
      final e2 = oprfEvaluate(b2.blinded, k);
      final o2 = oprfFinalize(words, b2.blindScalar, e2);
      expect(_toHex(o2), v['outputHex']);

      // Invalid compressed points (wrong length, infinity, uncompressed prefix, x >= P, and valid-prefix off-curve x=1) are strictly rejected.
      expect(() => decompressP256Point(Uint8List(32)), throwsFormatException);
      expect(() => decompressP256Point(Uint8List(34)), throwsFormatException);
      expect(() => decompressP256Point(Uint8List(33)), throwsFormatException);
      final badPrefix = Uint8List(33)..[0] = 0x04;
      expect(() => decompressP256Point(badPrefix), throwsFormatException);
      final outOfRange = Uint8List(33)
        ..fillRange(0, 33, 0xff)
        ..[0] = 0x02;
      expect(() => decompressP256Point(outOfRange), throwsFormatException);
      final offCurveEven = Uint8List(33)
        ..[0] = 0x02
        ..[32] = 1;
      expect(() => decompressP256Point(offCurveEven), throwsFormatException);
      final offCurveOdd = Uint8List(33)
        ..[0] = 0x03
        ..[32] = 1;
      expect(() => decompressP256Point(offCurveOdd), throwsFormatException);
    },
  );
}
