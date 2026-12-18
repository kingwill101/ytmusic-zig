//! Mechanical port of `src/models.rs`. Serde derives became hand-written
//! `toValue`/`fromValue` pairs over `std.json.Value`; `Duration` became
//! `duration_ms: ?u64` (milliseconds, JSON key `duration`).

const std = @import("std");
const context = @import("context.zig");
const nav = @import("nav.zig");

pub const Allocator = std.mem.Allocator;
pub const Value = nav.Value;
pub const FromError = error{ OutOfMemory, InvalidValue };

pub const Thumbnail = struct {
    url: []const u8,
    width: u32,
    height: u32,

    pub fn toValue(self: *const Thumbnail, alloc: Allocator) Allocator.Error!Value {
        var obj = try nav.makeObj(alloc);
        try nav.setStr(alloc, &obj, "url", self.url);
        try nav.setU64(alloc, &obj, "width", self.width);
        try nav.setU64(alloc, &obj, "height", self.height);
        return .{ .object = obj };
    }

    pub fn fromValue(alloc: Allocator, v: *const Value) FromError!Thumbnail {
        return .{
            .url = try dupReqStr(alloc, v, "url"),
            .width = @intCast(nav.u64Field(v, "width") orelse 0),
            .height = @intCast(nav.u64Field(v, "height") orelse 0),
        };
    }
};

pub const ArtistRef = struct {
    name: []const u8,
    id: ?[]const u8,
    /// True when the credit links to a plain YouTube channel and not an
    /// artist page, as on covers, edits and reactions anyone can upload.
    channel: bool = false,

    pub fn toValue(self: *const ArtistRef, alloc: Allocator) Allocator.Error!Value {
        var obj = try nav.makeObj(alloc);
        try nav.setStr(alloc, &obj, "name", self.name);
        try nav.setOptStr(alloc, &obj, "id", self.id);
        try nav.setBool(alloc, &obj, "channel", self.channel);
        return .{ .object = obj };
    }

    pub fn fromValue(alloc: Allocator, v: *const Value) FromError!ArtistRef {
        return .{
            .name = try dupReqStr(alloc, v, "name"),
            .id = try dupOptStr(alloc, v, "id"),
            .channel = nav.boolField(v, "channel") orelse false,
        };
    }
};

pub const AlbumRef = struct {
    name: []const u8,
    id: ?[]const u8,

    pub fn toValue(self: *const AlbumRef, alloc: Allocator) Allocator.Error!Value {
        var obj = try nav.makeObj(alloc);
        try nav.setStr(alloc, &obj, "name", self.name);
        try nav.setOptStr(alloc, &obj, "id", self.id);
        return .{ .object = obj };
    }

    pub fn fromValue(alloc: Allocator, v: *const Value) FromError!AlbumRef {
        return .{
            .name = try dupReqStr(alloc, v, "name"),
            .id = try dupOptStr(alloc, v, "id"),
        };
    }
};

pub const TrackKind = enum {
    song,
    video,

    pub fn toValue(self: TrackKind) Value {
        return .{ .string = switch (self) {
            .song => "Song",
            .video => "Video",
        } };
    }

    pub fn fromValue(v: *const Value) FromError!TrackKind {
        const s = nav.asStr(v) orelse return error.InvalidValue;
        if (std.mem.eql(u8, s, "Song")) return .song;
        if (std.mem.eql(u8, s, "Video")) return .video;
        return error.InvalidValue;
    }
};

