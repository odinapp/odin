import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;

import 'cli_storage.dart';
import 'tui.dart';

const cliVersion = '0.1.0';

Future<int> runCli(
  List<String> arguments, {
  OdinStorage? storage,
  StringSink? out,
  StringSink? err,
  CancelToken? cancelToken,
}) async {
  final outSink = out ?? stdout;
  final errSink = err ?? stderr;
  final parser = _buildParser();
  if (arguments.isNotEmpty && arguments.first == 'help') {
    final topic = arguments.length > 1 ? arguments[1] : null;
    outSink.writeln(
      parser.commands.containsKey(topic)
          ? _commandUsage(parser, topic!)
          : _usage(parser),
    );
    return 0;
  }
  ArgResults root;
  try {
    root = parser.parse(arguments);
  } on FormatException catch (e) {
    if (arguments.contains('--json')) {
      return _invalidArgument(e.message, isJson: true, err: errSink);
    }
    errSink
      ..writeln('Error: ${safeText(e.message)}')
      ..writeln(_usage(parser));
    return 64;
  }

  final command = root.command;
  if (root['version'] as bool) {
    outSink.writeln('odin $cliVersion');
    return 0;
  }
  if (command != null && (command['help'] as bool)) {
    outSink.writeln(_commandUsage(parser, command.name!));
    return 0;
  }
  if (command == null && root.rest.isNotEmpty) {
    final word = root.rest.first;
    if (arguments.contains('--json')) {
      return _invalidArgument(
        'Unknown command: $word',
        isJson: true,
        err: errSink,
      );
    }
    errSink
      ..writeln('Unknown command: ${safeText(word)}')
      ..writeln(_usage(parser));
    return 64;
  }
  if (root['help'] as bool) {
    outSink.writeln(_usage(parser));
    return 0;
  }

  final noTui = root['no-tui'] as bool;
  final isJson =
      (root['json'] as bool) || (command != null && (command['json'] as bool));
  final noColor =
      root['no-color'] as bool || Platform.environment.containsKey('NO_COLOR');

  final shouldRunHeadless =
      noTui || command != null || !stdout.hasTerminal || !stdin.hasTerminal;

  final env = OdinEnvironment.resolveForCli(
    envFilePath: root['env-file'] as String?,
    apiUrlOverride: root['api-url'] as String?,
    apiVersionOverride: root['api-version'] as String?,
  );

  final Uri linkBase;
  try {
    linkBase = Uri.parse(env.apiUrl);
    if (!linkBase.hasScheme || linkBase.host.isEmpty) {
      throw const FormatException('API URL must include a scheme and host.');
    }
  } on FormatException catch (e) {
    return _invalidArgument(
      'Invalid API URL "${env.apiUrl}": ${e.message}',
      isJson: isJson,
      err: errSink,
    );
  }

  final repo = OdinRepositoryImpl(
    config: OdinClientConfig(
      environment: env,
      appVersion: 'odin-cli/$cliVersion',
      deviceKey: loadDeviceKey(),
    ),
  );
  try {
    if (!shouldRunHeadless) {
      return await runTui(
        repo: repo,
        linkBase: linkBase,
        isJson: isJson,
        noColor: noColor,
        storage: storage,
      );
    }

    if (command == null) {
      if (isJson) {
        return _invalidArgument(
          'No command provided.',
          isJson: true,
          err: errSink,
        );
      }
      errSink
        ..writeln('No command provided.')
        ..writeln(_usage(parser));
      return 64;
    }

    final hasTerminalErr = err == null && stderr.hasTerminal;
    switch (command.name) {
      case 'upload':
        return await _runUpload(
          command,
          repo: repo,
          linkBase: linkBase,
          isJson: isJson,
          storage: storage,
          out: outSink,
          err: errSink,
          hasTerminalErr: hasTerminalErr,
          hasTerminalOut: out == null && stdout.hasTerminal,
          cancelToken: cancelToken,
        );
      case 'download':
        return await _runDownload(
          command,
          repo: repo,
          isJson: isJson,
          out: outSink,
          err: errSink,
          hasTerminalErr: hasTerminalErr,
          cancelToken: cancelToken,
        );
      default:
        return _invalidArgument(
          'Unknown command: ${command.name}',
          isJson: isJson,
          err: errSink,
        );
    }
  } finally {
    repo.close();
  }
}

