//! Mechanical port of `src/browse.rs`. `impl YtMusic` methods became
//! free functions taking `*YtMusic` + allocator; strings are duplicated
//! into `alloc` (arena per call in practice); failures are
//! `client.Error` with `lastError` messages.

const std = @import("std");
const client = @import("client.zig");
const context = @import("context.zig");
const models = @import("models.zig");
const nav = @import("nav.zig");
const parse = @import("parse.zig");
const util = @import("util.zig");

const Allocator = std.mem.Allocator;
const YtMusic = client.YtMusic;
const Value = nav.Value;

pub const MAX_PAGES: usize = 50;

fn browsePayload(alloc: Allocator, browse_id: []const u8) Allocator.Error!Value {
    var obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &obj, "browseId", browse_id);
    return .{ .object = obj };
}

fn continuationPayload(alloc: Allocator, token: []const u8) Allocator.Error!Value {
    var obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &obj, "continuation", token);
    return .{ .object = obj };
}

fn runTextAt(alloc: Allocator, node: *const Value, path: []const []const u8) ?[]u8 {
    return nav.runText(alloc, node, path);
}

fn dupOrEmpty(alloc: Allocator, s: ?[]const u8) Allocator.Error![]u8 {
    if (s) |v| {
                const duped = try alloc.dupe(u8, v);
                return duped;
            }
    return alloc.dupe(u8, "");
}

/// Port of `YtMusic::album`.
pub fn album(self: *YtMusic, alloc: Allocator, browse_id: []const u8) client.Error!models.AlbumDetail {
    const payload = try browsePayload(alloc, browse_id);
    const response = try client.execute(self, alloc, "browse", .music, payload);
    const header = (try parse.findRenderer(alloc, &response, "musicResponsiveHeaderRenderer")) orelse
        (try parse.findRenderer(alloc, &response, "musicDetailHeaderRenderer")) orelse {
        self.setLastError("album response has no header", .{});
        return error.Failed;
    };
    const title = try dupOrEmpty(alloc, runTextAt(alloc, header, &.{"title"}));
    const subtitle_runs = nav.runs(header, &.{"subtitle"});
    var kind = models.AlbumKind.album;
    for (subtitle_runs) |*run| {
        const text = nav.strField(run, "text") orelse continue;
        if (parse.albumKind(text)) |k| {
            kind = k;
            break;
        }
    }
    var year: ?i32 = null;
    for (subtitle_runs) |*run| {
        if (nav.strField(run, "text")) |text| {
            if (util.parseYear(text)) |y| {
                year = y;
                break;
            }
        }
    }
    if (year == null) {
        for (nav.runs(header, &.{"secondSubtitle"})) |*run| {
            if (nav.strField(run, "text")) |text| {
                if (util.parseYear(text)) |y| {
                    year = y;
                    break;
                }
            }
        }
    }
    var artists_list: std.ArrayList(models.ArtistRef) = .empty;
    errdefer artists_list.deinit(alloc);
    {
        const from_strapline = try parse.artistRuns(alloc, nav.runs(header, &.{"straplineTextOne"}));
        defer alloc.free(from_strapline);
        try artists_list.appendSlice(alloc, from_strapline);
        const from_subtitle = try parse.artistRuns(alloc, subtitle_runs);
        defer alloc.free(from_subtitle);
        try artists_list.appendSlice(alloc, from_subtitle);
    }
    if (artists_list.items.len == 0) {
        if (runTextAt(alloc, header, &.{"straplineTextOne"})) |text| {
            defer alloc.free(text);
            try artists_list.append(alloc, .{ .name = try alloc.dupe(u8, text), .id = null, .channel = false });
        }
    }
    var track_count: ?u32 = null;
    for (nav.runs(header, &.{"secondSubtitle"})) |*run| {
        const text = nav.strField(run, "text") orelse continue;
        if (parse.countFromText(text)) |count| {
            track_count = count;
            break;
        }
    }
    const thumbnails = try parse.thumbnails(alloc, header);
    const playlist_id = try playlistIdOf(alloc, header);
    var description: ?[]u8 = null;
    if (try parse.findRenderer(alloc, header, "musicDescriptionShelfRenderer")) |shelf| {
        description = runTextAt(alloc, shelf, &.{"description"});
    }
    if (description == null) description = runTextAt(alloc, header, &.{"description"});

    var tracks: std.ArrayList(models.Track) = .empty;
    errdefer tracks.deinit(alloc);
    const shelf_groups = [_][]const u8{ "musicShelfRenderer", "musicPlaylistShelfRenderer" };
    for (shelf_groups) |key| {
        const shelves = try parse.findRenderers(alloc, &response, key);
        defer alloc.free(shelves);
        for (shelves) |shelf| {
            for (nav.items(shelf, &.{"contents"})) |*item| {
                if (try parse.listItemTrack(alloc, item)) |track| try tracks.append(alloc, track);
            }
        }
    }
    const tracks_slice = try tracks.toOwnedSlice(alloc);
    const artists_slice = try artists_list.toOwnedSlice(alloc);
    for (tracks_slice) |*track| {
        if (track.album == null) {
            track.album = .{ .name = try alloc.dupe(u8, title), .id = try alloc.dupe(u8, browse_id) };
        }
        if (track.thumbnails.len == 0) track.thumbnails = thumbnails;
        if (track.artists.len == 0) track.artists = artists_slice;
    }
    return .{
        .album = .{
            .browse_id = try alloc.dupe(u8, browse_id),
            .playlist_id = playlist_id,
            .title = title,
            .artists = artists_slice,
            .kind = kind,
            .year = year,
            .track_count = track_count orelse @intCast(tracks_slice.len),
            .thumbnails = thumbnails,
        },
        .description = description,
        .duration_text = null,
        .tracks = tracks_slice,
    };
}