pub const Track = struct {
    video_id: ?[]const u8 = null,
    title: []const u8 = "",
    artists: []const ArtistRef = &.{},
    album: ?AlbumRef = null,
    duration_ms: ?u64 = null,
    thumbnails: []const Thumbnail = &.{},
    explicit: bool = false,
    available: bool = false,
    kind: TrackKind = .song,
    set_video_id: ?[]const u8 = null,
    liked: ?bool = null,
    views: ?[]const u8 = null,

    pub fn isVideo(self: *const Track) bool {
        return self.kind == .video;
    }

    pub fn toValue(self: *const Track, alloc: Allocator) Allocator.Error!Value {
        var obj = try nav.makeObj(alloc);
        try nav.setOptStr(alloc, &obj, "video_id", self.video_id);
        try nav.setStr(alloc, &obj, "title", self.title);
        var artists = nav.makeArr(alloc);
        for (self.artists) |*artist| try artists.append(try artist.toValue(alloc));
        try nav.set(alloc, &obj, "artists", .{ .array = artists });
        try nav.set(alloc, &obj, "album", if (self.album) |*album| try album.toValue(alloc) else .null);
        try nav.setOptU64(alloc, &obj, "duration", self.duration_ms);
        var thumbs = nav.makeArr(alloc);
        for (self.thumbnails) |*thumb| try thumbs.append(try thumb.toValue(alloc));
        try nav.set(alloc, &obj, "thumbnails", .{ .array = thumbs });
        try nav.setBool(alloc, &obj, "explicit", self.explicit);
        try nav.setBool(alloc, &obj, "available", self.available);
        try nav.set(alloc, &obj, "kind", self.kind.toValue());
        try nav.setOptStr(alloc, &obj, "set_video_id", self.set_video_id);
        try obj.put(alloc, "liked", if (self.liked) |liked| Value{ .bool = liked } else .null);
        try nav.setOptStr(alloc, &obj, "views", self.views);
        return .{ .object = obj };
    }

    pub fn fromValue(alloc: Allocator, v: *const Value) FromError!Track {
        var track = Track{
            .video_id = try dupOptStr(alloc, v, "video_id"),
            .title = try alloc.dupe(u8, nav.strField(v, "title") orelse ""),
            .album = if (nav.objGet(v, "album")) |held| blk: {
                if (held.* == .null) break :blk null;
                break :blk try AlbumRef.fromValue(alloc, held);
            } else null,
            .duration_ms = nav.u64Field(v, "duration"),
            .explicit = nav.boolField(v, "explicit") orelse false,
            .available = nav.boolField(v, "available") orelse false,
            .set_video_id = try dupOptStr(alloc, v, "set_video_id"),
            .liked = nav.boolField(v, "liked"),
            .views = try dupOptStr(alloc, v, "views"),
        };
        if (nav.objGet(v, "kind")) |held| {
            if (held.* != .null) track.kind = try TrackKind.fromValue(held);
        }
        if (nav.objGet(v, "artists")) |held| {
            if (held.* == .array) {
                var list: std.ArrayList(ArtistRef) = .empty;
                errdefer list.deinit(alloc);
                for (held.array.items) |*item| try list.append(alloc, try ArtistRef.fromValue(alloc, item));
                track.artists = try list.toOwnedSlice(alloc);
            }
        }
        if (nav.objGet(v, "thumbnails")) |held| {
            if (held.* == .array) {
                var list: std.ArrayList(Thumbnail) = .empty;
                errdefer list.deinit(alloc);
                for (held.array.items) |*item| try list.append(alloc, try Thumbnail.fromValue(alloc, item));
                track.thumbnails = try list.toOwnedSlice(alloc);
            }
        }
        return track;
    }
};

pub const AlbumKind = enum {
    album,
    single,
    ep,
    compilation,

    pub fn toValue(self: AlbumKind) Value {
        return .{ .string = switch (self) {
            .album => "Album",
            .single => "Single",
            .ep => "Ep",
            .compilation => "Compilation",
        } };
    }

    pub fn fromValue(v: *const Value) FromError!AlbumKind {
        const s = nav.asStr(v) orelse return error.InvalidValue;
        if (std.mem.eql(u8, s, "Album")) return .album;
        if (std.mem.eql(u8, s, "Single")) return .single;
        if (std.mem.eql(u8, s, "Ep")) return .ep;
        if (std.mem.eql(u8, s, "Compilation")) return .compilation;
        return error.InvalidValue;
    }
};

