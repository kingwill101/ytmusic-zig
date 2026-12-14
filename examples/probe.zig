//! Mechanical port of `examples/probe.rs`. Same commands, same output
//! shape. Durations print as `185s`/`3.0s` instead of Rust `{:?}`.

const std = @import("std");
const yt = @import("ytmusic");

const Allocator = std.mem.Allocator;

fn getenvZ(name: [*:0]const u8) ?[]const u8 {
    const value = std.c.getenv(name) orelse return null;
    return std.mem.span(value);
}

fn playerCachePath(alloc: Allocator) Allocator.Error![]u8 {
    if (getenvZ("YTMUSIC_PLAYER_CACHE")) |path| return alloc.dupe(u8, path);
    return alloc.dupe(u8, "/tmp/ytmusic-player.json");
}

fn makeClient(alloc: Allocator, io: std.Io) !*yt.client.YtMusic {
    var api: *yt.client.YtMusic = undefined;
    if (getenvZ("YTMUSIC_COOKIES")) |path| {
        if (yt.util.readFileAbsolute(io, alloc, path)) |cookies| {
            std.debug.print("probe: using cookie auth\n", .{});
            api = try yt.client.YtMusic.withCookies(alloc, io, std.mem.trim(u8, cookies, " \t\r\n"));
        } else {
            std.debug.print("probe: anonymous session\n", .{});
            api = try yt.client.YtMusic.anonymous(alloc, io);
        }
    } else {
        std.debug.print("probe: anonymous session\n", .{});
        api = try yt.client.YtMusic.anonymous(alloc, io);
    }
    const cache_path = try playerCachePath(alloc);
    _ = api.cachePlayer(cache_path);
    return api;
}

fn truncateAlloc(alloc: Allocator, text: []const u8, max: usize) Allocator.Error![]u8 {
    var count: usize = 0;
    var iter = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    while (iter.nextCodepoint()) |_| {
        count += 1;
        if (count > max) {
            // take max-1 codepoints + ellipsis
            var take_iter = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
            var taken: usize = 0;
            var end: usize = 0;
            while (taken < max - 1) : (taken += 1) {
                _ = take_iter.nextCodepoint() orelse break;
                end = take_iter.i;
            }
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            try out.appendSlice(alloc, text[0..end]);
            try out.appendSlice(alloc, "…");
            return out.toOwnedSlice(alloc);
        }
    }
    return alloc.dupe(u8, text);
}

fn artistNames(alloc: Allocator, artists: []const yt.models.ArtistRef) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (artists, 0..) |artist, i| {
        if (i > 0) try out.appendSlice(alloc, ", ");
        try out.appendSlice(alloc, artist.name);
    }
    return out.toOwnedSlice(alloc);
}

fn durationText(alloc: Allocator, duration_ms: ?u64) Allocator.Error![]u8 {
    if (duration_ms) |ms| {
        if (ms % 1000 == 0) return std.fmt.allocPrint(alloc, "{d}s", .{ms / 1000});
        return std.fmt.allocPrint(alloc, "{d}.{d}s", .{ ms / 1000, ms % 1000 });
    }
    return alloc.dupe(u8, "null");
}

fn optText(s: ?[]const u8) []const u8 {
    return s orelse "null";
}

fn printErr(api: *yt.client.YtMusic, err: anyerror) void {
    const msg = api.lastError() orelse @errorName(err);
    std.debug.print("probe: {s}: {s}\n", .{ @errorName(err), msg });
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const io = init.io;
    var args_list: std.ArrayList([]const u8) = .empty;
    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args_it.deinit();
    while (args_it.next()) |arg| try args_list.append(alloc, try alloc.dupe(u8, arg));
    const args = args_list.items;
    const command: []const u8 = if (args.len > 1) args[1] else "";
    const argument: []const u8 = if (args.len > 2) args[2] else "";

    const api = try makeClient(alloc, io);
    defer api.deinit();

    run(api, alloc, io, command, argument, if (args.len > 3) args[3] else "") catch |err| {
        printErr(api, err);
        std.process.exit(1);
    };
}