fn credit(albums: []models.Album, who: *const models.ArtistRef) void {
    if (who.name.len == 0) return;
    for (albums) |*entry| {
        if (entry.artists.len == 0) {
            entry.artists = &.{who.*};
        }
    }
}

/// Port of `YtMusic::artist`.
pub fn artist(self: *YtMusic, alloc: Allocator, browse_id: []const u8) client.Error!models.Artist {
    const payload = try browsePayload(alloc, browse_id);
    const response = try client.execute(self, alloc, "browse", .music, payload);
    const header = (try parse.findRenderer(alloc, &response, "musicImmersiveHeaderRenderer")) orelse
        (try parse.findRenderer(alloc, &response, "musicVisualHeaderRenderer")) orelse
        (try parse.findRenderer(alloc, &response, "musicHeaderRenderer")) orelse {
        self.setLastError("artist response has no header", .{});
        return error.Failed;
    };
    const name = try dupOrEmpty(alloc, runTextAt(alloc, header, &.{"title"}));
    var description = runTextAt(alloc, header, &.{"description"});
    if (description == null) {
        if (try parse.findRenderer(alloc, &response, "musicDescriptionShelfRenderer")) |shelf| {
            description = runTextAt(alloc, shelf, &.{"description"});
        }
    }
    if (description) |text| {
        if (text.len == 0) {
            alloc.free(text);
            description = null;
        }
    }
    var subscribers = runTextAt(alloc, header, &.{ "subscriptionButton", "subscribeButtonRenderer", "subscriberCountText" });
    if (subscribers == null) {
        if (nav.at(header, &.{ "subscriptionButton", "subscribeButtonRenderer" })) |button| {
            subscribers = runTextAt(alloc, button, &.{"subscriberCountText"});
        }
    }
    var top_tracks: std.ArrayList(models.Track) = .empty;
    errdefer top_tracks.deinit(alloc);
    var songs: ?[]u8 = null;
    if (try parse.findRenderer(alloc, &response, "musicShelfRenderer")) |shelf| {
        songs = try songsPlaylist(alloc, shelf);
        for (nav.items(shelf, &.{"contents"})) |*item| {
            if (try parse.listItemTrack(alloc, item)) |track| try top_tracks.append(alloc, track);
        }
    }
    var albums: std.ArrayList(models.Album) = .empty;
    errdefer albums.deinit(alloc);
    var singles: std.ArrayList(models.Album) = .empty;
    errdefer singles.deinit(alloc);
    const carousels = try parse.findRenderers(alloc, &response, "musicCarouselShelfRenderer");
    defer alloc.free(carousels);
    for (carousels) |carousel| {
        const label = runTextAt(alloc, carousel, &.{ "header", "musicCarouselShelfBasicHeaderRenderer", "title" }) orelse "";
        defer if (label.len > 0) alloc.free(label);
        if (std.mem.eql(u8, label, "Videos")) {
            for (nav.items(carousel, &.{"contents"})) |*item| {
                const video = (try parse.twoRowVideo(alloc, item)) orelse continue;
                var known = false;
                for (top_tracks.items) |existing| {
                    if (existing.video_id != null and video.video_id != null and
                        std.mem.eql(u8, existing.video_id.?, video.video_id.?)) known = true;
                }
                if (!known) try top_tracks.append(alloc, video);
            }
            continue;
        }
        const bucket: *std.ArrayList(models.Album) = if (std.mem.eql(u8, label, "Albums"))
            &albums
        else if (std.mem.eql(u8, label, "Singles") or std.mem.eql(u8, label, "Singles & EPs") or std.mem.eql(u8, label, "Singles and EPs"))
            &singles
        else
            continue;
        for (nav.items(carousel, &.{"contents"})) |*item| {
            if (try parse.twoRowAlbum(alloc, item)) |found_album| try bucket.append(alloc, found_album);
        }
    }
    const albums_slice = try albums.toOwnedSlice(alloc);
    const singles_slice = try singles.toOwnedSlice(alloc);
    const own = models.ArtistRef{ .name = name, .id = try alloc.dupe(u8, browse_id), .channel = false };
    credit(albums_slice, &own);
    credit(singles_slice, &own);
    return .{
        .browse_id = try alloc.dupe(u8, browse_id),
        .name = name,
        .description = description,
        .subscribers = subscribers,
        .thumbnails = try parse.thumbnails(alloc, header),
        .top_tracks = try top_tracks.toOwnedSlice(alloc),
        .songs = songs,
        .albums = albums_slice,
        .singles = singles_slice,
    };
}

