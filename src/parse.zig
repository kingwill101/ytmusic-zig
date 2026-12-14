//! Mechanical port of `src/parse.rs`. Strings are duplicated into the
//! caller's allocator (an arena per API response in practice); out-of-memory
//! is the only new failure mode vs the Rust `Option` returns.

const std = @import("std");
const models = @import("models.zig");
const nav = @import("nav.zig");
const util = @import("util.zig");

const Allocator = std.mem.Allocator;
const Value = nav.Value;
const Album = models.Album;
const AlbumKind = models.AlbumKind;
const AlbumRef = models.AlbumRef;
const ArtistRef = models.ArtistRef;
const Playlist = models.Playlist;
const Thumbnail = models.Thumbnail;
const Track = models.Track;
const TrackKind = models.TrackKind;

pub const EXPLICIT_BADGE = "MUSIC_EXPLICIT_BADGE";
const GREY_OUT = "MUSIC_ITEM_RENDERER_DISPLAY_POLICY_GREY_OUT";
const ALBUM_PAGE = "MUSIC_PAGE_TYPE_ALBUM";
const PLAYLIST_PAGE = "MUSIC_PAGE_TYPE_PLAYLIST";
const CHANNEL_PAGE = "MUSIC_PAGE_TYPE_USER_CHANNEL";

pub fn thumbnails(alloc: Allocator, node: *const Value) Allocator.Error![]Thumbnail {
    var found: std.ArrayList(*const Value) = .empty;
    defer found.deinit(alloc);
    try nav.findAll(alloc, node, "thumbnails", &found);
    if (found.items.len == 0) return &.{};
    const first = found.items[0];
    if (first.* != .array) return &.{};
    var list: std.ArrayList(Thumbnail) = .empty;
    errdefer list.deinit(alloc);
    for (first.array.items) |*thumb| {
        const url = nav.strField(thumb, "url") orelse continue;
        try list.append(alloc, .{
            .url = try alloc.dupe(u8, url),
            .width = @intCast(nav.u64Field(thumb, "width") orelse 0),
            .height = @intCast(nav.u64Field(thumb, "height") orelse 0),
        });
    }
    const slice = try list.toOwnedSlice(alloc);
    std.mem.sort(Thumbnail, slice, {}, struct {
        fn lessThan(_: void, a: Thumbnail, b: Thumbnail) bool {
            return a.width < b.width;
        }
    }.lessThan);
    return slice;
}

pub fn runsText(alloc: Allocator, node: *const Value) ?[]u8 {
    return nav.runText(alloc, node, &.{});
}

fn runBrowseId(run: *const Value) ?[]const u8 {
    return nav.strAt(run, &.{ "navigationEndpoint", "browseEndpoint", "browseId" });
}

pub fn artistRuns(alloc: Allocator, runs: []const Value) Allocator.Error![]ArtistRef {
    var list: std.ArrayList(ArtistRef) = .empty;
    errdefer list.deinit(alloc);
    for (runs) |*run| {
        const name = nav.strField(run, "text") orelse continue;
        const id = runBrowseId(run) orelse continue;
        if (!std.mem.startsWith(u8, id, "UC")) continue;
        try list.append(alloc, .{
            .name = try alloc.dupe(u8, name),
            .id = try alloc.dupe(u8, id),
            .channel = std.mem.eql(u8, pageType(run) orelse "", CHANNEL_PAGE),
        });
    }
    return list.toOwnedSlice(alloc);
}

fn albumRun(alloc: Allocator, runs: []const Value) Allocator.Error!?AlbumRef {
    for (runs) |*run| {
        const id = runBrowseId(run) orelse continue;
        if (!std.mem.startsWith(u8, id, "MPR")) continue;
        return AlbumRef{
            .name = try alloc.dupe(u8, nav.strField(run, "text") orelse ""),
            .id = try alloc.dupe(u8, id),
        };
    }
    return null;
}

