//! Mechanical port of `src/player.rs` (1057 lines, split in two writes).
//!
//! Deviations forced by Zig's stdlib (see PORTING.md):
//! - `impl YtMusic` methods became free functions taking `*YtMusic`;
//!   `Arc<Self>` became the borrowed pointer (the client must outlive
//!   streams it renews, as in the Rust weak-reference contract).
//! - anyhow chains became `error.Failed`/`error.SignInRequired`/
//!   `error.NetworkBlocked` plus `YtMusic.lastError` messages.
//! - reqwest `Url` query handling became hand-rolled percent-decode /
//!   form-encode helpers below (unit-tested).
//! - tokio `sleep` became `Io.sleep`; parallel download became 4 worker
//!   threads over range indexes guarded by a mutex.
//! - `Duration` became milliseconds (`duration_ms`, `ad_break` in ms).

const std = @import("std");
const client = @import("client.zig");
const context = @import("context.zig");
const deobf = @import("deobf.zig");
const models = @import("models.zig");
const nav = @import("nav.zig");
const potoken = @import("potoken.zig");
const stream = @import("stream.zig");
const util = @import("util.zig");

const Allocator = std.mem.Allocator;
const Client = context.Client;
const YtMusic = client.YtMusic;
const Value = nav.Value;

const CHUNK: u64 = 1024 * 1024;
const PARALLEL: usize = 4;
const MAX_STREAM_BYTES: u64 = 256 * 1024 * 1024;
/// The streams only a Premium account is offered: 256 kbps AAC and Opus.
const PREMIUM = [_]u32{ 141, 774 };
/// The clients asked as a guest before the signed-in one, in order.
const TOKENLESS = [_]Client{ .vision_os, .ios_producer, .tv_samsung, .embedded };
/// Where a visionOS stream the host stopped serving asks for a fresh url first.
const STAND_INS = [_]Client{ .ios_producer, .tv_samsung };
/// The longest a client's stream may make a track wait for the ads before the video.
const AD_LIMIT_MS: u64 = 8000;

pub const Error = error{ SignInRequired, NetworkBlocked, Failed } || Allocator.Error;

pub const Playability = struct {
    status: []const u8,
    reason: ?[]const u8,

    pub fn ok(self: *const Playability) bool {
        return std.mem.eql(u8, self.status, "OK");
    }

    pub fn gated(self: *const Playability) bool {
        return std.mem.eql(u8, self.status, "LOGIN_REQUIRED");
    }
};

const Choice = union(enum) {
    itag: u32,
    premium: void,
    within: ?u32,
};

/// The playable format (Rust `AudioFormat`) plus its live stream.
pub const OpenedAudio = struct {
    format: models.AudioFormat,
    stream: *stream.AudioStream,
};

pub const LoadedAudio = struct {
    format: models.AudioFormat,
    data: []u8,
};

fn isPremium(itag: u32) bool {
    for (PREMIUM) |p| {
        if (p == itag) return true;
    }
    return false;
}

fn dupOrEmpty(alloc: Allocator, s: ?[]const u8) Allocator.Error![]u8 {
    if (s) |v| return alloc.dupe(u8, v);
    return alloc.dupe(u8, "");
}

/// Port of `YtMusic::player_response`.
pub fn playerResponse(self: *YtMusic, alloc: Allocator, video_id: []const u8, client_kind: Client) Error!Value {
    const payload = try simplePayload(self, alloc, video_id);
    return client.executeWith(self, alloc, "player", client_kind, payload, !self.isCookieAuth()) catch |err| {
        return mapClientError(err);
    };
}

