//! Mechanical port of `src/potoken.rs` (proof-of-origin tokens).
//!
//! Deviations forced by Zig's sync model: the Rust `Minter::mint` is async
//! and called under a 5s `PATIENCE` timeout; the Zig `Minter.mintFn` is a
//! plain synchronous callback with no timeout enforcement. The contract is
//! otherwise the same: return what you have, never block on attestation.

const std = @import("std");
const context = @import("context.zig");
const util = @import("util.zig");

const Allocator = std.mem.Allocator;

/// How long a minted token is reused before another is asked for.
pub const KEEP_NS: i96 = 6 * std.time.ns_per_hour;
/// How long a mint may take before going out without a token (Rust only;
/// see module doc).
pub const PATIENCE_NS: i96 = 5 * std.time.ns_per_s;
/// How long a stream waits for a minted token.
pub const AWAIT_NS: i96 = 40 * std.time.ns_per_s;
/// How often the minter is asked again while a stream waits on it.
pub const POLL_NS: i96 = 1 * std.time.ns_per_s;
/// The first byte of a cold start token, a protobuf field tag.
const TAG: u8 = 34;
/// The bytes at the head of a cold start payload that double as the xor key.
const KEY: usize = 2;

/// Mints proof-of-origin tokens for a host that has a browser to run
/// BotGuard in. Port of the Rust `Minter` async trait as a vtable.
/// `mintFn` returns null when no token can be had right now.
pub const Minter = struct {
    ptr: *anyopaque,
    mintFn: *const fn (ptr: *anyopaque, binding: []const u8) ?[]const u8,

    pub fn mint(self: *const Minter, binding: []const u8) ?[]const u8 {
        return self.mintFn(self.ptr, binding);
    }
};

const Kept = struct {
    token: []u8,
    minted: std.Io.Timestamp,
};

/// The tokens one client sends, and the minter they come from.
/// Port of `potoken::PoTokens`.
pub const PoTokens = struct {
    io: std.Io,
    alloc: Allocator,
    minter: ?Minter = null,
    mutex: std.Io.Mutex = .init,
    kept: std.StringHashMap(Kept),

    pub fn init(io: std.Io, alloc: Allocator, minter: ?Minter) PoTokens {
        return .{
            .io = io,
            .alloc = alloc,
            .minter = minter,
            .kept = std.StringHashMap(Kept).init(alloc),
        };
    }

    pub fn deinit(self: *PoTokens) void {
        var it = self.kept.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            self.alloc.free(entry.value_ptr.token);
        }
        self.kept.deinit();
    }

    /// The token to send for `binding`: a minted one when the host has a
    /// minter with one ready, a cold start token otherwise.
    pub fn token(self: *PoTokens, alloc: Allocator, binding: []const u8) Allocator.Error![]u8 {
        if (try self.minted(alloc, binding)) |minted_token| return minted_token;
        return coldStart(self.io, alloc, binding);
    }

    pub fn hasMinter(self: *const PoTokens) bool {
        return self.minter != null;
    }

    /// A minted token for `binding`, asking every `POLL` for up to `AWAIT`.
    /// Never a cold start token; null at once when there is no minter.
    pub fn awaitMinted(self: *PoTokens, alloc: Allocator, binding: []const u8) Allocator.Error!?[]u8 {
        if (self.minter == null) return null;
        const deadline = util.monotonicNow(self.io).nanoseconds + AWAIT_NS;
        while (true) {
            if (try self.minted(alloc, binding)) |tok| return tok;
            const now = util.monotonicNow(self.io).nanoseconds;
            if (now + POLL_NS > deadline) return null;
            std.Io.sleep(self.io, .fromSeconds(1), .awake) catch {};
        }
    }

    fn minted(self: *PoTokens, alloc: Allocator, binding: []const u8) Allocator.Error!?[]u8 {
        const minter = self.minter orelse return null;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.kept.get(binding)) |kept| {
                if (util.monotonicNow(self.io).nanoseconds - kept.minted.nanoseconds < KEEP_NS) {
                    const copy = try alloc.dupe(u8, kept.token);
                    return copy;
                }
            }
        }
        const fresh = minter.mint(binding) orelse return null;
        const stored = try self.alloc.dupe(u8, fresh);
        errdefer self.alloc.free(stored);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var stale_keys: std.ArrayList([]const u8) = .empty;
        defer stale_keys.deinit(self.alloc);
        var it = self.kept.iterator();
        while (it.next()) |entry| {
            if (util.monotonicNow(self.io).nanoseconds - entry.value_ptr.minted.nanoseconds >= KEEP_NS) {
                try stale_keys.append(self.alloc, entry.key_ptr.*);
            }
        }
        for (stale_keys.items) |stale_key| {
            if (self.kept.getEntry(stale_key)) |stale| {
                const token_copy = stale.value_ptr.token;
                _ = self.kept.remove(stale_key);
                self.alloc.free(stale_key);
                self.alloc.free(token_copy);
            }
        }
        const key = try self.alloc.dupe(u8, binding);
        errdefer self.alloc.free(key);
        try self.kept.put(key, .{ .token = stored, .minted = util.monotonicNow(self.io) });
        const copy = try alloc.dupe(u8, stored);
        return copy;
    }
};

