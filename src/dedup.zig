//! Mechanical port of `src/dedup.rs`. The tokio `RwLock` became a
//! `std.Thread.Mutex`; cached tracks are deep-cloned into an arena the
//! cache owns, mirroring the Rust `Clone` on read/write.

const std = @import("std");
const models = @import("models.zig");
const nav = @import("nav.zig");
const util = @import("util.zig");

const Allocator = std.mem.Allocator;
const Track = models.Track;
const TrackKind = models.TrackKind;

pub const GetResult = union(enum) {
    miss: void,
    absent: void,
    present: Track,
};

pub const ResolveCache = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    entries: std.StringHashMap(?Track),
    arena: std.heap.ArenaAllocator,
    path: ?[]const u8 = null,

    pub fn memory(io: std.Io, alloc: Allocator) ResolveCache {
        return .{
            .io = io,
            .entries = std.StringHashMap(?Track).init(alloc),
            .arena = std.heap.ArenaAllocator.init(alloc),
        };
    }

    pub fn deinit(self: *ResolveCache) void {
        self.entries.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    fn arenaAlloc(self: *ResolveCache) Allocator {
        return self.arena.allocator();
    }

    /// Port of `ResolveCache::disk`: unreadable or malformed files read as
    /// an empty cache, exactly like the Rust `unwrap_or_default`.
    pub fn disk(io: std.Io, alloc: Allocator, path: []const u8) ResolveCache {
        var self = memory(io, alloc);
        self.path = self.arenaAlloc().dupe(u8, path) catch return self;
        const data = util.readFileAbsolute(io, self.arenaAlloc(), path) orelse return self;
        const doc = std.json.parseFromSlice(nav.Value, self.arenaAlloc(), data, .{}) catch return self;
        if (doc.value != .object) return self;
        var it = doc.value.object.iterator();
        while (it.next()) |entry| {
            const key = self.arenaAlloc().dupe(u8, entry.key_ptr.*) catch return self;
            if (entry.value_ptr.* == .null) {
                self.entries.put(key, null) catch return self;
            } else {
                const track = models.Track.fromValue(self.arenaAlloc(), entry.value_ptr) catch continue;
                self.entries.put(key, track) catch return self;
            }
        }
        return self;
    }

    /// Port of `ResolveCache::get`: miss, cached-absent, or a clone.
    pub fn get(self: *ResolveCache, alloc: Allocator, video_id: []const u8) Allocator.Error!GetResult {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const held = self.entries.get(video_id) orelse return .miss;
        if (held) |*track| return .{ .present = try cloneTrack(alloc, track) };
        return .absent;
    }

    /// Port of `ResolveCache::put`.
    pub fn put(self: *ResolveCache, video_id: []const u8, resolved: ?Track) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const key = try self.arenaAlloc().dupe(u8, video_id);
        const cloned: ?Track = if (resolved) |*track| try cloneTrack(self.arenaAlloc(), track) else null;
        try self.entries.put(key, cloned);
    }

    /// Port of `ResolveCache::flush`: best-effort JSON write.
    pub fn flush(self: *ResolveCache) void {
        const path = self.path orelse return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        var root = nav.makeObj(alloc) catch return;
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            const value: nav.Value = if (entry.value_ptr.*) |*track| track.toValue(alloc) catch return else .null;
            nav.set(alloc, &root, entry.key_ptr.*, value) catch return;
        }
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        buf.print(alloc, "{f}", .{std.json.fmt(nav.Value{ .object = root }, .{})}) catch return;
        util.writeFileAbsolute(self.io, path, buf.items) catch {};
    }
};

pub fn cloneTrack(alloc: Allocator, track: *const Track) Allocator.Error!Track {
    const artists = try alloc.alloc(models.ArtistRef, track.artists.len);
    for (track.artists, artists) |*src, *dst| {
        dst.* = .{
            .name = try alloc.dupe(u8, src.name),
            .id = if (src.id) |id| try alloc.dupe(u8, id) else null,
            .channel = src.channel,
        };
    }
    const thumbs = try alloc.alloc(models.Thumbnail, track.thumbnails.len);
    for (track.thumbnails, thumbs) |*src, *dst| {
        dst.* = .{ .url = try alloc.dupe(u8, src.url), .width = src.width, .height = src.height };
    }
    return .{
        .video_id = if (track.video_id) |id| try alloc.dupe(u8, id) else null,
        .title = try alloc.dupe(u8, track.title),
        .artists = artists,
        .album = if (track.album) |*album| models.AlbumRef{
            .name = try alloc.dupe(u8, album.name),
            .id = if (album.id) |id| try alloc.dupe(u8, id) else null,
        } else null,
        .duration_ms = track.duration_ms,
        .thumbnails = thumbs,
        .explicit = track.explicit,
        .available = track.available,
        .kind = track.kind,
        .set_video_id = if (track.set_video_id) |id| try alloc.dupe(u8, id) else null,
        .liked = track.liked,
        .views = if (track.views) |view| try alloc.dupe(u8, view) else null,
    };
}