fn mapClientError(err: client.Error) Error {
    return switch (err) {
        error.NetworkBlocked => error.NetworkBlocked,
        error.Failed => error.Failed,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn simplePayload(self: *YtMusic, alloc: Allocator, video_id: []const u8) Allocator.Error!Value {
    var root = try nav.makeObj(alloc);
    try nav.setStr(alloc, &root, "videoId", video_id);
    try nav.setBool(alloc, &root, "racyCheckOk", true);
    try nav.setBool(alloc, &root, "contentCheckOk", true);
    const cpn = try context.randomString(self.io, alloc, 16);
    try nav.setStr(alloc, &root, "cpn", cpn);
    var playback = try nav.makeObj(alloc);
    var content = try nav.makeObj(alloc);
    try nav.setU64(alloc, &content, "vis", 0);
    try nav.setBool(alloc, &content, "splay", false);
    try nav.setStr(alloc, &content, "lactMilliseconds", "-1");
    try nav.set(alloc, &playback, "contentPlaybackContext", .{ .object = content });
    try nav.set(alloc, &root, "playbackContext", .{ .object = playback });
    return .{ .object = root };
}

fn guestPayload(self: *YtMusic, alloc: Allocator, video_id: []const u8, sts: ?u32) Allocator.Error!Value {
    var root = try nav.makeObj(alloc);
    try nav.setStr(alloc, &root, "videoId", video_id);
    try nav.setBool(alloc, &root, "contentCheckOk", true);
    try nav.setBool(alloc, &root, "racyCheckOk", true);
    const cpn = try context.randomString(self.io, alloc, 16);
    try nav.setStr(alloc, &root, "cpn", cpn);
    var playback = try nav.makeObj(alloc);
    var content = try nav.makeObj(alloc);
    try nav.setStr(alloc, &content, "html5Preference", "HTML5_PREF_WANTS");
    if (sts) |s| try nav.setU64(alloc, &content, "signatureTimestamp", s);
    try nav.set(alloc, &playback, "contentPlaybackContext", .{ .object = content });
    try nav.set(alloc, &root, "playbackContext", .{ .object = playback });
    return .{ .object = root };
}

/// The signed-in client's proof-of-origin token for `video_id`, or an
/// empty string when no binding can be worked out. Port of `po_token`.
fn poToken(self: *YtMusic, alloc: Allocator, video_id: []const u8) []u8 {
    const binding = client.streamBinding(self, alloc, video_id) catch null orelse {
        std.log.warn("potoken: no session binding, the stream goes out without a token", .{});
        return alloc.dupe(u8, "") catch @as([]u8, &.{});
    };
    defer alloc.free(binding);
    return self.po_tokens.token(alloc, binding) catch alloc.dupe(u8, "") catch @as([]u8, &.{});
}

/// Port of `Ciphered` + `into_format`.
const Ciphered = struct {
    itag: u32,
    mime: []u8,
    codec: []u8,
    bitrate: u32,
    duration_ms: ?u64,
    content_length: ?u64,
    loudness_db: ?f32,
    url: []u8,
    signature_into: ?[]u8,
    signature: ?[]u8,

    fn intoFormat(self: *const Ciphered, alloc: Allocator, url: []const u8, client_kind: Client) Allocator.Error!models.AudioFormat {
        return .{
            .itag = self.itag,
            .from_client = client_kind,
            .url = try alloc.dupe(u8, url),
            .mime = try alloc.dupe(u8, self.mime),
            .codec = try alloc.dupe(u8, self.codec),
            .bitrate = self.bitrate,
            .duration_ms = self.duration_ms,
            .content_length = self.content_length,
            .loudness_db = self.loudness_db,
            .user_agent = client_kind.userAgent(),
        };
    }
};

fn codecOf(mime: []const u8, alloc: Allocator) Allocator.Error![]u8 {
    const marker = "codecs=\"";
    if (std.mem.indexOf(u8, mime, marker)) |at| {
        const tail = mime[at + marker.len ..];
        const trimmed = std.mem.trimEnd(u8, tail, "\"");
        return alloc.dupe(u8, trimmed);
    }
    return alloc.dupe(u8, "");
}

fn parseU64Text(text: []const u8) ?u64 {
    return std.fmt.parseInt(u64, text, 10) catch null;
}

/// Port of `player::audio_format` (direct formats only).
pub fn audioFormat(alloc: Allocator, format: *const Value, client_kind: Client) ?models.AudioFormat {
    const mime = nav.strField(format, "mimeType") orelse return null;
    if (!std.mem.startsWith(u8, mime, "audio/")) return null;
    const url = nav.strField(format, "url") orelse return null;
    const itag64 = nav.u64Field(format, "itag") orelse return null;
    const approx = nav.strField(format, "approxDurationMs");
    const length_text = nav.strField(format, "contentLength");
    return .{
        .itag = @intCast(itag64),
        .from_client = client_kind,
        .url = alloc.dupe(u8, url) catch return null,
        .mime = alloc.dupe(u8, mime) catch return null,
        .codec = codecOf(mime, alloc) catch return null,
        .bitrate = @intCast(nav.u64Field(format, "bitrate") orelse 0),
        .duration_ms = if (approx) |text| parseU64Text(text) else null,
        .content_length = if (length_text) |text| parseU64Text(text) else null,
        .loudness_db = if (nav.f64Field(format, "loudnessDb")) |db| @floatCast(db) else null,
        .user_agent = client_kind.userAgent(),
    };
}

/// Port of `player::ciphered`.
fn ciphered(alloc: Allocator, format: *const Value) ?Ciphered {
    const mime = nav.strField(format, "mimeType") orelse return null;
    if (!std.mem.startsWith(u8, mime, "audio/")) return null;
    var url: []u8 = undefined;
    var sig_into: ?[]u8 = null;
    var signature: ?[]u8 = null;
    if (nav.strField(format, "signatureCipher")) |cipher_text| {
        const url_param = queryParam(alloc, cipher_text, "url") orelse return null;
        defer alloc.free(url_param);
        const sig_param = queryParam(alloc, cipher_text, "s") orelse return null;
        defer alloc.free(sig_param);
        const into_param: []u8 = blk: {
            if (queryParam(alloc, cipher_text, "sp")) |sp| break :blk sp;
            const fallback: []u8 = alloc.dupe(u8, "signature") catch return null;
            break :blk fallback;
        };
        url = url_param;
        signature = sig_param;
        sig_into = into_param;
        // url/sig slices below dupe from the decoded params before the
        // defers free them.
        const itag64 = nav.u64Field(format, "itag") orelse return null;
        const approx = nav.strField(format, "approxDurationMs");
        const length_text = nav.strField(format, "contentLength");
        return .{
            .itag = @intCast(itag64),
            .mime = alloc.dupe(u8, mime) catch return null,
            .codec = codecOf(mime, alloc) catch return null,
            .bitrate = @intCast(nav.u64Field(format, "bitrate") orelse 0),
            .duration_ms = if (approx) |text| parseU64Text(text) else null,
            .content_length = if (length_text) |text| parseU64Text(text) else null,
            .loudness_db = if (nav.f64Field(format, "loudnessDb")) |db| @floatCast(db) else null,
            .url = alloc.dupe(u8, url) catch return null,
            .signature_into = alloc.dupe(u8, sig_into.?) catch return null,
            .signature = alloc.dupe(u8, signature.?) catch return null,
        };
    }
    const direct_url = nav.strField(format, "url") orelse return null;
    url = alloc.dupe(u8, direct_url) catch return null;
    const itag64 = nav.u64Field(format, "itag") orelse return null;
    const approx = nav.strField(format, "approxDurationMs");
    const length_text = nav.strField(format, "contentLength");
    return .{
        .itag = @intCast(itag64),
        .mime = alloc.dupe(u8, mime) catch return null,
        .codec = codecOf(mime, alloc) catch return null,
        .bitrate = @intCast(nav.u64Field(format, "bitrate") orelse 0),
        .duration_ms = if (approx) |text| parseU64Text(text) else null,
        .content_length = if (length_text) |text| parseU64Text(text) else null,
        .loudness_db = if (nav.f64Field(format, "loudnessDb")) |db| @floatCast(db) else null,
        .url = url,
        .signature_into = null,
        .signature = null,
    };
}

/// Percent-decodes one form component (`+` is a space). Returns null on
/// a malformed escape.
pub fn percentDecode(alloc: Allocator, text: []const u8) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        switch (text[i]) {
            '+' => {
                out.append(alloc, ' ') catch return null;
                i += 1;
            },
            '%' => {
                if (i + 2 >= text.len) return null;
                const byte = std.fmt.parseInt(u8, text[i + 1 .. i + 3], 16) catch return null;
                out.append(alloc, byte) catch return null;
                i += 3;
            },
            else => {
                out.append(alloc, text[i]) catch return null;
                i += 1;
            },
        }
    }
    return out.toOwnedSlice(alloc) catch return null;
}

fn hexUpper(byte: u8) [2]u8 {
    const digits = "0123456789ABCDEF";
    return .{ digits[byte >> 4], digits[byte & 0xF] };
}

/// Form-encodes one query component, as the `url` crate's query pairs do.
pub fn percentEncode(alloc: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.append(alloc, c);
        } else if (c == ' ') {
            try out.append(alloc, '+');
        } else {
            const hex = hexUpper(c);
            try out.appendSlice(alloc, &.{ '%', hex[0], hex[1] });
        }
    }
    return out.toOwnedSlice(alloc);
}

const QueryPair = struct {
    name: []u8,
    value: []u8,
};

/// Parses a query string (no leading `?`, no fragment) into decoded pairs.
fn parseQuery(alloc: Allocator, query: []const u8) Allocator.Error![]QueryPair {
    var list: std.ArrayList(QueryPair) = .empty;
    errdefer list.deinit(alloc);
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        const raw_name = pair[0..eq];
        const raw_value = if (eq < pair.len) pair[eq + 1 ..] else "";
        const name = percentDecode(alloc, raw_name) orelse try alloc.dupe(u8, raw_name);
        errdefer alloc.free(name);
        const value = percentDecode(alloc, raw_value) orelse try alloc.dupe(u8, raw_value);
        errdefer alloc.free(value);
        try list.append(alloc, .{ .name = name, .value = value });
    }
    return list.toOwnedSlice(alloc);
}