fn run(api: *yt.client.YtMusic, alloc: Allocator, io: std.Io, command: []const u8, argument: []const u8, third: []const u8) !void {
    if (std.mem.eql(u8, command, "search")) {
        const tracks = try yt.search.searchSongs(api, alloc, argument);
        for (tracks) |track| {
            const title = try truncateAlloc(alloc, track.title, 40);
            const names = try truncateAlloc(alloc, try artistNames(alloc, track.artists), 24);
            const dur = try durationText(alloc, track.duration_ms);
            std.debug.print("{s:>14} {s:<40} {s:<24} {s}\n", .{ track.video_id orelse "", title, names, dur });
        }
    } else if (std.mem.eql(u8, command, "searchalbums")) {
        const albums = try yt.search.searchAlbums(api, alloc, argument);
        for (albums) |album| {
            const title = try truncateAlloc(alloc, album.title, 40);
            const names = try truncateAlloc(alloc, try artistNames(alloc, album.artists), 24);
            const year_text = try if (album.year) |y| std.fmt.allocPrint(alloc, "{d}", .{y}) else alloc.dupe(u8, "null");
            std.debug.print("{s:>20} {s:<40} {s:<24} {s} {s} playlist={s}\n", .{ album.browse_id, title, names, @tagName(album.kind), year_text, optText(album.playlist_id) });
        }
    } else if (std.mem.eql(u8, command, "searchplaylists")) {
        const playlists = try yt.search.searchPlaylists(api, alloc, argument);
        for (playlists) |playlist| {
            const title = try truncateAlloc(alloc, playlist.title, 44);
            std.debug.print("{s:>38} {s:<44} author={s} tracks={d}\n", .{ playlist.id, title, optText(playlist.author), playlist.track_count orelse 0 });
        }
    } else if (std.mem.eql(u8, command, "album")) {
        const detail = try yt.browse.album(api, alloc, argument);
        const names = try artistNames(alloc, detail.album.artists);
        std.debug.print("{s} by {s} ({s}, {d}) tracks={d} playlist={s}\n", .{ detail.album.title, names, @tagName(detail.album.kind), detail.album.year orelse 0, detail.tracks.len, optText(detail.album.playlist_id) });
        for (detail.tracks) |track| {
            const title = try truncateAlloc(alloc, track.title, 40);
            const dur = try durationText(alloc, track.duration_ms);
            std.debug.print("  {s:>14} {s:<40} {s}\n", .{ track.video_id orelse "", title, dur });
        }
    } else if (std.mem.eql(u8, command, "artist")) {
        const info = try yt.browse.artist(api, alloc, argument);
        std.debug.print("{s} subs={s} top={d} albums={d} singles={d}\n", .{ info.name, optText(info.subscribers), info.top_tracks.len, info.albums.len, info.singles.len });
    } else if (std.mem.eql(u8, command, "playlist")) {
        const detail = try yt.browse.playlist(api, alloc, argument);
        std.debug.print("{s} by {s} owned={} public={} tracks={d}\n", .{ detail.playlist.title, optText(detail.playlist.author), detail.playlist.owned, detail.public, detail.tracks.len });
    } else if (std.mem.eql(u8, command, "radio")) {
        const tracks = try yt.radio.trackRadio(api, alloc, argument);
        for (tracks) |track| {
            const title = try truncateAlloc(alloc, track.title, 60);
            std.debug.print("{s:>14} {s}\n", .{ track.video_id orelse "", title });
        }
    } else if (std.mem.eql(u8, command, "stream")) {
        const started = yt.util.monotonicNow(io);
        const loaded = try yt.player.loadAudio(api, alloc, argument);
        std.debug.print("itag={d} codec={s} bitrate={d} loudness={d} got {d} bytes in {d}ms\n", .{
            loaded.format.itag,
            loaded.format.codec,
            loaded.format.bitrate,
            @as(i32, @intFromFloat(loaded.format.loudness_db orelse 0)),
            loaded.data.len,
            @divTrunc(yt.util.monotonicNow(io).nanoseconds - started.nanoseconds, std.time.ns_per_ms),
        });
    } else if (std.mem.eql(u8, command, "open")) {
        const started = yt.util.monotonicNow(io);
        const opened = try yt.player.openAudio(api, alloc, argument);
        defer opened.stream.deinit();
        var got: usize = 0;
        var preroll_ms: ?i64 = null;
        while (try opened.stream.chunk(alloc)) |chunk| {
            defer alloc.free(chunk);
            got += chunk.len;
            if (preroll_ms == null and got >= 256 * 1024) {
                preroll_ms = @intCast(@divTrunc(yt.util.monotonicNow(io).nanoseconds - started.nanoseconds, std.time.ns_per_ms));
            }
        }
        std.debug.print("itag={d} codec={s} preroll={d}ms, {d} of {d} bytes in {d}ms\n", .{
            opened.format.itag,
            opened.format.codec,
            preroll_ms orelse -1,
            got,
            opened.stream.total() orelse 0,
            @divTrunc(yt.util.monotonicNow(io).nanoseconds - started.nanoseconds, std.time.ns_per_ms),
        });
    } else if (std.mem.eql(u8, command, "via")) {
        var name: []const u8 = "tv_samsung";
        var id: []const u8 = argument;
        if (std.mem.indexOfScalar(u8, argument, ':')) |colon| {
            name = argument[0..colon];
            id = argument[colon + 1 ..];
        }
        const client_kind: yt.context.Client = blk: {
            if (std.mem.eql(u8, name, "tv_samsung")) break :blk .tv_samsung;
            if (std.mem.eql(u8, name, "visionos")) break :blk .vision_os;
            if (std.mem.eql(u8, name, "embedded")) break :blk .embedded;
            if (std.mem.eql(u8, name, "ios_producer")) break :blk .ios_producer;
            if (std.mem.eql(u8, name, "music")) break :blk .music;
            return error.UnknownClient;
        };
        const started = yt.util.monotonicNow(io);
        const opened = try yt.player.openAudioVia(api, alloc, id, client_kind);
        defer opened.stream.deinit();
        var got: usize = 0;
        while (try opened.stream.chunk(alloc)) |chunk| {
            defer alloc.free(chunk);
            got += chunk.len;
        }
        std.debug.print("{s} itag={d} codec={s} {d} of {d} bytes in {d}ms\n", .{
            name,
            opened.format.itag,
            opened.format.codec,
            got,
            opened.stream.total() orelse 0,
            @divTrunc(yt.util.monotonicNow(io).nanoseconds - started.nanoseconds, std.time.ns_per_ms),
        });
    } else if (std.mem.eql(u8, command, "liked")) {
        const tracks = try yt.library.likedSongs(api, alloc);
        for (tracks) |track| {
            const title = try truncateAlloc(alloc, track.title, 60);
            std.debug.print("{s:>14} {s}\n", .{ track.video_id orelse "", title });
        }
    } else if (std.mem.eql(u8, command, "albums")) {
        const albums = try yt.library.libraryAlbums(api, alloc);
        for (albums) |album| std.debug.print("{s:>20} {s}\n", .{ album.browse_id, album.title });
    } else if (std.mem.eql(u8, command, "playlists")) {
        const playlists = try yt.library.libraryPlaylists(api, alloc);
        for (playlists) |playlist| {
            std.debug.print("{s:>20} owned={} public={d} {s}\n", .{ playlist.id, playlist.owned, if (playlist.public) |p| @intFromBool(p) else 0, playlist.title });
        }
    } else if (std.mem.eql(u8, command, "profile")) {
        const prof = try yt.library.profile(api, alloc);
        std.debug.print("{s} ({s})\n", .{ prof.name, optText(prof.email) });
    } else if (std.mem.eql(u8, command, "artistdump")) {
        const response = dumpBrowse(api, alloc, argument, 0) catch null;
        if (response) |text| std.debug.print("{s}\n", .{text});
    } else if (std.mem.eql(u8, command, "lmdump")) {
        const index = std.fmt.parseInt(usize, argument, 10) catch 1;
        const response = dumpBrowse(api, alloc, "VLLM", index) catch null;
        if (response) |text| std.debug.print("{s}\n", .{text});
    } else if (std.mem.eql(u8, command, "resolveall")) {
        const raw = try yt.library.likedSongs(api, alloc);
        var videos_before: usize = 0;
        for (raw) |t| {
            if (t.isVideo()) videos_before += 1;
        }
        const resolved = try yt.library.likedSongsResolved(api, alloc);
        var videos_after: usize = 0;
        var with_album: usize = 0;
        for (resolved) |t| {
            if (t.isVideo()) videos_after += 1;
            if (t.album != null) with_album += 1;
        }
        std.debug.print("before: {d} tracks, {d} videos\nafter:  {d} tracks, {d} videos, {d} with album\n", .{ raw.len, videos_before, resolved.len, videos_after, with_album });
    } else if (std.mem.eql(u8, command, "resolve")) {
        const raw = try yt.browse.playlist(api, alloc, "LM");
        var taken: usize = 0;
        for (raw.tracks) |video| {
            if (!video.isVideo()) continue;
            if (taken >= 8) break;
            taken += 1;
            const resolved = try yt.library.resolveSong(api, alloc, &video);
            const vtitle = try truncateAlloc(alloc, video.title, 45);
            const vnames = try artistNames(alloc, video.artists);
            if (resolved) |song| {
                const stitle = try truncateAlloc(alloc, song.title, 45);
                const snames = try artistNames(alloc, song.artists);
                std.debug.print("VIDEO {s} {s}\n  -> SONG {s} {s} [{s}]\n", .{ vtitle, vnames, stitle, snames, if (song.album) |a| a.name else "-" });
            } else {
                std.debug.print("VIDEO {s} {s}\n  -> no song match\n", .{ vtitle, vnames });
            }
            std.Io.sleep(io, .fromSeconds(2), .awake) catch {};
        }
    } else if (std.mem.eql(u8, command, "likedraw")) {
        const raw = try yt.browse.playlist(api, alloc, "LM");
        const deduped = try yt.dedup.collapse(alloc, raw.tracks);
        var videos: usize = 0;
        for (raw.tracks) |t| {
            if (t.isVideo()) videos += 1;
        }
        std.debug.print("raw={d} deduped={d} removed={d} videos_in_raw={d}\n", .{ raw.tracks.len, deduped.len, raw.tracks.len - deduped.len, videos });
        for (raw.tracks) |track| {
            if (!track.isVideo()) continue;
            const title = try truncateAlloc(alloc, track.title, 40);
            const names = try artistNames(alloc, track.artists);
            std.debug.print("  VIDEO {s:>14} {s} {s}\n", .{ track.video_id orelse "", title, names });
        }
    } else if (std.mem.eql(u8, command, "delete")) {
        try yt.mutate.deletePlaylist(api, alloc, argument);
        std.debug.print("deleted {s}\n", .{argument});
    } else if (std.mem.eql(u8, command, "create")) {
        const id = try yt.mutate.createPlaylist(api, alloc, argument);
        std.debug.print("created {s}\n", .{id});
    } else if (std.mem.eql(u8, command, "rename")) {
        try yt.mutate.renamePlaylist(api, alloc, argument, third);
        std.debug.print("renamed {s} to {s}\n", .{ argument, third });
    } else if (std.mem.eql(u8, command, "raw")) {
        const payload_text = if (third.len > 0) third else "{}";
        const payload = try std.json.parseFromSlice(yt.nav.Value, alloc, payload_text, .{});
        const client_kind: yt.context.Client = blk: {
            const env_client = getenvZ("CLIENT") orelse "";
            if (std.mem.eql(u8, env_client, "tv")) break :blk .tv;
            if (std.mem.eql(u8, env_client, "visionos")) break :blk .vision_os;
            break :blk .music;
        };
        const response = try yt.client.execute(api, alloc, argument, client_kind, payload.value);
        var buf: std.ArrayList(u8) = .empty;
        try buf.print(alloc, "{f}", .{std.json.fmt(response, .{ .whitespace = .indent_2 })});
        std.debug.print("{s}\n", .{buf.items});
    } else if (std.mem.eql(u8, command, "players")) {
        try runPlayers(api, alloc, argument);
    } else if (std.mem.eql(u8, command, "suite")) {
        try runSuite(api, alloc, io);
    } else {
        std.debug.print("unknown command: {s}\n", .{command});
        std.debug.print("usage: probe <search|searchalbums|searchplaylists|album|artist|playlist|radio|stream|liked|albums|playlists|profile|suite> [arg]\n", .{});
    }
}

