//! Mechanical port of `src/context.rs`.

const std = @import("std");
const nav = @import("nav.zig");
const util = @import("util.zig");

const Allocator = std.mem.Allocator;
const Value = nav.Value;

const ID_ALPHABET: [64]u8 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".*;
/// The page the embedded client claims to be embedded on.
pub const EMBED_URL = "https://www.reddit.com/";

pub const Client = enum {
    music,
    web,
    tv,
    vision_os,
    /// The TV app as a Samsung Tizen set ships it. Its streams need
    /// deciphering but no proof-of-origin token.
    tv_samsung,
    /// The YouTube Studio app for iPhone.
    ios_producer,
    /// The player embedded on other sites.
    embedded,

    pub fn name(self: Client) []const u8 {
        return switch (self) {
            .music => "WEB_REMIX",
            .web => "WEB",
            .tv => "TVHTML5",
            .vision_os => "VISIONOS",
            .tv_samsung => "TVHTML5",
            .ios_producer => "IOS_PRODUCER",
            .embedded => "WEB_EMBEDDED_PLAYER",
        };
    }

    pub fn version(self: Client) []const u8 {
        return switch (self) {
            .music => "1.20260707.12.00",
            .web => "2.20260707.00.00",
            .tv => "7.20260707.07.00",
            .vision_os => "1.02",
            .tv_samsung => "5.20260707",
            .ios_producer => "0.147.945",
            .embedded => "2.20260708.00.00",
        };
    }

    pub fn id(self: Client) u32 {
        return switch (self) {
            .music => 67,
            .web => 1,
            .tv => 7,
            .vision_os => 101,
            .tv_samsung => 7,
            .ios_producer => 92,
            .embedded => 56,
        };
    }

    /// Stable identifier used by hosts to renew a stream with the same
    /// client strategy. This is distinct from YouTube's client id, where
    /// `tv` and `tv_samsung` both use 7.
    pub fn renewalId(self: Client) u32 {
        return switch (self) {
            .music => 1,
            .web => 2,
            .tv => 3,
            .vision_os => 4,
            .tv_samsung => 5,
            .ios_producer => 6,
            .embedded => 7,
        };
    }

    pub fn fromRenewalId(value: u32) ?Client {
        return switch (value) {
            1 => .music,
            2 => .web,
            3 => .tv,
            4 => .vision_os,
            5 => .tv_samsung,
            6 => .ios_producer,
            7 => .embedded,
            else => null,
        };
    }

    pub fn userAgent(self: Client) []const u8 {
        return switch (self) {
            .music, .web => "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36",
            .embedded => "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.5 Safari/605.1.15,gzip(gfe)",
            .tv => "Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version",
            .ios_producer => "com.google.ios.youtubeproducer/0.147.945 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
            .tv_samsung => "Mozilla/5.0 (SMART-TV; Linux; Tizen 2.4.0) AppleWebKit/538.1 (KHTML, like Gecko) Version/2.4.0 TV Safari/538.1",
            .vision_os => "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
        };
    }

    pub fn context(self: Client, alloc: Allocator, visitor_data: []const u8, hl: []const u8, gl: []const u8) Allocator.Error!Value {
        var client = try nav.makeObj(alloc);
        try nav.setStr(alloc, &client, "hl", hl);
        try nav.setStr(alloc, &client, "gl", gl);
        try nav.setStr(alloc, &client, "visitorData", visitor_data);
        try nav.setStr(alloc, &client, "clientName", self.name());
        try nav.setStr(alloc, &client, "clientVersion", self.version());
        try nav.setStr(alloc, &client, "userAgent", self.userAgent());
        try nav.setU64(alloc, &client, "utcOffsetMinutes", 0);

        switch (self) {
            .music, .web => {
                try nav.setStr(alloc, &client, "osName", "Windows");
                try nav.setStr(alloc, &client, "osVersion", "10.0");
                try nav.setStr(alloc, &client, "platform", "DESKTOP");
                try nav.setStr(alloc, &client, "clientFormFactor", "UNKNOWN_FORM_FACTOR");
                try nav.setStr(alloc, &client, "browserName", "Chrome");
                try nav.setStr(alloc, &client, "browserVersion", "125.0.0.0");
                try nav.setStr(alloc, &client, "originalUrl", if (self == .web) "https://www.youtube.com" else "https://music.youtube.com");
            },
            .embedded => {},
            .tv => {
                try nav.setStr(alloc, &client, "platform", "TV");
                try nav.setStr(alloc, &client, "clientFormFactor", "UNKNOWN_FORM_FACTOR");
            },
            .tv_samsung => {
                try nav.setStr(alloc, &client, "deviceMake", "Samsung");
                try nav.setStr(alloc, &client, "deviceModel", "UKS9800");
                try nav.setStr(alloc, &client, "osName", "Tizen");
                try nav.setStr(alloc, &client, "osVersion", "2.4.0");
            },
            .ios_producer => {
                try nav.setStr(alloc, &client, "deviceMake", "Apple");
                try nav.setStr(alloc, &client, "deviceModel", "iPhone16,2");
                try nav.setStr(alloc, &client, "osName", "iPhone");
                try nav.setStr(alloc, &client, "osVersion", "18.3.2.22D82");
            },
            .vision_os => {
                try nav.setStr(alloc, &client, "deviceMake", "Apple");
                try nav.setStr(alloc, &client, "deviceModel", "RealityDevice17,1");
                try nav.setStr(alloc, &client, "osName", "visionOS");
                try nav.setStr(alloc, &client, "osVersion", "26.5.23O471");
            },
        }
        if (visitor_data.len == 0) {
            _ = client.swapRemove("visitorData");
        }

        var user = try nav.makeObj(alloc);
        try nav.setBool(alloc, &user, "enableSafetyMode", false);
        try nav.setBool(alloc, &user, "lockedSafetyMode", false);
        var request = try nav.makeObj(alloc);
        try nav.setBool(alloc, &request, "useSsl", true);
        var flags = nav.makeArr(alloc);
        try nav.set(alloc, &request, "internalExperimentFlags", .{ .array = flags });
        _ = &flags;

        var root = try nav.makeObj(alloc);
        try nav.set(alloc, &root, "client", .{ .object = client });
        try nav.set(alloc, &root, "user", .{ .object = user });
        try nav.set(alloc, &root, "request", .{ .object = request });
        // The embedded player names the site it is embedded on.
        if (self == .embedded) {
            var third_party = try nav.makeObj(alloc);
            try nav.setStr(alloc, &third_party, "embedUrl", EMBED_URL);
            try nav.set(alloc, &root, "thirdParty", .{ .object = third_party });
        }
        return .{ .object = root };
    }
};

