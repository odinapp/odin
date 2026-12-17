import 'package:dart_tui/dart_tui.dart';
import 'package:odin_cli/src/cli.dart';
import 'package:odin_cli/src/tui.dart';
import 'package:odin_core/odin_core.dart';
import 'package:test/test.dart';

final class _NoRepo implements OdinRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

KeyPressMsg _char(String ch) =>
    KeyPressMsg(TeaKey(code: KeyCode.rune, text: ch));

Future<(int, String, String)> _run(List<String> args) async {
  final out = StringBuffer();
  final err = StringBuffer();
  final code = await runCli(args, out: out, err: err);
  return (code, out.toString(), err.toString());
}

void main() {
  group('commands', () {
    test('unknown command prints the name and usage, exit 64', () async {
      final (code, out, err) = await _run(['--no-tui', 'frobnicate']);
      expect(code, 64);
      expect(out, isEmpty);
      expect(err, contains('Unknown command: frobnicate'));
      expect(err, contains('Usage:'));
    });

    test('help alias, per-command help and --version', () async {
      final (c1, o1, _) = await _run(['help']);
      expect(c1, 0);
      expect(o1, contains('Exit codes:'));

      final (c2, o2, _) = await _run(['upload', '--help']);
      expect(c2, 0);
      expect(o2, contains('--expiry-days'));

      final (c3, o3, _) = await _run(['help', 'download']);
      expect(c3, 0);
      expect(o3, contains('-o, --output'));

      final (c4, o4, _) = await _run(['--version']);
      expect(c4, 0);
      expect(o4, startsWith('odin '));
    });

    test('--verbose is gone', () async {
      final (code, _, err) = await _run(['--verbose', 'upload']);
      expect(code, 64);
      expect(err, contains('verbose'));
    });
  });

  group('failures', () {
    OdinFailure f(OdinFailureReason r, {int? status, String? message}) =>
        OdinFailure(r, statusCode: status, message: message);

    test('map to exit codes', () {
      expect(failureExitCode(f(OdinFailureReason.unknown)), 2);
      expect(failureExitCode(f(OdinFailureReason.unknown, status: 500)), 1);
      expect(failureExitCode(f(OdinFailureReason.notFound)), 3);
      expect(failureExitCode(f(OdinFailureReason.tooLarge)), 4);
      expect(failureExitCode(f(OdinFailureReason.cancelled)), 130);
      expect(
        failureExitCode(f(OdinFailureReason.tooManyFiles), fallback: 66),
        66,
      );
    });

    test('map to short messages, server text otherwise', () {
      expect(
        failureMessage(f(OdinFailureReason.notFound, message: 'HTTP 404')),
        "That link doesn't exist or has expired.",
      );
      expect(
        failureMessage(f(OdinFailureReason.invalidRequest, message: 'bad\x1b')),
        'bad�',
      );
    });
  });

  group('CliProgress', () {
    test('shows speed and time left, padded over a longer line', () {
      var now = DateTime(2026);
      final buf = StringBuffer();
      final p = CliProgress('Uploading', buf, clock: () => now);
      p.update(0, 100 << 20);
      now = now.add(const Duration(seconds: 2));
      p.update(10 << 20, 100 << 20);
      expect(buf.toString(), contains('/s'));
      expect(buf.toString(), contains('left'));
      now = now.add(const Duration(seconds: 2));
      p.update(100 << 20, 100 << 20);
      final lines = buf.toString().split('\r');
      // Every redraw is at least as long as the one before it.
      for (var i = 2; i < lines.length; i++) {
        expect(
          lines[i].replaceAll('\n', '').length,
          greaterThanOrEqualTo(lines[i - 1].replaceAll('\n', '').length),
        );
      }
    });

    test(
      'not a terminal: a plain line every 10 s, never a carriage return',
      () {
        var now = DateTime(2026);
        final buf = StringBuffer();
        final p = CliProgress('Uploading', buf, tty: false, clock: () => now);
        p.update(1, 100);
        now = now.add(const Duration(seconds: 4));
        p.update(40, 100);
        expect(buf.toString(), isEmpty);
        now = now.add(const Duration(seconds: 7));
        p.update(60, 100);
        expect(buf.toString(), contains('60%'));
        expect('\n'.allMatches(buf.toString()), hasLength(1));
        expect(buf.toString(), isNot(contains('\r')));
      },
    );
  });

  test('formatExpiry', () {
    final now = DateTime(2026, 12, 17, 12);
    expect(
      formatExpiry(now.add(const Duration(minutes: 30)), now: now),
      startsWith('in 30 min'),
    );
    expect(
      formatExpiry(now.add(const Duration(days: 1)), now: now),
      'in 24 h (2026-12-18 12:00)',
    );
    expect(
      formatExpiry(now.add(const Duration(days: 7)), now: now),
      startsWith('in 7 days'),
    );
  });

  group('TUI', () {
    OdinTuiModel model() => OdinTuiModel.initial(
      repo: _NoRepo(),
      linkBase: Uri.parse('https://odin.prismwalls.com/'),
      send: (_) {},
      storage: _NoStorage(),
      plainUi: true,
    );

    test('a bad code shows inline and keeps the typed text', () {
      var m = model().copyWith(
        screen: TuiScreen.downloadToken,
        tokenInput: TextInputModel(
          label: 'x',
          value: 'tiger taco',
          cursorPos: 10,
        ),
      );
      m = m.update(KeyPressMsg(TeaKey(code: KeyCode.enter))).$1 as OdinTuiModel;
      expect(m.screen, TuiScreen.downloadToken);
      expect(m.tokenInput!.value, 'tiger taco');
      expect(m.tokenError, contains('5 words'));
      expect(m.view().content, contains('5 words'));
      m = m.update(_char('x')).$1 as OdinTuiModel;
      expect(m.tokenError, isNull);
    });

    test('e on the confirm screen cycles how long the link lasts', () {
      var m = model().copyWith(
        screen: TuiScreen.uploadConfirm,
        selectedInputs: const ['/tmp/a.txt'],
      );
      expect(m.view().content, contains('Link lasts: 1 day'));
      m = m.update(_char('e')).$1 as OdinTuiModel;
      expect(m.expiryDays, 7);
      expect(m.view().content, contains('Link lasts: 7 days'));
      m = m.update(_char('e')).$1 as OdinTuiModel;
      m = m.update(_char('e')).$1 as OdinTuiModel;
      expect(m.expiryDays, 1);
    });

    test('done screen shows the expiry', () {
      final m = model().copyWith(
        screen: TuiScreen.uploadDone,
        lastCode: ShareCode('K7QM3XPA', '7XK2QF9MPR4TW8ZDH3NV'),
        lastExpiresAt: DateTime.now().add(const Duration(days: 1)),
      );
      expect(m.view().content, contains('Expires'));
    });
  });
}

final class _NoStorage implements OdinStorage {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