fn dumpBrowse(api: *yt.client.YtMusic, alloc: Allocator, browse_id: []const u8, index: usize) !?[]u8 {
    var obj = try yt.nav.makeObj(alloc);
    try yt.nav.setStr(alloc, &obj, "browseId", browse_id);
    const response = try yt.client.execute(api, alloc, "browse", .music, .{ .object = obj });
    var found: std.ArrayList(*const yt.nav.Value) = .empty;
    defer found.deinit(alloc);
    try yt.nav.findAll(alloc, &response, "musicResponsiveListItemRenderer", &found);
    if (index >= found.items.len) return null;
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    try buf.print(alloc, "{f}", .{std.json.fmt(found.items[index].*, .{ .whitespace = .indent_2 })});
    const out = try buf.toOwnedSlice(alloc);
    return out;
}

fn runPlayers(api: *yt.client.YtMusic, alloc: Allocator, argument: []const u8) !void {
    const clients = [_]struct { label: []const u8, kind: yt.context.Client }{
        .{ .label = "music", .kind = .music },
        .{ .label = "tv", .kind = .tv },
        .{ .label = "visionos", .kind = .vision_os },
        .{ .label = "tv_samsung", .kind = .tv_samsung },
        .{ .label = "embedded", .kind = .embedded },
        .{ .label = "ios_producer", .kind = .ios_producer },
    };
    for (clients) |entry| {
        for ([_]bool{ true, false }) |auth| {
            const sts: u64 = blk: {
                const env_sts = getenvZ("STS") orelse break :blk 0;
                break :blk std.fmt.parseInt(u64, env_sts, 10) catch 0;
            };
            var root = try yt.nav.makeObj(alloc);
            try yt.nav.setStr(alloc, &root, "videoId", argument);
            try yt.nav.setBool(alloc, &root, "contentCheckOk", true);
            try yt.nav.setBool(alloc, &root, "racyCheckOk", true);
            var playback = try yt.nav.makeObj(alloc);
            var content = try yt.nav.makeObj(alloc);
            try yt.nav.setStr(alloc, &content, "html5Preference", "HTML5_PREF_WANTS");
            try yt.nav.setU64(alloc, &content, "signatureTimestamp", sts);
            try yt.nav.set(alloc, &playback, "contentPlaybackContext", .{ .object = content });
            try yt.nav.set(alloc, &root, "playbackContext", .{ .object = playback });
            const outcome: []u8 = blk: {
                const response = yt.client.executeWith(api, alloc, "player", entry.kind, .{ .object = root }, auth) catch |err| {
                    break :blk try std.fmt.allocPrint(alloc, "failed: {s}", .{api.lastError() orelse @errorName(err)});
                };
                const status = yt.nav.pointer(&response, "/playabilityStatus/status");
                const status_text = if (status) |held| yt.nav.asStr(held) orelse "NONE" else "NONE";
                const reason = yt.nav.pointer(&response, "/playabilityStatus/reason");
                const reason_text = if (reason) |held| yt.nav.asStr(held) orelse "" else "";
                var audio_count: usize = 0;
                var direct: usize = 0;
                if (yt.nav.pointer(&response, "/streamingData/adaptiveFormats")) |formats| {
                    if (formats.* == .array) {
                        for (formats.array.items) |*format| {
                            const mime = yt.nav.strField(format, "mimeType") orelse continue;
                            if (!std.mem.startsWith(u8, mime, "audio/")) continue;
                            audio_count += 1;
                            if (yt.nav.objGet(format, "url") != null) direct += 1;
                        }
                    }
                }
                break :blk try std.fmt.allocPrint(alloc, "{s:<16} audio={d:<3} direct={d:<3} {s}", .{ status_text, audio_count, direct, reason_text });
            };
            std.debug.print("{s:>14} auth={} {s}\n", .{ entry.label, auth, outcome });
        }
    }
}