pub const Album = struct {
    browse_id: []const u8,
    playlist_id: ?[]const u8,
    title: []const u8,
    artists: []const ArtistRef,
    kind: AlbumKind,
    year: ?i32,
    track_count: ?u32,
    thumbnails: []const Thumbnail,

    pub fn toValue(self: *const Album, alloc: Allocator) Allocator.Error!Value {
        var obj = try nav.makeObj(alloc);
        try nav.setStr(alloc, &obj, "browse_id", self.browse_id);
        try nav.setOptStr(alloc, &obj, "playlist_id", self.playlist_id);
        try nav.setStr(alloc, &obj, "title", self.title);
        var artists = nav.makeArr(alloc);
        for (self.artists) |*artist| try artists.append(try artist.toValue(alloc));
        try nav.set(alloc, &obj, "artists", .{ .array = artists });
        try nav.set(alloc, &obj, "kind", self.kind.toValue());
        try obj.put(alloc, "year", if (self.year) |year| Value{ .integer = year } else .null);
        try obj.put(alloc, "track_count", if (self.track_count) |count| Value{ .integer = count } else .null);
        var thumbs = nav.makeArr(alloc);
        for (self.thumbnails) |*thumb| try thumbs.append(try thumb.toValue(alloc));
        try nav.set(alloc, &obj, "thumbnails", .{ .array = thumbs });
        return .{ .object = obj };
    }

    pub fn fromValue(alloc: Allocator, v: *const Value) FromError!Album {
        var album: Album = .{
            .browse_id = try dupReqStr(alloc, v, "browse_id"),
            .playlist_id = try dupOptStr(alloc, v, "playlist_id"),
            .title = try dupReqStr(alloc, v, "title"),
            .artists = &.{},
            .kind = .album,
            .year = if (nav.objGet(v, "year")) |held| switch (held.*) {
                .integer => |n| @as(i32, @intCast(n)),
                else => null,
            } else null,
            .track_count = if (nav.u64Field(v, "track_count")) |n| @intCast(n) else null,
            .thumbnails = &.{},
        };
        if (nav.objGet(v, "kind")) |held| {
            if (held.* != .null) album.kind = try AlbumKind.fromValue(held);
        }
        album.artists = try artistListFrom(alloc, v, "artists");
        album.thumbnails = try thumbListFrom(alloc, v, "thumbnails");
        return album;
    }
};

pub const AlbumDetail = struct {
    album: Album,
    description: ?[]const u8,
    duration_text: ?[]const u8,
    tracks: []const Track,
};

pub const Playlist = struct {
    id: []const u8,
    title: []const u8,
    author: ?[]const u8,
    owned: bool,
    public: ?bool,
    track_count: ?u32,
    thumbnails: []const Thumbnail,

    pub fn toValue(self: *const Playlist, alloc: Allocator) Allocator.Error!Value {
        var obj = try nav.makeObj(alloc);
        try nav.setStr(alloc, &obj, "id", self.id);
        try nav.setStr(alloc, &obj, "title", self.title);
        try nav.setOptStr(alloc, &obj, "author", self.author);
        try nav.setBool(alloc, &obj, "owned", self.owned);
        try obj.put(alloc, "public", if (self.public) |p| Value{ .bool = p } else .null);
        try obj.put(alloc, "track_count", if (self.track_count) |count| Value{ .integer = count } else .null);
        var thumbs = nav.makeArr(alloc);
        for (self.thumbnails) |*thumb| try thumbs.append(try thumb.toValue(alloc));
        try nav.set(alloc, &obj, "thumbnails", .{ .array = thumbs });
        return .{ .object = obj };
    }

    pub fn fromValue(alloc: Allocator, v: *const Value) FromError!Playlist {
        return .{
            .id = try dupReqStr(alloc, v, "id"),
            .title = try dupReqStr(alloc, v, "title"),
            .author = try dupOptStr(alloc, v, "author"),
            .owned = nav.boolField(v, "owned") orelse false,
            .public = nav.boolField(v, "public"),
            .track_count = if (nav.u64Field(v, "track_count")) |n| @intCast(n) else null,
            .thumbnails = try thumbListFrom(alloc, v, "thumbnails"),
        };
    }
};

pub const PlaylistDetail = struct {
    playlist: Playlist,
    public: bool,
    tracks: []const Track,
    continuation: ?[]const u8,
};

pub const PlaylistPage = struct {
    tracks: []const Track,
    continuation: ?[]const u8,
};

pub const Artist = struct {
    browse_id: []const u8,
    name: []const u8,
    description: ?[]const u8,
    subscribers: ?[]const u8,
    thumbnails: []const Thumbnail,
    top_tracks: []const Track,
    /// The ranked playlist linked by the top songs shelf.
    songs: ?[]const u8 = null,
    albums: []const Album,
    singles: []const Album,
};

pub const Profile = struct {
    name: []const u8,
    email: ?[]const u8,
    thumbnails: []const Thumbnail,
};

pub const Identity = struct {
    profile: Profile,
    page_id: ?[]const u8,

    pub fn key(self: *const Identity, alloc: Allocator) Allocator.Error![]u8 {
        if (self.page_id) |page| return alloc.dupe(u8, page);
        if (self.profile.email) |handle| return alloc.dupe(u8, handle);
        return alloc.dupe(u8, self.profile.name);
    }
};