/// The placeholder the web player sends while BotGuard is still starting
/// up. Port of `potoken::cold_start`.
pub fn coldStart(io: std.Io, alloc: Allocator, binding: []const u8) Allocator.Error![]u8 {
    const now: u32 = @intCast(util.unixSeconds(io));
    var keys: [KEY]u8 = undefined;
    context.secureBytes(io, &keys);

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(alloc);
    try payload.appendSlice(alloc, &keys);
    try payload.appendSlice(alloc, &.{ 0, 1 });
    var ts_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &ts_bytes, now, .big);
    try payload.appendSlice(alloc, &ts_bytes);
    try payload.appendSlice(alloc, binding);
    for (payload.items[KEY..], KEY..) |*byte, at| {
        byte.* ^= payload.items[at % KEY];
    }

    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(alloc);
    try packet.append(alloc, TAG);
    try packet.append(alloc, @intCast(payload.items.len));
    try packet.appendSlice(alloc, payload.items);

    const encoder = std.base64.url_safe.Encoder;
    const out = try alloc.alloc(u8, encoder.calcSize(packet.items.len));
    errdefer alloc.free(out);
    const encoded = encoder.encode(out, packet.items);
    return out[0..encoded.len];
}

const StubMinter = struct {
    calls: usize = 0,
    token_value: []const u8 = "minted-token",
    fail_first: usize = 0,

    fn mint(ptr: *anyopaque, binding: []const u8) ?[]const u8 {
        _ = binding;
        const self: *StubMinter = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        if (self.calls <= self.fail_first) return null;
        return self.token_value;
    }

    fn asMinter(self: *StubMinter) Minter {
        return .{ .ptr = self, .mintFn = mint };
    }
};

test "cold start carries the binding" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    const encoded = try coldStart(io, alloc, "visitor123");
    defer alloc.free(encoded);
    const decoded = try alloc.alloc(u8, try std.base64.url_safe.Decoder.calcSizeForSlice(encoded));
    defer alloc.free(decoded);
    const decoded_len = try std.base64.url_safe.Decoder.calcSizeForSlice(encoded);
    try std.base64.url_safe.Decoder.decode(decoded, encoded);
    const got = decoded[0..decoded_len];
    try std.testing.expectEqual(@as(u8, 34), got[0]);
    try std.testing.expectEqual(@as(usize, got.len - 2), @as(usize, got[1]));
    const payload = got[2..];
    const key0 = payload[0];
    const key1 = payload[1];
    var plain: [64]u8 = undefined;
    for (payload[KEY..], 0..) |byte, i| {
        plain[i] = byte ^ payload[(i + KEY) % KEY];
    }
    const binding_len = payload.len - KEY - 2 - 4;
    try std.testing.expectEqualStrings("visitor123", plain[6 .. 6 + binding_len]);
    _ = key0;
    _ = key1;
}

test "without a minter every token is a cold start" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var tokens = PoTokens.init(io, alloc, null);
    defer tokens.deinit();
    try std.testing.expect(!tokens.hasMinter());
    const tok = try tokens.token(alloc, "binding");
    defer alloc.free(tok);
    try std.testing.expect(tok.len > 0);
    try std.testing.expectEqual(@as(?[]u8, null), try tokens.awaitMinted(alloc, "binding"));
}

test "a minted token is cached" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var stub = StubMinter{};
    var tokens = PoTokens.init(io, alloc, stub.asMinter());
    defer tokens.deinit();
    const first = try tokens.token(alloc, "binding");
    defer alloc.free(first);
    try std.testing.expectEqualStrings("minted-token", first);
    const second = try tokens.token(alloc, "binding");
    defer alloc.free(second);
    try std.testing.expectEqualStrings("minted-token", second);
    try std.testing.expectEqual(@as(usize, 1), stub.calls);
}

test "awaitMinted polls until the minter answers" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var stub = StubMinter{ .fail_first = 1 };
    var tokens = PoTokens.init(io, alloc, stub.asMinter());
    defer tokens.deinit();
    const got = (try tokens.awaitMinted(alloc, "binding")).?;
    defer alloc.free(got);
    try std.testing.expectEqualStrings("minted-token", got);
    try std.testing.expect(stub.calls >= 2);
}