/// Port of `YtMusic::discography`.
pub fn discography(self: *YtMusic, alloc: Allocator, channel_id: []const u8) client.Error![]models.Album {
    const browse_id = try std.fmt.allocPrint(alloc, "MPAD{s}", .{channel_id});
    defer alloc.free(browse_id);
    const payload = try browsePayload(alloc, browse_id);
    var response = try client.execute(self, alloc, "browse", .music, payload);
    const own_name: []const u8 = if (try parse.findRenderer(alloc, &response, "musicHeaderRenderer")) |header|
        (runTextAt(alloc, header, &.{"title"}) orelse "")
    else
        "";
    const own = models.ArtistRef{ .name = own_name, .id = try alloc.dupe(u8, channel_id), .channel = false };
    var albums: std.ArrayList(models.Album) = .empty;
    errdefer albums.deinit(alloc);
    var pages: usize = 0;
    while (true) {
        var token: ?[]const u8 = null;
        const grid_keys = [_][]const u8{ "gridRenderer", "gridContinuation" };
        for (grid_keys) |key| {
            const grids = try parse.findRenderers(alloc, &response, key);
            defer alloc.free(grids);
            for (grids) |grid| {
                for (nav.items(grid, &.{"items"})) |*item| {
                    if (try parse.twoRowAlbum(alloc, item)) |found_album| try albums.append(alloc, found_album);
                }
                if (token == null) token = parse.shelfContinuation(grid);
            }
        }
        pages += 1;
        const next_token = token orelse break;
        if (pages >= MAX_PAGES) break;
        const next_payload = try continuationPayload(alloc, next_token);
        response = try client.execute(self, alloc, "browse", .music, next_payload);
    }
    const albums_slice = try albums.toOwnedSlice(alloc);
    credit(albums_slice, &own);
    return albums_slice;
}

/// Port of `YtMusic::playlist`.
pub fn playlist(self: *YtMusic, alloc: Allocator, playlist_id: []const u8) client.Error!models.PlaylistDetail {
    var detail = try playlistPage(self, alloc, playlist_id);
    var pages: usize = 0;
    while (detail.continuation) |token| {
        pages += 1;
        if (pages > MAX_PAGES) break;
        const page = try playlistContinuation(self, alloc, token);
        var tracks: std.ArrayList(models.Track) = .empty;
        errdefer tracks.deinit(alloc);
        try tracks.appendSlice(alloc, detail.tracks);
        try tracks.appendSlice(alloc, page.tracks);
        detail.tracks = try tracks.toOwnedSlice(alloc);
        detail.continuation = page.continuation;
        detail.playlist.track_count = @intCast(detail.tracks.len);
    }
    return detail;
}