pub const AudioFormat = struct {
    itag: u32,
    /// Client strategy to pass back to `renewedAudio(from)`.
    from_client: context.Client,
    url: []const u8,
    mime: []const u8,
    codec: []const u8,
    bitrate: u32,
    duration_ms: ?u64,
    content_length: ?u64,
    loudness_db: ?f32,
    user_agent: []const u8,
};

pub fn bestThumbnail(thumbnails: []const Thumbnail) ?*const Thumbnail {
    var best: ?*const Thumbnail = null;
    for (thumbnails) |*thumb| {
        if (best == null or thumb.width > best.?.width) best = thumb;
    }
    return best;
}

fn dupReqStr(alloc: Allocator, v: *const Value, key: []const u8) FromError![]u8 {
    const s = nav.strField(v, key) orelse return error.InvalidValue;
    return alloc.dupe(u8, s);
}

fn dupOptStr(alloc: Allocator, v: *const Value, key: []const u8) FromError!?[]u8 {
    const held = nav.objGet(v, key) orelse return null;
    if (held.* == .null) return null;
    const s = nav.asStr(held) orelse return error.InvalidValue;
    const duped = try alloc.dupe(u8, s);
    return duped;
}

fn artistListFrom(alloc: Allocator, v: *const Value, key: []const u8) FromError![]const ArtistRef {
    const held = nav.objGet(v, key) orelse return &.{};
    if (held.* != .array) return &.{};
    var list: std.ArrayList(ArtistRef) = .empty;
    errdefer list.deinit(alloc);
    for (held.array.items) |*item| try list.append(alloc, try ArtistRef.fromValue(alloc, item));
    return list.toOwnedSlice(alloc);
}

fn thumbListFrom(alloc: Allocator, v: *const Value, key: []const u8) FromError![]const Thumbnail {
    const held = nav.objGet(v, key) orelse return &.{};
    if (held.* != .array) return &.{};
    var list: std.ArrayList(Thumbnail) = .empty;
    errdefer list.deinit(alloc);
    for (held.array.items) |*item| try list.append(alloc, try Thumbnail.fromValue(alloc, item));
    return list.toOwnedSlice(alloc);
}

test "track json round trip" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const track = Track{
        .video_id = "abc",
        .title = "Song",
        .artists = &.{.{ .name = "Artist", .id = "UC1", .channel = true }},
        .album = .{ .name = "Alb", .id = "MPR1" },
        .duration_ms = 201_000,
        .thumbnails = &.{.{ .url = "https://img", .width = 60, .height = 60 }},
        .explicit = true,
        .available = true,
        .kind = .song,
        .set_video_id = "set1",
        .liked = true,
        .views = "1M views",
    };
    const value = try track.toValue(a);
    const back = try Track.fromValue(a, &value);
    try std.testing.expectEqualStrings("abc", back.video_id.?);
    try std.testing.expectEqualStrings("Song", back.title);
    try std.testing.expectEqual(@as(usize, 1), back.artists.len);
    try std.testing.expect(back.artists[0].channel);
    try std.testing.expectEqual(@as(?u64, 201_000), back.duration_ms);
    try std.testing.expectEqual(TrackKind.song, back.kind);
    try std.testing.expect(back.isVideo() == false);
}

test "identity key precedence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const with_page = Identity{ .profile = .{ .name = "N", .email = "e@x", .thumbnails = &.{} }, .page_id = "PAGE" };
    try std.testing.expectEqualStrings("PAGE", try with_page.key(alloc));
    const with_email = Identity{ .profile = .{ .name = "N", .email = "e@x", .thumbnails = &.{} }, .page_id = null };
    try std.testing.expectEqualStrings("e@x", try with_email.key(alloc));
    const plain = Identity{ .profile = .{ .name = "N", .email = null, .thumbnails = &.{} }, .page_id = null };
    try std.testing.expectEqualStrings("N", try plain.key(alloc));
}

test "best thumbnail picks widest" {
    const thumbs = [_]Thumbnail{
        .{ .url = "a", .width = 60, .height = 60 },
        .{ .url = "b", .width = 544, .height = 544 },
        .{ .url = "c", .width = 226, .height = 226 },
    };
    try std.testing.expectEqualStrings("b", bestThumbnail(&thumbs).?.url);
    try std.testing.expect(bestThumbnail(&.{}) == null);
}
