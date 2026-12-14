//! Browser entry point for the wasm build (`zig build web` →
//! web/ytmusic.wasm). Exports the C ABI that web/app.js drives;
//! HTTP goes through the host's `ytm.fetch` import (the host-fetch
//! transport in src/client.zig), so no sockets are needed.
//!
//! Memory protocol: ytm_search returns a malloc'd JSON string;
//! JS reads `ytm_result_len()` bytes from the returned pointer and
//! frees it with ytm_free. ytm_alloc/ytm_free/ytm_setResponse are
//! exported from src/client.zig.

const std = @import("std");
const ytmusic = @import("ytmusic");

var threaded: std.Io.Threaded = .init_single_threaded;
var api: ?*ytmusic.client.YtMusic = null;
var result_len: usize = 0;

/// WASI entry point (instantiation calls this once, then JS drives
/// the exports below).
pub fn main() void {}

export fn ytm_version() [*:0] const u8 {
    return "ytmusic-zig web (wasm32-wasi)";
}

fn getApi() !*ytmusic.client.YtMusic {
    if (api) |a| return a;
    const a = try ytmusic.client.YtMusic.anonymous(std.heap.page_allocator, threaded.io());
    api = a;
    return a;
}

/// Searches songs and returns a malloc'd JSON array of track objects
/// (models.Track.toValue shape), or null on failure.
export fn ytm_search(query_ptr: [*]const u8, query_len: usize) ?[*]u8 {
    const owned = searchImpl(query_ptr[0..query_len]) catch |err| {
        std.log.err("ytmusic-web: search failed: {s}", .{@errorName(err)});
        return null;
    };
    return owned;
}

fn searchImpl(query: []const u8) ![*]u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const yt = try getApi();
    const tracks = try ytmusic.search.searchSongs(yt, a, query);
    var arr = ytmusic.nav.makeArr(a);
    for (tracks) |*t| try arr.append(try t.toValue(a));
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try buf.print(a, "{f}", .{std.json.fmt(ytmusic.nav.Value{ .array = arr }, .{})});
    const owned = try std.heap.page_allocator.dupe(u8, buf.items);
    result_len = owned.len;
    return owned.ptr;
}

/// Length in bytes of the last ytm_search result.
export fn ytm_result_len() usize {
    return result_len;
}
