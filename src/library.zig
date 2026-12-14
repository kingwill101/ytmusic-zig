//! Mechanical port of `src/library.rs`. The tokio semaphore + JoinSet
//! resolution became a 6-thread pool over track indexes writing into
//! indexed slots; string ownership follows dedup.zig's arena clones.

const std = @import("std");
const browse = @import("browse.zig");
const client = @import("client.zig");
const dedup = @import("dedup.zig");
const models = @import("models.zig");
const nav = @import("nav.zig");
const parse = @import("parse.zig");
const search = @import("search.zig");
const util = @import("util.zig");

const Allocator = std.mem.Allocator;
const YtMusic = client.YtMusic;
const Value = nav.Value;

pub const LIKED_SONGS = "LM";
const LIBRARY_ALBUMS = "FEmusic_liked_albums";
const LIBRARY_PLAYLISTS = "FEmusic_liked_playlists";
const RESOLVE_CONCURRENCY: usize = 6;

/// Port of `YtMusic::liked_songs`.
pub fn likedSongs(self: *YtMusic, alloc: Allocator) client.Error![]const models.Track {
    const detail = try browse.playlist(self, alloc, LIKED_SONGS);
    return dedup.collapse(alloc, detail.tracks) catch error.OutOfMemory;
}

/// Port of `YtMusic::track_duration` (seconds, as Rust `Duration` reads).
pub fn trackDuration(self: *YtMusic, alloc: Allocator, video_id: []const u8) ?u64 {
    var obj = nav.makeObj(alloc) catch return null;
    nav.setStr(alloc, &obj, "videoId", video_id) catch return null;
    const response = client.execute(self, alloc, "next", .music, .{ .object = obj }) catch return null;
    const renderers = parse.findRenderers(alloc, &response, "playlistPanelVideoRenderer") catch return null;
    defer alloc.free(renderers);
    for (renderers) |renderer| {
        const text = nav.runText(alloc, renderer, &.{"lengthText"}) orelse continue;
        defer alloc.free(text);
        return util.parseClock(text);
    }
    return null;
}

/// Port of `YtMusic::resolve_song`.
pub fn resolveSong(self: *YtMusic, alloc: Allocator, track: *const models.Track) client.Error!?models.Track {
    if (!track.isVideo()) return null;
    const query = dedup.searchQuery(alloc, track) catch return error.OutOfMemory;
    defer alloc.free(query);
    const candidates = try search.searchSongsWith(self, alloc, query, false);
    return dedup.bestSongMatch(alloc, track, candidates) catch error.OutOfMemory;
}

const ResolvePool = struct {
    api: *YtMusic,
    alloc: Allocator,
    tracks: []models.Track,
    /// Borrowed or owned replacement per index (null track = keep original
    /// for resolve_videos semantics handled by caller via mode flag).
    next: usize = 0,
    mutex: std.Io.Mutex = .init,
    mode_swap: bool,
};

fn resolveWorker(pool: *ResolvePool) void {
    const io = pool.api.io;
    while (true) {
        pool.mutex.lockUncancelable(io);
        if (pool.next >= pool.tracks.len) {
            pool.mutex.unlock(io);
            return;
        }
        const index = pool.next;
        pool.next += 1;
        pool.mutex.unlock(io);
        resolveOne(pool, index);
    }
}

fn resolveOne(pool: *ResolvePool, index: usize) void {
    const api = pool.api;
    const alloc = pool.alloc;
    var track = pool.tracks[index];
    if (!track.isVideo()) return;
    const video_id = track.video_id orelse return;
    const cached = api.resolve_cache.get(alloc, video_id) catch return;
    switch (cached) {
        .miss => {
            const resolved_opt = resolveSong(api, alloc, &track) catch null;
            api.resolve_cache.put(video_id, resolved_opt) catch {};
            applyResolved(pool, index, resolved_opt);
        },
        .absent => {
            if (!pool.mode_swap) {
                // resolve_videos: cached absent keeps the video track.
                return;
            }
            return;
        },
        .present => |song| {
            if (pool.mode_swap) {
                applyResolved(pool, index, song);
            } else {
                pool.tracks[index] = song;
            }
        },
    }
}

fn applyResolved(pool: *ResolvePool, index: usize, resolved_opt: ?models.Track) void {
    var track = pool.tracks[index];
    if (pool.mode_swap) {
        if (resolved_opt) |song| {
            track.video_id = song.video_id;
            if (song.duration_ms != null) track.duration_ms = song.duration_ms;
            track.kind = .song;
            if (track.album == null) track.album = song.album;
            pool.tracks[index] = track;
        }
        return;
    }
    if (resolved_opt) |song| pool.tracks[index] = song;
}

