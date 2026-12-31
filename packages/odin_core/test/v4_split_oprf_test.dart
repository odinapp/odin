import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;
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

      // Out-of-range explicit scalars (<= 0 or >= p256Order) must be rejected.
      for (final bad in [BigInt.zero, -BigInt.one, p256Order, p256Order + BigInt.one]) {
        expect(() => oprfBlind(words, scalar: bad), throwsRangeError);
        expect(() => oprfEvaluate(blinded, bad), throwsRangeError);
        expect(() => oprfFinalize(words, bad, evaluated), throwsRangeError);
      }

      // Malformed split fragments (bad trailing bit or appended `==`) must throw, not fall back to v3.
      final split = vectors['splitKey'] as Map<String, dynamic>;
      final splitId = split['id'] as String;
      final splitSecret = split['secret'] as String;
      final badTrailing = '${splitSecret.substring(0, 21)}B';
      expect(
        () => ShareCode.check('https://odin.test/d/$splitId#$badTrailing'),
        throwsFormatException,
      );
      expect(
        () => ShareCode.check('${split['link']}=='),
        throwsFormatException,
      );
    },
  );

  test(
    'OdinRepositoryImpl end-to-end OPRF uploadV4Extent -> fetchInfo -> download round-trip',
    () async {
      final tmp = await Directory.systemTemp.createTemp('odin_oprf_e2e_');
      addTearDown(() => tmp.delete(recursive: true));

      final serverScalar = randomP256Scalar();
      final shares = <String, Map<String, dynamic>>{};
      final parts = <String, Uint8List>{};
      var oprfEvalCalls = 0;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/api/v4/shares' && req.method == 'POST') {
          final body =
              jsonDecode(await utf8.decoder.bind(req).join())
                  as Map<String, dynamic>;
          expect(body['oprf'], isTrue);
          expect(body.containsKey('manifest'), isFalse);
          final blinded = base64Url.decode(
            base64Url.normalize(body['blinded'] as String),
          );
          final evaluated = oprfEvaluate(blinded, serverScalar);
          final id = body['id'] as String;
          final expiresAt = DateTime.now()
              .toUtc()
              .add(const Duration(days: 1))
              .toIso8601String();
          shares[id] = {
            'v': 4,
            'status': 'uploading',
            'layout': 'extent',
            'salt': body['salt'],
            'manifest': '',
            'ctSize': body['ctSize'],
            'partSize': v4PartSize,
            'partCount': v4PartCountFor(body['ctSize'] as int),
            'uploadedParts': <int>[],
            'expiresAt': expiresAt,
            'oprf': true,
          };
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'v': 4,
                'id': id,
                'ownerSecret': 'owner-secret',
                'uploadToken': 'up-tok',
                'layout': 'extent',
                'partSize': v4PartSize,
                'partCount': v4PartCountFor(body['ctSize'] as int),
                'expiresAt': expiresAt,
                'oprf': true,
                'oprfEvaluated': base64Url
                    .encode(evaluated)
                    .replaceAll('=', ''),
              }),
            );
          await req.response.close();
          return;
        }
        final manifestMatch = RegExp(
          r'^/api/v4/shares/([0-9A-Z]+)/manifest$',
        ).firstMatch(path);
        if (manifestMatch != null && req.method == 'PUT') {
          final id = manifestMatch.group(1)!;
          final body =
              jsonDecode(await utf8.decoder.bind(req).join())
                  as Map<String, dynamic>;
          shares[id]!['manifest'] = body['manifest'];
          req.response.statusCode = 204;
          await req.response.close();
          return;
        }
        final partMatch = RegExp(
          r'^/api/v4/shares/([0-9A-Z]+)/parts/(\d+)$',
        ).firstMatch(path);
        if (partMatch != null) {
          final id = partMatch.group(1)!;
          final pIdx = int.parse(partMatch.group(2)!);
          if (req.method == 'PUT') {
            final bb = BytesBuilder(copy: false);
            await for (final chunk in req) {
              bb.add(chunk);
            }
            parts['$id:$pIdx'] = bb.takeBytes();
            (shares[id]!['uploadedParts'] as List<int>).add(pIdx);
            shares[id]!['status'] = 'complete';
            req.response
              ..statusCode = 200
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({'part': pIdx, 'status': 'complete'}));
            await req.response.close();
            return;
          }
          if (req.method == 'GET') {
            final data = parts['$id:$pIdx']!;
            req.response
              ..statusCode = 200
              ..contentLength = data.length
              ..add(data);
            await req.response.close();
            return;
          }
        }
        final oprfMatch = RegExp(
          r'^/api/v4/shares/([0-9A-Z]+)/oprf$',
        ).firstMatch(path);
        if (oprfMatch != null && req.method == 'POST') {
          oprfEvalCalls++;
          final body =
              jsonDecode(await utf8.decoder.bind(req).join())
                  as Map<String, dynamic>;
          final blinded = base64Url.decode(
            base64Url.normalize(body['blinded'] as String),
          );
          final evaluated = oprfEvaluate(blinded, serverScalar);
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'evaluated': base64Url.encode(evaluated).replaceAll('=', ''),
                'remaining': 9,
              }),
            );
          await req.response.close();
          return;
        }
        final infoMatch = RegExp(
          r'^/api/v3/files/([0-9A-Z]+)$',
        ).firstMatch(path);
        if (infoMatch != null && req.method == 'GET') {
          final s = shares[infoMatch.group(1)!];
          if (s == null || (s['manifest'] as String).isEmpty) {
            req.response.statusCode = 404;
            await req.response.close();
            return;
          }
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(s));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final repo = OdinRepositoryImpl(
        config: OdinClientConfig(
          environment: OdinEnvironment(
            apiUrl: 'http://127.0.0.1:${server.port}/',
            apiVersion: 'v3',
            successfulStatusCode: 200,
          ),
          appVersion: '2.0.0',
        ),
      );
      addTearDown(repo.close);

      final srcFile = File(p.join(tmp.path, 'hello_oprf.txt'));
      final expectedBytes = utf8.encode('end-to-end P-256 OPRF payload!');
      await srcFile.writeAsBytes(expectedBytes);

      final upRes = await repo.uploadV4Extent(
        [srcFile.path],
        splitKey: false,
        oprf: true,
      );
      expect(upRes, isA<Success<UploadResult, OdinFailure>>());
      final uploaded = (upRes as Success<UploadResult, OdinFailure>).value;
      expect(uploaded.code.isWords, isTrue);

      final outDir = p.join(tmp.path, 'out');
      final dlRes = await repo.download(uploaded.code, outDir);
      expect(dlRes, isA<Success<DownloadResult, OdinFailure>>());
      final downloaded = (dlRes as Success<DownloadResult, OdinFailure>).value;
      expect(oprfEvalCalls, 1);
      expect(await File(downloaded.path).readAsBytes(), expectedBytes);
    },
  );
}
