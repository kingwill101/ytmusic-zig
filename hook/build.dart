import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_zig/native_toolchain_zig.dart';

Future<void> main(List<String> arguments) async {
  await build(arguments, (input, output) async {
    final code = input.config.code;
    final extraArguments = <String>[
      '-Dlinkage=${switch (code.linkModePreference) {
        LinkModePreference.static || LinkModePreference.preferStatic => 'static',
        _ => 'dynamic',
      }}',
    ];
    if (code.targetOS == OS.android) {
      final ndk = findNdkDirectory();
      if (ndk != null) extraArguments.add('-Dndk=$ndk');
    }
    if (code.targetOS == OS.iOS) {
      final sdkroot = Platform.environment['SDKROOT'];
      if (sdkroot != null && Directory(sdkroot).existsSync()) {
        extraArguments.add('-Dios-sysroot=$sdkroot');
      }
    }
    await ZigBuilder(
      assetName: 'ytmusic_ffi.dart',
      zigDir: '.',
      libraryName: 'ytmusic',
      optimization: Optimization.releaseFast,
      extraArguments: extraArguments,
    ).run(input: input, output: output);
  });
}

/// Finds the newest Android NDK under the usual SDK locations
/// (mirrors the autodetection in build.zig; passing it explicitly
/// keeps the hook independent of the zig build's environment).
String? findNdkDirectory() {
  final env = Platform.environment;
  final direct = env['ANDROID_NDK_HOME'];
  if (direct != null && Directory(direct).existsSync()) return direct;
  final roots = <String>[
    if (env['ANDROID_SDK_ROOT'] != null) '${env['ANDROID_SDK_ROOT']}/ndk',
    if (env['ANDROID_HOME'] != null) '${env['ANDROID_HOME']}/ndk',
    if (env['HOME'] != null) '${env['HOME']}/Android/Sdk/ndk',
    if (env['HOME'] != null) '${env['HOME']}/Library/Android/sdk/ndk',
  ];
  String? best;
  for (final root in roots) {
    final dir = Directory(root);
    if (!dir.existsSync()) continue;
    for (final entity in dir.listSync()) {
      if (entity is! Directory) continue;
      if (best == null || entity.path.compareTo(best) > 0) best = entity.path;
    }
  }
  return best;
}
