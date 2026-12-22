//! C ABI for FFI hosts (Dart via native_toolchain_zig, other embedding
//! languages). String results are NUL-terminated, allocated with the
//! page allocator, and must be freed with `ytm_free_str`. Handles are
//! opaque `*YtMusic` pointers from `ytm_anonymous_create` /
//! `ytm_with_cookies_create`, released with `ytm_destroy`.
//!
//! The wasm demo's JS host also uses `ytm_alloc`/`ytm_free` here for
//! response buffers (see web/app.js); `ytm_setResponse` itself stays
//! with the host-fetch transport in client.zig.

const std = @import("std");
const client = @import("client.zig");
const context = @import("context.zig");
const nav = @import("nav.zig");
const player = @import("player.zig");
const search = @import("search.zig");

const Allocator = std.mem.Allocator;
const Value = nav.Value;

var shared_io: std.Io = undefined;
var android_vtable: std.Io.VTable = undefined;
var threaded: std.Io.Threaded = undefined;
/// 0 = uninitialized, 1 = initializing, 2 = ready.
var threaded_state: std.atomic.Value(u8) = .init(0);

extern fn ytm_android_prepare_signals() c_int;

fn io() std.Io {
    if (threaded_state.load(.acquire) == 2) return shared_io;
    if (threaded_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
        if (comptime @import("builtin").abi.isAndroid()) {
            // Threaded.init unconditionally changes process signal dispositions.
            // Start with its signal-free initializer and enable worker threads
            // only when Bionic can safely handle syscall cancellation.
            threaded = .init_single_threaded;
            threaded.allocator = std.heap.page_allocator;
            if (ytm_android_prepare_signals() == 0) {
                threaded.async_limit = .limited(@max(1, (std.Thread.getCpuCount() catch 2) -| 1));
                threaded.concurrent_limit = .unlimited;
            }
            shared_io = threaded.io();
            android_vtable = shared_io.vtable.*;
            android_vtable.netLookup = @import("android_dns.zig").lookup;
            shared_io.vtable = &android_vtable;
        } else {
            threaded = .init(std.heap.page_allocator, .{});
            shared_io = threaded.io();
        }
        threaded_state.store(2, .release);
    } else {
        while (threaded_state.load(.acquire) != 2) std.Thread.yield() catch {};
    }
    return shared_io;
}

fn dupeZ(text: []const u8) Allocator.Error![*:0]u8 {
    const out = try std.heap.page_allocator.alloc(u8, text.len + 1);
    @memcpy(out[0..text.len], text);
    out[text.len] = 0;
    return @ptrCast(out.ptr);
}

fn valueJson(a: Allocator, value: Value) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    try buf.print(a, "{f}", .{std.json.fmt(value, .{})});
    return buf.toOwnedSlice(a);
}

pub export fn ytm_version() [*:0]const u8 {
    return "ytmusic-zig 0.1.0";
}

/// Allocator for host-held buffers crossing the boundary (libc
/// malloc). Paired with `ytm_free`.
pub export fn ytm_alloc(len: usize) ?[*]u8 {
    const p = std.c.malloc(len) orelse return null;
    return @ptrCast(p);
}

/// Frees a buffer from `ytm_alloc`.
pub export fn ytm_free(ptr: [*]u8) void {
    std.c.free(ptr);
}

/// Frees a string returned by this API (search results, last error).
pub export fn ytm_free_str(ptr: [*:0]u8) void {
    var len: usize = 0;
    while (ptr[len] != 0) len += 1;
    std.heap.page_allocator.free(ptr[0 .. len + 1]);
}

/// Creates an anonymous (signed-out) client. Null on failure.
pub export fn ytm_anonymous_create() ?*client.YtMusic {
    return client.YtMusic.anonymous(std.heap.page_allocator, io()) catch null;
}

/// Creates a signed-in client from a `Cookie` header value.
pub export fn ytm_with_cookies_create(cookies: [*:0]const u8) ?*client.YtMusic {
    return client.YtMusic.withCookies(std.heap.page_allocator, io(), std.mem.span(cookies)) catch null;
}

/// Releases a client from `ytm_*_create`.
pub export fn ytm_destroy(handle: *client.YtMusic) void {
    handle.deinit();
}

