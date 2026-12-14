//! Mechanical port of `src/search.rs`. The tokio `join!` of songs+videos
//! became a detached video thread whose box is polled with the 5s
//! deadline; a timed-out video search keeps running detached (its box
//! is freed by the thread) while the songs go out without it.

const std = @import("std");
const client = @import("client.zig");
const models = @import("models.zig");
const nav = @import("nav.zig");
const parse = @import("parse.zig");
const util = @import("util.zig");

const Allocator = std.mem.Allocator;
const YtMusic = client.YtMusic;
const Value = nav.Value;

pub const SONGS = "EgWKAQIIAQ%3D%3D";
pub const VIDEOS = "EgWKAQIQAQ%3D%3D";
pub const ALBUMS = "EgWKAQIYAQ%3D%3D";
pub const ARTISTS = "EgWKAQIgAQ%3D%3D";
pub const PLAYLISTS = "EgWKAQIoAQ%3D%3D";

const VIDEO_TIMEOUT_NS: i96 = 5 * std.time.ns_per_s;

const VideoBox = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    done: bool = false,
    tracks: ?[]models.Track = null,
};

fn videoWorker(box: *VideoBox, api: *YtMusic, alloc: Allocator, query: []const u8) void {
    const found = searchTracks(api, alloc, query, VIDEOS, true) catch null;
    box.mutex.lockUncancelable(box.io);
    box.tracks = found;
    box.done = true;
    box.mutex.unlock(box.io);
    alloc.destroy(box);
}

/// Port of `YtMusic::search_songs`.
pub fn searchSongs(self: *YtMusic, alloc: Allocator, query: []const u8) client.Error![]models.Track {
    if (!util.supports_threads) {
        // No detached video search on single-threaded targets.
        return searchSongsWith(self, alloc, query, true);
    }
    const box = alloc.create(VideoBox) catch return error.OutOfMemory;
    box.* = .{ .io = self.io };
    const thread = std.Thread.spawn(.{}, videoWorker, .{ box, self, alloc, query }) catch {
        alloc.destroy(box);
        return searchSongsWith(self, alloc, query, true);
    };
    thread.detach();

    const songs = try searchSongsWith(self, alloc, query, true);
    var tracks: std.ArrayList(models.Track) = .empty;
    errdefer tracks.deinit(alloc);
    try tracks.appendSlice(alloc, songs);

    const deadline = util.monotonicNow(self.io).nanoseconds + VIDEO_TIMEOUT_NS;
    while (util.monotonicNow(self.io).nanoseconds < deadline) {
        box.mutex.lockUncancelable(self.io);
        const done = box.done;
        const videos = box.tracks;
        box.mutex.unlock(self.io);
        if (done) {
            if (videos) |found| {
                for (found) |video| {
                    var known = false;
                    for (tracks.items) |existing| {
                        if (existing.video_id != null and video.video_id != null and
                            std.mem.eql(u8, existing.video_id.?, video.video_id.?)) known = true;
                    }
                    if (!known) try tracks.append(alloc, video);
                }
            }
            alloc.destroy(box);
            return tracks.toOwnedSlice(alloc);
        }
        std.Io.sleep(self.io, .fromMilliseconds(5), .awake) catch {};
    }
    // Timed out: the detached thread still owns and frees the box.
    return tracks.toOwnedSlice(alloc);
}

/// Port of `YtMusic::search_songs_with`.
pub fn searchSongsWith(self: *YtMusic, alloc: Allocator, query: []const u8, use_auth: bool) client.Error![]models.Track {
    return searchTracks(self, alloc, query, SONGS, use_auth);
}

fn searchPayload(alloc: Allocator, query: []const u8, params: []const u8) Allocator.Error!Value {
    var obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &obj, "query", query);
    try nav.setStr(alloc, &obj, "params", params);
    return .{ .object = obj };
}

fn searchTracks(self: *YtMusic, alloc: Allocator, query: []const u8, params: []const u8, use_auth: bool) client.Error![]models.Track {
    const payload = try searchPayload(alloc, query, params);
    const response = try client.executeWith(self, alloc, "search", .music, payload, use_auth);
    var tracks: std.ArrayList(models.Track) = .empty;
    errdefer tracks.deinit(alloc);
    const shelves = try parse.findRenderers(alloc, &response, "musicShelfRenderer");
    defer alloc.free(shelves);
    for (shelves) |shelf| {
        for (nav.items(shelf, &.{"contents"})) |*item| {
            if (try parse.listItemTrack(alloc, item)) |track| {
                if (track.video_id != null) try tracks.append(alloc, track);
            }
        }
    }
    return tracks.toOwnedSlice(alloc);
}

/// Port of `YtMusic::search_albums`.
pub fn searchAlbums(self: *YtMusic, alloc: Allocator, query: []const u8) client.Error![]models.Album {
    return searchAlbumsWith(self, alloc, query, true);
}

/// Port of `YtMusic::search_albums_with`.
pub fn searchAlbumsWith(self: *YtMusic, alloc: Allocator, query: []const u8, use_auth: bool) client.Error![]models.Album {
    const payload = try searchPayload(alloc, query, ALBUMS);
    const response = try client.executeWith(self, alloc, "search", .music, payload, use_auth);
    var albums: std.ArrayList(models.Album) = .empty;
    errdefer albums.deinit(alloc);
    const shelves = try parse.findRenderers(alloc, &response, "musicShelfRenderer");
    defer alloc.free(shelves);
    for (shelves) |shelf| {
        for (nav.items(shelf, &.{"contents"})) |*item| {
            if (try parse.listItemAlbum(alloc, item)) |album| try albums.append(alloc, album);
        }
    }
    return albums.toOwnedSlice(alloc);
}

/// Port of `YtMusic::search_playlists`.
pub fn searchPlaylists(self: *YtMusic, alloc: Allocator, query: []const u8) client.Error![]models.Playlist {
    return searchPlaylistsWith(self, alloc, query, true);
}

/// Port of `YtMusic::search_playlists_with`.
pub fn searchPlaylistsWith(self: *YtMusic, alloc: Allocator, query: []const u8, use_auth: bool) client.Error![]models.Playlist {
    const payload = try searchPayload(alloc, query, PLAYLISTS);
    const response = try client.executeWith(self, alloc, "search", .music, payload, use_auth);
    var playlists: std.ArrayList(models.Playlist) = .empty;
    errdefer playlists.deinit(alloc);
    const shelves = try parse.findRenderers(alloc, &response, "musicShelfRenderer");
    defer alloc.free(shelves);
    for (shelves) |shelf| {
        for (nav.items(shelf, &.{"contents"})) |*item| {
            if (try parse.listItemPlaylist(alloc, item)) |playlist| try playlists.append(alloc, playlist);
        }
    }
    return playlists.toOwnedSlice(alloc);
}

/// Port of `YtMusic::search_suggestions`.
pub fn searchSuggestions(self: *YtMusic, alloc: Allocator, input: []const u8) client.Error![][]u8 {
    var obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &obj, "input", input);
    const response = try client.execute(self, alloc, "music/get_search_suggestions", .music, .{ .object = obj });
    var out: std.ArrayList([]u8) = .empty;
    errdefer out.deinit(alloc);
    const suggestions = try parse.findRenderers(alloc, &response, "searchSuggestionRenderer");
    defer alloc.free(suggestions);
    for (suggestions) |suggestion| {
        if (nav.runText(alloc, suggestion, &.{"suggestion"})) |text| try out.append(alloc, text);
    }
    return out.toOwnedSlice(alloc);
}
