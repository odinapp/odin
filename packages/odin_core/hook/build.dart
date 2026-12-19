import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) {
      return;
    }

    final cbuilder = CBuilder.library(
      name: 'odin_crypto',
      assetName: 'src/native_crypto_ffi.dart',
      sources: ['native/odin_crypto.c'],
      includes: ['native'],
      std: 'c11',
      optimizationLevel: OptimizationLevel.o3,
    );
    await cbuilder.run(input: input, output: output);
  });
}
