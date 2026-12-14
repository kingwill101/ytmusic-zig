//! Mechanical port of `src/history.rs`. The playback ping URL is built
//! with the player's query helpers (host swap + appended params).

const std = @import("std");
const client = @import("client.zig");
const context = @import("context.zig");
const nav = @import("nav.zig");
const player = @import("player.zig");

const Allocator = std.mem.Allocator;
const YtMusic = client.YtMusic;
const Value = nav.Value;

/// The host the web player sends its playback ping to.
const PING_HOST = "music.youtube.com";

/// Port of `history::playback_ping`.
pub fn playbackPing(alloc: Allocator, response: *const Value, cpn: []const u8) ?[]u8 {
    const base = nav.pointer(response, "/playbackTracking/videostatsPlaybackUrl/baseUrl") orelse return null;
    const base_text = nav.asStr(base) orelse return null;
    // Swap the host: scheme://host/path...
    const scheme_end = std.mem.indexOf(u8, base_text, "://") orelse return null;
    const after_scheme = base_text[scheme_end + 3 ..];
    const path_start = std.mem.indexOfScalar(u8, after_scheme, '/') orelse after_scheme.len;
    var url: std.ArrayList(u8) = .empty;
    defer url.deinit(alloc);
    url.appendSlice(alloc, base_text[0 .. scheme_end + 3]) catch return null;
    url.appendSlice(alloc, PING_HOST) catch return null;
    url.appendSlice(alloc, after_scheme[path_start..]) catch return null;
    const with_params = player.setQueryParams(alloc, url.items, &.{
        .{ "ver", "2" },
        .{ "c", context.Client.music.name() },
        .{ "cpn", cpn },
    }) catch return null;
    return with_params;
}

/// Port of `YtMusic::record_play`.
pub fn recordPlay(self: *YtMusic, alloc: Allocator, video_id: []const u8) client.Error!void {
    if (!self.isAuthenticated()) return;
    const cpn = try context.randomString(self.io, alloc, 16);
    defer alloc.free(cpn);
    var obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &obj, "videoId", video_id);
    try nav.setStr(alloc, &obj, "cpn", cpn);
    try nav.setBool(alloc, &obj, "contentCheckOk", true);
    try nav.setBool(alloc, &obj, "racyCheckOk", true);
    const response = try client.execute(self, alloc, "player", .music, .{ .object = obj });
    const url = playbackPing(alloc, &response, cpn) orelse {
        self.setLastError("the player names no playback ping for {s}", .{video_id});
        return error.Failed;
    };
    defer alloc.free(url);
    try client.ping(self, alloc, url);
    std.log.debug("history: recorded a play of {s}", .{video_id});
}

test "moves the ping and adds the nonce" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const response = try std.json.parseFromSlice(Value, a, "{\"playbackTracking\":{\"videostatsPlaybackUrl\":{\"baseUrl\":\"https://s.youtube.com/api/stats/playback?cl=1&docid=abc&ei=x\"}}}", .{});
    const url = playbackPing(a, &response.value, "nonce").?;
    try std.testing.expectEqualStrings("https://music.youtube.com/api/stats/playback?cl=1&docid=abc&ei=x&ver=2&c=WEB_REMIX&cpn=nonce", url);
}

test "needs a ping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const response = try std.json.parseFromSlice(Value, a, "{}", .{});
    try std.testing.expect(playbackPing(a, &response.value, "nonce") == null);
}