const NOISE = [_][]const u8{
    "official video",
    "official music video",
    "official audio",
    "official lyric video",
    "official lyrics video",
    "lyric video",
    "lyrics video",
    "music video",
    "visualizer",
    "audio",
    "mv",
};

/// Port of `dedup::collapse`. Consumes `tracks` (structs are moved into the
/// result; their strings keep their existing allocations).
pub fn collapse(alloc: Allocator, tracks: []const Track) Allocator.Error![]const Track {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var seen_ids = std.StringHashMap(void).init(sa);
    var best = std.StringHashMap(usize).init(sa);
    var order: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList(Track) = .empty;
    errdefer kept.deinit(alloc);
    for (tracks) |track| {
        if (track.video_id) |id| {
            const gop = try seen_ids.getOrPut(id);
            if (gop.found_existing) continue;
        }
        const key = try groupKey(sa, &track);
        if (best.get(key)) |index| {
            if (prefers(&track, &kept.items[index])) kept.items[index] = track;
        } else {
            try best.put(key, kept.items.len);
            try order.append(sa, key);
            try kept.append(alloc, track);
        }
    }
    return kept.toOwnedSlice(alloc);
}

pub fn searchQuery(alloc: Allocator, track: *const Track) Allocator.Error![]u8 {
    const title = try normalizeTitle(alloc, track.title);
    defer alloc.free(title);
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    try joined.appendSlice(alloc, title);
    try joined.append(alloc, ' ');
    for (track.artists, 0..) |artist, i| {
        if (i > 0) try joined.append(alloc, ' ');
        try joined.appendSlice(alloc, artist.name);
    }
    const trimmed = std.mem.trim(u8, joined.items, " ");
    return alloc.dupe(u8, trimmed);
}

pub fn bestSongMatch(alloc: Allocator, video: *const Track, candidates: []const Track) Allocator.Error!?Track {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const target = try groupKey(sa, video);
    for (candidates) |*candidate| {
        if (candidate.isVideo()) continue;
        if (std.mem.eql(u8, try groupKey(sa, candidate), target)) return candidate.*;
    }
    return null;
}

fn prefers(candidate: *const Track, current: *const Track) bool {
    return rank(candidate) > rank(current);
}

fn rank(track: *const Track) u8 {
    const song: u8 = if (track.kind == .song) 1 else 0;
    const album: u8 = if (track.album != null) 1 else 0;
    return song * 2 + album;
}

fn groupKey(alloc: Allocator, track: *const Track) Allocator.Error![]u8 {
    const title = try normalizeTitle(alloc, track.title);
    defer alloc.free(title);
    var artists: std.ArrayList([]u8) = .empty;
    defer artists.deinit(alloc);
    for (track.artists) |artist| {
        const name = try normalize(alloc, artist.name);
        if (name.len == 0) {
            alloc.free(name);
            continue;
        }
        try artists.append(alloc, name);
    }
    defer for (artists.items) |name| alloc.free(name);
    std.mem.sort([]u8, artists.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    // dedup adjacent equal names
    var w: usize = 0;
    for (artists.items) |name| {
        if (w > 0 and std.mem.eql(u8, artists.items[w - 1], name)) {
            alloc.free(name);
            continue;
        }
        artists.items[w] = name;
        w += 1;
    }
    artists.shrinkRetainingCapacity(w);
    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(alloc);
    try key.appendSlice(alloc, title);
    try key.append(alloc, '|');
    for (artists.items, 0..) |name, i| {
        if (i > 0) try key.append(alloc, ',');
        try key.appendSlice(alloc, name);
    }
    return key.toOwnedSlice(alloc);
}

fn normalizeTitle(alloc: Allocator, title: []const u8) Allocator.Error![]u8 {
    var cleaned: std.ArrayList(u8) = .empty;
    defer cleaned.deinit(alloc);
    var segment: std.ArrayList(u8) = .empty;
    defer segment.deinit(alloc);
    var depth: u32 = 0;
    var chars = std.unicode.Utf8Iterator{ .bytes = title, .i = 0 };
    while (chars.nextCodepoint()) |cp| {
        switch (cp) {
            '(', '[' => {
                depth += 1;
                segment.clearRetainingCapacity();
            },
            ')', ']' => {
                depth = depth -| 1;
                const trimmed = std.mem.trim(u8, segment.items, " \t\r\n");
                var lowered_buf: std.ArrayList(u8) = .empty;
                defer lowered_buf.deinit(alloc);
                for (trimmed) |c| try lowered_buf.append(alloc, std.ascii.toLower(c));
                const lowered = lowered_buf.items;
                var is_noise = false;
                for (NOISE) |noise| {
                    if (std.mem.indexOf(u8, lowered, noise) != null) is_noise = true;
                }
                if (!is_noise and trimmed.len > 0) {
                    try cleaned.append(alloc, ' ');
                    try cleaned.appendSlice(alloc, trimmed);
                }
                segment.clearRetainingCapacity();
            },
            else => {
                if (depth > 0) {
                    var buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &buf) catch continue;
                    try segment.appendSlice(alloc, buf[0..len]);
                } else {
                    var buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &buf) catch continue;
                    try cleaned.appendSlice(alloc, buf[0..len]);
                }
            },
        }
    }
    return normalize(alloc, cleaned.items);
}

