import 'package:flutter/foundation.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:odin_core/odin_core.dart' as core;

class EnvironmentService {
  static final core.OdinEnvironment _defaultEnvironment = core.OdinEnvironment(
    apiUrl: core.OdinEnvironment.defaultApiUrl,
    apiVersion: core.OdinEnvironment.defaultApiVersion,
    successfulStatusCode: 200,
  );

  static const _defaults = <String, String>{
    'API_URL': core.OdinEnvironment.defaultApiUrl,
    'API_VERSION': core.OdinEnvironment.defaultApiVersion,
    'SUCCESSFUL_STATUS_CODE': '200',
  };

  core.OdinEnvironment? _environment;
  Future<core.OdinEnvironment>? _initFuture;

  core.OdinEnvironment get environment => _environment ?? _defaultEnvironment;

  bool get isInitialized => _environment != null;

  Future<core.OdinEnvironment> init() {
    if (_environment case final env?) return Future.value(env);
    return _initFuture ??= _load();
  }

  Future<core.OdinEnvironment> _load() async {
    try {
      await dotenv.load(fileName: '.env', isOptional: true);

      final resolved = Map<String, String>.from(dotenv.env);
      for (final e in _defaults.entries) {
        final v = resolved[e.key];
        if (v == null || v.isEmpty) {
          resolved[e.key] = e.value;
        }
      }

      final env = core.OdinEnvironment(
        apiUrl: resolved['API_URL']!,
        apiVersion: resolved['API_VERSION']!,
        successfulStatusCode:
            int.tryParse(resolved['SUCCESSFUL_STATUS_CODE'] ?? '') ?? 200,
      );
      _environment = env;
      return env;
    } catch (_) {
      _initFuture = null;
      rethrow;
    }
  }

  @visibleForTesting
  void setEnvironmentForTesting(core.OdinEnvironment env) {
    _environment = env;
    _initFuture = null;
  }
}
