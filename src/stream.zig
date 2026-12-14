//! Mechanical port of `src/stream.rs`.
//!
//! Deviations forced by Zig's stdlib (see PORTING.md):
//! - Ranges are fetched whole (1MiB) instead of streaming chunk-by-chunk
//!   from a live response. A mid-range break therefore re-asks the whole
//!   range from its start byte rather than resuming at the stop byte,
//!   and there is no per-read stall deadline (`STALL`): `std.http.Client`
//!   has no read-timeout API. Retry counts and renewal semantics match.
//! - `Arc<Mutex<Link>>` became a refcounted heap `Locator`; `Weak<YtMusic>`
//!   became a borrowed `*YtMusic` (the client must outlive its streams,
//!   which is how the probe and library already use it).
//! - `Refused` is `error.Refused`; messages live in `AudioStream.err_value`.

const std = @import("std");
const client = @import("client.zig");
const context = @import("context.zig");
const models = @import("models.zig");

const Allocator = std.mem.Allocator;
const YtMusic = client.YtMusic;

/// How much one request asks for. The stream host answers a range this long at full speed.
pub const CHUNK: u64 = 1024 * 1024;
/// How many times in a row the same byte may be asked for before the stream gives up.
const RETRIES: u32 = 3;
/// The headers every request to the stream host carries besides the client's `User-Agent`.
const HEADERS = [_]client.Header{
    .{ .name = "Accept-Encoding", .value = "identity" },
    .{ .name = "Origin", .value = "https://www.youtube.com" },
    .{ .name = "Referer", .value = "https://www.youtube.com/" },
};

pub const Error = error{ Refused, Failed } || Allocator.Error;

fn rangeEnd(total: ?u64, offset: u64) u64 {
    const last = offset + CHUNK - 1;
    if (total) |t| return @min(last, t -| 1);
    return last;
}

/// The url a stream asks with now, and the user agent that goes with it.
/// Both are read under one lock so a renewal never pairs one client's
/// url with another client's headers.
pub const Link = struct {
    url: []u8,
    agent: []const u8,
};

const Renewal = struct {
    client_ptr: *YtMusic,
    video_id: []u8,
    itag: u32,
    from: context.Client,
};

/// Where the file of one audio stream is fetched from and how, for
/// reading it from any byte with requests of one's own. Clones share the
/// url, so a renewal through one is seen by all. Reference-counted:
/// `AudioStream` and each `locator()` handle hold one reference;
/// `release` drops it.
pub const Locator = struct {
    alloc: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    refs: usize = 1,
    url: []u8,
    agent: []const u8,
    total: ?u64,
    renewal: ?Renewal = null,

    pub fn init(alloc: Allocator, io: std.Io, url: []const u8, agent: []const u8, total: ?u64) Allocator.Error!*Locator {
        const self = try alloc.create(Locator);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .io = io,
            .url = try alloc.dupe(u8, url),
            .agent = agent,
            .total = total,
        };
        return self;
    }

    pub fn retain(self: *Locator) *Locator {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.refs += 1;
        return self;
    }

    pub fn release(self: *Locator) void {
        self.mutex.lockUncancelable(self.io);
        self.refs -= 1;
        const last = self.refs == 0;
        self.mutex.unlock(self.io);
        if (!last) return;
        if (self.renewal) |renewal| self.alloc.free(renewal.video_id);
        self.alloc.free(self.url);
        self.alloc.destroy(self);
    }

    /// The url and user agent to ask with now (copies allocated with `alloc`).
    pub fn link(self: *Locator, alloc: Allocator) Allocator.Error!Link {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ .url = try alloc.dupe(u8, self.url), .agent = self.agent };
    }

    /// The url to ask for the file at now and the headers every request
    /// for it has to carry. Header storage is allocated with `alloc`;
    /// the array itself is caller-owned.
    pub fn request(self: *Locator, alloc: Allocator, out_url: *[]u8) Allocator.Error![]client.Header {
        const held = try self.link(alloc);
        out_url.* = held.url;
        var headers: std.ArrayList(client.Header) = .empty;
        errdefer headers.deinit(alloc);
        try headers.append(alloc, .{ .name = "User-Agent", .value = held.agent });
        for (HEADERS) |h| try headers.append(alloc, h);
        return headers.toOwnedSlice(alloc);
    }

    pub fn totalBytes(self: *Locator) ?u64 {
        return self.total;
    }

    fn videoId(self: *Locator) []const u8 {
        if (self.renewal) |renewal| return renewal.video_id;
        return "the stream";
    }

    /// Asks the player for a fresh url of the same file after the host
    /// refused the current one, and makes it the url every holder asks
    /// with. Returns the new url (allocated with `alloc`).
    pub fn renew(self: *Locator, alloc: Allocator) Error![]u8 {
        const renewal = self.renewal orelse {
            std.log.debug("stream: the stream has no way to renew its url", .{});
            return error.Failed;
        };
        // Imported lazily to keep the player<->stream cycle obvious.
        const player = @import("player.zig");
        const format = player.renewedAudio(renewal.client_ptr, alloc, renewal.video_id, renewal.itag, renewal.from) catch return error.Failed;
        defer {
            alloc.free(format.url);
        }
        if (format.content_length != self.total) {
            std.log.debug("stream: the renewed url for {s} is {d} bytes long, not {d}", .{ renewal.video_id, format.content_length orelse 0, self.total orelse 0 });
            return error.Failed;
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const duped = alloc.dupe(u8, format.url) catch return error.OutOfMemory;
        self.alloc.free(self.url);
        self.url = duped;
        self.agent = format.user_agent;
        return alloc.dupe(u8, format.url);
    }
};