fn freePairs(alloc: Allocator, pairs: []QueryPair) void {
    for (pairs) |pair| {
        alloc.free(pair.name);
        alloc.free(pair.value);
    }
    alloc.free(pairs);
}

/// The first decoded value for `key` in a url, or in a bare query string
/// when `url_or_query` has no `?`. Port of `player::param`.
pub fn queryParam(alloc: Allocator, url_or_query: []const u8, key: []const u8) ?[]u8 {
    const query = queryPart(url_or_query);
    const pairs = parseQuery(alloc, query) catch return null;
    defer freePairs(alloc, pairs);
    for (pairs) |pair| {
        if (std.mem.eql(u8, pair.name, key)) return alloc.dupe(u8, pair.value) catch return null;
    }
    return null;
}

fn queryPart(url: []const u8) []const u8 {
    const q = std.mem.indexOfScalar(u8, url, '?') orelse return url;
    const rest = url[q + 1 ..];
    if (std.mem.indexOfScalar(u8, rest, '#')) |hash| return rest[0..hash];
    return rest;
}

/// Applies `changes` to the query of `url` (replacing every existing
/// pair of that name, appending new names last) and returns the new url
/// allocated with `alloc`. Port of `player::set_params`.
pub fn setQueryParams(alloc: Allocator, url: []const u8, changes: []const [2][]const u8) Allocator.Error![]u8 {
    const base_len = std.mem.indexOfScalar(u8, url, '?') orelse url.len;
    const base = url[0..base_len];
    const pairs = try parseQuery(alloc, queryPart(url));
    defer freePairs(alloc, pairs);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, base);
    var first = true;
    const writeSep = struct {
        fn sep(list: *std.ArrayList(u8), alloc_: Allocator, first_: *bool) Allocator.Error!void {
            try list.append(alloc_, if (first_.*) '?' else '&');
            first_.* = false;
        }
    }.sep;
    for (pairs) |pair| {
        var replacement: ?[]const u8 = null;
        for (changes) |change| {
            if (std.mem.eql(u8, pair.name, change[0])) replacement = change[1];
        }
        try writeSep(&out, alloc, &first);
        {
            const enc_name = try percentEncode(alloc, pair.name);
            defer alloc.free(enc_name);
            try out.appendSlice(alloc, enc_name);
        }
        try out.append(alloc, '=');
        {
            const enc_value = try percentEncode(alloc, replacement orelse pair.value);
            defer alloc.free(enc_value);
            try out.appendSlice(alloc, enc_value);
        }
    }
    for (changes) |change| {
        var exists = false;
        for (pairs) |pair| {
            if (std.mem.eql(u8, pair.name, change[0])) exists = true;
        }
        if (exists) continue;
        try writeSep(&out, alloc, &first);
        {
            const enc_name = try percentEncode(alloc, change[0]);
            defer alloc.free(enc_name);
            try out.appendSlice(alloc, enc_name);
        }
        try out.append(alloc, '=');
        {
            const enc_value = try percentEncode(alloc, change[1]);
            defer alloc.free(enc_value);
            try out.appendSlice(alloc, enc_value);
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Adds the proof-of-origin parameter, leaving a url that already
/// carries one (or an empty token) alone. Port of `player::with_pot`.
fn withPot(alloc: Allocator, url: []const u8, token: []const u8) []u8 {
    if (token.len == 0) return alloc.dupe(u8, url) catch @as([]u8, @constCast(url));
    if (queryParam(alloc, url, "pot")) |existing| {
        alloc.free(existing);
        return alloc.dupe(u8, url) catch @as([]u8, @constCast(url));
    }
    return setQueryParams(alloc, url, &.{.{ "pot", token }}) catch alloc.dupe(u8, url) catch @as([]u8, @constCast(url));
}

/// Port of `player::decipher`.
fn decipher(alloc: Allocator, self: *YtMusic, solver: *deobf.Solver, format: *const Ciphered) Error![]u8 {
    const throttle = queryParam(alloc, format.url, "n");
    defer if (throttle) |t| alloc.free(t);
    const started = util.monotonicNow(self.io);
    const solved = solver.solve(alloc, format.signature, throttle) catch {
        self.setLastError("the solver is gone", .{});
        return error.Failed;
    };
    defer switch (solved) {
        .ok => |done| {
            if (done.sig) |s| alloc.free(s);
            if (done.n) |n| alloc.free(n);
        },
        .failed => |reason| alloc.free(reason),
    };
    if (solved == .failed) {
        const gone_at = util.monotonicNow(self.io);
        _ = gone_at;
        self.setLastError("the solver failed: {s}", .{firstLineOf(solved.failed)});
        return error.Failed;
    }
    std.log.debug("deobf: itag {d} solved in {d}ms, signature {d} chars, n {s} -> {s}", .{
        format.itag,
        @divTrunc(util.monotonicNow(self.io).nanoseconds - started.nanoseconds, std.time.ns_per_ms),
        if (solved.ok.sig) |s| s.len else 0,
        throttle orelse "none",
        solved.ok.n orelse "none",
    });
    var changes: std.ArrayList([2][]const u8) = .empty;
    defer changes.deinit(alloc);
    if (format.signature_into) |into| {
        const sig = solved.ok.sig orelse {
            self.setLastError("the solver returned no signature", .{});
            return error.Failed;
        };
        try changes.append(alloc, .{ into, sig });
    }
    if (throttle != null) {
        const n_value = solved.ok.n orelse {
            self.setLastError("the solver returned no n parameter", .{});
            return error.Failed;
        };
        try changes.append(alloc, .{ "n", n_value });
    }
    return setQueryParams(alloc, format.url, changes.items) catch error.OutOfMemory;
}

fn firstLineOf(text: []const u8) []const u8 {
    const nl = std.mem.indexOfScalar(u8, text, '\n') orelse return text;
    return text[0..nl];
}

/// The playable format once deciphered and tokened. Port of `player::signed`.
fn signed(alloc: Allocator, self: *YtMusic, chosen: *const Ciphered, solver: *deobf.Solver, token: []const u8) Error!models.AudioFormat {
    const url = try decipher(alloc, self, solver, chosen);
    defer alloc.free(url);
    const with_token = withPot(alloc, url, token);
    defer alloc.free(with_token);
    return chosen.intoFormat(alloc, with_token, .music) catch error.OutOfMemory;
}

fn playabilityOf(response: *const Value) Playability {
    const status_value = nav.objGet(response, "playabilityStatus");
    return .{
        .status = if (status_value) |held| nav.strField(held, "status") orelse "UNKNOWN" else "UNKNOWN",
        .reason = if (status_value) |held| nav.strField(held, "reason") else null,
    };
}

/// The adaptive formats of a playable response. Port of `player::playable`.
fn playable(self: *YtMusic, response: *const Value, video_id: []const u8) Error![]const Value {
    const playability = playabilityOf(response);
    if (!playability.ok()) {
        const reason = playability.reason orelse "no reason";
        self.setLastError("{s} is not playable: {s} ({s})", .{ video_id, playability.status, reason });
        if (playability.gated()) return error.SignInRequired;
        return error.Failed;
    }
    if (nav.pointer(response, "/streamingData/adaptiveFormats")) |held| {
        if (held.* == .array) return held.array.items;
    }
    if (nav.pointer(response, "/streamingData/serverAbrStreamingUrl") != null) {
        self.setLastError("{s} is served over sabr only", .{video_id});
        return error.Failed;
    }
    self.setLastError("{s} offers no audio stream", .{video_id});
    return error.Failed;
}

/// Index of the chosen format format. Port of `player::choose` over
/// AudioFormat slices.
fn chooseAudio(formats: []const models.AudioFormat, ceiling: ?u32) ?usize {
    var has_aac = false;
    for (formats) |f| {
        if (std.mem.startsWith(u8, f.mime, "audio/mp4")) has_aac = true;
    }
    var best_within: ?usize = null;
    var best_above: ?usize = null;
    for (formats, 0..) |f, i| {
        if (has_aac and !std.mem.startsWith(u8, f.mime, "audio/mp4")) continue;
        const within = ceiling == null or f.bitrate <= ceiling.?;
        if (within) {
            if (best_within == null or f.bitrate > formats[best_within.?].bitrate) best_within = i;
        } else {
            if (best_above == null or f.bitrate < formats[best_above.?].bitrate) best_above = i;
        }
    }
    return best_within orelse best_above;
}

fn chooseCiphered(formats: []const Ciphered, ceiling: ?u32) ?usize {
    var has_aac = false;
    for (formats) |f| {
        if (std.mem.startsWith(u8, f.mime, "audio/mp4")) has_aac = true;
    }
    var best_within: ?usize = null;
    var best_above: ?usize = null;
    for (formats, 0..) |f, i| {
        if (has_aac and !std.mem.startsWith(u8, f.mime, "audio/mp4")) continue;
        const within = ceiling == null or f.bitrate <= ceiling.?;
        if (within) {
            if (best_within == null or f.bitrate > formats[best_within.?].bitrate) best_within = i;
        } else {
            if (best_above == null or f.bitrate < formats[best_above.?].bitrate) best_above = i;
        }
    }
    return best_within orelse best_above;
}

fn offeredText(alloc: Allocator, formats: []const models.AudioFormat) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (formats, 0..) |f, i| {
        if (i > 0) try out.append(alloc, ' ');
        try out.print(alloc, "{d}@{d}", .{ f.itag, f.bitrate / 1000 });
    }
    return out.toOwnedSlice(alloc);
}

fn offeredCiphered(alloc: Allocator, formats: []const Ciphered) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (formats, 0..) |f, i| {
        if (i > 0) try out.append(alloc, ' ');
        try out.print(alloc, "{d}@{d}", .{ f.itag, f.bitrate / 1000 });
    }
    return out.toOwnedSlice(alloc);
}

