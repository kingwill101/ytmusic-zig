// Declaration-only root for Dart FFI bindings generation.
//
// The real C ABI lives in ../../src/capi.zig and is built through
// build.zig in this directory. This file is never compiled into the
// library; it exists so `native_toolchain_zig` can generate
// ../lib/ytmusic_ffi.dart without walking the full Zig source tree
// (the 0.3.0 extractor crashes on slice types and on typeless
// `union(enum)` members in internal modules).
//
// Keep these signatures in sync with ../../src/capi.zig. Pointer
// optionality is not written here because it is invisible at the C
// ABI level (a null pointer is still a pointer) and the generator
// cannot parse optional many-pointers.
//
// Regenerate from the dart/ directory:
//
//   dart run native_toolchain_zig:zig bindings \
//     --output lib/ytmusic_ffi.dart \
//     --root-source-file ffi_root.zig --link-libc

pub export fn ytm_version() [*:0]const u8 {
    unreachable;
}

pub export fn ytm_alloc(len: usize) [*]u8 {
    unreachable;
}

pub export fn ytm_free(ptr: [*]u8) void {
    unreachable;
}

pub export fn ytm_free_str(ptr: [*:0]u8) void {
    unreachable;
}

pub export fn ytm_anonymous_create() ?*anyopaque {
    unreachable;
}

pub export fn ytm_with_cookies_create(cookies: [*:0]const u8) ?*anyopaque {
    unreachable;
}

pub export fn ytm_destroy(handle: *anyopaque) void {
    unreachable;
}

pub export fn ytm_last_error(handle: *anyopaque) [*:0]u8 {
    unreachable;
}

pub export fn ytm_search_songs(handle: *anyopaque, query: [*:0]const u8) [*:0]u8 {
    unreachable;
}

pub export fn ytm_search_albums(handle: *anyopaque, query: [*:0]const u8) [*:0]u8 {
    unreachable;
}

pub export fn ytm_search_playlists(handle: *anyopaque, query: [*:0]const u8) [*:0]u8 {
    unreachable;
}

pub export fn ytm_best_audio(handle: *anyopaque, video_id: [*:0]const u8) [*:0]u8 {
    unreachable;
}

pub export fn ytm_renewed_audio(
    handle: *anyopaque,
    video_id: [*:0]const u8,
    itag: u32,
    from_client: u32,
) [*:0]u8 {
    unreachable;
}