fn plainArtistRuns(alloc: Allocator, runs: []const Value) Allocator.Error![]ArtistRef {
    var list: std.ArrayList(ArtistRef) = .empty;
    errdefer list.deinit(alloc);
    for (runs) |*run| {
        const text = nav.strField(run, "text") orelse "";
        if (std.mem.eql(u8, text, "") or std.mem.eql(u8, text, " • ") or std.mem.eql(u8, text, ", ") or std.mem.eql(u8, text, " & ")) continue;
        if (text.len > 0 and allDigitsColon(text)) break;
        try list.append(alloc, .{
            .name = try alloc.dupe(u8, text),
            .id = if (runBrowseId(run)) |id| try alloc.dupe(u8, id) else null,
            .channel = std.mem.eql(u8, pageType(run) orelse "", CHANNEL_PAGE),
        });
    }
    return list.toOwnedSlice(alloc);
}

pub fn explicit(alloc: Allocator, node: *const Value) bool {
    var badges: std.ArrayList(*const Value) = .empty;
    defer badges.deinit(alloc);
    nav.findAll(alloc, node, "musicInlineBadgeRenderer", &badges) catch return false;
    for (badges.items) |badge| {
        if (std.mem.eql(u8, nav.strAt(badge, &.{ "icon", "iconType" }) orelse "", EXPLICIT_BADGE)) return true;
    }
    return false;
}

fn dupOpt(alloc: Allocator, s: ?[]const u8) Allocator.Error!?[]u8 {
    if (s) |v| return try alloc.dupe(u8, v);
    return null;
}

pub fn listItemTrack(alloc: Allocator, item: *const Value) Allocator.Error!?Track {
    const renderer = nav.at(item, &.{"musicResponsiveListItemRenderer"}) orelse item;
    const columns = try flexColumns(alloc, renderer);
    defer alloc.free(columns);
    if (columns.len == 0) return null;
    const first = columns[0];
    const title = nav.runText(alloc, first, &.{"text"}) orelse return null;
    const video_id = nav.strAt(renderer, &.{ "playlistItemData", "videoId" }) orelse
        nav.strAt(first, &.{ "text", "runs", "0", "navigationEndpoint", "watchEndpoint", "videoId" }) orelse
        nav.strAt(renderer, &.{ "overlay", "musicItemThumbnailOverlayRenderer", "content", "musicPlayButtonRenderer", "playNavigationEndpoint", "watchEndpoint", "videoId" });

    var artists: []ArtistRef = &.{};
    var album: ?AlbumRef = null;
    if (columns.len > 1) {
        var collected: std.ArrayList(ArtistRef) = .empty;
        defer collected.deinit(alloc);
        for (columns[1..]) |column| {
            const col_runs = nav.runs(column, &.{"text"});
            const found = try artistRuns(alloc, col_runs);
            defer alloc.free(found);
            try collected.appendSlice(alloc, found);
            if (album == null) album = try albumRun(alloc, col_runs);
        }
        artists = try collected.toOwnedSlice(alloc);
    }
    if (artists.len == 0 and columns.len > 1) {
        artists = try plainArtistRuns(alloc, nav.runs(columns[1], &.{"text"}));
    }

    var duration_ms: ?u64 = null;
    const fixed = nav.items(renderer, &.{"fixedColumns"});
    if (fixed.len > 0) {
        if (nav.runText(alloc, &fixed[0], &.{"musicResponsiveListItemFixedColumnRenderer", "text"})) |text| {
            defer alloc.free(text);
            if (util.parseClock(text)) |secs| duration_ms = secs * 1000;
        }
    }
    if (duration_ms == null and columns.len > 1) {
        // the length ends the subtitle, after an album title that may look like one ("4:44")
        var ci = columns.len;
        while (ci > 1 and duration_ms == null) {
            ci -= 1;
            const col_runs = nav.runs(columns[ci], &.{"text"});
            var ri = col_runs.len;
            while (ri > 0) {
                ri -= 1;
                const text = nav.strField(&col_runs[ri], "text") orelse continue;
                if (std.mem.indexOfScalar(u8, text, ':') != null and allDigitsColon(text)) {
                    if (util.parseClock(text)) |secs| duration_ms = secs * 1000;
                    break;
                }
            }
        }
    }

    const unavailable = std.mem.eql(u8, nav.strAt(renderer, &.{"musicItemRendererDisplayPolicy"}) orelse "", GREY_OUT);
    return Track{
        .available = video_id != null and !unavailable,
        .video_id = try dupOpt(alloc, video_id),
        .title = title,
        .artists = artists,
        .album = album,
        .duration_ms = duration_ms,
        .thumbnails = try thumbnails(alloc, renderer),
        .explicit = explicit(alloc, renderer),
        .kind = trackKind(first, album != null),
        .set_video_id = try dupOpt(alloc, nav.strAt(renderer, &.{ "playlistItemData", "playlistSetVideoId" })),
        .liked = null,
        .views = null,
    };
}