fn runResolvePool(api: *YtMusic, alloc: Allocator, tracks: []models.Track, mode_swap: bool) void {
    var pool = ResolvePool{ .api = api, .alloc = alloc, .tracks = tracks, .mode_swap = mode_swap };
    var threads: std.ArrayList(std.Thread) = .empty;
    defer threads.deinit(alloc);
    const worker_count = @min(RESOLVE_CONCURRENCY, tracks.len);
    var spawned: usize = 0;
    if (util.supports_threads) {
        while (spawned < worker_count) : (spawned += 1) {
            const t = std.Thread.spawn(.{}, resolveWorker, .{&pool}) catch break;
            threads.append(alloc, t) catch {};
        }
    }
    if (threads.items.len == 0) {
        while (pool.next < tracks.len) {
            const index = pool.next;
            pool.next += 1;
            resolveOne(&pool, index);
        }
        return;
    }
    for (threads.items) |t| t.join();
}

/// Port of `YtMusic::resolve_videos`.
pub fn resolveVideos(self: *YtMusic, alloc: Allocator, tracks: []const models.Track) client.Error![]models.Track {
    const owned = try alloc.dupe(models.Track, tracks);
    runResolvePool(self, alloc, owned, false);
    self.resolve_cache.flush();
    return owned;
}

/// Port of `YtMusic::swap_playable`: resolved songs swap identity onto
/// the video track instead of replacing it.
pub fn swapPlayable(self: *YtMusic, alloc: Allocator, tracks: []const models.Track) client.Error![]models.Track {
    const owned = try alloc.dupe(models.Track, tracks);
    runResolvePool(self, alloc, owned, true);
    self.resolve_cache.flush();
    return owned;
}

/// Port of `YtMusic::liked_songs_resolved`.
pub fn likedSongsResolved(self: *YtMusic, alloc: Allocator) client.Error![]const models.Track {
    const raw = try likedSongs(self, alloc);
    const resolved = try resolveVideos(self, alloc, raw);
    return dedup.collapse(alloc, resolved) catch error.OutOfMemory;
}

fn browsePayload(alloc: Allocator, key: []const u8, value: []const u8) Allocator.Error!Value {
    var obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &obj, key, value);
    return .{ .object = obj };
}

/// The token for a library grid's next page. Port of `grid_continuation`.
pub fn gridContinuation(alloc: Allocator, response: *const Value) Allocator.Error!?[]u8 {
    const keys = [_][]const u8{ "gridRenderer", "gridContinuation" };
    for (keys) |key| {
        const grids = try parse.findRenderers(alloc, response, key);
        defer alloc.free(grids);
        for (grids) |grid| {
            if (parse.shelfContinuation(grid)) |token| {
                const duped = try alloc.dupe(u8, token);
                return duped;
            }
        }
    }
    return null;
}

/// Port of `YtMusic::library_albums`.
pub fn libraryAlbums(self: *YtMusic, alloc: Allocator) client.Error![]models.Album {
    var response = try client.execute(self, alloc, "browse", .music, try browsePayload(alloc, "browseId", LIBRARY_ALBUMS));
    var items: std.ArrayList(models.Album) = .empty;
    errdefer items.deinit(alloc);
    var pages: usize = 0;
    while (true) {
        const renderers = try parse.findRenderers(alloc, &response, "musicTwoRowItemRenderer");
        defer alloc.free(renderers);
        for (renderers) |renderer| {
            if (try parse.twoRowAlbum(alloc, renderer)) |album| try items.append(alloc, album);
        }
        pages += 1;
        const token = (try gridContinuation(alloc, &response)) orelse break;
        defer alloc.free(token);
        if (pages >= browse.MAX_PAGES) break;
        response = try client.execute(self, alloc, "browse", .music, try browsePayload(alloc, "continuation", token));
    }
    return items.toOwnedSlice(alloc);
}

/// Port of `YtMusic::library_playlists`.
pub fn libraryPlaylists(self: *YtMusic, alloc: Allocator) client.Error![]models.Playlist {
    var response = try client.execute(self, alloc, "browse", .music, try browsePayload(alloc, "browseId", LIBRARY_PLAYLISTS));
    var items: std.ArrayList(models.Playlist) = .empty;
    errdefer items.deinit(alloc);
    var pages: usize = 0;
    while (true) {
        const renderers = try parse.findRenderers(alloc, &response, "musicTwoRowItemRenderer");
        defer alloc.free(renderers);
        for (renderers) |renderer| {
            if (try parse.twoRowPlaylist(alloc, renderer)) |playlist| {
                if (!std.mem.eql(u8, playlist.id, LIKED_SONGS)) try items.append(alloc, playlist);
            }
        }
        pages += 1;
        const token = (try gridContinuation(alloc, &response)) orelse break;
        defer alloc.free(token);
        if (pages >= browse.MAX_PAGES) break;
        response = try client.execute(self, alloc, "browse", .music, try browsePayload(alloc, "continuation", token));
    }
    return items.toOwnedSlice(alloc);
}

/// The names of the top-level fields of `value`, for a log line.
pub fn fieldsText(alloc: Allocator, value: *const Value) Allocator.Error![]u8 {
    if (value.* != .object) return alloc.dupe(u8, "no object");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var it = value.object.iterator();
    var first = true;
    while (it.next()) |entry| {
        if (!first) try out.appendSlice(alloc, ", ");
        first = false;
        try out.appendSlice(alloc, entry.key_ptr.*);
    }
    return out.toOwnedSlice(alloc);
}