fn pause(io: std.Io) void {
    std.Io.sleep(io, .fromSeconds(3), .awake) catch {};
}

fn runSuite(api: *yt.client.YtMusic, alloc: Allocator, io: std.Io) !void {
    var results: std.ArrayList([2][]const u8) = .empty;
    defer results.deinit(alloc);
    const push = struct {
        fn push(list: *std.ArrayList([2][]const u8), alloc_: Allocator, name: []const u8, text: []u8) Allocator.Error!void {
            try list.append(alloc_, .{ name, text });
        }
    }.push;

    var track_id: ?[]const u8 = null;
    {
        const search_result = yt.search.searchSongs(api, alloc, "daft punk get lucky");
        if (search_result) |tracks| {
            if (tracks.len > 0) track_id = tracks[0].video_id;
            try push(&results, alloc, "search", try std.fmt.allocPrint(alloc, "OK {d}", .{tracks.len}));
        } else |err| {
            try push(&results, alloc, "search", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
        }
    }
    pause(io);
    {
        const album_result = yt.browse.album(api, alloc, "MPREb_K8qWMWVqXGi");
        if (album_result) |detail| {
            try push(&results, alloc, "album", try std.fmt.allocPrint(alloc, "OK {d}", .{detail.tracks.len}));
        } else |err| {
            try push(&results, alloc, "album", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
        }
    }
    pause(io);
    {
        const artist_result = yt.browse.artist(api, alloc, "UCRr1xG_2WIDs18a6cIiCxeA");
        if (artist_result) |info| {
            try push(&results, alloc, "artist", try std.fmt.allocPrint(alloc, "OK {d}", .{info.top_tracks.len}));
        } else |err| {
            try push(&results, alloc, "artist", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
        }
    }
    pause(io);
    {
        const radio_result = yt.radio.trackRadio(api, alloc, "4D7u5KF7SP8");
        if (radio_result) |tracks| {
            try push(&results, alloc, "radio", try std.fmt.allocPrint(alloc, "OK {d}", .{tracks.len}));
        } else |err| {
            try push(&results, alloc, "radio", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
        }
    }
    pause(io);
    {
        const best_result = yt.player.bestAudio(api, alloc, "4D7u5KF7SP8");
        if (best_result) |format| {
            const data_result = yt.player.download(api, alloc, &format);
            if (data_result) |data| {
                try push(&results, alloc, "stream+download", try std.fmt.allocPrint(alloc, "OK {d}", .{data.len}));
            } else |err| {
                try push(&results, alloc, "stream+download", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
            }
        } else |err| {
            try push(&results, alloc, "stream+download", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
        }
    }
    pause(io);
    {
        const profile_result = yt.library.profile(api, alloc);
        if (profile_result) |prof| {
            try push(&results, alloc, "profile", try std.fmt.allocPrint(alloc, "OK {d}", .{prof.name.len}));
        } else |err| {
            try push(&results, alloc, "profile", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
        }
    }
    pause(io);
    {
        const liked_result = yt.library.likedSongs(api, alloc);
        if (liked_result) |tracks| {
            try push(&results, alloc, "liked songs", try std.fmt.allocPrint(alloc, "OK {d}", .{tracks.len}));
        } else |err| {
            try push(&results, alloc, "liked songs", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
        }
    }
    pause(io);
    {
        const albums_result = yt.library.libraryAlbums(api, alloc);
        if (albums_result) |albums| {
            try push(&results, alloc, "library albums", try std.fmt.allocPrint(alloc, "OK {d}", .{albums.len}));
        } else |err| {
            try push(&results, alloc, "library albums", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
        }
    }
    pause(io);
    {
        const playlists_result = yt.library.libraryPlaylists(api, alloc);
        if (playlists_result) |playlists| {
            try push(&results, alloc, "library playlists", try std.fmt.allocPrint(alloc, "OK {d}", .{playlists.len}));
        } else |err| {
            try push(&results, alloc, "library playlists", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
        }
    }
    pause(io);

    const created = yt.mutate.createPlaylist(api, alloc, "sonora test suite") catch null;
    if (created) |playlist_id| {
        try push(&results, alloc, "playlist create", try std.fmt.allocPrint(alloc, "OK {s}", .{playlist_id}));
        pause(io);
        {
            const rename_result = yt.mutate.renamePlaylist(api, alloc, playlist_id, "sonora test renamed");
            if (rename_result) |_| {
                try push(&results, alloc, "playlist rename", try alloc.dupe(u8, "OK 0"));
            } else |err| {
                try push(&results, alloc, "playlist rename", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
            }
        }
        pause(io);
        if (track_id) |tid| {
            {
                const add_result = yt.mutate.addPlaylistTrack(api, alloc, playlist_id, tid);
                if (add_result) |_| {
                    try push(&results, alloc, "playlist add track", try alloc.dupe(u8, "OK 0"));
                } else |err| {
                    try push(&results, alloc, "playlist add track", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
                }
            }
            pause(io);
            var set_video_id: ?[]const u8 = null;
            {
                const detail_result = yt.browse.playlist(api, alloc, playlist_id);
                if (detail_result) |detail| {
                    if (detail.tracks.len > 0) set_video_id = detail.tracks[0].set_video_id;
                    try push(&results, alloc, "playlist read back", try std.fmt.allocPrint(alloc, "OK {d}", .{detail.tracks.len}));
                } else |err| {
                    try push(&results, alloc, "playlist read back", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
                }
            }
            pause(io);
            if (set_video_id) |svid| {
                const remove_result = yt.mutate.removePlaylistTrack(api, alloc, playlist_id, tid, svid);
                if (remove_result) |_| {
                    try push(&results, alloc, "playlist remove track", try alloc.dupe(u8, "OK 0"));
                } else |err| {
                    try push(&results, alloc, "playlist remove track", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
                }
            }
            pause(io);
            {
                const like_result = yt.mutate.rateTrack(api, alloc, tid, true);
                if (like_result) |_| {
                    try push(&results, alloc, "like track", try alloc.dupe(u8, "OK 0"));
                } else |err| {
                    try push(&results, alloc, "like track", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
                }
            }
            pause(io);
            {
                const unlike_result = yt.mutate.rateTrack(api, alloc, tid, false);
                if (unlike_result) |_| {
                    try push(&results, alloc, "unlike track", try alloc.dupe(u8, "OK 0"));
                } else |err| {
                    try push(&results, alloc, "unlike track", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
                }
            }
            pause(io);
        }
        {
            const delete_result = yt.mutate.deletePlaylist(api, alloc, playlist_id);
            if (delete_result) |_| {
                try push(&results, alloc, "playlist delete", try alloc.dupe(u8, "OK 0"));
            } else |err| {
                try push(&results, alloc, "playlist delete", try std.fmt.allocPrint(alloc, "FAIL {s}", .{api.lastError() orelse @errorName(err)}));
            }
        }
    } else {
        try push(&results, alloc, "playlist create", try alloc.dupe(u8, "FAIL"));
    }

    std.debug.print("\n", .{});
    var failed: usize = 0;
    for (results.items) |entry| {
        std.debug.print("{s:<22} {s}\n", .{ entry[0], entry[1] });
        if (std.mem.startsWith(u8, entry[1], "FAIL")) failed += 1;
    }
    std.debug.print("\n{d} checks, {d} failed\n", .{ results.items.len, failed });
}