fn describe(alloc: Allocator, format: *const models.AudioFormat, bytes: usize) Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "itag {d} {s} {d} kbps, {d:.1} MiB", .{ format.itag, format.codec, format.bitrate / 1000, @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0) });
}

/// How long the ads before the video run in `response`, milliseconds.
/// Port of `player::ad_break` + `ad_length`.
pub fn adBreakMs(response: *const Value) u64 {
    var total: u64 = 0;
    if (nav.objGet(response, "adPlacements")) |held| {
        if (held.* == .array) {
            for (held.array.items) |*placement| {
                const kind = nav.pointer(placement, "/adPlacementRenderer/config/adPlacementConfig/kind");
                if (kind == null or !std.mem.eql(u8, nav.asStr(kind.?) orelse "", "AD_PLACEMENT_KIND_START")) continue;
                const renderer = nav.pointer(placement, "/adPlacementRenderer/renderer") orelse continue;
                total += adLengthMs(renderer);
            }
        }
    }
    if (nav.objGet(response, "adSlots")) |held| {
        if (held.* == .array) {
            for (held.array.items) |*slot| {
                const trigger = nav.pointer(slot, "/adSlotRenderer/adSlotMetadata/triggerEvent");
                if (trigger == null or !std.mem.eql(u8, nav.asStr(trigger.?) orelse "", "SLOT_TRIGGER_EVENT_BEFORE_CONTENT")) continue;
                const content = nav.pointer(slot, "/adSlotRenderer/fulfillmentContent/fulfilledLayout/playerBytesAdLayoutRenderer/renderingContent") orelse continue;
                total += adLengthMs(content);
                if (nav.pointer(content, "/playerBytesSequentialLayoutRenderer/sequentialLayouts")) |seq| {
                    if (seq.* == .array) {
                        for (seq.array.items) |*layout| {
                            const inner = nav.pointer(layout, "/playerBytesAdLayoutRenderer/renderingContent") orelse continue;
                            total += adLengthMs(inner);
                        }
                    }
                }
            }
        }
    }
    return total;
}

fn adLengthMs(renderer: *const Value) u64 {
    const ad = nav.objGet(renderer, "instreamVideoAdRenderer") orelse return 0;
    if (nav.f64Field(ad, "skipOffsetMilliseconds")) |skip| {
        if (skip >= 0) return @intFromFloat(skip);
    }
    const vars = nav.strField(ad, "playerVars") orelse return 0;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const length_text = queryParam(scratch.allocator(), vars, "length_seconds") orelse return 0;
    return (parseU64Text(length_text) orelse 0) * 1000;
}

fn sitOutAds(self: *YtMusic, alloc: Allocator, response: *const Value, video_id: []const u8, client_kind: Client) Error!void {
    const wait_ms = adBreakMs(response);
    if (wait_ms == 0) return;
    if (wait_ms * std.time.ns_per_ms > AD_LIMIT_MS * std.time.ns_per_ms) {
        self.setLastError("{s} holds {s} back for {d}ms of ads", .{ client_kind.name(), video_id, wait_ms });
        return error.Failed;
    }
    std.log.debug("player: {s} holds {s} back for {d}ms of ads", .{ client_kind.name(), video_id, wait_ms });
    std.Io.sleep(self.io, .fromMilliseconds(@intCast(wait_ms)), .awake) catch {};
    _ = alloc;
}

const EmbedPage = struct {
    flags: []u8,
    visitor: []u8,
};