/// The body of one audio format, handed out chunk by chunk in file order.
pub const AudioStream = struct {
    alloc: Allocator,
    io: std.Io,
    http: *std.http.Client,
    locator: *Locator,
    offset: u64 = 0,
    end: u64 = 0,
    /// The range body currently being handed out, and the next byte in it.
    current: ?[]u8 = null,
    pos: usize = 0,
    /// The fetched range came back shorter than asked (no total given):
    /// the file is over once it is handed out.
    finished: bool = false,
    failures: u32 = 0,
    renewed_at: ?u64 = null,
    err_value: ?[]u8 = null,

    /// Sends the first range request and checks the stream host accepts
    /// it, as the Rust `open` does.
    pub fn open(alloc: Allocator, io: std.Io, http: *std.http.Client, format: *const models.AudioFormat) Error!*AudioStream {
        const locator = try Locator.init(alloc, io, format.url, format.user_agent, format.content_length);
        errdefer locator.release();
        const self = try alloc.create(AudioStream);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .io = io,
            .http = http,
            .locator = locator,
        };
        try self.requestRange();
        return self;
    }

    pub fn deinit(self: *AudioStream) void {
        if (self.current) |body| self.alloc.free(body);
        if (self.err_value) |msg| self.alloc.free(msg);
        self.locator.release();
        const alloc = self.alloc;
        alloc.destroy(self);
    }

    /// The length of the body, when the player response gave one.
    pub fn total(self: *const AudioStream) ?u64 {
        return self.locator.total;
    }

    /// Where this stream's file is fetched from, for reading it from
    /// another byte. Shares the url with this stream, renewals included.
    /// Caller owns one reference; call `release` when done.
    pub fn locatorHandle(self: *AudioStream) *Locator {
        return self.locator.retain();
    }

    /// Lets the stream renew its url through `client` when the host
    /// refuses it partway through.
    pub fn renewing(self: *AudioStream, api: *YtMusic, video_id: []const u8, itag: u32, from: context.Client) void {
        self.locator.mutex.lockUncancelable(self.io);
        defer self.locator.mutex.unlock(self.io);
        if (self.locator.renewal) |old| self.alloc.free(old.video_id);
        self.locator.renewal = .{
            .client_ptr = api,
            .video_id = self.alloc.dupe(u8, video_id) catch @as([]u8, @constCast(video_id)),
            .itag = itag,
            .from = from,
        };
    }

    pub fn lastError(self: *const AudioStream) ?[]const u8 {
        return self.err_value;
    }

    fn setError(self: *AudioStream, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.alloc, fmt, args) catch return;
        if (self.err_value) |old| self.alloc.free(old);
        self.err_value = msg;
    }

    /// The next part of the body (allocated with `alloc`, caller frees),
    /// or null once all of it has been handed out.
    pub fn chunk(self: *AudioStream, alloc: Allocator) Error!?[]u8 {
        while (true) {
            if (self.locator.total) |total_bytes| {
                if (self.offset >= total_bytes) return null;
            }
            if (self.finished and self.current == null) return null;
            if (self.current == null) {
                self.requestRange() catch |err| switch (err) {
                    error.Refused => {
                        try self.renewWithRefused();
                        continue;
                    },
                    else => {
                        try self.retry();
                        continue;
                    },
                };
            }
            const body = self.current.?;
            if (self.pos >= body.len) {
                self.alloc.free(body);
                self.current = null;
                self.pos = 0;
                continue;
            }
            const slice = body[self.pos..];
            const out = try alloc.dupe(u8, slice);
            self.offset += slice.len;
            self.pos = body.len;
            self.failures = 0;
            return out;
        }
    }

    fn requestRange(self: *AudioStream) Error!void {
        const end = rangeEnd(self.locator.total, self.offset);
        var url: []u8 = undefined;
        const loc_headers = self.locator.request(self.alloc, &url) catch return error.Failed;
        defer {
            self.alloc.free(url);
            self.alloc.free(loc_headers);
        }
        var range_buf: [64]u8 = undefined;
        const range_value = std.fmt.bufPrint(&range_buf, "bytes={d}-{d}", .{ self.offset, end }) catch unreachable;
        var all_headers: std.ArrayList(client.Header) = .empty;
        defer all_headers.deinit(self.alloc);
        all_headers.appendSlice(self.alloc, loc_headers) catch return error.Failed;
        all_headers.append(self.alloc, .{ .name = "Range", .value = range_value }) catch return error.Failed;
        const headers = all_headers.items;

        var response = client.doRequest(self.alloc, self.http, .GET, url, headers, null) catch {
            self.setError("cannot reach stream host", .{});
            return error.Failed;
        };
        defer client.freeResponse(self.alloc, &response);
        if (response.status.class() != .success) {
            self.setError("stream host refused the download with status {d} (the proof-of-origin token it carried was not accepted)", .{@intFromEnum(response.status)});
            return error.Refused;
        }
        self.end = end;
        if (self.locator.total == null and response.body.len < end - self.offset + 1) {
            self.finished = true;
        }
        self.current = response.body;
        response.body = &.{};
        self.pos = 0;
    }

    fn renewWithRefused(self: *AudioStream) Error!void {
        if (self.locator.renewal == null or (self.renewed_at != null and self.renewed_at.? == self.offset)) {
            return error.Refused;
        }
        self.renewed_at = self.offset;
        std.log.debug("player: {s} was refused at byte {d}, renewing the url", .{ self.locator.videoId(), self.offset });
        const fresh = self.locator.renew(self.alloc) catch {
            // Rust wraps: refused.context("cannot renew the url: ...").
            // The refusal message already sits in err_value; prefix it.
            const old = self.err_value;
            const wrapped = std.fmt.allocPrint(self.alloc, "cannot renew the url: {s}", .{if (old) |o| o else "refused"}) catch null;
            if (wrapped) |w| {
                self.err_value = w;
            }
            return error.Failed;
        };
        self.alloc.free(fresh);
    }

    fn retry(self: *AudioStream) Error!void {
        if (self.current) |body| {
            self.alloc.free(body);
            self.current = null;
            self.pos = 0;
        }
        self.failures += 1;
        if (self.failures > RETRIES) {
            const old = self.err_value;
            const wrapped = std.fmt.allocPrint(self.alloc, "the stream stalled at byte {d} {d} times: {s}", .{ self.offset, RETRIES, if (old) |o| o else "the stream host did not answer" }) catch null;
            if (wrapped) |w| {
                if (old) |o| self.alloc.free(o);
                self.err_value = w;
            }
            return error.Failed;
        }
        std.log.debug("player: the stream broke at byte {d}, asking again", .{self.offset});
    }
};