/// The message behind the handle's last failure ("" if none).
/// Caller owns the result; free with `ytm_free_str`.
pub export fn ytm_last_error(handle: *client.YtMusic) [*:0]u8 {
    const text = handle.lastError() orelse "";
    return dupeZ(text) catch blk: {
        const empty = std.heap.page_allocator.alloc(u8, 1) catch unreachable;
        empty[0] = 0;
        break :blk @ptrCast(empty.ptr);
    };
}

fn searchToJson(handle: *client.YtMusic, query: []const u8, comptime listFn: anytype) ?[*:0]u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = listFn(handle, a, query) catch return null;
    var arr = nav.makeArr(a);
    for (items) |*item| arr.append(item.toValue(a) catch return null) catch return null;
    const json = valueJson(a, .{ .array = arr }) catch return null;
    return dupeZ(json) catch return null;
}

/// Searches songs; returns a JSON array of track objects
/// (models.Track.toValue shape), or null on failure (see
/// ytm_last_error). Caller frees with `ytm_free_str`.
pub export fn ytm_search_songs(handle: *client.YtMusic, query: [*:0]const u8) ?[*:0]u8 {
    return searchToJson(handle, std.mem.span(query), search.searchSongs);
}

/// Searches albums; same contract as `ytm_search_songs`.
pub export fn ytm_search_albums(handle: *client.YtMusic, query: [*:0]const u8) ?[*:0]u8 {
    return searchToJson(handle, std.mem.span(query), search.searchAlbums);
}

/// Searches playlists; same contract as `ytm_search_songs`.
pub export fn ytm_search_playlists(handle: *client.YtMusic, query: [*:0]const u8) ?[*:0]u8 {
    return searchToJson(handle, std.mem.span(query), search.searchPlaylists);
}

/// Resolves the best audio format for a video; returns a JSON object
/// (models.AudioFormat fields including from_client), or null on
/// failure (see ytm_last_error). Caller frees with `ytm_free_str`.
fn audioToJson(a: Allocator, format: anytype) ?[*:0]u8 {
    var obj = nav.makeObj(a) catch return null;
    nav.setU64(a, &obj, "itag", format.itag) catch return null;
    nav.setU64(a, &obj, "from_client", format.from_client.renewalId()) catch return null;
    nav.setStr(a, &obj, "url", format.url) catch return null;
    nav.setStr(a, &obj, "mime", format.mime) catch return null;
    nav.setStr(a, &obj, "codec", format.codec) catch return null;
    nav.setU64(a, &obj, "bitrate", format.bitrate) catch return null;
    nav.setOptU64(a, &obj, "duration_ms", format.duration_ms) catch return null;
    nav.setOptU64(a, &obj, "content_length", format.content_length) catch return null;
    nav.set(a, &obj, "loudness_db", if (format.loudness_db) |db| Value{ .float = @floatCast(db) } else Value.null) catch return null;
    nav.setStr(a, &obj, "user_agent", format.user_agent) catch return null;
    const json = valueJson(a, .{ .object = obj }) catch return null;
    return dupeZ(json) catch return null;
}

pub export fn ytm_best_audio(handle: *client.YtMusic, video_id: [*:0]const u8) ?[*:0]u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const format = player.bestAudio(handle, a, std.mem.span(video_id)) catch return null;
    return audioToJson(a, format);
}

/// Renews an expired audio URL while preserving the original video, itag,
/// and client strategy. `from_client` is returned by `ytm_best_audio`;
/// it is not YouTube's public client id.
pub export fn ytm_renewed_audio(
    handle: *client.YtMusic,
    video_id: [*:0]const u8,
    itag: u32,
    from_client: u32,
) ?[*:0]u8 {
    const from = context.Client.fromRenewalId(from_client) orelse {
        handle.setLastError("unknown renewal client id: {d}", .{from_client});
        return null;
    };
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const format = player.renewedAudio(handle, a, std.mem.span(video_id), itag, from) catch return null;
    return audioToJson(a, format);
}

test "capi version and handle lifecycle" {
    try std.testing.expectEqualStrings("ytmusic-zig 0.1.0", std.mem.span(ytm_version()));
    const handle = ytm_anonymous_create() orelse return error.TestUnexpectedResult;
    defer ytm_destroy(handle);
    const err = ytm_last_error(handle);
    defer ytm_free_str(err);
    try std.testing.expectEqualStrings("", std.mem.span(err));
}