/// Port of `YtMusic::playlist_page`.
pub fn playlistPage(self: *YtMusic, alloc: Allocator, playlist_id: []const u8) client.Error!models.PlaylistDetail {
    const browse_id: []u8 = if (std.mem.startsWith(u8, playlist_id, "VL"))
        try alloc.dupe(u8, playlist_id)
    else
        try std.fmt.allocPrint(alloc, "VL{s}", .{playlist_id});
    defer alloc.free(browse_id);
    const payload = try browsePayload(alloc, browse_id);
    const response = try client.execute(self, alloc, "browse", .music, payload);
    const editable = (try parse.findRenderer(alloc, &response, "musicEditablePlaylistDetailHeaderRenderer")) != null;
    const privacy = try privacyOf(alloc, &response);
    defer if (privacy) |p| alloc.free(p);
    const header = (try parse.findRenderer(alloc, &response, "musicResponsiveHeaderRenderer")) orelse
        (try parse.findRenderer(alloc, &response, "musicDetailHeaderRenderer")) orelse {
        self.setLastError("playlist response has no header", .{});
        return error.Failed;
    };
    const title = try dupOrEmpty(alloc, runTextAt(alloc, header, &.{"title"}));
    var author: ?[]u8 = null;
    if (!editable) {
        outer: for (nav.runs(header, &.{"straplineTextOne"})) |*run| {
            const text = nav.strField(run, "text") orelse continue;
            if (isAuthorNoise(text)) continue :outer;
            author = try alloc.dupe(u8, text);
            break;
        }
        if (author == null) {
            for (nav.runs(header, &.{"subtitle"})) |*run| {
                const text = nav.strField(run, "text") orelse continue;
                if (isAuthorNoise(text)) continue;
                author = try alloc.dupe(u8, text);
                break;
            }
        }
    }
    var track_count: ?u32 = null;
    for (nav.runs(header, &.{"secondSubtitle"})) |*run| {
        const text = nav.strField(run, "text") orelse continue;
        if (parse.countFromText(text)) |count| {
            track_count = count;
            break;
        }
    }
    const thumbnails = try parse.thumbnails(alloc, header);
    var tracks: std.ArrayList(models.Track) = .empty;
    errdefer tracks.deinit(alloc);
    try collectListTracks(alloc, &response, &tracks);
    const tracks_slice = try tracks.toOwnedSlice(alloc);
    return .{
        .playlist = .{
            .id = try alloc.dupe(u8, stripVl(browse_id)),
            .title = title,
            .author = author,
            .owned = editable,
            .public = if (privacy) |status| std.mem.eql(u8, status, "PUBLIC") else null,
            .track_count = track_count orelse @intCast(tracks_slice.len),
            .thumbnails = thumbnails,
        },
        .public = if (privacy) |status| std.mem.eql(u8, status, "PUBLIC") else false,
        .tracks = tracks_slice,
        .continuation = try nextContinuation(alloc, &response),
    };
}

fn isAuthorNoise(text: []const u8) bool {
    if (std.mem.eql(u8, text, " • ") or std.mem.eql(u8, text, ", ")) return true;
    if (std.mem.startsWith(u8, text, "Playlist")) return true;
    if (std.mem.startsWith(u8, text, "Album")) return true;
    return util.parseYear(text) != null;
}

fn stripVl(id: []const u8) []const u8 {
    var rest = id;
    while (std.mem.startsWith(u8, rest, "VL")) rest = rest[2..];
    return rest;
}

/// Port of `YtMusic::playlist_continuation`.
pub fn playlistContinuation(self: *YtMusic, alloc: Allocator, token: []const u8) client.Error!models.PlaylistPage {
    const payload = try continuationPayload(alloc, token);
    const response = try client.execute(self, alloc, "browse", .music, payload);
    var tracks: std.ArrayList(models.Track) = .empty;
    errdefer tracks.deinit(alloc);
    try collectListTracks(alloc, &response, &tracks);
    return .{
        .tracks = try tracks.toOwnedSlice(alloc),
        .continuation = try nextContinuation(alloc, &response),
    };
}

