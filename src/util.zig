//! Mechanical port of `src/util.rs`, plus the small time/hex helpers the
//! Rust original inlined at its call sites (client sid_hash, deobf bundle).

const std = @import("std");
const builtin = @import("builtin");

/// Whether `std.Thread.spawn` exists on this target. Wasm builds are
/// single-threaded; callers fall back to running the work inline.
pub const supports_threads = switch (builtin.os.tag) {
    .wasi, .emscripten, .freestanding, .uefi => false,
    else => true,
};

/// Seconds in a `m:ss` / `h:mm:ss` clock string, or null. Port of
/// `util::parse_clock` (Rust `Duration` seconds became plain `u64` seconds).
pub fn parseClock(text: []const u8) ?u64 {
    if (std.mem.indexOfScalar(u8, text, ':') == null) return null;
    var seconds: u64 = 0;
    var parts = std.mem.splitScalar(u8, text, ':');
    while (parts.next()) |part| {
        const value = std.fmt.parseInt(u64, std.mem.trim(u8, part, " \t"), 10) catch return null;
        seconds = seconds * 60 + value;
    }
    return seconds;
}

/// A 4-digit year, or null. Port of `util::parse_year`.
pub fn parseYear(text: []const u8) ?i32 {
    const year = std.fmt.parseInt(i32, std.mem.trim(u8, text, " \t"), 10) catch return null;
    return if (year >= 1000 and year <= 9999) year else null;
}

/// Lowercase hex of `bytes`, allocated. Used by sid_hash and the deobf
/// bundle hash, which formatted `{byte:02x}` per byte in Rust.
pub fn hexLower(alloc: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    for (bytes) |byte| {
        try list.print(alloc, "{x:0>2}", .{byte});
    }
    return list.toOwnedSlice(alloc);
}

/// Unix seconds from the real clock. Rust used
/// `SystemTime::now().duration_since(UNIX_EPOCH).as_secs()`.
pub fn unixSeconds(io: std.Io) u64 {
    const secs = std.Io.Clock.real.now(io).toSeconds();
    return if (secs < 0) 0 else @intCast(secs);
}

/// Monotonic nanoseconds, for elapsed-time checks (flags freshness,
/// potoken keep, solver wait). Rust used `std::time::Instant`.
pub fn monotonicNow(io: std.Io) std.Io.Timestamp {
    return std.Io.Clock.awake.now(io);
}

pub fn elapsedLessThan(since: std.Io.Timestamp, io: std.Io, limit_ns: i96) bool {
    const now = monotonicNow(io);
    return now.nanoseconds - since.nanoseconds < limit_ns;
}

pub const ns_per_hour: i96 = std.time.ns_per_hour;
pub const ns_per_minute: i96 = std.time.ns_per_min;
pub const ns_per_second: i96 = std.time.ns_per_s;

