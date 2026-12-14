//! Mechanical port of `src/radio.rs`.

const std = @import("std");
const client = @import("client.zig");
const models = @import("models.zig");
const nav = @import("nav.zig");
const parse = @import("parse.zig");

const Allocator = std.mem.Allocator;
const YtMusic = client.YtMusic;

/// Port of `YtMusic::track_radio`.
pub fn trackRadio(self: *YtMusic, alloc: Allocator, video_id: []const u8) client.Error![]models.Track {
    const playlist_id = try std.fmt.allocPrint(alloc, "RDAMVM{s}", .{video_id});
    defer alloc.free(playlist_id);
    var obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &obj, "videoId", video_id);
    try nav.setStr(alloc, &obj, "playlistId", playlist_id);
    try nav.setBool(alloc, &obj, "enablePersistentPlaylistPanel", true);
    try nav.setStr(alloc, &obj, "tunerSettingValue", "AUTOMIX_SETTING_NORMAL");
    const response = try client.execute(self, alloc, "next", .music, .{ .object = obj });
    var tracks: std.ArrayList(models.Track) = .empty;
    errdefer tracks.deinit(alloc);
    const panels = try parse.findRenderers(alloc, &response, "playlistPanelRenderer");
    defer alloc.free(panels);
    for (panels) |panel| {
        for (nav.items(panel, &.{"contents"})) |*item| {
            if (try parse.panelTrack(alloc, item)) |track| try tracks.append(alloc, track);
        }
    }
    return tracks.toOwnedSlice(alloc);
}
