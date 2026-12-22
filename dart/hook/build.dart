import 'dart:io';

import 'package:native_prebuilt/hooks.dart';

/// Resolves the Zig library from `binary/<target>/` inside the package
/// (see native_prebuilt.yaml). In a source checkout without bundles,
/// falls back to building from `zig/` via the recipe in
/// native_prebuilt.yaml; set `hooks.user_defines.ytmusic.build_from_source: true`
/// to always build from source.
Future<void> main(List<String> args) => nativePrebuiltBuild(
  args,
  bundledDirectory: 'binary',
  sourceDependencies: (input) => [
    // zig/ depends on the ytmusic package in the repo root via a
    // zig.zon path dependency, so track those sources explicitly.
    ..._filesUnder(input.packageRoot.resolve('../src')),
    ..._filesUnder(input.packageRoot.resolve('../assets')),
    ..._filesUnder(input.packageRoot.resolve('../vendor/quickjs')),
    input.packageRoot.resolve('../build.zig'),
    input.packageRoot.resolve('../build.zig.zon'),
    input.packageRoot.resolve('zig/build.zig'),
    input.packageRoot.resolve('zig/build.zig.zon'),
  ],
);

Iterable<Uri> _filesUnder(Uri dir) {
  final directory = Directory.fromUri(dir);
  if (!directory.existsSync()) return const [];
  return directory
      .listSync(recursive: true)
      .whereType<File>()
      .map((file) => file.uri);
}