/// Port of `YtMusic::embed_page` field reads: `"<field>"\s*:\s*"([^"]+)"`.
fn scanEmbedField(page: []const u8, field: []const u8) ?[]const u8 {
    var key_buf: [64]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "\"{s}\"", .{field}) catch return null;
    const at = std.mem.indexOf(u8, page, key) orelse return null;
    var i = client.skipColonValue(page, at + key.len) orelse return null;
    if (i >= page.len or page[i] != '"') return null;
    i += 1;
    const end = std.mem.indexOfScalarPos(u8, page, i, '"') orelse return null;
    if (end == i) return null;
    return page[i..end];
}

fn embedPage(self: *YtMusic, alloc: Allocator, video_id: []const u8) Error!EmbedPage {
    const url = try std.fmt.allocPrint(alloc, "https://www.youtube.com/embed/{s}?html5=1", .{video_id});
    defer alloc.free(url);
    const headers = [_]std.http.Header{
        .{ .name = "User-Agent", .value = Client.embedded.userAgent() },
        .{ .name = "Referer", .value = context.EMBED_URL },
    };
    var response = client.doRequest(alloc, &self.http, .GET, url, &headers, null) catch {
        self.setLastError("cannot reach the embed page", .{});
        return error.Failed;
    };
    defer client.freeResponse(alloc, &response);
    const flags = scanEmbedField(response.body, "encryptedHostFlags") orelse {
        self.setLastError("the embed page carries no encryptedHostFlags", .{});
        return error.Failed;
    };
    const visitor_value = scanEmbedField(response.body, "VISITOR_DATA") orelse {
        self.setLastError("the embed page carries no VISITOR_DATA", .{});
        return error.Failed;
    };
    return .{
        .flags = try alloc.dupe(u8, flags),
        .visitor = try alloc.dupe(u8, visitor_value),
    };
}

fn guestRequest(self: *YtMusic, alloc: Allocator, video_id: []const u8, client_kind: Client, guest: ?[]const u8) Error!Value {
    const payload = try guestPayload(self, alloc, video_id, null);
    return client.executeVisiting(self, alloc, "player", client_kind, payload, false, guest) catch |err| {
        return mapClientError(err);
    };
}

/// Port of `YtMusic::guest_player`.
fn guestPlayer(self: *YtMusic, alloc: Allocator, video_id: []const u8, client_kind: Client) Error!Value {
    const response = try guestRequest(self, alloc, video_id, client_kind, null);
    if (!std.mem.eql(u8, playabilityOf(&response).status, "LOGIN_REQUIRED")) return response;
    const issued = nav.pointer(&response, "/responseContext/visitorData") orelse return response;
    const issued_text = nav.asStr(issued) orelse return response;
    const issued_copy = try alloc.dupe(u8, issued_text);
    std.log.debug("player: the stream visitor was refused, priming a fresh one", .{});
    client.adoptVisitor(self, issued_copy);
    return guestRequest(self, alloc, video_id, client_kind, issued_copy);
}

const CipheredStreams = struct {
    chosen: Ciphered,
    solver: *deobf.Solver,
    response: Value,
};

/// Port of `YtMusic::ciphered_streams`.
fn cipheredStreams(self: *YtMusic, alloc: Allocator, video_id: []const u8, client_kind: Client, choice: Choice) Error!CipheredStreams {
    const solver = switch (choice) {
        .premium => client.solverSoon(self) catch {
            return mapClientError(error.Failed);
        },
        else => client.solver(self) catch return mapClientError(error.Failed),
    };
    std.log.debug("player: asking {s} for {s}, player {s} sts {d}", .{ client_kind.name(), video_id, solver.id, solver.sts });
    var payload = try guestPayload(self, alloc, video_id, solver.sts);
    var visitor_given: ?[]u8 = null;
    defer if (visitor_given) |v| alloc.free(v);
    if (client_kind == .embedded) {
        const page_opt = embedPage(self, alloc, video_id) catch null;
        if (page_opt) |page| {
            defer {
                alloc.free(page.flags);
                alloc.free(page.visitor);
            }
            if (nav.at(&payload, &.{ "playbackContext", "contentPlaybackContext" })) |content| {
                if (content.* == .object) {
                    const content_mut: *Value = @constCast(content);
                    content_mut.object.put(alloc, "encryptedHostFlags", .{ .string = page.flags }) catch {};
                }
            }
            visitor_given = try alloc.dupe(u8, page.visitor);
        } else {
            std.log.debug("player: no host flags for {s}", .{video_id});
        }
    }
    const signed_in = client_kind == .music;
    const response = client.executeVisiting(self, alloc, "player", client_kind, payload, signed_in, visitor_given) catch |err| {
        return mapClientError(err);
    };
    const formats = try playable(self, &response, video_id);
    var audio: std.ArrayList(Ciphered) = .empty;
    errdefer audio.deinit(alloc);
    for (formats) |*format| {
        if (ciphered(alloc, format)) |parsed| try audio.append(alloc, parsed);
    }
    const audio_slice = try audio.toOwnedSlice(alloc);
    const offered = try offeredCiphered(alloc, audio_slice);
    defer alloc.free(offered);
    std.log.debug("player: {s} offers {s} as {s}", .{ client_kind.name(), video_id, offered });
    const chosen_index: usize = switch (choice) {
        .itag => |itag| blk: {
            for (audio_slice, 0..) |f, i| {
                if (f.itag == itag) break :blk i;
            }
            self.setLastError("itag {d} is no longer offered for {s}", .{ itag, video_id });
            return error.Failed;
        },
        .premium => blk: {
            var premium: std.ArrayList(Ciphered) = .empty;
            defer premium.deinit(alloc);
            for (audio_slice) |f| {
                if (isPremium(f.itag)) try premium.append(alloc, f);
            }
            const picked = chooseCiphered(premium.items, null) orelse {
                self.setLastError("{s} offers no premium stream", .{client_kind.name()});
                return error.Failed;
            };
            break :blk indexOfCiphered(audio_slice, premium.items[picked].itag);
        },
        .within => |ceiling| blk: {
            const picked = chooseCiphered(audio_slice, ceiling) orelse {
                self.setLastError("no addressable audio stream for {s}", .{video_id});
                return error.Failed;
            };
            break :blk picked;
        },
    };
    return .{ .chosen = audio_slice[chosen_index], .solver = solver, .response = response };
}

fn indexOfCiphered(formats: []const Ciphered, itag: u32) usize {
    for (formats, 0..) |f, i| {
        if (f.itag == itag) return i;
    }
    return 0;
}

