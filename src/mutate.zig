//! Mechanical port of `src/mutate.rs`.

const std = @import("std");
const client = @import("client.zig");
const nav = @import("nav.zig");

const Allocator = std.mem.Allocator;
const YtMusic = client.YtMusic;
const Value = nav.Value;

fn stripVl(playlist_id: []const u8) []const u8 {
    var rest = playlist_id;
    while (std.mem.startsWith(u8, rest, "VL")) rest = rest[2..];
    return rest;
}

fn targetPayload(alloc: Allocator, key: []const u8, value: []const u8) Allocator.Error!Value {
    var target = try nav.makeObj(alloc);
    try nav.setStr(alloc, &target, key, value);
    var root = try nav.makeObj(alloc);
    try nav.set(alloc, &root, "target", .{ .object = target });
    return .{ .object = root };
}

fn likeEndpoint(liked: bool) []const u8 {
    return if (liked) "like/like" else "like/removelike";
}

/// Port of `YtMusic::rate_track`.
pub fn rateTrack(self: *YtMusic, alloc: Allocator, video_id: []const u8, liked: bool) client.Error!void {
    const payload = try targetPayload(alloc, "videoId", video_id);
    _ = try client.execute(self, alloc, likeEndpoint(liked), .music, payload);
}

/// Port of `YtMusic::rate_playlist`.
pub fn ratePlaylist(self: *YtMusic, alloc: Allocator, playlist_id: []const u8, saved: bool) client.Error!void {
    const payload = try targetPayload(alloc, "playlistId", playlist_id);
    _ = try client.execute(self, alloc, likeEndpoint(saved), .music, payload);
}

/// Port of `YtMusic::create_playlist`.
pub fn createPlaylist(self: *YtMusic, alloc: Allocator, title: []const u8) client.Error![]u8 {
    var obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &obj, "title", title);
    try nav.setStr(alloc, &obj, "privacyStatus", "PRIVATE");
    const response = try client.execute(self, alloc, "playlist/create", .music, .{ .object = obj });
    const id = nav.strField(&response, "playlistId") orelse {
        self.setLastError("create response has no playlistId", .{});
        return error.Failed;
    };
    return alloc.dupe(u8, id);
}

fn editPayload(alloc: Allocator, playlist_id: []const u8, actions: Value) Allocator.Error!Value {
    var obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &obj, "playlistId", stripVl(playlist_id));
    try nav.set(alloc, &obj, "actions", actions);
    return .{ .object = obj };
}

fn editPlaylist(self: *YtMusic, alloc: Allocator, playlist_id: []const u8, actions: Value) client.Error!void {
    const payload = try editPayload(alloc, playlist_id, actions);
    _ = try client.execute(self, alloc, "browse/edit_playlist", .music, payload);
}

fn actionObj(alloc: Allocator, action: []const u8) Allocator.Error!Value {
    var obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &obj, "action", action);
    return .{ .object = obj };
}

fn thumbnailKeyValue(alloc: Allocator) Allocator.Error!Value {
    var obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &obj, "name", "studio_square_thumbnail");
    try nav.setStr(alloc, &obj, "type", "PLAYLIST_IMAGE_TYPE_CUSTOM_THUMBNAIL");
    return .{ .object = obj };
}

/// Fails unless an `edit_playlist` reply reports success.
fn succeeded(self: *YtMusic, reply: *const Value) client.Error!void {
    const status = nav.strField(reply, "status");
    if (status) |text| {
        if (std.mem.eql(u8, text, "STATUS_SUCCEEDED")) return;
    }
    self.setLastError("YouTube refused the edit: {s}", .{status orelse "no status"});
    return error.Failed;
}

/// Port of `YtMusic::delete_playlist`.
pub fn deletePlaylist(self: *YtMusic, alloc: Allocator, playlist_id: []const u8) client.Error!void {
    var obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &obj, "playlistId", stripVl(playlist_id));
    _ = try client.execute(self, alloc, "playlist/delete", .music, .{ .object = obj });
}