/// Rust `char::is_alphanumeric` + `to_lowercase`. Zig std has no Unicode
/// alphanumeric table; ASCII folds exactly, and non-ASCII codepoints are
/// kept as word characters (lowercasing ASCII only). Titles/artists in
/// practice are ASCII here; documented deviation.
fn normalize(alloc: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var space = false;
    var chars = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    while (chars.nextCodepoint()) |cp| {
        const alnum = std.ascii.isAlphanumeric(@intCast(cp)) or cp >= 128;
        if (alnum) {
            var buf: [4]u8 = undefined;
            const lowered: u21 = if (cp < 128) std.ascii.toLower(@intCast(cp)) else cp;
            const len = std.unicode.utf8Encode(lowered, &buf) catch continue;
            try out.appendSlice(alloc, buf[0..len]);
            space = false;
        } else if (out.items.len > 0 and !space) {
            try out.append(alloc, ' ');
            space = true;
        }
    }
    const trimmed = std.mem.trim(u8, out.items, " ");
    const result = try alloc.dupe(u8, trimmed);
    out.deinit(alloc);
    return result;
}

fn mkTrack(alloc: Allocator, id: []const u8, title: []const u8, artist: []const u8, kind: TrackKind, album: bool) Allocator.Error!Track {
    return .{
        .video_id = try alloc.dupe(u8, id),
        .title = try alloc.dupe(u8, title),
        .artists = try alloc.dupe(models.ArtistRef, &.{.{ .name = try alloc.dupe(u8, artist), .id = null, .channel = false }}),
        .album = if (album) .{ .name = "Album", .id = "MPREb" } else null,
        .kind = kind,
        .available = true,
    };
}

test "strips video noise from title" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "Get Lucky (Official Video)", .want = "get lucky" },
        .{ .in = "Song [Official Music Video]", .want = "song" },
        .{ .in = "Track (Remix)", .want = "track remix" },
    };
    for (cases) |case| {
        const got = try normalizeTitle(alloc, case.in);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(case.want, got);
    }
}

test "prefers song over video" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const song = try mkTrack(a, "a", "Get Lucky", "Daft Punk", .song, true);
    const video = try mkTrack(a, "b", "Get Lucky (Official Video)", "Daft Punk", .video, false);
    const collapsed = try collapse(a, &.{ video, song });
    try std.testing.expectEqual(@as(usize, 1), collapsed.len);
    try std.testing.expectEqualStrings("a", collapsed[0].video_id.?);
}

test "drops exact id duplicates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try mkTrack(a, "x", "Song", "Artist", .song, true);
    const collapsed = try collapse(a, &.{ one, one });
    try std.testing.expectEqual(@as(usize, 1), collapsed.len);
}

test "keeps distinct songs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try mkTrack(a, "a", "One", "Artist", .song, true);
    const two = try mkTrack(a, "b", "Two", "Artist", .song, true);
    try std.testing.expectEqual(@as(usize, 2), (try collapse(a, &.{ one, two })).len);
}

test "keeps remix separate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const original = try mkTrack(a, "a", "Song", "Artist", .song, true);
    const remix = try mkTrack(a, "b", "Song (Remix)", "Artist", .song, true);
    try std.testing.expectEqual(@as(usize, 2), (try collapse(a, &.{ original, remix })).len);
}

test "matches video to song" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const video = try mkTrack(a, "v", "Get Lucky (Official Video)", "Daft Punk", .video, false);
    const song = try mkTrack(a, "s", "Get Lucky", "Daft Punk", .song, true);
    const other = try mkTrack(a, "o", "Something Else", "Daft Punk", .song, true);
    const matched = (try bestSongMatch(a, &video, &.{ other, song })).?;
    try std.testing.expectEqualStrings("s", matched.video_id.?);
}

test "resolve cache memory and disk round trip" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var cache = ResolveCache.memory(io, alloc);
    defer cache.deinit();
    switch (try cache.get(a, "nope")) {
        .miss => {},
        else => return error.TestExpectedMiss,
    }
    try cache.put("v1", try mkTrack(a, "s1", "Song", "Artist", .song, true));
    try cache.put("v2", null);
    const hit = try cache.get(a, "v1");
    try std.testing.expectEqualStrings("s1", hit.present.video_id.?);
    switch (try cache.get(a, "v2")) {
        .absent => {},
        else => return error.TestExpectedAbsent,
    }

    const cwd = try std.process.currentPathAlloc(io, a);
    const path = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "dedup-test", "cache.json" });
    var disk = ResolveCache.disk(io, alloc, path);
    defer disk.deinit();
    try disk.put("v9", try mkTrack(a, "s9", "Title", "Singer", .song, false));
    disk.flush();
    var reloaded = ResolveCache.disk(io, alloc, path);
    defer reloaded.deinit();
    const again = try reloaded.get(a, "v9");
    try std.testing.expectEqualStrings("s9", again.present.video_id.?);
    try std.testing.expectEqualStrings("Title", again.present.title);
}