/// Port of `YtMusic::guest_audio`.
fn guestAudio(self: *YtMusic, alloc: Allocator, video_id: []const u8, client_kind: Client, choice: Choice) Error!models.AudioFormat {
    const response = try guestPlayer(self, alloc, video_id, client_kind);
    const formats = try playable(self, &response, video_id);
    var audio: std.ArrayList(models.AudioFormat) = .empty;
    errdefer audio.deinit(alloc);
    for (formats) |*format| {
        if (audioFormat(alloc, format, client_kind)) |parsed| try audio.append(alloc, parsed);
    }
    const audio_slice = try audio.toOwnedSlice(alloc);
    const offered = try offeredText(alloc, audio_slice);
    defer alloc.free(offered);
    std.log.debug("player: {s} offers {s} as {s}", .{ client_kind.name(), video_id, offered });
    const chosen_index: usize = switch (choice) {
        .itag => |itag| blk: {
            for (audio_slice, 0..) |f, i| {
                if (f.itag == itag) break :blk i;
            }
            self.setLastError("no direct audio stream for {s}", .{video_id});
            return error.Failed;
        },
        .premium => {
            self.setLastError("no direct audio stream for {s}", .{video_id});
            return error.Failed;
        },
        .within => |ceiling| blk: {
            const picked = chooseAudio(audio_slice, ceiling) orelse {
                self.setLastError("no direct audio stream for {s}", .{video_id});
                return error.Failed;
            };
            break :blk picked;
        },
    };
    return audio_slice[chosen_index];
}

/// Port of `YtMusic::guest_ciphered`.
fn guestCiphered(self: *YtMusic, alloc: Allocator, video_id: []const u8, client_kind: Client, choice: Choice) Error!models.AudioFormat {
    const streams = try cipheredStreams(self, alloc, video_id, client_kind, choice);
    const url = try decipher(alloc, self, streams.solver, &streams.chosen);
    defer alloc.free(url);
    try sitOutAds(self, alloc, &streams.response, video_id, client_kind);
    return streams.chosen.intoFormat(alloc, url, client_kind) catch error.OutOfMemory;
}

/// Port of `YtMusic::signed_streams` choice step.
fn signedStreams(self: *YtMusic, alloc: Allocator, video_id: []const u8, choice: Choice) Error!CipheredStreams {
    return cipheredStreams(self, alloc, video_id, .music, choice);
}

/// Port of `YtMusic::signed_audio`.
fn signedAudio(self: *YtMusic, alloc: Allocator, video_id: []const u8, choice: Choice) Error!models.AudioFormat {
    const streams = try signedStreams(self, alloc, video_id, choice);
    const token: []u8 = blk: {
        if (isPremium(streams.chosen.itag)) {
            const binding = client.streamBinding(self, alloc, video_id) catch null;
            if (binding) |b| {
                defer alloc.free(b);
                break :blk potoken.coldStart(self.io, alloc, b) catch alloc.dupe(u8, "") catch @as([]u8, &.{});
            }
            break :blk try alloc.dupe(u8, "");
        }
        break :blk poToken(self, alloc, video_id);
    };
    defer alloc.free(token);
    return signed(alloc, self, &streams.chosen, streams.solver, token);
}

/// Port of `YtMusic::tokenless_audio`.
fn tokenlessAudio(self: *YtMusic, alloc: Allocator, video_id: []const u8, client_kind: Client, choice: Choice) Error!models.AudioFormat {
    return switch (client_kind) {
        .vision_os, .ios_producer => guestAudio(self, alloc, video_id, client_kind, choice),
        else => guestCiphered(self, alloc, video_id, client_kind, choice),
    };
}

/// Whether the stream host will serve this url, asked with the
/// smallest range there is. Port of `YtMusic::serves`.
fn serves(self: *YtMusic, alloc: Allocator, format: *const models.AudioFormat) bool {
    const body = stream.fetchRange(alloc, &self.http, format.url, format.user_agent, 0, 0) catch {
        std.log.debug("player: itag {d} is not being served", .{format.itag});
        return false;
    };
    alloc.free(body);
    return true;
}

/// Port of `YtMusic::renewed_audio`.
pub fn renewedAudio(self: *YtMusic, alloc: Allocator, video_id: []const u8, itag: u32, from: Client) Error!models.AudioFormat {
    switch (from) {
        .tv_samsung, .ios_producer, .embedded => {
            return tokenlessAudio(self, alloc, video_id, from, .{ .itag = itag });
        },
        .vision_os => {
            for (STAND_INS) |stand_in| {
                const found_opt = tokenlessAudio(self, alloc, video_id, stand_in, .{ .itag = itag }) catch blk: {
                    std.log.debug("player: {s} has no fresh url for {s}", .{ stand_in.name(), video_id });
                    break :blk null;
                };
                if (found_opt) |found| {
                    if (serves(self, alloc, &found)) return found;
                }
            }
        },
        else => {},
    }
    const binding = client.streamBinding(self, alloc, video_id) catch null orelse {
        self.setLastError("no session binding to mint a token for", .{});
        return error.Failed;
    };
    defer alloc.free(binding);
    const token = self.po_tokens.awaitMinted(alloc, binding) catch null orelse {
        self.setLastError("no proof-of-origin token was minted in time", .{});
        return error.Failed;
    };
    defer alloc.free(token);
    const streams = try signedStreams(self, alloc, video_id, .{ .itag = itag });
    return signed(alloc, self, &streams.chosen, streams.solver, token);
}

/// Port of `player::exhausted`: combines the signed-in failure with the
/// tokenless refusals, preferring NetworkBlocked when one occurred.
fn exhausted(self: *YtMusic, last_blocked: bool, refused: []const u8) Error {
    if (last_blocked) {
        const prev = self.lastError() orelse "failed";
        const combined = std.fmt.allocPrint(self.alloc, "{s}, and the tokenless streams failed too ({s})", .{ prev, refused }) catch null;
        if (combined) |msg| {
            self.alloc.free(self.err_value.?);
            self.err_value = msg;
        }
        return error.NetworkBlocked;
    }
    const prev = self.lastError() orelse "failed";
    const combined = std.fmt.allocPrint(self.alloc, "{s}, and the tokenless streams failed too ({s})", .{ prev, refused }) catch null;
    if (combined) |msg| {
        self.alloc.free(self.err_value.?);
        self.err_value = msg;
    }
    return error.Failed;
}

/// Port of `YtMusic::best_audio`.
pub fn bestAudio(self: *YtMusic, alloc: Allocator, video_id: []const u8) Error!models.AudioFormat {
    var refusals: std.ArrayList(u8) = .empty;
    defer refusals.deinit(alloc);
    var blocked = false;
    for (TOKENLESS) |client_kind| {
        const found = tokenlessAudio(self, alloc, video_id, client_kind, .{ .within = null }) catch |err| {
            if (err == error.NetworkBlocked) blocked = true;
            const msg = self.lastError() orelse @errorName(err);
            if (refusals.items.len > 0) refusals.append(alloc, ',') catch {};
            refusals.appendSlice(alloc, msg) catch {};
            continue;
        };
        if (serves(self, alloc, &found)) return found;
        if (refusals.items.len > 0) refusals.append(alloc, ',') catch {};
        const msg = try std.fmt.allocPrint(alloc, "the stream host refused the {s} url", .{client_kind.name()});
        defer alloc.free(msg);
        refusals.appendSlice(alloc, msg) catch {};
    }
    std.log.debug("player: the tokenless streams for {s} failed ({s})", .{ video_id, refusals.items });
    return signedAudio(self, alloc, video_id, .{ .within = null }) catch |err| {
        const last_blocked = blocked or err == error.NetworkBlocked;
        return exhausted(self, last_blocked, refusals.items);
    };
}

