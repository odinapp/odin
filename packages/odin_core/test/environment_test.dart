import 'dart:io';

import 'package:odin_core/odin_core.dart';
import 'package:test/test.dart';

void main() {
  group('OdinEnvironment.resolveForCli', () {
    test('defaults to the production v3 worker', () {
      final env = OdinEnvironment.resolveForCli(
        environmentForTesting: const {},
      );
      expect(env.apiUrl, 'https://odin.prismwalls.com/');
      expect(env.apiVersion, 'v3');
      expect(env.successfulStatusCode, 200);
      expect(
        OdinClientConfig(environment: env).baseUrl,
        'https://odin.prismwalls.com/api/v3/',
      );
    });

    test('CLI overrides fill missing env', () {
      final env = OdinEnvironment.resolveForCli(
        environmentForTesting: const {'API_URL': 'https://a.example/'},
        apiVersionOverride: 'v9',
      );
      expect(env.apiUrl, 'https://a.example/');
      expect(env.apiVersion, 'v9');
    });

    test('process env overrides file values', () async {
      final dir = await Directory.systemTemp.createTemp('odin_env_test');
      final path = '${dir.path}/.env';
      File(path).writeAsStringSync('''
API_URL=https://from-file.example/
API_VERSION=v3
''');
      final env = OdinEnvironment.resolveForCli(
        envFilePath: path,
        environmentForTesting: const {'API_URL': 'https://from-shell.example/'},
      );
      await dir.delete(recursive: true);
      expect(env.apiUrl, 'https://from-shell.example/');
      expect(env.apiVersion, 'v3', reason: 'from the file');
    });

    test('SUCCESSFUL_STATUS_CODE from env is applied', () {
      final env = OdinEnvironment.resolveForCli(
        environmentForTesting: const {'SUCCESSFUL_STATUS_CODE': '201'},
      );
      expect(env.successfulStatusCode, 201);
    });
  });
}
