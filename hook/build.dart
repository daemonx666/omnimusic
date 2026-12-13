import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

Future<void> main(List<String> args) => build(args, (input, output) async {
  if (!input.config.buildCodeAssets) return;
  final os = input.config.code.targetOS;
  await CBuilder.library(
    name: 'omni_js',
    assetName: 'js',
    sources: ['native/bridge.c', 'native/quickjs/quickjs-amalgam.c'],
    defines: {
      '_GNU_SOURCE': null,
      if (os == OS.windows) '_WIN32_WINNT': '0x0601',
    },
    std: os == OS.windows ? 'c11' : 'gnu11',
    flags: os == OS.windows ? ['/experimental:c11atomics', '/utf-8'] : [],
    libraries: [if (os == OS.android || os == OS.linux) 'm'],
  ).run(input: input, output: output);
});