/// Port of `YtMusic::open_format`.
fn openFormat(self: *YtMusic, alloc: Allocator, video_id: []const u8, format: models.AudioFormat, client_kind: Client) Error!OpenedAudio {
    const opened_stream = stream.AudioStream.open(alloc, self.io, &self.http, &format) catch {
        self.setLastError("itag {d} is not being served", .{format.itag});
        return error.Failed;
    };
    opened_stream.renewing(self, video_id, format.itag, client_kind);
    return .{ .format = format, .stream = opened_stream };
}

/// Port of `YtMusic::open_signed`.
fn openSigned(self: *YtMusic, alloc: Allocator, video_id: []const u8, choice: Choice) Error!OpenedAudio {
    const format = try signedAudio(self, alloc, video_id, choice);
    return openFormat(self, alloc, video_id, format, .music);
}

/// Port of `YtMusic::open_audio_within`.
pub fn openAudioWithin(self: *YtMusic, alloc: Allocator, video_id: []const u8, ceiling: ?u32) Error!OpenedAudio {
    if (ceiling == null and self.isCookieAuth()) {
        const premium_opened = openSigned(self, alloc, video_id, .premium) catch null;
        if (premium_opened) |opened| return opened;
        std.log.debug("player: no premium stream for {s}", .{video_id});
    }
    var refusals: std.ArrayList(u8) = .empty;
    defer refusals.deinit(alloc);
    var blocked = false;
    for (TOKENLESS) |client_kind| {
        const opened: union(enum) { ok: OpenedAudio, err: Error } = blk: {
            const found = tokenlessAudio(self, alloc, video_id, client_kind, .{ .within = ceiling }) catch |err| {
                break :blk .{ .err = err };
            };
            break :blk .{ .ok = openFormat(self, alloc, video_id, found, client_kind) catch |err2| return err2 };
        };
        if (opened == .ok) return opened.ok;
        const err = opened.err;
        if (err == error.NetworkBlocked) blocked = true;
        std.log.debug("player: the {s} stream for {s} failed", .{ client_kind.name(), video_id });
        if (refusals.items.len > 0) refusals.append(alloc, ',') catch {};
        const msg = self.lastError() orelse @errorName(err);
        refusals.appendSlice(alloc, msg) catch {};
    }
    return openSigned(self, alloc, video_id, .{ .within = ceiling }) catch |err| {
        const last_blocked = blocked or err == error.NetworkBlocked;
        return exhausted(self, last_blocked, refusals.items);
    };
}

/// Port of `YtMusic::open_audio`.
pub fn openAudio(self: *YtMusic, alloc: Allocator, video_id: []const u8) Error!OpenedAudio {
    return openAudioWithin(self, alloc, video_id, null);
}

/// Port of `YtMusic::open_audio_via`.
pub fn openAudioVia(self: *YtMusic, alloc: Allocator, video_id: []const u8, client_kind: Client) Error!OpenedAudio {
    const format = if (client_kind == .music)
        try signedAudio(self, alloc, video_id, .{ .within = null })
    else
        try tokenlessAudio(self, alloc, video_id, client_kind, .{ .within = null });
    return openFormat(self, alloc, video_id, format, client_kind);
}

/// Port of `YtMusic::load_audio`.
pub fn loadAudio(self: *YtMusic, alloc: Allocator, video_id: []const u8) Error!LoadedAudio {
    const started = util.monotonicNow(self.io);
    const format = try bestAudio(self, alloc, video_id);
    const data = try download(self, alloc, &format);
    const desc_opt = describe(alloc, &format, data.len) catch null;
    defer if (desc_opt) |d| alloc.free(d);
    std.log.debug("player: {s} loaded, {s} in {d}ms", .{ video_id, desc_opt orelse "?", @divTrunc(util.monotonicNow(self.io).nanoseconds - started.nanoseconds, std.time.ns_per_ms) });
    return .{ .format = format, .data = data };
}

const DownloadJob = struct {
    shared: *DownloadShared,
    index: usize,
    start: u64,
    end: u64,
};

const DownloadShared = struct {
    alloc: Allocator,
    io: std.Io,
    http: *std.http.Client,
    url: []const u8,
    agent: []const u8,
    mutex: std.Io.Mutex = .init,
    parts: [][]u8,
    failed: bool = false,
};

fn downloadWorker(job: DownloadJob) void {
    const shared = job.shared;
    const body = stream.fetchRange(shared.alloc, shared.http, shared.url, shared.agent, job.start, job.end) catch {
        shared.mutex.lockUncancelable(shared.io);
        shared.failed = true;
        shared.mutex.unlock(shared.io);
        return;
    };
    shared.parts[job.index] = body;
}

/// Port of `YtMusic::download`: parallel ranges when the length is
/// known, serial otherwise.
pub fn download(self: *YtMusic, alloc: Allocator, format: *const models.AudioFormat) Error![]u8 {
    const total = format.content_length orelse {
        return downloadSerial(self, alloc, format);
    };
    var indexes: std.ArrayList(u64) = .empty;
    defer indexes.deinit(alloc);
    var offset: u64 = 0;
    while (offset < total) {
        try indexes.append(alloc, offset);
        offset = @min(offset + CHUNK, total);
    }
    const part_count = indexes.items.len;
    const parts = try alloc.alloc([]u8, part_count);
    errdefer alloc.free(parts);
    for (parts) |*part| part.* = &.{};
    var shared = DownloadShared{
        .alloc = alloc,
        .io = self.io,
        .http = &self.http,
        .url = format.url,
        .agent = format.user_agent,
        .parts = parts,
    };
    return downloadParallel(self, alloc, format, total, &shared, indexes.items);
}