fn trackKind(first_column: *const Value, has_album: bool) TrackKind {
    const video_type = nav.strAt(first_column, &.{ "text", "runs", "0", "navigationEndpoint", "watchEndpoint", "watchEndpointMusicSupportedConfigs", "watchEndpointMusicConfig", "musicVideoType" });
    if (video_type) |vt| {
        return if (std.mem.eql(u8, vt, "MUSIC_VIDEO_TYPE_ATV")) .song else .video;
    }
    return if (has_album) .song else .video;
}

pub fn panelTrack(alloc: Allocator, item: *const Value) Allocator.Error!?Track {
    const renderer = nav.at(item, &.{"playlistPanelVideoRenderer"}) orelse
        nav.at(item, &.{ "playlistPanelVideoWrapperRenderer", "primaryRenderer", "playlistPanelVideoRenderer" }) orelse
        item;
    const video_id = nav.strField(renderer, "videoId") orelse return null;
    const title = nav.runText(alloc, renderer, &.{"title"}) orelse return null;
    const byline = nav.runs(renderer, &.{"longBylineText"});
    var artists = try artistRuns(alloc, byline);
    if (artists.len == 0) {
        alloc.free(artists);
        artists = try plainArtistRuns(alloc, byline);
    }
    var duration_ms: ?u64 = null;
    if (nav.runText(alloc, renderer, &.{"lengthText"})) |text| {
        defer alloc.free(text);
        if (util.parseClock(text)) |secs| duration_ms = secs * 1000;
    }
    return Track{
        .available = true,
        .video_id = try alloc.dupe(u8, video_id),
        .title = title,
        .artists = artists,
        .album = try albumRun(alloc, byline),
        .duration_ms = duration_ms,
        .thumbnails = try thumbnails(alloc, renderer),
        .explicit = explicit(alloc, renderer),
        .kind = panelKind(renderer),
        .set_video_id = try dupOpt(alloc, nav.strField(renderer, "playlistSetVideoId")),
        .liked = null,
        .views = null,
    };
}

fn panelKind(renderer: *const Value) TrackKind {
    const video_type = nav.strAt(renderer, &.{ "navigationEndpoint", "watchEndpoint", "watchEndpointMusicSupportedConfigs", "watchEndpointMusicConfig", "musicVideoType" });
    if (video_type) |vt| {
        return if (std.mem.eql(u8, vt, "MUSIC_VIDEO_TYPE_ATV")) .song else .video;
    }
    return .song;
}

fn isViewsText(text: []const u8) bool {
    return std.mem.endsWith(u8, text, " views") or std.mem.endsWith(u8, text, " view");
}

