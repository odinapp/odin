import 'dart:convert';
import 'dart:io';

import 'package:odin_cli/src/cli.dart';
import 'package:odin_cli/src/tui.dart';
import 'package:test/test.dart';

void main() {
  test('safeText replaces escapes, C1 and bidi overrides', () {
    final dirty = 'a\x1b]52;c;Zm9v\x07b\x7f\u0085\u202E\u2066c';
    expect(safeText(dirty), 'a�]52;c;Zm9v�b����c');
    expect(safeText('plain ok.txt'), 'plain ok.txt');
  });

  test(
    'a failure message with escape bytes never reaches the terminal',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        await req.drain<void>();
        req.response
          ..statusCode = 400
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'error': 'bad\x1b]52;c;Zm9v\x07end'}));
        await req.response.close();
      });
      final err = StringBuffer();
      final code = await runCli(
        [
          '--no-tui',
          '--api-url',
          'http://127.0.0.1:${server.port}/',
          'download',
          'K7QM3XPA-7XK2-QF9M-PR4T-W8ZD-H3NV',
        ],
        out: StringBuffer(),
        err: err,
      );
      expect(code, 1);
      expect(err.toString(), contains('end'));
      expect(err.toString(), isNot(contains('\x1b')));
      expect(err.toString(), isNot(contains('\x07')));
    },
  );
}
