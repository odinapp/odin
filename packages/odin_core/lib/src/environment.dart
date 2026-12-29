import 'dart:io';

import 'package:dotenv/dotenv.dart' as dotenv;

class OdinEnvironment {
  OdinEnvironment({
    required this.apiUrl,
    required this.apiVersion,
    required this.successfulStatusCode,
  });

  final String apiUrl;
  final String apiVersion;
  final int successfulStatusCode;

  static const defaultApiUrl = 'https://odin.prismwalls.com/';
  static const defaultApiVersion = 'v3';

  static const _configKeys = <String>[
    'API_URL',
    'API_VERSION',
    'SUCCESSFUL_STATUS_CODE',
  ];

  /// Resolves API base configuration for the CLI.
  ///
  /// Merge order (later wins): optional [envFilePath] (if the file exists),
  /// [Platform.environment], then [apiUrlOverride] / [apiVersionOverride].
  ///
  /// Unset values fall back to [defaultApiUrl], [defaultApiVersion] and a
  /// `SUCCESSFUL_STATUS_CODE` of `200`.
  ///
  /// When [environmentForTesting] is non-null, it replaces [Platform.environment]
  /// for the process-env merge step (intended for tests).
  static OdinEnvironment resolveForCli({
    String? envFilePath,
    String? apiUrlOverride,
    String? apiVersionOverride,
    Map<String, String>? environmentForTesting,
  }) {
    final processEnv = environmentForTesting ?? Platform.environment;
    final merged = <String, String>{};

    if (envFilePath != null) {
      final file = File(envFilePath);
      if (file.existsSync()) {
        final fileEnv = dotenv.DotEnv(
          includePlatformEnvironment: false,
          quiet: true,
        )..load(<String>[envFilePath]);
        for (final key in _configKeys) {
          final v = fileEnv[key];
          final t = v?.trim();
          if (t != null && t.isNotEmpty) {
            merged[key] = t;
          }
        }
      }
    }

    for (final key in _configKeys) {
      final v = processEnv[key];
      final t = v?.trim();
      if (t != null && t.isNotEmpty) {
        merged[key] = t;
      }
    }

    return OdinEnvironment(
      apiUrl: _nonEmpty(apiUrlOverride) ?? merged['API_URL'] ?? defaultApiUrl,
      apiVersion:
          _nonEmpty(apiVersionOverride) ??
          merged['API_VERSION'] ??
          defaultApiVersion,
      successfulStatusCode:
          int.tryParse(merged['SUCCESSFUL_STATUS_CODE'] ?? '') ?? 200,
    );
  }

  static String? _nonEmpty(String? s) {
    if (s == null) {
      return null;
    }
    final t = s.trim();
    return t.isEmpty ? null : t;
  }
}

class OdinClientConfig {
  OdinClientConfig({
    required this.environment,
    String? appVersion,
    String? timezone,
    Duration? connectTimeout,
    this.deviceKey,
    this.waitOutRateLimit = true,
  }) : appVersion = appVersion ?? 'odin-cli-dev',
       timezone = timezone ?? Platform.environment['TZ'] ?? 'UTC',
       connectTimeout = connectTimeout ?? const Duration(milliseconds: 3000);

  final OdinEnvironment environment;
  final String appVersion;
  final String timezone;
  final Duration connectTimeout;

  /// 32 random bytes this device made and keeps to itself. They tell a
  /// one-download link that this is the same downloader after a restart. Null:
  /// a new key for each repository, so only a restart is a problem.
  final List<int>? deviceKey;

  /// Whether a `429` rate limit on starting an upload sleeps out its
  /// `Retry-After` inside the client. False hands the failure back at once,
  /// for a caller that shows the wait. A `429` on a single part is always
  /// retried inside, so the parts in flight are not thrown away.
  final bool waitOutRateLimit;

  String get baseUrl {
    final normalizedApiUrl = environment.apiUrl.endsWith('/')
        ? environment.apiUrl
        : '${environment.apiUrl}/';
    final normalizedApiVersion = environment.apiVersion
        .replaceAll(RegExp('^/+'), '')
        .replaceAll(RegExp(r'/+$'), '');
    return '${normalizedApiUrl}api/$normalizedApiVersion/';
  }
}