/// A video card from the artist page "Videos" carousel.
pub fn twoRowVideo(alloc: Allocator, item: *const Value) Allocator.Error!?Track {
    const renderer = nav.at(item, &.{"musicTwoRowItemRenderer"}) orelse item;
    const video_id = nav.strAt(renderer, &.{ "navigationEndpoint", "watchEndpoint", "videoId" }) orelse return null;
    const title = nav.runText(alloc, renderer, &.{"title"}) orelse return null;
    const unavailable = std.mem.eql(u8, nav.strAt(renderer, &.{"musicItemRendererDisplayPolicy"}) orelse "", GREY_OUT);
    const sub_runs = nav.runs(renderer, &.{"subtitle"});
    var views: ?[]u8 = null;
    var credited: std.ArrayList(Value) = .empty;
    defer credited.deinit(alloc);
    for (sub_runs) |*run| {
        const text = nav.strField(run, "text") orelse continue;
        if (isViewsText(text)) {
            if (views == null) views = try alloc.dupe(u8, text);
        } else {
            try credited.append(alloc, run.*);
        }
    }
    return Track{
        .video_id = try alloc.dupe(u8, video_id),
        .title = title,
        .artists = try subtitleArtists(alloc, credited.items),
        .album = null,
        .duration_ms = null,
        .thumbnails = try thumbnails(alloc, renderer),
        .explicit = explicit(alloc, renderer),
        .available = !unavailable,
        .kind = .video,
        .set_video_id = null,
        .liked = null,
        .views = views,
    };
}

pub fn twoRowAlbum(alloc: Allocator, item: *const Value) Allocator.Error!?Album {
    const renderer = nav.at(item, &.{"musicTwoRowItemRenderer"}) orelse item;
    const browse_id = nav.strAt(renderer, &.{ "navigationEndpoint", "browseEndpoint", "browseId" }) orelse return null;
    if (!std.mem.startsWith(u8, browse_id, "MPR") and !std.mem.startsWith(u8, browse_id, "FEmusic_library")) return null;
    const title = nav.runText(alloc, renderer, &.{"title"}) orelse return null;
    const sub_runs = nav.runs(renderer, &.{"subtitle"});
    var kind: AlbumKind = .album;
    var kind_found = false;
    var year: ?i32 = null;
    for (sub_runs) |*run| {
        const text = nav.strField(run, "text") orelse continue;
        if (!kind_found) {
            if (albumKind(text)) |k| {
                kind = k;
                kind_found = true;
            }
        }
        if (year == null) year = util.parseYear(text);
    }
    const playlist_id = nav.strAt(renderer, &.{ "thumbnailOverlay", "musicItemThumbnailOverlayRenderer", "content", "musicPlayButtonRenderer", "playNavigationEndpoint", "watchPlaylistEndpoint", "playlistId" });
    return Album{
        .browse_id = try alloc.dupe(u8, browse_id),
        .playlist_id = try dupOpt(alloc, playlist_id),
        .title = title,
        .artists = try subtitleArtists(alloc, sub_runs),
        .kind = kind,
        .year = year,
        .track_count = null,
        .thumbnails = try thumbnails(alloc, renderer),
    };
}

pub fn listItemAlbum(alloc: Allocator, item: *const Value) Allocator.Error!?Album {
    const renderer = nav.at(item, &.{"musicResponsiveListItemRenderer"}) orelse item;
    if (!std.mem.eql(u8, pageType(renderer) orelse "", ALBUM_PAGE)) return null;
    const browse_id = browseId(renderer) orelse return null;
    const columns = try flexColumns(alloc, renderer);
    defer alloc.free(columns);
    if (columns.len == 0) return null;
    const first = columns[0];
    const title = nav.runText(alloc, first, &.{"text"}) orelse return null;
    const sub_runs = subtitleColumn(columns);
    var kind: AlbumKind = .album;
    var kind_found = false;
    var year: ?i32 = null;
    for (sub_runs) |*run| {
        const text = nav.strField(run, "text") orelse continue;
        if (!kind_found) {
            if (albumKind(text)) |k| {
                kind = k;
                kind_found = true;
            }
        }
        if (year == null) year = util.parseYear(text);
    }
    return Album{
        .browse_id = try alloc.dupe(u8, browse_id),
        .playlist_id = try overlayPlaylistId(alloc, renderer),
        .title = title,
        .artists = try subtitleArtists(alloc, sub_runs),
        .kind = kind,
        .year = year,
        .track_count = null,
        .thumbnails = try thumbnails(alloc, renderer),
    };
}

pub fn albumKind(text: []const u8) ?AlbumKind {
    if (std.mem.eql(u8, text, "Album")) return .album;
    if (std.mem.eql(u8, text, "Single")) return .single;
    if (std.mem.eql(u8, text, "EP")) return .ep;
    if (std.mem.eql(u8, text, "Compilation")) return .compilation;
    return null;
}

