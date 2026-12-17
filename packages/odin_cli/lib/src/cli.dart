import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;

import 'cli_storage.dart';
import 'tui.dart';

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
  if ((root['help'] as bool) ||
      (command != null && (command['help'] as bool))) {
    outSink.writeln(_usage(parser));
    return 0;
  }

  final noTui = root['no-tui'] as bool;
  final isJson =
      (root['json'] as bool) || (command != null && (command['json'] as bool));
  final verbose = root['verbose'] as bool;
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
    config: OdinClientConfig(environment: env, appVersion: 'odin-cli/0.1.0'),
  );
  try {
    if (!shouldRunHeadless) {
      return await runTui(
        repo: repo,
        linkBase: linkBase,
        isJson: isJson,
        noColor: noColor,
        verbose: verbose,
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
        if (isJson) {
          return _invalidArgument(
            'Unknown command: ${command.name}',
            isJson: true,
            err: errSink,
          );
        }
        errSink
          ..writeln('Unknown command: ${safeText(command.name ?? '')}')
          ..writeln(_usage(parser));
        return 64;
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
    ..addFlag('verbose', abbr: 'v', negatable: false, help: 'Verbose output')
    ..addFlag('json', negatable: false, help: 'JSON output for scripting')
    ..addFlag('no-color', negatable: false, help: 'Disable ANSI colors');

  parser.addCommand('upload')
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage')
    ..addFlag('json', negatable: false, help: 'JSON output for scripting')
    ..addOption(
      'expiry-days',
      help: 'Days until the file expires (your tier decides which are allowed)',
      defaultsTo: '1',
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
  odin download <link-or-code> [-o dir] [--json]

Files are encrypted on this device. The server never sees the secret, which
is in the link after '#' and in the last 20 characters of the code.

Configuration (optional): API_URL (default ${OdinEnvironment.defaultApiUrl})
and API_VERSION (default ${OdinEnvironment.defaultApiVersion}), from the shell
or --env-file (shell overrides file).

Global options:
${parser.usage}
''';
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
}) {
  progress?.ensureNewline();
  if (isJson) {
    err.writeln(
      jsonEncode({'error': failure.reason.name, 'message': '$failure'}),
    );
  } else {
    err.writeln('$what failed: ${safeText('$failure')}');
  }
  return 1;
}

final class CliProgress {
  CliProgress(this._label, this._err);

  final String _label;
  final StringSink _err;
  int _last = -1;
  bool _wrote = false;
  bool _ended = false;

  bool get isMidLine => _wrote && !_ended;

  void update(int done, int total) {
    if (_ended) return;
    final rawPct = total <= 0 ? 100 : done * 100 ~/ total;
    final pct = rawPct.clamp(0, 100);
    if (pct == _last) return;
    _last = pct;
    _wrote = true;
    _err.write('\r$_label ${formatBytes(done)} / ${formatBytes(total)} $pct%');
    if (done >= total || pct == 100) {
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
  if (isJson || !hasTerminalErr) return null;
  return CliProgress(label, err);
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
    final prepared = await repo.prepareUpload(paths, expiryDays: expiryDays);
    final UploadJob job;
    switch (prepared) {
      case Failure(:final value):
        _fail('Upload', value, isJson, err: err, progress: progress);
        return 66;
      case Success(:final value):
        job = value;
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
      'Usage: odin download <link-or-code> [-o dir]',
      isJson: isJson,
      err: err,
    );
  }
  final ShareCode code;
  try {
    code = await ShareCode.parse(command.rest.join(' '));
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
        return _fail('Download', value, isJson, err: err, progress: progress);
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
            }),
          );
        } else {
          if (value.extractionFailed) {
            err.writeln(
              "Couldn't unpack the folder, so Odin saved the .zip instead.",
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