test "clock minutes" {
    try std.testing.expectEqual(@as(?u64, 185), parseClock("3:05"));
}
test "clock hours" {
    try std.testing.expectEqual(@as(?u64, 3723), parseClock("1:02:03"));
}
test "clock invalid" {
    try std.testing.expectEqual(@as(?u64, null), parseClock("abc"));
}
test "year valid" {
    try std.testing.expectEqual(@as(?i32, 2021), parseYear("2021"));
    try std.testing.expectEqual(@as(?i32, null), parseYear("21"));
}
/// Reads a whole file, or null on any error. Rust call sites used
/// `std::fs::read(...).ok()`.
pub fn readFileAbsolute(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ?[]u8 {
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    var buffer: [8192]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return reader.interface.allocRemaining(alloc, .unlimited) catch return null;
}

/// Creates parent directories of `path` best-effort.
pub fn createParentDirs(io: std.Io, path: []const u8) void {
    const dir = std.fs.path.dirname(path) orelse return;
    if (dir.len == 0) return;
    if (std.fs.path.isAbsolute(path)) {
        var start: usize = 1;
        while (std.mem.indexOfScalarPos(u8, dir, start, '/')) |slash| {
            std.Io.Dir.createDirAbsolute(io, dir[0..slash], .default_dir) catch {};
            start = slash + 1;
        }
        std.Io.Dir.createDirAbsolute(io, dir, .default_dir) catch {};
    } else {
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    }
}

/// Writes a whole file (creating parent dirs), truncating any existing one.
pub fn writeFileAbsolute(io: std.Io, path: []const u8, data: []const u8) !void {
    createParentDirs(io, path);
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

/// CA roots vendored from the build host's system bundle
/// (`/etc/ssl/certs/ca-certificates.crt`; refresh manually, see
/// PORTING.md). Embedded so targets whose OS store
/// `std.http.Client`'s rescan cannot read (iOS, wasm) can still
/// verify TLS.
const CA_PEM = @embedFile("ca-certificates.pem");

/// Point `client` at a usable CA bundle: the OS store when one is
/// readable, otherwise the embedded roots. Sets `client.now` so
/// the client trusts the pre-populated bundle instead of rescanning
/// the filesystem on first use. The client's `deinit` frees it.
pub fn installCaBundle(client: *std.http.Client, alloc: std.mem.Allocator, io: std.Io) !void {
    if (comptime std.http.Client.disable_tls) return;
    const now = std.Io.Clock.real.now(io);
    var bundle: std.crypto.Certificate.Bundle = .empty;
    errdefer bundle.deinit(alloc);
    bundle.rescan(alloc, io, now) catch {
        bundle.deinit(alloc);
        bundle = .empty;
    };
    if (bundle.map.count() == 0) {
        bundle.deinit(alloc);
        bundle = .empty;
        try addCertsFromPem(&bundle, alloc, CA_PEM, @intCast(unixSeconds(io)));
        if (bundle.map.count() == 0) return error.CertificateBundleLoadFailure;
    }
    client.ca_bundle = bundle;
    client.now = now;
    bundle = .empty;
}

/// Mirror of `Certificate.Bundle.addCertsFromFile` for an in-memory
/// PEM buffer (the std version needs a real file). Unparseable or
/// expired certs are skipped; a missing END marker is fatal.
fn addCertsFromPem(cb: *std.crypto.Certificate.Bundle, gpa: std.mem.Allocator, pem: []const u8, now_sec: i64) !void {
    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    var start_index: usize = 0;
    while (std.mem.findPos(u8, pem, start_index, begin_marker)) |begin_start| {
        const cert_start = begin_start + begin_marker.len;
        const cert_end = std.mem.findPos(u8, pem, cert_start, end_marker) orelse
            return error.CertificateBundleLoadFailure;
        start_index = cert_end + end_marker.len;
        const encoded = std.mem.trim(u8, pem[cert_start..cert_end], " \t\r\n");
        const decoded = try gpa.alloc(u8, encoded.len / 4 * 3 + 4);
        defer gpa.free(decoded);
        const decoded_len = decoder.decode(decoded, encoded) catch continue;
        const decoded_start: u32 = @intCast(cb.bytes.items.len);
        try cb.bytes.appendSlice(gpa, decoded[0..decoded_len]);
        cb.parseCert(gpa, decoded_start, now_sec) catch {
            cb.bytes.items.len = decoded_start;
            continue;
        };
    }
}

test "embedded CA pem parses" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const alloc = std.testing.allocator;
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(alloc);
    try addCertsFromPem(&bundle, alloc, CA_PEM, @intCast(unixSeconds(threaded.io())));
    try std.testing.expect(bundle.map.count() >= 100);
}

test "installCaBundle populates client" {
    if (comptime std.http.Client.disable_tls) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();
    try installCaBundle(&client, alloc, io);
    try std.testing.expect(client.now != null);
    try std.testing.expect(client.ca_bundle.map.count() > 0);
}

test "hex lower" {
    const got = try hexLower(std.testing.allocator, &.{ 0x0a, 0xff, 0x10 });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("0aff10", got);
}