pub fn twoRowPlaylist(alloc: Allocator, item: *const Value) Allocator.Error!?Playlist {
    const renderer = nav.at(item, &.{"musicTwoRowItemRenderer"}) orelse item;
    const browse_id = nav.strAt(renderer, &.{ "navigationEndpoint", "browseEndpoint", "browseId" }) orelse return null;
    if (!std.mem.startsWith(u8, browse_id, "VL")) return null;
    const title = nav.runText(alloc, renderer, &.{"title"}) orelse return null;
    const sub_runs = nav.runs(renderer, &.{"subtitle"});
    const owned = hasIcon(alloc, renderer, "DELETE");
    var track_count: ?u32 = null;
    for (sub_runs) |*run| {
        const text = nav.strField(run, "text") orelse continue;
        if (track_count == null) track_count = countFromText(text);
    }
    return Playlist{
        .id = try alloc.dupe(u8, stripVl(browse_id)),
        .title = title,
        .author = if (!owned) try dupOpt(alloc, plainAuthor(sub_runs)) else null,
        .owned = owned,
        .public = privacy(alloc, renderer),
        .track_count = track_count,
        .thumbnails = try thumbnails(alloc, renderer),
    };
}

pub fn listItemPlaylist(alloc: Allocator, item: *const Value) Allocator.Error!?Playlist {
    const renderer = nav.at(item, &.{"musicResponsiveListItemRenderer"}) orelse item;
    if (!std.mem.eql(u8, pageType(renderer) orelse "", PLAYLIST_PAGE)) return null;
    const held_id = browseId(renderer) orelse return null;
    const columns = try flexColumns(alloc, renderer);
    defer alloc.free(columns);
    if (columns.len == 0) return null;
    const first = columns[0];
    const title = nav.runText(alloc, first, &.{"text"}) orelse return null;
    const sub_runs = subtitleColumn(columns);
    const owned = hasIcon(alloc, renderer, "DELETE");
    var track_count: ?u32 = null;
    for (sub_runs) |*run| {
        const text = nav.strField(run, "text") orelse continue;
        if (track_count == null) track_count = countFromText(text);
    }
    return Playlist{
        .id = try alloc.dupe(u8, stripVl(held_id)),
        .title = title,
        .author = if (!owned) try dupOpt(alloc, channelAuthor(sub_runs) orelse plainAuthor(sub_runs)) else null,
        .owned = owned,
        .public = privacy(alloc, renderer),
        .track_count = track_count,
        .thumbnails = try thumbnails(alloc, renderer),
    };
}

fn allDigitsColon(text: []const u8) bool {
    for (text) |c| {
        if (!(std.ascii.isDigit(c) or c == ':')) return false;
    }
    return true;
}

fn stripVl(id: []const u8) []const u8 {
    var rest = id;
    while (std.mem.startsWith(u8, rest, "VL")) rest = rest[2..];
    return rest;
}

fn hasIcon(alloc: Allocator, renderer: *const Value, wanted: []const u8) bool {
    var icons: std.ArrayList(*const Value) = .empty;
    defer icons.deinit(alloc);
    nav.findAll(alloc, renderer, "iconType", &icons) catch return false;
    for (icons.items) |icon| {
        if (nav.asStr(icon)) |text| {
            if (std.mem.eql(u8, text, wanted)) return true;
        }
    }
    return false;
}

fn privacy(alloc: Allocator, renderer: *const Value) ?bool {
    if (hasIcon(alloc, renderer, "PRIVACY_PUBLIC")) return true;
    if (hasIcon(alloc, renderer, "PRIVACY_PRIVATE")) return false;
    return null;
}

pub fn countFromText(text: []const u8) ?u32 {
    var split = std.mem.splitScalar(u8, text, ' ');
    const head = split.next() orelse return null;
    const tail = split.next() orelse return null;
    if (!std.mem.startsWith(u8, tail, "song") and !std.mem.startsWith(u8, tail, "track")) return null;
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    for (head) |c| {
        if (c == ',') continue;
        if (n >= buf.len) return null;
        buf[n] = c;
        n += 1;
    }
    return std.fmt.parseInt(u32, buf[0..n], 10) catch return null;
}