/// Port of `YtMusic::rename_playlist`.
pub fn renamePlaylist(self: *YtMusic, alloc: Allocator, playlist_id: []const u8, title: []const u8) client.Error!void {
    var action = try actionObj(alloc, "ACTION_SET_PLAYLIST_NAME");
    try action.object.put(alloc, "playlistName", .{ .string = title });
    var actions = nav.makeArr(alloc);
    try actions.append(action);
    try editPlaylist(self, alloc, playlist_id, .{ .array = actions });
}

/// Port of `YtMusic::set_playlist_privacy`.
pub fn setPlaylistPrivacy(self: *YtMusic, alloc: Allocator, playlist_id: []const u8, public: bool) client.Error!void {
    var action = try actionObj(alloc, "ACTION_SET_PLAYLIST_PRIVACY");
    try action.object.put(alloc, "playlistPrivacy", .{ .string = if (public) "PUBLIC" else "PRIVATE" });
    var actions = nav.makeArr(alloc);
    try actions.append(action);
    try editPlaylist(self, alloc, playlist_id, .{ .array = actions });
}

/// Port of `YtMusic::set_playlist_thumbnail`.
pub fn setPlaylistThumbnail(self: *YtMusic, alloc: Allocator, playlist_id: []const u8, image: []const u8) client.Error!void {
    const blob = try client.uploadPlaylistImage(self, alloc, image);
    defer alloc.free(blob);
    var added = try nav.makeObj(alloc);
    try nav.set(alloc, &added, "imageKey", try thumbnailKeyValue(alloc));
    try nav.setStr(alloc, &added, "playlistScottyEncryptedBlobId", blob);
    var action = try actionObj(alloc, "ACTION_SET_CUSTOM_THUMBNAIL");
    try action.object.put(alloc, "addedCustomThumbnail", .{ .object = added });
    var actions = nav.makeArr(alloc);
    try actions.append(action);
    const payload = try editPayload(alloc, playlist_id, .{ .array = actions });
    const reply = client.execute(self, alloc, "browse/edit_playlist", .music, payload) catch |err| {
        const prev = self.lastError() orelse "failed";
        const wrapped = try std.fmt.allocPrint(self.alloc, "cannot attach the thumbnail: {s}", .{prev});
        self.alloc.free(self.err_value.?);
        self.err_value = wrapped;
        return err;
    };
    try succeeded(self, &reply);
}

/// Port of `YtMusic::remove_playlist_thumbnail`.
pub fn removePlaylistThumbnail(self: *YtMusic, alloc: Allocator, playlist_id: []const u8) client.Error!void {
    var action = try actionObj(alloc, "ACTION_REMOVE_CUSTOM_THUMBNAIL");
    try action.object.put(alloc, "deletedCustomThumbnail", try thumbnailKeyValue(alloc));
    var actions = nav.makeArr(alloc);
    try actions.append(action);
    const payload = try editPayload(alloc, playlist_id, .{ .array = actions });
    const reply = try client.execute(self, alloc, "browse/edit_playlist", .music, payload);
    try succeeded(self, &reply);
}

/// Port of `YtMusic::add_playlist_track`.
pub fn addPlaylistTrack(self: *YtMusic, alloc: Allocator, playlist_id: []const u8, video_id: []const u8) client.Error!void {
    var action = try actionObj(alloc, "ACTION_ADD_VIDEO");
    try action.object.put(alloc, "addedVideoId", .{ .string = video_id });
    try action.object.put(alloc, "dedupeOption", .{ .string = "DEDUPE_OPTION_SKIP" });
    var actions = nav.makeArr(alloc);
    try actions.append(action);
    try editPlaylist(self, alloc, playlist_id, .{ .array = actions });
}

/// Port of `YtMusic::remove_playlist_track`.
pub fn removePlaylistTrack(self: *YtMusic, alloc: Allocator, playlist_id: []const u8, video_id: []const u8, set_video_id: []const u8) client.Error!void {
    var action = try actionObj(alloc, "ACTION_REMOVE_VIDEO");
    try action.object.put(alloc, "setVideoId", .{ .string = set_video_id });
    try action.object.put(alloc, "removedVideoId", .{ .string = video_id });
    var actions = nav.makeArr(alloc);
    try actions.append(action);
    try editPlaylist(self, alloc, playlist_id, .{ .array = actions });
}