test "client renewal identifiers are stable and unambiguous" {
    const clients = [_]Client{ .music, .web, .tv, .vision_os, .tv_samsung, .ios_producer, .embedded };
    for (clients) |client| {
        try std.testing.expectEqual(client, Client.fromRenewalId(client.renewalId()).?);
    }
    try std.testing.expectEqual(@as(?Client, null), Client.fromRenewalId(0));
    try std.testing.expectEqual(@as(?Client, null), Client.fromRenewalId(8));
}

/// Fills `buf` with random bytes. Tries the OS CSPRNG via the `Io`
/// interface (portable across Linux/Android/iOS/wasm); falls back to
/// a DefaultPrng seeded from the real clock and thread id. The Rust
/// original used `rand::rng()` (thread_rng).
pub fn secureBytes(io: std.Io, buf: []u8) void {
    io.randomSecure(buf) catch {
        var prng = std.Random.DefaultPrng.init(seedFrom(io));
        var i: usize = 0;
        while (i < buf.len) : (i += 1) {
            buf[i] = prng.random().int(u8);
        }
    };
}

fn seedFrom(io: std.Io) u64 {
    const ns: u64 = @intCast(@abs(std.Io.Clock.real.now(io).nanoseconds));
    return ns ^ (@as(u64, std.Thread.getCurrentId()) << 32);
}

/// Port of `context::random_string`. The alphabet is 64 long, so masking
/// a random byte with 63 is unbiased.
pub fn randomString(io: std.Io, alloc: Allocator, length: usize) Allocator.Error![]u8 {
    const out = try alloc.alloc(u8, length);
    var raw: [128]u8 = undefined;
    var filled: usize = 0;
    while (filled < length) {
        const take = @min(raw.len, length - filled);
        secureBytes(io, raw[0..take]);
        for (raw[0..take], 0..) |byte, idx| {
            out[filled + idx] = ID_ALPHABET[byte & 63];
        }
        filled += take;
    }
    return out;
}

test "context music" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctx = try Client.music.context(a, "abc", "en", "US");
    try std.testing.expectEqualStrings("WEB_REMIX", nav.strAt(&ctx, &.{ "client", "clientName" }).?);
    try std.testing.expectEqualStrings("abc", nav.strAt(&ctx, &.{ "client", "visitorData" }).?);
}

test "context drops an empty visitor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctx = try Client.vision_os.context(a, "", "en", "US");
    try std.testing.expectEqualStrings("VISIONOS", nav.strAt(&ctx, &.{ "client", "clientName" }).?);
    try std.testing.expect(nav.at(&ctx, &.{ "client", "visitorData" }) == null);
}

test "random string alphabet and length" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    const s = try randomString(io, alloc, 16);
    defer alloc.free(s);
    try std.testing.expectEqual(@as(usize, 16), s.len);
    for (s) |c| try std.testing.expect(std.mem.indexOfScalar(u8, &ID_ALPHABET, c) != null);
    _ = util.unixSeconds(io);
}