fn profileOf(alloc: Allocator, node: *const Value) Allocator.Error!models.Profile {
    var email = nav.runText(alloc, node, &.{"channelHandle"});
    if (email == null) email = nav.runText(alloc, node, &.{"email"});
    if (email == null) email = nav.runText(alloc, node, &.{"accountByline"});
    const name = blk: {
        const account_name = nav.runText(alloc, node, &.{"accountName"});
        if (account_name) |n| break :blk n;
        if (email) |e| break :blk try alloc.dupe(u8, e);
        break :blk try alloc.dupe(u8, "YouTube Music");
    };
    return .{
        .name = name,
        .email = email,
        .thumbnails = try parse.thumbnails(alloc, node),
    };
}

fn pageIdOf(alloc: Allocator, item: *const Value) Allocator.Error!?[]u8 {
    var found: std.ArrayList(*const Value) = .empty;
    defer found.deinit(alloc);
    try nav.findAll(alloc, item, "pageIdToken", &found);
    for (found.items) |value| {
        if (nav.strField(value, "pageId")) |id| return alloc.dupe(u8, id);
    }
    return null;
}

fn identityOf(alloc: Allocator, item: *const Value) Allocator.Error!models.Identity {
    return .{
        .profile = try profileOf(alloc, item),
        .page_id = try pageIdOf(alloc, item),
    };
}

/// Port of `YtMusic::profile`.
pub fn profile(self: *YtMusic, alloc: Allocator) client.Error!models.Profile {
    if (self.isCookieAuth()) return profileFromMenu(self, alloc);
    return profileFromAccounts(self, alloc);
}

fn profileFromMenu(self: *YtMusic, alloc: Allocator) client.Error!models.Profile {
    var obj = try nav.makeObj(alloc);
    _ = &obj;
    const response = try client.execute(self, alloc, "account/account_menu", .music, .{ .object = obj });
    const account = (try parse.findRenderer(alloc, &response, "activeAccountHeaderRenderer")) orelse {
        self.setLastError("account menu has no active account", .{});
        return error.Failed;
    };
    return profileOf(alloc, account) catch error.OutOfMemory;
}

fn profileFromAccounts(self: *YtMusic, alloc: Allocator) client.Error!models.Profile {
    var obj = try nav.makeObj(alloc);
    _ = &obj;
    const response = try client.execute(self, alloc, "account/accounts_list", .tv, .{ .object = obj });
    const account = (try parse.findRenderer(alloc, &response, "accountItem")) orelse {
        self.setLastError("accounts list has no account", .{});
        return error.Failed;
    };
    return profileOf(alloc, account) catch error.OutOfMemory;
}

/// Port of `YtMusic::identities`.
pub fn identities(self: *YtMusic, alloc: Allocator) client.Error![]models.Identity {
    var payload_obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &payload_obj, "requestType", "ACCOUNTS_LIST_REQUEST_TYPE_ACCOUNT_SWITCHER");
    const response_opt = client.execute(self, alloc, "account/accounts_list", .web, .{ .object = payload_obj }) catch null;
    var found: std.ArrayList(models.Identity) = .empty;
    errdefer found.deinit(alloc);
    if (response_opt) |response| {
        const items = try parse.findRenderers(alloc, &response, "accountItem");
        defer alloc.free(items);
        for (items) |item| {
            if (nav.boolField(item, "isDisabled") orelse false) continue;
            try found.append(alloc, try identityOf(alloc, item));
        }
    }
    std.log.debug("identities: authuser {d} sees {d} in the switcher", .{ self.authuser, found.items.len });
    if (found.items.len > 0) return found.toOwnedSlice(alloc);
    const own_profile = try profile(self, alloc);
    try found.append(alloc, .{ .profile = own_profile, .page_id = null });
    return found.toOwnedSlice(alloc);
}

test "fields lists object keys only" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSlice(Value, a, "{\"a\":1,\"b\":2}", .{});
    const text = try fieldsText(a, &doc.value);
    try std.testing.expectEqualStrings("a, b", text);
    const plain = try std.json.parseFromSlice(Value, a, "\"x\"", .{});
    try std.testing.expectEqualStrings("no object", try fieldsText(a, &plain.value));
}

test "grid continuation only from grids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSlice(Value, a, "{\"gridRenderer\":{\"continuations\":[{\"nextContinuationData\":{\"continuation\":\"tok1\"}}]}}", .{});
    try std.testing.expectEqualStrings("tok1", (try gridContinuation(a, &doc.value)).?);
}

test "profile name falls back to email then default" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSlice(Value, a, "{\"email\":{\"simpleText\":\"e@x.test\"}}", .{});
    const prof = try profileOf(a, &doc.value);
    try std.testing.expectEqualStrings("e@x.test", prof.name);
    try std.testing.expectEqualStrings("e@x.test", prof.email.?);
}