pub fn shelfContinuation(node: *const Value) ?[]const u8 {
    return nav.strAt(node, &.{ "continuations", "0", "nextContinuationData", "continuation" });
}

pub fn findRenderer(alloc: Allocator, response: *const Value, key: []const u8) Allocator.Error!?*const Value {
    const found = try findRenderers(alloc, response, key);
    defer alloc.free(found);
    return if (found.len > 0) found[0] else null;
}

pub fn findRenderers(alloc: Allocator, response: *const Value, key: []const u8) Allocator.Error![]*const Value {
    var found: std.ArrayList(*const Value) = .empty;
    errdefer found.deinit(alloc);
    try nav.findAll(alloc, response, key, &found);
    return found.toOwnedSlice(alloc);
}

fn flexColumns(alloc: Allocator, renderer: *const Value) Allocator.Error![]*const Value {
    var list: std.ArrayList(*const Value) = .empty;
    errdefer list.deinit(alloc);
    for (nav.items(renderer, &.{"flexColumns"})) |*column| {
        if (nav.at(column, &.{"musicResponsiveListItemFlexColumnRenderer"})) |held| {
            try list.append(alloc, held);
        }
    }
    return list.toOwnedSlice(alloc);
}

fn subtitleColumn(columns: []*const Value) []const Value {
    if (columns.len < 2) return &.{};
    return nav.runs(columns[1], &.{"text"});
}

fn pageType(renderer: *const Value) ?[]const u8 {
    return nav.strAt(renderer, &.{ "navigationEndpoint", "browseEndpoint", "browseEndpointContextSupportedConfigs", "browseEndpointContextMusicConfig", "pageType" });
}

fn browseId(renderer: *const Value) ?[]const u8 {
    return nav.strAt(renderer, &.{ "navigationEndpoint", "browseEndpoint", "browseId" });
}

fn overlayPlaylistId(alloc: Allocator, renderer: *const Value) Allocator.Error!?[]u8 {
    const play = nav.at(renderer, &.{ "overlay", "musicItemThumbnailOverlayRenderer", "content", "musicPlayButtonRenderer", "playNavigationEndpoint" }) orelse return null;
    const held = nav.strAt(play, &.{ "watchPlaylistEndpoint", "playlistId" }) orelse
        nav.strAt(play, &.{ "watchEndpoint", "playlistId" }) orelse
        return null;
    const duped = try alloc.dupe(u8, held);
    return duped;
}

fn subtitleArtists(alloc: Allocator, runs: []const Value) Allocator.Error![]ArtistRef {
    const artists = try artistRuns(alloc, runs);
    if (artists.len > 0) return artists;
    alloc.free(artists);
    var list: std.ArrayList(ArtistRef) = .empty;
    errdefer list.deinit(alloc);
    for (runs) |*run| {
        const text = nav.strField(run, "text") orelse continue;
        if (std.mem.eql(u8, text, " • ") or std.mem.eql(u8, text, ", ") or std.mem.eql(u8, text, " & ")) continue;
        if (albumKind(text) != null) continue;
        if (util.parseYear(text) != null) continue;
        try list.append(alloc, .{
            .name = try alloc.dupe(u8, text),
            .id = if (runBrowseId(run)) |id| try alloc.dupe(u8, id) else null,
            .channel = false,
        });
    }
    return list.toOwnedSlice(alloc);
}

fn channelAuthor(runs: []const Value) ?[]const u8 {
    for (runs) |*run| {
        const id = runBrowseId(run) orelse continue;
        if (!std.mem.startsWith(u8, id, "UC")) continue;
        return nav.strField(run, "text");
    }
    return null;
}