fn collectListTracks(alloc: Allocator, response: *const Value, tracks: *std.ArrayList(models.Track)) Allocator.Error!void {
    var items: std.ArrayList(*const Value) = .empty;
    defer items.deinit(alloc);
    {
        const shelves = try parse.findRenderers(alloc, response, "musicPlaylistShelfRenderer");
        defer alloc.free(shelves);
        for (shelves) |shelf| {
            for (nav.items(shelf, &.{"contents"})) |*item| try items.append(alloc, item);
        }
    }
    if (items.items.len == 0) {
        const shelves = try parse.findRenderers(alloc, response, "musicShelfRenderer");
        defer alloc.free(shelves);
        for (shelves) |shelf| {
            for (nav.items(shelf, &.{"contents"})) |*item| try items.append(alloc, item);
        }
    }
    if (items.items.len == 0) {
        const actions = try parse.findRenderers(alloc, response, "appendContinuationItemsAction");
        defer alloc.free(actions);
        for (actions) |action| {
            for (nav.items(action, &.{"continuationItems"})) |*item| try items.append(alloc, item);
        }
        const cont_keys = [_][]const u8{ "musicPlaylistShelfContinuation", "musicShelfContinuation" };
        for (cont_keys) |key| {
            const continuations = try parse.findRenderers(alloc, response, key);
            defer alloc.free(continuations);
            for (continuations) |continuation| {
                for (nav.items(continuation, &.{"contents"})) |*item| try items.append(alloc, item);
            }
        }
    }
    for (items.items) |item| {
        if (try parse.listItemTrack(alloc, item)) |track| try tracks.append(alloc, track);
    }
}

fn nextContinuation(alloc: Allocator, response: *const Value) Allocator.Error!?[]u8 {
    const keys = [_][]const u8{
        "musicPlaylistShelfRenderer",
        "musicShelfRenderer",
        "musicPlaylistShelfContinuation",
        "musicShelfContinuation",
    };
    for (keys) |key| {
        const shelves = try parse.findRenderers(alloc, response, key);
        defer alloc.free(shelves);
        for (shelves) |shelf| {
            if (parse.shelfContinuation(shelf)) |token| {
                const duped = try alloc.dupe(u8, token);
                return duped;
            }
        }
    }
    const items = try parse.findRenderers(alloc, response, "continuationItemRenderer");
    defer alloc.free(items);
    for (items) |item| {
        if (nav.strAt(item, &.{ "continuationEndpoint", "continuationCommand", "token" })) |token| {
            const duped = try alloc.dupe(u8, token);
            return duped;
        }
    }
    return null;
}

fn playlistIdOf(alloc: Allocator, response: *const Value) Allocator.Error!?[]u8 {
    const keys = [_][]const u8{ "watchPlaylistEndpoint", "watchEndpoint" };
    for (keys) |key| {
        const endpoints = try parse.findRenderers(alloc, response, key);
        defer alloc.free(endpoints);
        for (endpoints) |endpoint| {
            if (nav.strField(endpoint, "playlistId")) |id| {
                const duped = try alloc.dupe(u8, id);
                return duped;
            }
        }
    }
    return null;
}

fn privacyOf(alloc: Allocator, response: *const Value) Allocator.Error!?[]u8 {
    var found: std.ArrayList(*const Value) = .empty;
    defer found.deinit(alloc);
    try nav.findAll(alloc, response, "privacy", &found);
    for (found.items) |value| {
        if (nav.asStr(value)) |text| {
            const duped = try alloc.dupe(u8, text);
            return duped;
        }
    }
    return null;
}

/// Port of `browse::songs_playlist`.
fn songsPlaylist(alloc: Allocator, shelf: *const Value) Allocator.Error!?[]u8 {
    var endpoint: ?*const Value = null;
    for (nav.runs(shelf, &.{"title"})) |*run| {
        if (nav.at(run, &.{ "navigationEndpoint", "browseEndpoint" })) |held| {
            endpoint = held;
            break;
        }
    }
    if (endpoint == null) endpoint = nav.at(shelf, &.{ "bottomEndpoint", "browseEndpoint" });
    const held = endpoint orelse return null;
    const browse_id = nav.strField(held, "browseId") orelse return null;
    if (!std.mem.startsWith(u8, browse_id, "VL")) return null;
    const duped = try alloc.dupe(u8, browse_id[2..]);
    return duped;
}
