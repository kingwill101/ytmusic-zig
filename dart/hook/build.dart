import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_zig/native_toolchain_zig.dart';
import 'package:path/path.dart' as p;

Future<void> main(List<String> arguments) async {
  await build(arguments, (input, output) async {
    if (!input.config.buildCodeAssets) return;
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
      // zig/ is a thin wrapper project that depends on the ytmusic
      // package in the repo root via zig.zon (see zig/build.zig.zon).
      zigDir: 'zig',
      libraryName: 'ytmusic',
      optimization: Optimization.releaseFast,
      extraArguments: extraArguments,
    ).run(input: input, output: output);
    addYtmusicSourceDependencies(input.packageRoot, output.dependencies);
  });
}

/// The zig/ wrapper depends on the ytmusic package in the repo
/// root via a zig.zon path dependency, so ZigBuilder's own
/// dependency tracking (which only sees zig/'s zon `paths`) would
/// miss edits to the ytmusic sources. Register them explicitly so
/// the hook reruns when they change.
void addYtmusicSourceDependencies(
  Uri packageRoot,
  HookOutputDependenciesBuilder dependencies,
) {
  // Platform.script points to the compiled hook under .dart_tool.
  final repoRoot = Directory.fromUri(packageRoot).parent;
  for (final rel in ['src', 'assets', 'vendor/quickjs']) {
    final dir = Directory(p.join(repoRoot.path, rel));
    if (!dir.existsSync()) continue;
    for (final entity in dir.listSync(recursive: true)) {
      if (entity is File) dependencies.add(entity.uri);
    }
  }
  for (final rel in ['build.zig', 'build.zig.zon']) {
    final file = File(p.join(repoRoot.path, rel));
    if (file.existsSync()) dependencies.add(file.uri);
  }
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