ArgParser _buildParser() {
  final parser = ArgParser(allowTrailingOptions: true)
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage')
    ..addFlag(
      'no-tui',
      negatable: false,
      help: 'Disable TUI and use plain output',
    )
    ..addOption('api-url', help: 'Override API_URL')
    ..addOption('api-version', help: 'Override API_VERSION')
    ..addOption(
      'env-file',
      help:
          'Optional .env path (merged first; process env and --api-* override)',
    )
    ..addFlag('version', negatable: false, help: 'Print the version')
    ..addFlag('json', negatable: false, help: 'JSON output for scripting')
    ..addFlag('no-color', negatable: false, help: 'Disable ANSI colors');

  parser.addCommand('upload')
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage')
    ..addFlag('json', negatable: false, help: 'JSON output for scripting')
    ..addOption(
      'expiry-days',
      help: 'Days until the file expires (your tier decides which are allowed)',
      defaultsTo: '1',
    )
    ..addOption('from', help: 'Your name, for the receiver (encrypted)')
    ..addOption('note', help: 'A short note for the receiver (encrypted)')
    ..addFlag(
      'once',
      negatable: false,
      help: 'Stop the link after one download',
    );
  parser.addCommand('download')
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage')
    ..addFlag('json', negatable: false, help: 'JSON output for scripting')
    ..addOption('output', abbr: 'o', help: 'Output directory', defaultsTo: '.');
  return parser;
}

String _usage(ArgParser parser) {
  return '''
Odin CLI

Usage:
  odin [global options]                # Start TUI (if terminal supports it)
  odin upload <paths...> [--expiry-days 1] [--json]
  odin download <link-or-words> [-o dir] [--json]
  odin help [command]
  odin --version

Files are encrypted on this device. The server never sees the secret, which
is in the link after '#' and in the 5 words.

Exit codes: 0 done, 1 other failure, 2 no network, 3 not found or expired,
4 too large, 64 bad command or input, 130 stopped (Ctrl+C).

Configuration (optional): API_URL (default ${OdinEnvironment.defaultApiUrl})
and API_VERSION (default ${OdinEnvironment.defaultApiVersion}), from the shell
or --env-file (shell overrides file).

Global options:
${parser.usage}
''';
}

String _commandUsage(ArgParser parser, String name) {
  final sub = parser.commands[name]!;
  final line = name == 'upload'
      ? 'odin upload <paths...> [--expiry-days N] [--from name] '
            '[--note text] [--once] [--json]'
      : 'odin download <link-or-words> [-o dir] [--json]';
  return 'Usage:\n  $line\n\nOptions:\n${sub.usage}\n';
}

int _invalidArgument(
  String message, {
  required bool isJson,
  required StringSink err,
}) {
  if (isJson) {
    err.writeln(
      jsonEncode({
        'error': OdinFailureReason.invalidRequest.name,
        'message': message,
      }),
    );
  } else {
    err.writeln(safeText(message));
  }
  return 64;
}

int _fail(
  String what,
  OdinFailure failure,
  bool isJson, {
  required StringSink err,
  CliProgress? progress,
  int fallback = 1,
}) {
  progress?.ensureNewline();
  final message = failureMessage(failure);
  if (isJson) {
    err.writeln(jsonEncode({'error': failure.reason.name, 'message': message}));
  } else if (failure.reason == OdinFailureReason.cancelled) {
    err.writeln(message);
  } else {
    err.writeln('$what failed: $message');
  }
  return failureExitCode(failure, fallback: fallback);
}

/// One progress line: terminal mode rewrites it in place with speed and time
/// left; otherwise (stderr is a file or pipe) it prints a plain line every
/// [plainEvery].
final class CliProgress {
  CliProgress(
    this._label,
    this._err, {
    this.tty = true,
    this.plainEvery = const Duration(seconds: 10),
    TransferRate? rate,
    DateTime Function()? clock,
  }) : _rate = rate ?? TransferRate(clock: clock),
       _clock = clock ?? DateTime.now {
    _lastPlain = _clock();
  }

  final String _label;
  final StringSink _err;
  final bool tty;
  final Duration plainEvery;
  final TransferRate _rate;
  final DateTime Function() _clock;
  late DateTime _lastPlain;
  DateTime _lastDraw = DateTime.fromMillisecondsSinceEpoch(0);
  int _last = -1;
  int _lineLen = 0;
  bool _wrote = false;
  bool _ended = false;

