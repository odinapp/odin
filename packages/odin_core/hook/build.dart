import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

Future<({bool ok, String? swiftLibDir})> _buildAppleCryptoKitArchive(
  BuildInput input,
  BuildOutputBuilder output,
  String archivePath,
) async {
  final targetOS = input.config.code.targetOS;
  if (targetOS != OS.macOS && targetOS != OS.iOS) {
    return (ok: false, swiftLibDir: null);
  }
  if (!Platform.isMacOS) {
    throw StateError(
      'odin_core hook: Apple target ($targetOS) requires macOS Xcode toolchain for CryptoKit',
    );
  }

  final arch = switch (input.config.code.targetArchitecture) {
    Architecture.arm64 => 'arm64',
    Architecture.x64 => 'x86_64',
    _ => null,
  };
  if (arch == null) {
    throw StateError(
      'odin_core hook: unsupported Apple architecture ${input.config.code.targetArchitecture}',
    );
  }

  String sdk;
  String triple;
  if (targetOS == OS.macOS) {
    sdk = 'macosx';
    final ver = input.config.code.macOS.targetVersion;
    triple = '$arch-apple-macos$ver.0';
  } else {
    final isSim = input.config.code.iOS.targetSdk == IOSSdk.iPhoneSimulator;
    sdk = isSim ? 'iphonesimulator' : 'iphoneos';
    final ver = input.config.code.iOS.targetVersion;
    triple = isSim
        ? '$arch-apple-ios$ver.0-simulator'
        : '$arch-apple-ios$ver.0';
  }

  final sdkRes = await Process.run('xcrun', ['--sdk', sdk, '--show-sdk-path']);
  if (sdkRes.exitCode != 0) {
    throw StateError(
      'odin_core hook: xcrun --sdk $sdk --show-sdk-path failed (${sdkRes.exitCode}): ${sdkRes.stderr}',
    );
  }
  final sdkPath = (sdkRes.stdout as String).trim();

  final swiftcPathRes = await Process.run('xcrun', ['--find', 'swiftc']);
  String? swiftLibDir;
  if (swiftcPathRes.exitCode == 0) {
    // .../Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc -> .../usr/lib/swift/<sdk>
    final swiftcDir = File((swiftcPathRes.stdout as String).trim()).parent;
    final candidate = Directory('${swiftcDir.parent.path}/lib/swift/$sdk');
    if (candidate.existsSync()) swiftLibDir = candidate.path;
  }

  final swiftFile = input.packageRoot
      .resolve('native/odin_apple_crypto.swift')
      .toFilePath();
  output.dependencies.add(Uri.file(swiftFile));

  final res = await Process.run('xcrun', [
    '--sdk',
    sdk,
    'swiftc',
    '-O',
    '-parse-as-library',
    '-emit-library',
    '-static',
    '-target',
    triple,
    '-sdk',
    sdkPath,
    swiftFile,
    '-o',
    archivePath,
  ]);
  if (res.exitCode != 0) {
    throw StateError(
      'odin_core hook: swiftc CryptoKit build failed (${res.exitCode}): ${res.stderr}',
    );
  }
  return (ok: true, swiftLibDir: swiftLibDir);
}

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) {
      return;
    }

    final outDir = input.outputDirectory.toFilePath();
    final appleArchive = '${outDir}libodin_apple_crypto.a';
    final apple = await _buildAppleCryptoKitArchive(
      input,
      output,
      appleArchive,
    );

    final cbuilder = CBuilder.library(
      name: 'odin_crypto',
      assetName: 'src/native_crypto_ffi.dart',
      sources: ['native/odin_crypto.c'],
      includes: ['native'],
      std: 'c11',
      optimizationLevel: OptimizationLevel.o3,
      defines: apple.ok ? const {'ODIN_USE_APPLE_CRYPTOKIT': '1'} : const {},
      frameworks: apple.ok
          ? const ['Foundation', 'CryptoKit']
          : const ['Foundation'],
      libraries: apple.ok ? const ['odin_apple_crypto'] : const [],
      libraryDirectories: apple.ok
          ? [outDir, if (apple.swiftLibDir != null) apple.swiftLibDir!]
          : const [],
    );
    await cbuilder.run(input: input, output: output);
  });
}