/// Sends one range request and hands back the body once its status says
/// the body follows. Port of stream.rs `request`.
pub fn fetchRange(alloc: Allocator, http: *std.http.Client, url: []const u8, agent: []const u8, start: u64, end: u64) Error![]u8 {
    var headers: std.ArrayList(client.Header) = .empty;
    defer headers.deinit(alloc);
    try headers.append(alloc, .{ .name = "User-Agent", .value = agent });
    for (HEADERS) |h| try headers.append(alloc, h);
    const range_value = try std.fmt.allocPrint(alloc, "bytes={d}-{d}", .{ start, end });
    defer alloc.free(range_value);
    try headers.append(alloc, .{ .name = "Range", .value = range_value });
    var response = client.doRequest(alloc, http, .GET, url, headers.items, null) catch return error.Failed;
    defer client.freeResponse(alloc, &response);
    if (response.status.class() != .success) return error.Refused;
    const body = try alloc.dupe(u8, response.body);
    return body;
}

test "range end clamps at the total" {
    try std.testing.expectEqual(@as(u64, 99), rangeEnd(100, 0));
    try std.testing.expectEqual(@as(u64, 99), rangeEnd(100, 90));
    try std.testing.expectEqual(@as(u64, CHUNK - 1), rangeEnd(null, 0));
    try std.testing.expectEqual(@as(u64, CHUNK + 5 - 1), rangeEnd(null, 5));
}

test "locator link swap is seen by every handle" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    const locator = try Locator.init(alloc, io, "https://old", "AgentA", 100);
    defer locator.release();
    const again = locator.retain();
    defer again.release();
    locator.mutex.lockUncancelable(io);
    const old_url = locator.url;
    locator.url = try alloc.dupe(u8, "https://new");
    locator.mutex.unlock(io);
    alloc.free(old_url);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const held = try again.link(a);
    try std.testing.expectEqualStrings("https://new", held.url);
    try std.testing.expectEqual(@as(?u64, 100), again.totalBytes());
}

test "chunk at end of known total is done" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var http: std.http.Client = .{ .allocator = alloc, .io = io };
    defer http.deinit();
    const locator = try Locator.init(alloc, io, "https://example.invalid/x", "Agent", 10);
    const stream = try alloc.create(AudioStream);
    stream.* = .{ .alloc = alloc, .io = io, .http = &http, .locator = locator, .offset = 10 };
    defer {
        stream.locator.release();
        alloc.destroy(stream);
    }
    try std.testing.expectEqual(@as(?[]u8, null), try stream.chunk(alloc));
}