fn downloadParallel(self: *YtMusic, alloc: Allocator, format: *const models.AudioFormat, total: u64, shared: *DownloadShared, starts: []const u64) Error![]u8 {
    // Thread pool over range indexes; each worker pulls the next index.
    const SharedPool = struct {
        shared: *DownloadShared,
        starts: []const u64,
        total: u64,
        io: std.Io,
        next: usize = 0,

        fn endFor(pool_self: *@This(), idx: usize) u64 {
            const start = pool_self.starts[idx];
            return @min(start + CHUNK - 1, pool_self.total - 1);
        }

        fn run(pool_self: *@This()) void {
            while (true) {
                pool_self.shared.mutex.lockUncancelable(pool_self.io);
                if (pool_self.next >= pool_self.starts.len or pool_self.shared.failed) {
                    pool_self.shared.mutex.unlock(pool_self.io);
                    return;
                }
                const idx = pool_self.next;
                pool_self.next += 1;
                pool_self.shared.mutex.unlock(pool_self.io);
                downloadWorker(.{ .shared = pool_self.shared, .index = idx, .start = pool_self.starts[idx], .end = pool_self.endFor(idx) });
            }
        }
    };
    var pool = SharedPool{ .shared = shared, .starts = starts, .total = total, .io = self.io };
    var threads: std.ArrayList(std.Thread) = .empty;
    defer threads.deinit(alloc);
    const worker_count = @min(PARALLEL, starts.len);
    var spawned: usize = 0;
    if (util.supports_threads) {
        while (spawned < worker_count) : (spawned += 1) {
            const t = std.Thread.spawn(.{}, SharedPool.run, .{&pool}) catch break;
            try threads.append(alloc, t);
        }
        for (threads.items) |t| t.join();
    } else {
        // Single-threaded target: drain the pool on this thread.
        pool.run();
    }
    if (util.supports_threads and threads.items.len == 0) {
        // Spawning failed entirely; run inline on this thread.
        const body = stream.fetchRange(alloc, &self.http, format.url, format.user_agent, 0, @min(CHUNK - 1, total - 1)) catch {
            self.setLastError("cannot read stream chunk", .{});
            return error.Failed;
        };
        alloc.free(body);
        self.setLastError("cannot spawn download threads", .{});
        return error.Failed;
    }
    if (shared.failed) {
        for (shared.parts) |part| {
            if (part.len > 0) alloc.free(part);
        }
        alloc.free(shared.parts);
        self.setLastError("cannot read stream chunk", .{});
        return error.Failed;
    }
    const data = try alloc.alloc(u8, @intCast(total));
    var at: usize = 0;
    for (shared.parts) |part| {
        @memcpy(data[at .. at + part.len], part);
        at += part.len;
        alloc.free(part);
    }
    alloc.free(shared.parts);
    return data[0..at];
}

/// Port of `YtMusic::download_serial`.
fn downloadSerial(self: *YtMusic, alloc: Allocator, format: *const models.AudioFormat) Error![]u8 {
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(alloc);
    var offset: u64 = 0;
    while (offset < MAX_STREAM_BYTES) {
        const end = offset + CHUNK - 1;
        const chunk_body = stream.fetchRange(alloc, &self.http, format.url, format.user_agent, offset, end) catch {
            self.setLastError("cannot read stream chunk", .{});
            return error.Failed;
        };
        defer alloc.free(chunk_body);
        const short = chunk_body.len < CHUNK;
        offset += chunk_body.len;
        try data.appendSlice(alloc, chunk_body);
        if (short) break;
    }
    return data.toOwnedSlice(alloc);
}

test "skips ciphered formats in direct parser" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSlice(Value, a, "{\"itag\":140,\"mimeType\":\"audio/mp4; codecs=\\\"mp4a.40.2\\\"\",\"signatureCipher\":\"s=abc&sp=sig&url=https%3A%2F%2Fx\",\"bitrate\":130000}", .{});
    try std.testing.expect(audioFormat(a, &doc.value, .vision_os) == null);
}

test "parses direct format" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSlice(Value, a, "{\"itag\":140,\"mimeType\":\"audio/mp4; codecs=\\\"mp4a.40.2\\\"\",\"url\":\"https://example.com/stream\",\"bitrate\":130000,\"contentLength\":\"3200000\",\"approxDurationMs\":\"185000\",\"loudnessDb\":-4.5}", .{});
    const parsed = audioFormat(a, &doc.value, .vision_os).?;
    try std.testing.expectEqual(@as(u32, 140), parsed.itag);
    try std.testing.expectEqualStrings("mp4a.40.2", parsed.codec);
    try std.testing.expectEqual(@as(?u64, 185_000), parsed.duration_ms);
    try std.testing.expectEqual(@as(?u64, 3_200_000), parsed.content_length);
}

test "prefers aac" {
    const formats = [_]models.AudioFormat{
        .{ .itag = 251, .from_client = .music, .url = "opus", .mime = "audio/webm; codecs=\"opus\"", .codec = "opus", .bitrate = 160_000, .duration_ms = null, .content_length = null, .loudness_db = null, .user_agent = "" },
        .{ .itag = 140, .from_client = .music, .url = "aac", .mime = "audio/mp4; codecs=\"mp4a.40.2\"", .codec = "mp4a.40.2", .bitrate = 130_000, .duration_ms = null, .content_length = null, .loudness_db = null, .user_agent = "" },
    };
    try std.testing.expectEqual(@as(u32, 140), formats[chooseAudio(&formats, null).?].itag);
    // Ceiling below both AAC bitrates still takes the lowest AAC.
    try std.testing.expectEqual(@as(u32, 140), formats[chooseAudio(&formats, 100_000).?].itag);
    // No AAC present: ceiling picks highest within.
    const opus_only = formats[0..1];
    try std.testing.expectEqual(@as(u32, 251), opus_only[chooseAudio(opus_only, 200_000).?].itag);
}

test "parses ciphered format" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try std.json.parseFromSlice(Value, a, "{\"itag\":140,\"mimeType\":\"audio/mp4; codecs=\\\"mp4a.40.2\\\"\",\"signatureCipher\":\"s=abc&sp=sig&url=https%3A%2F%2Fx%2Fy%3Fa%3D1\"}", .{});
    const parsed = ciphered(a, &doc.value).?;
    try std.testing.expectEqualStrings("https://x/y?a=1", parsed.url);
    try std.testing.expectEqualStrings("sig", parsed.signature_into.?);
    try std.testing.expectEqualStrings("abc", parsed.signature.?);
}

test "sets query params in place and appends" {
    const alloc = std.testing.allocator;
    const out = try setQueryParams(alloc, "https://x/y?a=1&n=old&b=2", &.{ .{ "n", "new" }, .{ "pot", "tok" } });
    defer alloc.free(out);
    try std.testing.expectEqualStrings("https://x/y?a=1&n=new&b=2&pot=tok", out);
}

test "with pot leaves url alone for empty token" {
    const alloc = std.testing.allocator;
    const out = withPot(alloc, "https://x/y?a=1", "");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("https://x/y?a=1", out);
    const tokened = withPot(alloc, "https://x/y?a=1", "tok");
    defer alloc.free(tokened);
    try std.testing.expectEqualStrings("https://x/y?a=1&pot=tok", tokened);
}

test "percent decode form component" {
    const alloc = std.testing.allocator;
    const out = percentDecode(alloc, "a+b%20c%2fd").?;
    defer alloc.free(out);
    try std.testing.expectEqualStrings("a b c/d", out);
}
