import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:odin_core/src/http_transport.dart';
import 'package:test/test.dart';

void main() {
  late HttpServer server;
  late HttpClient client;
  late IoHttpTransport transport;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    client = HttpClient()..maxConnectionsPerHost = 16;
    transport = IoHttpTransport(
      baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
      clientProvider: () => client,
      appVersion: '2.0.0',
      defaultTimeout: const Duration(seconds: 5),
    );
  });

  tearDown(() async {
    client.close(force: true);
    await server.close(force: true);
  });

  test(
    'allows legitimate ~90 KiB manifest JSON responses within 256 KiB cap',
    () async {
      final bigManifest = 'A' * 90000;
      server.listen((req) async {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write('{"manifest":"$bigManifest"}');
        await req.response.close();
      });

      final res = await transport.send(
        method: 'GET',
        path: '/api/v3/files/TEST1234',
      );
      expect(res.statusCode, 200);
      expect(res.body.length, greaterThan(90000));
    },
  );

  test(
    'rejects oversized response bodies including gzip-expanded payloads',
    () async {
      final oversized = List<int>.filled(300 * 1024, 0x41);
      final gzipped = gzip.encode(oversized);
      server.listen((req) async {
        req.response
          ..statusCode = 200
          ..headers.set(HttpHeaders.contentEncodingHeader, 'gzip')
          ..add(gzipped);
        await req.response.close();
      });

      await expectLater(
        transport.send(method: 'GET', path: '/gzip-bomb'),
        throwsA(isA<HttpException>()),
      );
    },
  );

  test(
    'cancels in-flight body reception immediately when CancelToken fires',
    () async {
      final firstChunkSent = Completer<void>();
      final releaseTail = Completer<void>();
      server.listen((req) async {
        req.response
          ..statusCode = 200
          ..bufferOutput = false;
        req.response.write('{"partial":');
        await req.response.flush();
        firstChunkSent.complete();
        await releaseTail.future.timeout(
          const Duration(seconds: 2),
          onTimeout: () {},
        );
        try {
          req.response.write('true}');
          await req.response.close();
        } catch (_) {}
      });

      final token = CancelToken();
      final future = transport.send(
        method: 'GET',
        path: '/slow-body',
        cancelToken: token,
      );
      await firstChunkSent.future;
      token.cancel('user cancelled');
      releaseTail.complete();

      await expectLater(
        future,
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.cancel,
          ),
        ),
      );
    },
  );

  test(
    'aborts timed-out requests cleanly without wedging subsequent calls',
    () async {
      var count = 0;
      server.listen((req) async {
        final n = ++count;
        if (n == 1) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
        try {
          req.response
            ..statusCode = 200
            ..write('{"n":$n}');
          await req.response.close();
        } catch (_) {}
      });

      await expectLater(
        transport.send(
          method: 'GET',
          path: '/slow',
          timeout: const Duration(milliseconds: 50),
        ),
        throwsA(isA<TimeoutException>()),
      );

      final ok = await transport.send(method: 'GET', path: '/fast');
      expect(ok.statusCode, 200);
      expect(ok.body, '{"n":2}');
    },
  );
}