  bool get isMidLine => tty && _wrote && !_ended;

  static String line(String label, int done, int total, String? rate) {
    final pct = (total <= 0 ? 100 : done * 100 ~/ total).clamp(0, 100);
    final tail = rate == null ? '' : ' · $rate';
    return '$label ${formatBytes(done)} / ${formatBytes(total)} $pct%$tail';
  }

  void update(int done, int total) {
    if (_ended) return;
    _rate.add(done);
    final pct = (total <= 0 ? 100 : done * 100 ~/ total).clamp(0, 100);
    final finished = done >= total || pct == 100;
    final now = _clock();
    if (!tty) {
      if (now.difference(_lastPlain) >= plainEvery) {
        _lastPlain = now;
        _err.writeln(line(_label, done, total, _rate.describe(total)));
      }
      if (finished) _ended = true;
      return;
    }
    // Redraw when the percent moves, or once a second so the speed stays fresh.
    final stale = now.difference(_lastDraw) >= const Duration(seconds: 1);
    if (pct == _last && !stale && !finished) return;
    _last = pct;
    _lastDraw = now;
    _wrote = true;
    final text = line(_label, done, total, _rate.describe(total));
    // Pad so a shorter line leaves nothing of the longer one behind.
    final pad = _lineLen > text.length ? ' ' * (_lineLen - text.length) : '';
    _lineLen = text.length;
    _err.write('\r$text$pad');
    if (finished) {
      _ended = true;
      _err.writeln();
    }
  }

  void ensureNewline() {
    if (isMidLine) {
      _ended = true;
      _err.writeln();
    }
  }
}

CliProgress? _progress(
  String label,
  bool isJson, {
  required StringSink err,
  required bool hasTerminalErr,
}) {
  if (isJson) return null;
  return CliProgress(label, err, tty: hasTerminalErr);
}

StreamSubscription<ProcessSignal>? _watchSigint(
  CancelToken Function() currentToken,
) {
  try {
    return ProcessSignal.sigint.watch().listen((_) {
      final token = currentToken();
      if (!token.isCancelled) {
        token.cancel('Interrupted');
      }
    });
  } on Object {
    // Signal watching is unavailable on some platforms or isolates.
    return null;
  }
}

Future<int> _runUpload(
  ArgResults command, {
  required OdinRepository repo,
  required Uri linkBase,
  required bool isJson,
  required OdinStorage? storage,
  required StringSink out,
  required StringSink err,
  required bool hasTerminalErr,
  bool hasTerminalOut = false,
  CancelToken? cancelToken,
}) async {
  final paths = command.rest.map(p.normalize).toList(growable: false);
  if (paths.isEmpty) {
    return _invalidArgument(
      'No files provided. Usage: odin upload <paths...>',
      isJson: isJson,
      err: err,
    );
  }
  final expiryDays = int.tryParse(command['expiry-days'] as String);
  if (expiryDays == null || expiryDays <= 0) {
    return _invalidArgument(
      '--expiry-days must be a positive whole number.',
      isJson: isJson,
      err: err,
    );
  }

  final token = cancelToken ?? CancelToken();
  var activeToken = token;
  final sigintSub = _watchSigint(() => activeToken);
  final progress = _progress(
    'Uploading',
    isJson,
    err: err,
    hasTerminalErr: hasTerminalErr,
  );
  try {
    if (repo is OdinRepositoryImpl) {
      unawaited(repo.prewarmConnection());
    }
    if (!isJson &&
        (paths.length > 1 || paths.any(FileSystemEntity.isDirectorySync))) {
      err.writeln('Preparing (zipping)…');
    }
    final prepared = await repo.prepareUpload(paths, expiryDays: expiryDays);
    final UploadJob job;
    switch (prepared) {
      case Failure(:final value):
        return _fail(
          'Upload',
          value,
          isJson,
          err: err,
          progress: progress,
          fallback: 66,
        );
      case Success(:final value):
        job = value
          ..addDetails(
            from: command['from'] as String?,
            note: command['note'] as String?,
            once: command['once'] as bool,
          );
    }

    if (token.isCancelled) {
      final abortToken = CancelToken();
      activeToken = abortToken;
      try {
        await repo.abortUpload(job, cancelToken: abortToken);
      } finally {
        if (job.isTempZip) await deleteTempZip(job.sourcePath);
      }
      return _fail(
        'Upload',
        const OdinFailure(OdinFailureReason.cancelled, message: 'Cancelled'),
        isJson,
        err: err,
        progress: progress,
      );
    }

    final result = await repo.runUpload(
      job,
      cancelToken: token,
      onProgress: progress?.update,
    );
    switch (result) {
      case Failure(:final value):
        // A headless run cannot resume, so do not leave the upload behind.
        final abortToken = CancelToken();
        activeToken = abortToken;
        try {
          await repo.abortUpload(job, cancelToken: abortToken);
        } finally {
          if (job.isTempZip) await deleteTempZip(job.sourcePath);
        }
        return _fail('Upload', value, isJson, err: err, progress: progress);
      case Success(:final value):
        try {
          await recordPendingUpload(
            storage ?? CliOdinStorage(),
            value,
            job.fileSummary,
          );
        } on Object {
          // The list only feeds the TUI's delete action.
        }
        final link = value.code.link(linkBase).toString();
        if (isJson) {
          out.writeln(
            jsonEncode({
              'link': link,
              'code': value.code.typed,
              'id': value.code.id,
              'ownerSecret': value.ownerSecret,
              'expiresAt': value.expiresAt.toIso8601String(),
            }),
          );
        } else if (hasTerminalOut) {
          out
            ..writeln('Link:    ${safeText(link)}')
            ..writeln(
              '${value.code.isWords ? 'Words:' : 'Code: '}   ${value.code.typed}',
            )
            ..writeln('Expires: ${formatExpiry(value.expiresAt)}');
        } else {
          out
            ..writeln(safeText(link))
            ..writeln(value.code.typed);
        }
        return 0;
    }
  } finally {
    await sigintSub?.cancel();
  }
}

