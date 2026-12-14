// FFI bindings for the Zig ytmusic C ABI (src/capi.zig).
//
// Hand-written: native_toolchain_zig's bindings generator (0.2.0)
// does not run on Zig 0.16 yet (its dump tool uses the removed
// `std.process.argsAlloc`). Regenerate or adjust by hand when the
// C ABI in src/capi.zig changes.
//
// Asset id must match `assetName` in hook/build.dart.

import 'dart:ffi' as ffi;

import 'package:ffi/ffi.dart' show Utf8;

const _asset = 'package:ytmusic/ytmusic_ffi.dart';

@ffi.Native<ffi.Pointer<Utf8> Function()>(assetId: _asset)
external ffi.Pointer<Utf8> ytm_version();

@ffi.Native<ffi.Pointer<ffi.Void> Function(ffi.IntPtr)>(assetId: _asset)
external ffi.Pointer<ffi.Void> ytm_alloc(int len);

@ffi.Native<ffi.Void Function(ffi.Pointer<ffi.Void>)>(assetId: _asset)
external void ytm_free(ffi.Pointer<ffi.Void> ptr);

@ffi.Native<ffi.Void Function(ffi.Pointer<Utf8>)>(assetId: _asset)
external void ytm_free_str(ffi.Pointer<Utf8> ptr);

@ffi.Native<ffi.Pointer<ffi.Void> Function()>(assetId: _asset)
external ffi.Pointer<ffi.Void> ytm_anonymous_create();

@ffi.Native<ffi.Pointer<ffi.Void> Function(ffi.Pointer<Utf8>)>(
  assetId: _asset,
)
external ffi.Pointer<ffi.Void> ytm_with_cookies_create(
  ffi.Pointer<Utf8> cookies,
);

@ffi.Native<ffi.Void Function(ffi.Pointer<ffi.Void>)>(assetId: _asset)
external void ytm_destroy(ffi.Pointer<ffi.Void> handle);

@ffi.Native<ffi.Pointer<Utf8> Function(ffi.Pointer<ffi.Void>)>(
  assetId: _asset,
)
external ffi.Pointer<Utf8> ytm_last_error(ffi.Pointer<ffi.Void> handle);

@ffi.Native<
  ffi.Pointer<Utf8> Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>)
>(assetId: _asset)
external ffi.Pointer<Utf8> ytm_search_songs(
  ffi.Pointer<ffi.Void> handle,
  ffi.Pointer<Utf8> query,
);

@ffi.Native<
  ffi.Pointer<Utf8> Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>)
>(assetId: _asset)
external ffi.Pointer<Utf8> ytm_search_albums(
  ffi.Pointer<ffi.Void> handle,
  ffi.Pointer<Utf8> query,
);

@ffi.Native<
  ffi.Pointer<Utf8> Function(ffi.Pointer<ffi.Void>, ffi.Pointer<Utf8>)
>(assetId: _asset)
external ffi.Pointer<Utf8> ytm_search_playlists(
  ffi.Pointer<ffi.Void> handle,
  ffi.Pointer<Utf8> query,
);