fn plainAuthor(runs: []const Value) ?[]const u8 {
    for (runs) |*run| {
        const text = nav.strField(run, "text") orelse continue;
        if (std.mem.eql(u8, text, " • ") or std.mem.eql(u8, text, ", ")) continue;
        if (std.mem.startsWith(u8, text, "Playlist")) continue;
        if (std.mem.indexOf(u8, text, "view") != null) continue;
        if (std.mem.indexOf(u8, text, "song") != null) continue;
        if (std.mem.indexOf(u8, text, "track") != null) continue;
        return text;
    }
    return null;
}

test "parses list item" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSlice(Value, a,
        \\{"musicResponsiveListItemRenderer":{
        \\"playlistItemData":{"videoId":"abc123","playlistSetVideoId":"set1"},
        \\"flexColumns":[
        \\{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Song Title","navigationEndpoint":{"watchEndpoint":{"videoId":"abc123"}}}]}}},
        \\{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Artist","navigationEndpoint":{"browseEndpoint":{"browseId":"UCxyz"}}},{"text":" • "},{"text":"Album","navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_1"}}}]}}}
        \\],
        \\"fixedColumns":[{"musicResponsiveListItemFixedColumnRenderer":{"text":{"runs":[{"text":"3:21"}]}}}],
        \\"thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"https://img","width":60,"height":60}]}}},
        \\"badges":[{"musicInlineBadgeRenderer":{"icon":{"iconType":"MUSIC_EXPLICIT_BADGE"}}}]
        \\}}
    , .{});
    const found = (try listItemTrack(a, &doc.value)).?;
    try std.testing.expectEqualStrings("abc123", found.video_id.?);
    try std.testing.expectEqualStrings("Song Title", found.title);
    try std.testing.expectEqual(@as(usize, 1), found.artists.len);
    try std.testing.expectEqualStrings("UCxyz", found.artists[0].id.?);
    try std.testing.expectEqualStrings("MPREb_1", found.album.?.id.?);
    try std.testing.expectEqual(@as(?u64, 201_000), found.duration_ms);
    try std.testing.expect(found.explicit);
    try std.testing.expect(found.available);
    try std.testing.expectEqualStrings("set1", found.set_video_id.?);
}

test "parses panel track" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSlice(Value, a,
        \\{"playlistPanelVideoRenderer":{
        \\"videoId":"vid1",
        \\"title":{"runs":[{"text":"Radio Song"}]},
        \\"lengthText":{"runs":[{"text":"2:04"}]},
        \\"longBylineText":{"runs":[{"text":"Someone","navigationEndpoint":{"browseEndpoint":{"browseId":"UCa"}}},{"text":" • "},{"text":"An Album","navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_2"}}}]},
        \\"playlistSetVideoId":"set9"
        \\}}
    , .{});
    const found = (try panelTrack(a, &doc.value)).?;
    try std.testing.expectEqualStrings("vid1", found.video_id.?);
    try std.testing.expectEqualStrings("Someone", found.artists[0].name);
    try std.testing.expectEqualStrings("An Album", found.album.?.name);
}

test "parses two row album" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSlice(Value, a,
        \\{"musicTwoRowItemRenderer":{
        \\"navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_9"}},
        \\"title":{"runs":[{"text":"Great Album"}]},
        \\"subtitle":{"runs":[{"text":"Album"},{"text":" • "},{"text":"Artist","navigationEndpoint":{"browseEndpoint":{"browseId":"UCb"}}},{"text":" • "},{"text":"2019"}]}
        \\}}
    , .{});
    const album = (try twoRowAlbum(a, &doc.value)).?;
    try std.testing.expectEqualStrings("MPREb_9", album.browse_id);
    try std.testing.expectEqual(AlbumKind.album, album.kind);
    try std.testing.expectEqual(@as(?i32, 2019), album.year);
    try std.testing.expectEqualStrings("Artist", album.artists[0].name);
}

test "counts" {
    try std.testing.expectEqual(@as(?u32, 34), countFromText("34 songs"));
    try std.testing.expectEqual(@as(?u32, 1), countFromText("1 song"));
    try std.testing.expectEqual(@as(?u32, 1204), countFromText("1,204 songs"));
    try std.testing.expectEqual(@as(?u32, null), countFromText("2016"));
}