Future<int> _runDownload(
  ArgResults command, {
  required OdinRepository repo,
  required bool isJson,
  required StringSink out,
  required StringSink err,
  required bool hasTerminalErr,
  CancelToken? cancelToken,
}) async {
  if (command.rest.isEmpty) {
    return _invalidArgument(
      'Usage: odin download <link-or-words> [-o dir]',
      isJson: isJson,
      err: err,
    );
  }
  final rawCode = command.rest.join(' ');
  final ShareCode code;
  try {
    final checked = ShareCode.check(rawCode);
    if (checked.id == null && repo is OdinRepositoryImpl) {
      unawaited(repo.prewarmConnection());
    }
    code = checked.id != null
        ? ShareCode(checked.id!, checked.secret)
        : ShareCode(await ShareCode.wordsIdFor(checked.secret), checked.secret);
  } on FormatException catch (e) {
    return _invalidArgument(e.message, isJson: isJson, err: err);
  }

  final token = cancelToken ?? CancelToken();
  final sigintSub = _watchSigint(() => token);
  final progress = _progress(
    'Downloading',
    isJson,
    err: err,
    hasTerminalErr: hasTerminalErr,
  );
  try {
    final result = await repo.download(
      code,
      p.normalize(command['output'] as String),
      cancelToken: token,
      onProgress: progress?.update,
    );
    switch (result) {
      case Failure(:final value):
        final code = _fail(
          'Download',
          value,
          isJson,
          err: err,
          progress: progress,
        );
        if (!isJson && failureIsResumable(value)) {
          err.writeln('Run the same command to resume.');
        }
        return code;
      case Success(:final value):
        if (isJson) {
          out.writeln(
            jsonEncode({
              'path': value.path,
              'name': value.info.name,
              'size': value.info.size,
              'extracted': value.extracted,
              'extractionFailed': value.extractionFailed,
              'fileCount': value.info.fileCount,
              'from': ?value.info.from,
              'note': ?value.info.note,
            }),
          );
        } else {
          if (value.extractionFailed) {
            err.writeln(
              "Couldn't unpack the folder, so Odin saved the .zip instead.",
            );
          }
          // On stderr: scripts read the path from stdout.
          if (value.info.from case final from?) {
            err.writeln('From:    ${safeText(from)} (typed by the sender)');
          }
          if (value.info.note case final note?) {
            err.writeln(
              'Note:    ${note.split('\n').map(safeText).join('\n         ')}',
            );
          }
          out.writeln(safeText(value.path));
        }
        return 0;
    }
  } finally {
    await sigintSub?.cancel();
  }
}
