import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;

import 'cli_storage.dart';
import 'tui.dart';

Future<int> runCli(List<String> arguments) async {
  final parser = _buildParser();
  ArgResults root;
  try {
    root = parser.parse(arguments);
  } on FormatException catch (e) {
    stderr.writeln('Error: ${e.message}');
    stderr.writeln(_usage(parser));
    return 64;
  }

  if (root['help'] as bool) {
    stdout.writeln(_usage(parser));
    return 0;
  }

  final noTui = root['no-tui'] as bool;
  final isJson = root['json'] as bool;
  final verbose = root['verbose'] as bool;
  final noColor =
      root['no-color'] as bool || Platform.environment.containsKey('NO_COLOR');

  final command = root.command;
  final shouldRunHeadless =
      noTui || command != null || !stdout.hasTerminal || !stdin.hasTerminal;

  final env = OdinEnvironment.resolveForCli(
    envFilePath: root['env-file'] as String?,
    apiUrlOverride: root['api-url'] as String?,
    apiVersionOverride: root['api-version'] as String?,
  );
  final repo = OdinRepositoryImpl(
    config: OdinClientConfig(environment: env, appVersion: 'odin-cli/0.1.0'),
  );
  final linkBase = Uri.parse(env.apiUrl);

  if (!shouldRunHeadless) {
    return runTui(
      repo: repo,
      linkBase: linkBase,
      isJson: isJson,
      noColor: noColor,
      verbose: verbose,
    );
  }

  if (command == null) {
    stderr.writeln('No command provided.');
    stderr.writeln(_usage(parser));
    return 64;
  }

  switch (command.name) {
    case 'upload':
      return _runUpload(
        command,
        repo: repo,
        linkBase: linkBase,
        isJson: isJson,
      );
    case 'download':
      return _runDownload(command, repo: repo, isJson: isJson);
    default:
      stderr.writeln('Unknown command: ${command.name}');
      stderr.writeln(_usage(parser));
      return 64;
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

  parser
      .addCommand('upload')
      .addOption(
        'expiry-days',
        help:
            'Days until the file expires (your tier decides which are allowed)',
        defaultsTo: '1',
      );
  parser
      .addCommand('download')
      .addOption(
        'output',
        abbr: 'o',
        help: 'Output directory',
        defaultsTo: '.',
      );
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

int _fail(String what, OdinFailure failure, bool isJson) {
  if (isJson) {
    stderr.writeln(
      jsonEncode({'error': failure.reason.name, 'message': '$failure'}),
    );
  } else {
    stderr.writeln('$what failed: $failure');
  }
  return 1;
}

void Function(int, int)? _progress(String label, bool isJson) {
  if (isJson || !stderr.hasTerminal) return null;
  var last = -1;
  return (done, total) {
    final pct = total == 0 ? 100 : done * 100 ~/ total;
    if (pct == last) return;
    last = pct;
    stderr.write('\r$label ${formatBytes(done)} / ${formatBytes(total)} $pct%');
    if (done >= total) stderr.writeln();
  };
}

Future<int> _runUpload(
  ArgResults command, {
  required OdinRepository repo,
  required Uri linkBase,
  required bool isJson,
}) async {
  final paths = command.rest.map(p.normalize).toList(growable: false);
  if (paths.isEmpty) {
    stderr.writeln('No files provided. Usage: odin upload <paths...>');
    return 64;
  }
  final expiryDays = int.tryParse(command['expiry-days'] as String);
  if (expiryDays == null) {
    stderr.writeln('--expiry-days must be a whole number.');
    return 64;
  }

  final prepared = await repo.prepareUpload(paths, expiryDays: expiryDays);
  final UploadJob job;
  switch (prepared) {
    case Failure(:final value):
      _fail('Upload', value, isJson);
      return 66;
    case Success(:final value):
      job = value;
  }

  final result = await repo.runUpload(
    job,
    onProgress: _progress('Uploading', isJson),
  );
  switch (result) {
    case Failure(:final value):
      // A headless run cannot resume, so do not leave the upload behind.
      await repo.abortUpload(job);
      return _fail('Upload', value, isJson);
    case Success(:final value):
      try {
        await recordPendingUpload(CliOdinStorage(), value, job.fileSummary);
      } on Object {
        // The list only feeds the TUI's delete action.
      }
      final link = value.code.link(linkBase).toString();
      if (isJson) {
        stdout.writeln(
          jsonEncode({
            'link': link,
            'code': value.code.typed,
            'id': value.code.id,
            'ownerSecret': value.ownerSecret,
            'expiresAt': value.expiresAt.toIso8601String(),
          }),
        );
      } else {
        stdout
          ..writeln(link)
          ..writeln(value.code.typed);
      }
      return 0;
  }
}

Future<int> _runDownload(
  ArgResults command, {
  required OdinRepository repo,
  required bool isJson,
}) async {
  if (command.rest.isEmpty) {
    stderr.writeln('Usage: odin download <link-or-code> [-o dir]');
    return 64;
  }
  final ShareCode code;
  try {
    code = ShareCode.parse(command.rest.join(' '));
  } on FormatException catch (e) {
    stderr.writeln(e.message);
    return 64;
  }

  final result = await repo.download(
    code,
    p.normalize(command['output'] as String),
    onProgress: _progress('Downloading', isJson),
  );
  switch (result) {
    case Failure(:final value):
      return _fail('Download', value, isJson);
    case Success(:final value):
      if (isJson) {
        stdout.writeln(
          jsonEncode({
            'path': value.path,
            'name': value.info.name,
            'size': value.info.size,
            'extracted': value.extracted,
            'fileCount': value.info.fileCount,
          }),
        );
      } else {
        stdout.writeln(value.path);
      }
      return 0;
  }
}
