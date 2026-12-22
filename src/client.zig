//! Mechanical port of `src/client.rs` (925 lines, split in two writes).
//!
//! Deviations forced by Zig's stdlib (see PORTING.md):
//! - reqwest + reqwest_cookie_store became `std.http.Client` (Io-based,
//!   built-in TLS/gzip) plus the hand-rolled `CookieStore` below. The
//!   persisted cookie JSON format is our own v1, not cookie_store's.
//! - tokio `RwLock`s became `std.Io.Mutex` + condition state machines;
//!   calls are synchronous. The solver-start timeout uses a starter
//!   thread + timed condition wait.
//! - `anyhow` context chains became `error.Failed`/`error.NetworkBlocked`
//!   plus a `last_error` message buffer on the client.
//! - regex-lite scans became hand-rolled scanners (visitor id,
//!   DATASYNC_ID, serialized experiment flags).
//! - SOCKS proxy support (reqwest `socks` feature) is dropped: nothing in
//!   the Rust crate configures a proxy.
//! - `Expires=` cookie attributes are not parsed (session cookie); only
//!   `Max-Age` expiry is honored. YouTube session cookies use Max-Age.
//!
//! Ownership: `YtMusic` is heap-allocated (`anonymous`/`withCookies`
//! return `*YtMusic`); call `deinit`. Response JSON values are allocated
//! with the caller's allocator (an arena per call in practice).

const std = @import("std");
const context = @import("context.zig");
const dedup = @import("dedup.zig");
const deobf = @import("deobf.zig");
const nav = @import("nav.zig");
const potoken = @import("potoken.zig");
const util = @import("util.zig");

const Allocator = std.mem.Allocator;
const Client = context.Client;
const Value = nav.Value;
const build_options = @import("build_options");

/// Browser (wasm) builds route HTTP through the host's `ytm.fetch`
/// import instead of std.http.Client sockets (see examples/web).
/// Set by build.zig's `web` step; false for native/tests/probe.
const host_fetch_enabled = build_options.web_fetch;

const API_BASE = "https://www.youtube.com/youtubei/v1/";
const MUSIC_API_BASE = "https://music.youtube.com/youtubei/v1/";
/// Where YouTube Music uploads a playlist's own picture before
/// `edit_playlist` attaches it.
const THUMBNAIL_UPLOAD = "https://music.youtube.com/playlist_image_upload/playlist_custom_thumbnail";
const VISITOR_URL = "https://www.youtube.com/sw.js_data";
/// Where the signed-in account's data sync id is published.
const HOME_URL = "https://www.youtube.com/";
/// The page whose player configuration says what a `WEB_REMIX` stream
/// token is bound to.
const MUSIC_URL = "https://music.youtube.com/";
/// The experiment that binds a stream token to the video instead of the session.
const CONTENT_BINDING = "html5_generate_content_po_token";
/// How long a reading of the experiment flags is trusted.
const FLAGS_KEEP_NS: i96 = std.time.ns_per_hour;
/// How long a failed reading of the flags stands before the page is tried again.
const FLAGS_RETRY_NS: i96 = 60 * std.time.ns_per_s;
/// How long an unreadable player script is taken as still current.
const PLAYER_RECHECK_NS: i96 = 10 * std.time.ns_per_min;
/// How long a Premium stream waits for the solver before falling back.
const SOLVER_WAIT_NS: i96 = 3 * std.time.ns_per_s;
/// The url a pasted cookie is stored against.
const COOKIE_ORIGIN = "https://music.youtube.com/";
/// Attributes added to each pasted cookie.
const SEEDED = "Domain=youtube.com; Path=/; Secure; Max-Age=34560000";
/// Attributes for a `__Host-` cookie, which cannot have a domain.
const SEEDED_HOST_ONLY = "Path=/; Secure; Max-Age=34560000";
const SAPISID_NAMES = [_][]const u8{ "SAPISID", "__Secure-3PAPISID" };
/// Where a YouTube tab asks Google for fresh `__Secure-*PSIDTS` cookies.
const ROTATE_URL = "https://accounts.youtube.com/RotateCookies";
const ROTATE_ORIGIN = "https://accounts.youtube.com";
/// The fixed body the rotation frame sends.
const ROTATE_BODY = "[000,\"-0000000000000000000\"]";
/// What Google's "Sorry..." page carries in place of an API answer.
const SORRY = [_][]const u8{ "<title>Sorry...</title>", "/sorry/" };

pub const Error = error{ NetworkBlocked, Failed } || Allocator.Error;

/// The error a request fails with when Google answers with its "Sorry..."
/// page instead of the API. Port of `client::NetworkBlocked`
/// (`error.NetworkBlocked`, message via `YtMusic.lastError`).
pub const network_blocked_message = "youtube refuses requests from this network";

pub const Header = std.http.Header;

pub const HttpResponse = struct {
    status: std.http.Status,
    headers: []Header,
    body: []u8,
};

// Keep request URLs, headers and response bodies out of diagnostics.
extern fn __android_log_write(priority: c_int, tag: [*:0]const u8, text: [*:0]const u8) c_int;

fn reportFailure(comptime stage: []const u8, err: anyerror) void {
    if (comptime @import("builtin").abi.isAndroid()) {
        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrintZ(&buf, "stage={s} error={s}", .{ stage, @errorName(err) }) catch return;
        _ = __android_log_write(5, "ytmusic-zig", msg);
    } else {
        std.log.warn("ytmusic stage={s} error={s}", .{ stage, @errorName(err) });
    }
}

fn requestFailure(comptime stage: []const u8, err: anyerror) Error {
    reportFailure(stage, err);
    return error.Failed;
}

/// One HTTP request/response round trip on an `std.http.Client`, headers
/// collected before the body stream invalidates them. All transport and
/// protocol failures collapse to `error.Failed` (Rust's anyhow context
/// carried the detail; callers add their own message where it matters).
pub fn doRequest(alloc: Allocator, client: *std.http.Client, method: std.http.Method, url: []const u8, headers: []const std.http.Header, payload: ?[]const u8) Error!HttpResponse {
    if (comptime host_fetch_enabled) {
        return hostFetchRequest(alloc, method, url, headers, payload);
    }
    const uri = std.Uri.parse(url) catch |err| return requestFailure("uri", err);
    var req = client.request(method, uri, .{
        .extra_headers = headers,
        .redirect_behavior = if (method == .GET) @enumFromInt(3) else .unhandled,
    }) catch |err| return requestFailure("connect", err);
    defer req.deinit();

    if (payload) |body_bytes| {
        req.transfer_encoding = .{ .content_length = body_bytes.len };
        var body = req.sendBodyUnflushed(&.{}) catch |err| return requestFailure("send", err);
        body.writer.writeAll(body_bytes) catch |err| return requestFailure("write", err);
        body.end() catch |err| return requestFailure("end", err);
        if (req.connection) |conn| conn.flush() catch |err| return requestFailure("flush", err);
    } else {
        req.sendBodiless() catch |err| return requestFailure("send_get", err);
    }

    const redirect_buffer: []u8 = if (method == .GET) try alloc.alloc(u8, 8192) else &.{};
    defer if (method == .GET) alloc.free(redirect_buffer);
    var response = req.receiveHead(redirect_buffer) catch |err| return requestFailure("headers", err);
    const status = response.head.status;
    const encoding = response.head.content_encoding;

    var collected: std.ArrayList(Header) = .empty;
    errdefer collected.deinit(alloc);
    var hit = response.head.iterateHeaders();
    while (hit.next()) |h| {
        try collected.append(alloc, .{
            .name = try alloc.dupe(u8, h.name),
            .value = try alloc.dupe(u8, h.value),
        });
    }
    const collected_slice = try collected.toOwnedSlice(alloc);
    errdefer {
        for (collected_slice) |h| {
            alloc.free(h.name);
            alloc.free(h.value);
        }
        alloc.free(collected_slice);
    }

    const decompress_buffer: []u8 = switch (encoding) {
        .identity => &.{},
        .gzip, .deflate => try alloc.alloc(u8, 66000),
        .zstd => try alloc.alloc(u8, std.compress.zstd.default_window_len),
        .compress => return error.Failed,
    };
    defer if (encoding != .identity) alloc.free(decompress_buffer);

    var transfer_buffer: [8192]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
    var aw = std.Io.Writer.Allocating.init(alloc);
    errdefer aw.deinit();
    _ = reader.streamRemaining(&aw.writer) catch |err| return requestFailure("body", err);
    const body = try aw.toOwnedSlice();
    return .{ .status = status, .headers = collected_slice, .body = body };
}

pub fn freeResponse(alloc: Allocator, response: *HttpResponse) void {
    for (response.headers) |h| {
        alloc.free(h.name);
        alloc.free(h.value);
    }
    alloc.free(response.headers);
    alloc.free(response.body);
}

// --- Host fetch transport (browser/wasm builds) ---------------------------
//
// With the `web` build option (build.zig), doRequest delegates to the
// `ytm_fetch` import the JS host provides as `env.ytm_fetch` (Zig's
// default extern namespace; sync XHR in web/app.js).
// Protocol: wasm passes method/url/headers/body as (ptr,len) pairs;
// JS performs the request, allocates the response buffers via
// ytm_alloc, copies the bytes in, and reports them back through
// ytm_setResponse. Response headers cross as "name: value" lines.
// Buffers are libc-malloc'd (wasi) and freed with ytm_free after the
// wasm side has copied what it needs.

extern fn ytm_fetch(
    method_ptr: [*]const u8,
    method_len: usize,
    url_ptr: [*]const u8,
    url_len: usize,
    headers_ptr: [*]const u8,
    headers_len: usize,
    body_ptr: [*]const u8,
    body_len: usize,
) u8;

var resp_status: u16 = 0;
var resp_body: [*]u8 = undefined;
var resp_body_len: usize = 0;
var resp_headers: [*]u8 = undefined;
var resp_headers_len: usize = 0;

/// JS reports the fetch response here (called from inside ytm_fetch).
/// (ytm_alloc/ytm_free for JS-held buffers live in capi.zig.)
export fn ytm_setResponse(status: u16, body_ptr: [*]u8, body_len: usize, headers_ptr: [*]u8, headers_len: usize) void {
    resp_status = status;
    resp_body = body_ptr;
    resp_body_len = body_len;
    resp_headers = headers_ptr;
    resp_headers_len = headers_len;
}

var dummy_byte: [1]u8 = .{0};

fn ptrOrZero(slice: []const u8) [*]const u8 {
    return if (slice.len == 0) &dummy_byte else slice.ptr;
}

fn hostFetchRequest(alloc: Allocator, method: std.http.Method, url: []const u8, headers: []const std.http.Header, payload: ?[]const u8) Error!HttpResponse {
    var headers_buf: std.ArrayList(u8) = .empty;
    errdefer headers_buf.deinit(alloc);
    for (headers) |h| try headers_buf.print(alloc, "{s}: {s}\n", .{ h.name, h.value });
    const body: []const u8 = payload orelse "";
    const method_name = @tagName(method);
    resp_status = 0;
    resp_body_len = 0;
    resp_headers_len = 0;
    const ok = ytm_fetch(method_name.ptr, method_name.len, ptrOrZero(url), url.len, ptrOrZero(headers_buf.items), headers_buf.items.len, ptrOrZero(body), body.len);
    if (ok == 0) return error.Failed;
    defer {
        if (resp_body_len > 0) std.c.free(resp_body);
        if (resp_headers_len > 0) std.c.free(resp_headers);
        resp_status = 0;
        resp_body_len = 0;
        resp_headers_len = 0;
    }
    const status = std.enums.fromInt(std.http.Status, resp_status) orelse .internal_server_error;
    var collected: std.ArrayList(Header) = .empty;
    errdefer {
        for (collected.items) |h| {
            alloc.free(h.name);
            alloc.free(h.value);
        }
        collected.deinit(alloc);
    }
    var lines = std.mem.splitScalar(u8, resp_headers[0..resp_headers_len], '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        try collected.append(alloc, .{ .name = try alloc.dupe(u8, name), .value = try alloc.dupe(u8, value) });
    }
    const collected_slice = try collected.toOwnedSlice(alloc);
    errdefer {
        for (collected_slice) |h| {
            alloc.free(h.name);
            alloc.free(h.value);
        }
        alloc.free(collected_slice);
    }
    const body_copy = try alloc.dupe(u8, resp_body[0..resp_body_len]);
    return .{ .status = status, .headers = collected_slice, .body = body_copy };
}

fn valuesInto(alloc: Allocator, headers: []const Header, name: []const u8, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) try out.append(alloc, h.value);
    }
}

/// One stored cookie. Port of the cookie_store entries the Rust client
/// kept: name/value plus the matching attributes.
pub const Cookie = struct {
    name: []u8,
    value: []u8,
    domain: []u8,
    path: []u8,
    secure: bool,
    host_only: bool,
    expires: ?i64,

    fn matches(self: *const Cookie, host: []const u8, path: []const u8, https: bool, now: i64) bool {
        if (self.expires) |exp| {
            if (exp <= now) return false;
        }
        if (self.secure and !https) return false;
        if (self.host_only) {
            if (!std.ascii.eqlIgnoreCase(host, self.domain)) return false;
        } else {
            if (!domainMatches(host, self.domain)) return false;
        }
        return std.mem.startsWith(u8, path, self.path);
    }
};

fn uriPath(uri: *const std.Uri) []const u8 {
    return switch (uri.path) {
        .raw => |raw| if (raw.len == 0) "/" else raw,
        .percent_encoded => |raw| if (raw.len == 0) "/" else raw,
    };
}

fn domainMatches(host: []const u8, domain: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, domain)) return true;
    if (host.len <= domain.len + 1) return false;
    if (!std.ascii.eqlIgnoreCase(host[host.len - domain.len ..], domain)) return false;
    return host[host.len - domain.len - 1] == '.';
}

/// Hand-rolled replacement for `cookie_store::CookieStore`: seed from a
/// `Cookie` header, ingest `Set-Cookie`, render the `Cookie` request
/// header, JSON save/load (own v1 format). Not thread-safe by itself;
/// `Authed` guards it with a mutex.
pub const CookieStore = struct {
    alloc: Allocator,
    cookies: std.ArrayList(Cookie) = .empty,

    pub fn init(alloc: Allocator) CookieStore {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *CookieStore) void {
        for (self.cookies.items) |*cookie| freeCookie(self.alloc, cookie);
        self.cookies.deinit(self.alloc);
        self.* = undefined;
    }

    fn freeCookie(alloc: Allocator, cookie: *const Cookie) void {
        alloc.free(cookie.name);
        alloc.free(cookie.value);
        alloc.free(cookie.domain);
        alloc.free(cookie.path);
    }

    /// Port of `client::seed` + `insert_raw`: each `name=value` pair
    /// becomes a secure cookie with SEEDED (or SEEDED_HOST_ONLY for
    /// `__Host-`) attributes against COOKIE_ORIGIN's host.
    pub fn seed(self: *CookieStore, header: []const u8, now: i64) void {
        var pairs = std.mem.splitScalar(u8, header, ';');
        while (pairs.next()) |raw_pair| {
            const pair = std.mem.trim(u8, raw_pair, " \t");
            if (std.mem.indexOfScalar(u8, pair, '=') == null) continue;
            const attrs = if (std.mem.startsWith(u8, pair, "__Host-")) SEEDED_HOST_ONLY else SEEDED;
            const combined = std.fmt.allocPrint(self.alloc, "{s}; {s}", .{ pair, attrs }) catch continue;
            defer self.alloc.free(combined);
            self.insertRaw(combined, "music.youtube.com", "/", true, now) catch |err| {
                std.log.warn("ytmusic: cannot parse a pasted cookie, skipping it: {s}", .{@errorName(err)});
            };
        }
    }

    /// Parses one `Set-Cookie` value in response to a request to
    /// (host, path) over https-or-not. Port of `insert_raw` semantics.
    pub fn insertRaw(self: *CookieStore, set_cookie: []const u8, req_host: []const u8, req_path: []const u8, req_https: bool, now: i64) Allocator.Error!void {
        _ = req_https;
        var segments = std.mem.splitScalar(u8, set_cookie, ';');
        const first = std.mem.trim(u8, segments.next() orelse return, " \t");
        const eq = std.mem.indexOfScalar(u8, first, '=') orelse return;
        const name = std.mem.trim(u8, first[0..eq], " \t");
        const value = std.mem.trim(u8, first[eq + 1 ..], " \t");
        if (name.len == 0) return;

        var domain: ?[]const u8 = null;
        var path_attr: ?[]const u8 = null;
        var secure = false;
        var max_age: ?i64 = null;
        while (segments.next()) |raw_attr| {
            const attr = std.mem.trim(u8, raw_attr, " \t");
            if (std.mem.eql(u8, attr, "")) continue;
            if (std.ascii.eqlIgnoreCase(attr, "Secure")) {
                secure = true;
                continue;
            }
            const aeq = std.mem.indexOfScalar(u8, attr, '=') orelse continue;
            const key = std.mem.trim(u8, attr[0..aeq], " \t");
            const val = std.mem.trim(u8, attr[aeq + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(key, "Domain")) {
                domain = val;
            } else if (std.ascii.eqlIgnoreCase(key, "Path")) {
                path_attr = val;
            } else if (std.ascii.eqlIgnoreCase(key, "Max-Age")) {
                max_age = std.fmt.parseInt(i64, val, 10) catch null;
            }
            // Expires is intentionally not parsed (see module doc).
        }

        const effective_domain: []const u8 = if (domain) |d| blk2: {
            var rest = d;
            while (rest.len > 0 and rest[0] == '.') rest = rest[1..];
            break :blk2 rest;
        } else req_host;
        const host_only = domain == null;
        const effective_path = path_attr orelse defaultPath(req_path);

        // Max-Age <= 0 deletes any matching cookie.
        if (max_age) |age| {
            if (age <= 0) {
                self.removeMatching(name, effective_domain, effective_path);
                return;
            }
        }

        var cookie = Cookie{
            .name = try self.alloc.dupe(u8, name),
            .value = try self.alloc.dupe(u8, value),
            .domain = try self.alloc.dupe(u8, effective_domain),
            .path = try self.alloc.dupe(u8, effective_path),
            .secure = secure,
            .host_only = host_only,
            .expires = if (max_age) |age| now + age else null,
        };
        // Replace an identical (name, domain, path) cookie, as stores do.
        for (self.cookies.items) |*existing| {
            if (std.mem.eql(u8, existing.name, name) and
                std.ascii.eqlIgnoreCase(existing.domain, effective_domain) and
                std.mem.eql(u8, existing.path, effective_path))
            {
                const old = existing.*;
                existing.* = cookie;
                freeCookie(self.alloc, &old);
                return;
            }
        }
        self.cookies.append(self.alloc, cookie) catch |err| {
            freeCookie(self.alloc, &cookie);
            return err;
        };
    }

    fn defaultPath(req_path: []const u8) []const u8 {
        if (req_path.len == 0 or req_path[0] != '/') return "/";
        const last_slash = std.mem.lastIndexOfScalar(u8, req_path, '/') orelse return "/";
        if (last_slash == 0) return "/";
        return req_path[0..last_slash];
    }

    fn removeMatching(self: *CookieStore, name: []const u8, domain: []const u8, path: []const u8) void {
        var i: usize = 0;
        while (i < self.cookies.items.len) {
            const c = &self.cookies.items[i];
            if (std.mem.eql(u8, c.name, name) and std.ascii.eqlIgnoreCase(c.domain, domain) and std.mem.eql(u8, c.path, path)) {
                var dead = self.cookies.orderedRemove(i);
                freeCookie(self.alloc, &dead);
            } else {
                i += 1;
            }
        }
    }

    /// The `Cookie` header value for a request to `url`, or an empty
    /// string allocated with `alloc` when nothing matches.
    pub fn cookieHeaderFor(self: *const CookieStore, alloc: Allocator, url: []const u8, now: i64) Allocator.Error![]u8 {
        const uri = std.Uri.parse(url) catch return alloc.dupe(u8, "");
        var host_buf: [255]u8 = undefined;
        const host = (uri.getHost(&host_buf) catch return alloc.dupe(u8, "")).bytes;
        const path = uriPath(&uri);
        const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");

        var matched: std.ArrayList(*const Cookie) = .empty;
        defer matched.deinit(alloc);
        for (self.cookies.items) |*cookie| {
            if (cookie.matches(host, path, https, now)) try matched.append(alloc, cookie);
        }
        // Longest path first (cookie_store ordering), stable for ties.
        var i: usize = 1;
        while (i < matched.items.len) : (i += 1) {
            var j = i;
            while (j > 0 and matched.items[j - 1].path.len < matched.items[j].path.len) : (j -= 1) {
                const tmp = matched.items[j - 1];
                matched.items[j - 1] = matched.items[j];
                matched.items[j] = tmp;
            }
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        for (matched.items, 0..) |cookie, idx| {
            if (idx > 0) try out.appendSlice(alloc, "; ");
            try out.appendSlice(alloc, cookie.name);
            try out.append(alloc, '=');
            try out.appendSlice(alloc, cookie.value);
        }
        return out.toOwnedSlice(alloc);
    }

    /// The SAPISID cookie value for COOKIE_ORIGIN, preferring `SAPISID`
    /// over `__Secure-3PAPISID`. Port of `client::sapisid`.
    pub fn sapisid(self: *const CookieStore, now: i64) ?[]const u8 {
        for (SAPISID_NAMES) |wanted| {
            for (self.cookies.items) |*cookie| {
                if (!std.mem.eql(u8, cookie.name, wanted)) continue;
                if (cookie.matches("music.youtube.com", "/", true, now)) return cookie.value;
            }
        }
        return null;
    }

    pub fn toValue(self: *const CookieStore, alloc: Allocator) Allocator.Error!Value {
        var arr = nav.makeArr(alloc);
        for (self.cookies.items) |*cookie| {
            var obj = try nav.makeObj(alloc);
            try nav.setStr(alloc, &obj, "name", cookie.name);
            try nav.setStr(alloc, &obj, "value", cookie.value);
            try nav.setStr(alloc, &obj, "domain", cookie.domain);
            try nav.setStr(alloc, &obj, "path", cookie.path);
            try nav.setBool(alloc, &obj, "secure", cookie.secure);
            try nav.setBool(alloc, &obj, "host_only", cookie.host_only);
            try obj.put(alloc, "expires", if (cookie.expires) |e| Value{ .integer = e } else .null);
            try arr.append(.{ .object = obj });
        }
        var root = try nav.makeObj(alloc);
        try nav.set(alloc, &root, "v", .{ .integer = 1 });
        try nav.set(alloc, &root, "cookies", .{ .array = arr });
        return .{ .object = root };
    }

    pub fn fromValue(self: *CookieStore, v: *const Value) bool {
        const arr = nav.objGet(v, "cookies") orelse return false;
        if (arr.* != .array) return false;
        for (arr.array.items) |*item| {
            const name = nav.strField(item, "name") orelse continue;
            const value = nav.strField(item, "value") orelse continue;
            const domain = nav.strField(item, "domain") orelse continue;
            const path = nav.strField(item, "path") orelse "/";
            const cookie = Cookie{
                .name = self.alloc.dupe(u8, name) catch continue,
                .value = self.alloc.dupe(u8, value) catch continue,
                .domain = self.alloc.dupe(u8, domain) catch continue,
                .path = self.alloc.dupe(u8, path) catch continue,
                .secure = nav.boolField(item, "secure") orelse false,
                .host_only = nav.boolField(item, "host_only") orelse false,
                .expires = if (nav.objGet(item, "expires")) |held| switch (held.*) {
                    .integer => |n| @as(i64, @intCast(n)),
                    else => null,
                } else null,
            };
            self.cookies.append(self.alloc, cookie) catch {
                var dead = cookie;
                freeCookie(self.alloc, &dead);
            };
        }
        return true;
    }
};

/// Port of `client::sid_hash`: `"{timestamp}_{sha1hex("{timestamp} {secret} {origin}")}"`.
pub fn sidHash(alloc: Allocator, timestamp: u64, secret: []const u8, origin: []const u8) Allocator.Error![]u8 {
    var hasher = std.crypto.hash.Sha1.init(.{});
    const material = try std.fmt.allocPrint(alloc, "{d} {s} {s}", .{ timestamp, secret, origin });
    defer alloc.free(material);
    hasher.update(material);
    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    const hex = try util.hexLower(alloc, &digest);
    defer alloc.free(hex);
    return std.fmt.allocPrint(alloc, "{d}_{s}", .{ timestamp, hex });
}

/// Replaces `path` through a unique temporary file synced before rename.
/// Port of `client::write_private`.
pub fn writePrivate(io: std.Io, alloc: Allocator, path: []const u8, body: []const u8) Error!void {
    const parent = std.fs.path.dirname(path) orelse ".";
    const parent_dir = if (parent.len == 0) "." else parent;
    util.createParentDirs(io, path);
    var counter: u64 = 0;
    while (counter < 100) : (counter += 1) {
        var rand_bytes: [6]u8 = undefined;
        context.secureBytes(io, &rand_bytes);
        const rand_hex = try util.hexLower(alloc, &rand_bytes);
        defer alloc.free(rand_hex);
        const temp_name = try std.fmt.allocPrint(alloc, ".cookies-{d}-{s}", .{ counter, rand_hex });
        defer alloc.free(temp_name);
        const temp_path = if (std.fs.path.isAbsolute(path))
            try std.fs.path.join(alloc, &.{ parent_dir, temp_name })
        else
            try std.fs.path.join(alloc, &.{ parent_dir, temp_name });
        defer alloc.free(temp_path);
        const file = std.Io.Dir.createFileAbsolute(io, temp_path, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return error.Failed,
        };
        file.writeStreamingAll(io, body) catch {
            file.close(io);
            return error.Failed;
        };
        file.sync(io) catch {
            file.close(io);
            return error.Failed;
        };
        file.close(io);
        std.Io.Dir.renameAbsolute(temp_path, path, io) catch {
            std.Io.Dir.cwd().deleteFile(io, temp_path) catch {};
            return error.Failed;
        };
        // Sync the directory so the rename itself is durable (best effort).
        if (std.fs.path.isAbsolute(parent_dir)) {
            if (std.Io.Dir.openFileAbsolute(io, parent_dir, .{})) |dir_file| {
                defer dir_file.close(io);
                dir_file.sync(io) catch {};
            } else |_| {}
        }
        return;
    }
    return error.Failed;
}

/// The cookies of a signed-in account, the http client that sends them,
/// and the file they are saved to. Port of `client::Authed`.
pub const Authed = struct {
    alloc: Allocator,
    io: std.Io,
    http: std.http.Client,
    store: *CookieStore,
    mutex: std.Io.Mutex = .init,
    file: ?[]u8 = null,

    fn authorization(self: *Authed, alloc: Allocator, origin: []const u8) ?[]u8 {
        const now: u64 = util.unixSeconds(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const sapisid = self.store.sapisid(@intCast(now)) orelse return null;
        const hash = sidHash(alloc, now, sapisid, origin) catch return null;
        defer alloc.free(hash);
        return std.fmt.allocPrint(alloc, "SAPISIDHASH {s}", .{hash}) catch null;
    }

    fn ingest(self: *Authed, response_headers: []const Header, url: []const u8) void {
        const uri = std.Uri.parse(url) catch return;
        var host_buf: [255]u8 = undefined;
        const host = (uri.getHost(&host_buf) catch return).bytes;
        const path = uriPath(&uri);
        const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
        var set_cookies: std.ArrayList([]const u8) = .empty;
        defer set_cookies.deinit(self.alloc);
        valuesInto(self.alloc, response_headers, "set-cookie", &set_cookies) catch return;
        if (set_cookies.items.len == 0) return;
        const now: i64 = @intCast(util.unixSeconds(self.io));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (set_cookies.items) |value| {
            self.store.insertRaw(value, host, path, https, now) catch {};
        }
    }

    fn hasSetCookie(response_headers: []const Header) bool {
        for (response_headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "set-cookie")) return true;
        }
        return false;
    }

    /// Serializes and replaces the cookie file under one lock. Port of
    /// `Authed::save`; failures are logged and leave cookies in memory.
    fn save(self: *Authed) void {
        const path = self.file orelse return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const value = self.store.toValue(sa) catch {
            std.log.warn("ytmusic: cannot encode the cookies", .{});
            return;
        };
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(sa);
        buf.print(sa, "{f}", .{std.json.fmt(value, .{})}) catch return;
        writePrivate(self.io, sa, path, buf.items) catch {
            std.log.warn("ytmusic: cannot save the cookies", .{});
        };
    }

    fn loadInto(self: *Authed, path: []const u8) void {
        const body = util.readFileAbsolute(self.io, self.alloc, path) orelse return;
        defer self.alloc.free(body);
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const doc = std.json.parseFromSlice(Value, sa, body, .{}) catch {
            std.log.warn("ytmusic: cannot read {s}", .{path});
            return;
        };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Clear existing (seeded) cookies, then load the file's.
        for (self.store.cookies.items) |*cookie| {
            self.alloc.free(cookie.name);
            self.alloc.free(cookie.value);
            self.alloc.free(cookie.domain);
            self.alloc.free(cookie.path);
        }
        self.store.cookies.clearRetainingCapacity();
        _ = self.store.fromValue(&doc.value);
    }
};

const Flags = struct {
    content_bound: bool,
    read: bool,
    at: std.Io.Timestamp,
};

const SolverSlot = enum { idle, starting, ready, unreadable };

/// The YouTube Music client. Port of `client::YtMusic`.
pub const YtMusic = struct {
    alloc: Allocator,
    io: std.Io,
    http: std.http.Client,
    decompress: [66000]u8 = undefined,

    visitor_mutex: std.Io.Mutex = .init,
    visitor_value: ?[]u8 = null,

    solver_mutex: std.Io.Mutex = .init,
    solver_cond: std.Io.Condition = .init,
    solver_state: SolverSlot = .idle,
    solver_ptr: ?*deobf.Solver = null,
    solver_unreadable: ?deobf.Unreadable = null,
    solver_at: std.Io.Timestamp = .{ .nanoseconds = 0 },
    player_cache: ?[]u8 = null,

    authed: ?*Authed = null,
    authuser: usize = 0,
    page_id: ?[]u8 = null,
    resolve_cache: dedup.ResolveCache,
    po_tokens: potoken.PoTokens,

    data_sync_mutex: std.Io.Mutex = .init,
    data_sync_done: bool = false,
    data_sync_value: ?[]u8 = null,

    flags_mutex: std.Io.Mutex = .init,
    flags_value: ?Flags = null,

    hl: []u8,
    gl: []u8,

    err_mutex: std.Io.Mutex = .init,
    err_value: ?[]u8 = null,

    /// Records the message behind the next failure (see lastError).
    pub fn setLastError(self: *YtMusic, comptime fmt: []const u8, args: anytype) void {
        self.setError(fmt, args);
    }

    fn setError(self: *YtMusic, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.alloc, fmt, args) catch return;
        self.err_mutex.lockUncancelable(self.io);
        defer self.err_mutex.unlock(self.io);
        if (self.err_value) |old| self.alloc.free(old);
        self.err_value = msg;
    }

    /// The message behind the last `error.Failed`/`error.NetworkBlocked`.
    pub fn lastError(self: *YtMusic) ?[]const u8 {
        self.err_mutex.lockUncancelable(self.io);
        defer self.err_mutex.unlock(self.io);
        return self.err_value;
    }

    fn baseInit(alloc: Allocator, io: std.Io) !*YtMusic {
        const self = try alloc.create(YtMusic);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .io = io,
            .http = .{ .allocator = alloc, .io = io },
            .resolve_cache = dedup.ResolveCache.memory(io, alloc),
            .po_tokens = potoken.PoTokens.init(io, alloc, null),
            .hl = try alloc.dupe(u8, "en"),
            .gl = try alloc.dupe(u8, "US"),
        };
        try util.installCaBundle(&self.http, alloc, io);
        return self;
    }

    /// Signs in with the value of a `Cookie` request header.
    pub fn withCookies(alloc: Allocator, io: std.Io, cookies: []const u8) !*YtMusic {
        const self = try baseInit(alloc, io);
        errdefer self.deinit();
        const authed = try alloc.create(Authed);
        errdefer alloc.destroy(authed);
        const store = try alloc.create(CookieStore);
        errdefer alloc.destroy(store);
        store.* = CookieStore.init(alloc);
        store.seed(cookies, @intCast(util.unixSeconds(io)));
        authed.* = .{
            .alloc = alloc,
            .io = io,
            .http = .{ .allocator = alloc, .io = io },
            .store = store,
        };
        try util.installCaBundle(&authed.http, alloc, io);
        self.authed = authed;
        return self;
    }

    pub fn anonymous(alloc: Allocator, io: std.Io) !*YtMusic {
        return baseInit(alloc, io);
    }

    pub fn deinit(self: *YtMusic) void {
        self.http.deinit();
        if (self.authed) |authed| {
            authed.http.deinit();
            authed.store.deinit();
            self.alloc.destroy(authed.store);
            if (authed.file) |f| self.alloc.free(f);
            self.alloc.destroy(authed);
        }
        if (self.visitor_value) |v| self.alloc.free(v);
        waitSolverSettled(self);
        self.solver_mutex.lockUncancelable(self.io);
        const solver_ptr = self.solver_ptr;
        self.solver_mutex.unlock(self.io);
        if (solver_ptr) |s| s.deinit();
        if (self.solver_unreadable) |u| {
            self.alloc.free(u.id);
            self.alloc.free(u.reason);
        }
        if (self.player_cache) |p| self.alloc.free(p);
        if (self.page_id) |p| self.alloc.free(p);
        self.resolve_cache.deinit();
        self.po_tokens.deinit();
        if (self.data_sync_value) |v| self.alloc.free(v);
        if (self.err_value) |v| self.alloc.free(v);
        self.alloc.free(self.hl);
        self.alloc.free(self.gl);
        const alloc = self.alloc;
        alloc.destroy(self);
    }

    pub fn asUser(self: *YtMusic, authuser: usize) *YtMusic {
        self.authuser = authuser;
        return self;
    }

    pub fn asPage(self: *YtMusic, page_id: []const u8) *YtMusic {
        if (self.page_id) |old| self.alloc.free(old);
        self.page_id = self.alloc.dupe(u8, page_id) catch null;
        return self;
    }

    pub fn cacheResolutions(self: *YtMusic, path: []const u8) *YtMusic {
        self.resolve_cache.deinit();
        self.resolve_cache = dedup.ResolveCache.disk(self.io, self.alloc, path);
        return self;
    }

    pub fn cachePlayer(self: *YtMusic, path: []const u8) *YtMusic {
        if (self.player_cache) |old| self.alloc.free(old);
        self.player_cache = self.alloc.dupe(u8, path) catch null;
        return self;
    }

    /// Mints proof-of-origin tokens through `minter` (see potoken.zig).
    pub fn mintPoTokens(self: *YtMusic, minter: potoken.Minter) *YtMusic {
        self.po_tokens.deinit();
        self.po_tokens = potoken.PoTokens.init(self.io, self.alloc, minter);
        return self;
    }

    /// Saves the signed-in cookies to `path`; an existing file replaces
    /// the pasted cookies. Does nothing for a guest.
    pub fn persistCookies(self: *YtMusic, path: []const u8) *YtMusic {
        const authed = self.authed orelse return self;
        authed.loadInto(path);
        if (authed.file) |old| self.alloc.free(old);
        authed.file = self.alloc.dupe(u8, path) catch null;
        return self;
    }

    pub fn isCookieAuth(self: *const YtMusic) bool {
        return self.authed != null;
    }

    pub fn isAuthenticated(self: *const YtMusic) bool {
        return self.authed != null;
    }

    /// The guest http client (Rust `client::client()`).
    pub fn httpClient(self: *YtMusic) *std.http.Client {
        return &self.http;
    }

    pub fn lang(self: *const YtMusic) []const u8 {
        return self.hl;
    }

    pub fn region(self: *const YtMusic) []const u8 {
        return self.gl;
    }
};

/// Scanners for the three regex-lite patterns in client.rs (PORTING.md
/// regex list 1-3). Each returns a slice into `body` or null.

/// `"(Cg[A-Za-z0-9%_+=-]{20,})"` — a quoted visitor token.
pub fn scanVisitorToken(body: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, body, i, '"')) |q| {
        const start = q + 1;
        if (start + 2 > body.len or body[start] != 'C' or body[start + 1] != 'g') {
            i = q + 1;
            continue;
        }
        var end = start + 2;
        while (end < body.len and isVisitorChar(body[end])) end += 1;
        if (end - start >= 22 and end < body.len and body[end] == '"') {
            return body[start..end];
        }
        i = q + 1;
    }
    return null;
}

fn isVisitorChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '%' or c == '_' or c == '+' or c == '=' or c == '-';
}

/// Skips whitespace, one `:`, whitespace. Returns index past the colon
/// (and following whitespace) or null.
pub fn skipColonValue(body: []const u8, at: usize) ?usize {
    var i = at;
    while (i < body.len and (body[i] == ' ' or body[i] == '\t' or body[i] == '\n' or body[i] == '\r')) i += 1;
    if (i >= body.len or body[i] != ':') return null;
    i += 1;
    while (i < body.len and (body[i] == ' ' or body[i] == '\t' or body[i] == '\n' or body[i] == '\r')) i += 1;
    return i;
}

/// `"DATASYNC_ID"\s*:\s*"([^"]+)"` (regex list 2).
pub fn scanDataSyncId(body: []const u8) ?[]const u8 {
    const key = "\"DATASYNC_ID\"";
    const at = std.mem.indexOf(u8, body, key) orelse return null;
    var i = skipColonValue(body, at + key.len) orelse return null;
    if (i >= body.len or body[i] != '"') return null;
    i += 1;
    const end = std.mem.indexOfScalarPos(u8, body, i, '"') orelse return null;
    if (end == i) return null;
    return body[i..end];
}

/// Whether a player configuration on `page` turns the content binding
/// experiment on (regex list 3). Port of `client::content_bound`.
pub fn contentBoundIn(alloc: Allocator, page: []const u8) bool {
    const marker = "\"WEB_PLAYER_CONTEXT_CONFIGS\"";
    const at = std.mem.indexOf(u8, page, marker) orelse return false;
    const configs = page[at..];
    const key = "\"serializedExperimentFlags\"";
    var search_from: usize = 0;
    while (std.mem.indexOfPos(u8, configs, search_from, key)) |found| {
        var i = skipColonValue(configs, found + key.len) orelse break;
        if (i >= configs.len or configs[i] != '"') {
            search_from = found + key.len;
            continue;
        }
        i += 1;
        const capture_start = i;
        var escaped = false;
        var closed = false;
        while (i < configs.len) {
            const c = configs[i];
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                closed = true;
                break;
            }
            i += 1;
        }
        if (!closed) break;
        const raw = configs[capture_start..i];
        search_from = i + 1;
        const quoted = std.fmt.allocPrint(alloc, "\"{s}\"", .{raw}) catch continue;
        defer alloc.free(quoted);
        const parsed_flags = std.json.parseFromSlice([]const u8, alloc, quoted, .{}) catch continue;
        const flags = parsed_flags.value;
        defer alloc.free(flags);
        var last_value: ?[]const u8 = null;
        var pairs = std.mem.splitScalar(u8, flags, '&');
        while (pairs.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            if (std.mem.eql(u8, pair[0..eq], CONTENT_BINDING)) last_value = pair[eq + 1 ..];
        }
        if (last_value) |value| {
            if (std.mem.eql(u8, value, "true")) return true;
        }
    }
    return false;
}


/// Port of `YtMusic::execute`.
pub fn execute(self: *YtMusic, alloc: Allocator, endpoint: []const u8, client: Client, payload: Value) Error!Value {
    return executeWith(self, alloc, endpoint, client, payload, true);
}

/// Port of `YtMusic::execute_with`.
pub fn executeWith(self: *YtMusic, alloc: Allocator, endpoint: []const u8, client: Client, payload: Value, use_auth: bool) Error!Value {
    return executeVisiting(self, alloc, endpoint, client, payload, use_auth, null);
}

fn isSuccess(status: std.http.Status) bool {
    return status.class() == .success;
}

/// Port of `YtMusic::execute_visiting`. `payload` must be an object
/// Value; its map backing is mutated (context inserted), as in Rust.
pub fn executeVisiting(self: *YtMusic, alloc: Allocator, endpoint: []const u8, client: Client, payload: Value, use_auth: bool, guest: ?[]const u8) Error!Value {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const sa = scratch.allocator();

    const authed: ?*Authed = if (use_auth) self.authed else null;
    const visitor_str: []const u8 = if (authed != null) "" else if (guest) |g| g else try visitor(self, sa);

    if (payload != .object) {
        self.setError("payload must be an object", .{});
        return error.Failed;
    }
    var obj = payload.object;
    const ctx = try client.context(sa, visitor_str, self.hl, self.gl);
    try obj.put(alloc, "context", ctx);
    if (client == .music) try obj.put(alloc, "isAudioOnly", .{ .bool = true });

    const base = if (client == .music) MUSIC_API_BASE else API_BASE;
    const origin = if (client == .music) "https://music.youtube.com" else "https://www.youtube.com";
    const url = try std.fmt.allocPrint(sa, "{s}{s}?prettyPrint=false&alt=json", .{ base, endpoint });

    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(sa);
    const add = struct {
        fn add(list: *std.ArrayList(std.http.Header), alloc_: Allocator, name: []const u8, value: []const u8) Allocator.Error!void {
            try list.append(alloc_, .{ .name = name, .value = value });
        }
    }.add;
    try add(&headers, sa, "Accept", "*/*");
    try add(&headers, sa, "Accept-Language", "*");
    try add(&headers, sa, "Content-Type", "application/json");
    try add(&headers, sa, "Origin", origin);
    try add(&headers, sa, "User-Agent", client.userAgent());
    try add(&headers, sa, "X-Youtube-Client-Name", try std.fmt.allocPrint(sa, "{d}", .{client.id()}));
    try add(&headers, sa, "X-Youtube-Client-Version", client.version());

    if (authed) |a| {
        const authorization = a.authorization(sa, origin) orelse {
            self.setError("cookies have no SAPISID", .{});
            return error.Failed;
        };
        try add(&headers, sa, "Authorization", authorization);
        try add(&headers, sa, "X-Origin", origin);
        try add(&headers, sa, "X-Goog-AuthUser", try std.fmt.allocPrint(sa, "{d}", .{self.authuser}));
        if (self.page_id) |page| try add(&headers, sa, "X-Goog-PageId", page);
        const cookie_header = blk: {
            a.mutex.lockUncancelable(self.io);
            defer a.mutex.unlock(self.io);
            break :blk try a.store.cookieHeaderFor(sa, url, @intCast(util.unixSeconds(self.io)));
        };
        if (cookie_header.len > 0) try add(&headers, sa, "Cookie", cookie_header);
    } else {
        try add(&headers, sa, "X-Goog-Visitor-Id", visitor_str);
    }

    var body_buf: std.ArrayList(u8) = .empty;
    defer body_buf.deinit(sa);
    try body_buf.print(sa, "{f}", .{std.json.fmt(Value{ .object = obj }, .{})});

    const http_client: *std.http.Client = if (authed) |a| &a.http else &self.http;
    var response = doRequest(sa, http_client, .POST, url, headers.items, body_buf.items) catch |err| {
        if (err == error.Failed) self.setError("cannot reach {s}", .{endpoint});
        return err;
    };
    defer freeResponse(sa, &response);

    if (authed) |a| {
        if (Authed.hasSetCookie(response.headers)) {
            a.ingest(response.headers, url);
            a.save();
        }
    }
    std.log.debug("{s} via {s}: {d}, {d} bytes", .{ endpoint, client.name(), @intFromEnum(response.status), response.body.len });

    const parsed = std.json.parseFromSlice(Value, alloc, response.body, .{}) catch {
        const text = response.body;
        for (SORRY) |mark| {
            if (std.mem.indexOf(u8, text, mark) != null) {
                self.setError("{s} answered {d} with google's sorry page", .{ endpoint, @intFromEnum(response.status) });
                std.log.warn("{s} answered {d} with google's sorry page", .{ endpoint, @intFromEnum(response.status) });
                return error.NetworkBlocked;
            }
        }
        std.log.warn("{s} non-json body: {s}", .{ endpoint, text[0..@min(text.len, 600)] });
        self.setError("{s} returned non-json response with status {d}", .{ endpoint, @intFromEnum(response.status) });
        return error.Failed;
    };
    if (nav.objGet(&parsed.value, "error")) |error_value| {
        const message = nav.strField(error_value, "message") orelse "unknown error";
        std.log.warn("{s} error body: {f}", .{ endpoint, std.json.fmt(error_value.*, .{}) });
        self.setError("{s} failed ({d}): {s}", .{ endpoint, @intFromEnum(response.status), message });
        return error.Failed;
    }
    if (!isSuccess(response.status)) {
        self.setError("{s} failed with status {d}", .{ endpoint, @intFromEnum(response.status) });
        return error.Failed;
    }
    return parsed.value;
}

/// Headers of the YouTube Music page (Origin/Referer/client/auth), as
/// `as_music_page` builds them. Caller owns strings via `alloc`.
fn musicPageHeaders(self: *YtMusic, alloc: Allocator, authed: *Authed, url: []const u8, out: *std.ArrayList(std.http.Header)) Error!void {
    const origin = "https://music.youtube.com";
    const authorization = authed.authorization(alloc, origin) orelse {
        self.setError("cookies have no SAPISID", .{});
        return error.Failed;
    };
    try out.append(alloc, .{ .name = "Origin", .value = origin });
    try out.append(alloc, .{ .name = "X-Origin", .value = origin });
    try out.append(alloc, .{ .name = "Referer", .value = MUSIC_URL });
    try out.append(alloc, .{ .name = "User-Agent", .value = Client.music.userAgent() });
    try out.append(alloc, .{ .name = "X-Youtube-Client-Name", .value = try std.fmt.allocPrint(alloc, "{d}", .{Client.music.id()}) });
    try out.append(alloc, .{ .name = "X-Youtube-Client-Version", .value = Client.music.version() });
    try out.append(alloc, .{ .name = "Authorization", .value = authorization });
    try out.append(alloc, .{ .name = "X-Goog-AuthUser", .value = try std.fmt.allocPrint(alloc, "{d}", .{self.authuser}) });
    if (self.page_id) |page| try out.append(alloc, .{ .name = "X-Goog-PageId", .value = page });
    authed.mutex.lockUncancelable(self.io);
    defer authed.mutex.unlock(self.io);
    const cookie_header = try authed.store.cookieHeaderFor(alloc, url, @intCast(util.unixSeconds(self.io)));
    if (cookie_header.len > 0) try out.append(alloc, .{ .name = "Cookie", .value = cookie_header });
}

/// Port of `YtMusic::ping`.
pub fn ping(self: *YtMusic, alloc: Allocator, url: []const u8) Error!void {
    const authed = self.authed orelse {
        self.setError("the session is not signed in", .{});
        return error.Failed;
    };
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(sa);
    try musicPageHeaders(self, sa, authed, url, &headers);
    var response = doRequest(sa, &authed.http, .GET, url, headers.items, null) catch {
        self.setError("cannot reach the tracking url", .{});
        return error.Failed;
    };
    defer freeResponse(sa, &response);
    if (Authed.hasSetCookie(response.headers)) {
        authed.ingest(response.headers, url);
        authed.save();
    }
    if (!isSuccess(response.status)) {
        self.setError("the tracking url answered {d}", .{@intFromEnum(response.status)});
        return error.Failed;
    }
}

/// Port of `YtMusic::upload_playlist_image`.
pub fn uploadPlaylistImage(self: *YtMusic, alloc: Allocator, image: []const u8) Error![]u8 {
    const authed = self.authed orelse {
        self.setError("uploading a thumbnail needs a signed-in account", .{});
        return error.Failed;
    };
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const sa = scratch.allocator();

    var start_headers: std.ArrayList(std.http.Header) = .empty;
    defer start_headers.deinit(sa);
    try musicPageHeaders(self, sa, authed, THUMBNAIL_UPLOAD, &start_headers);
    try start_headers.append(sa, .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded;charset=utf-8" });
    try start_headers.append(sa, .{ .name = "Content-Length", .value = "0" });
    try start_headers.append(sa, .{ .name = "X-Goog-Upload-Command", .value = "start" });
    try start_headers.append(sa, .{ .name = "X-Goog-Upload-Protocol", .value = "resumable" });
    try start_headers.append(sa, .{ .name = "X-Goog-Upload-Header-Content-Length", .value = try std.fmt.allocPrint(sa, "{d}", .{image.len}) });

    var started = doRequest(sa, &authed.http, .POST, THUMBNAIL_UPLOAD, start_headers.items, &.{}) catch {
        self.setError("cannot start the thumbnail upload", .{});
        return error.Failed;
    };
    defer freeResponse(sa, &started);
    if (!isSuccess(started.status)) {
        self.setError("starting the thumbnail upload failed with status {d}", .{@intFromEnum(started.status)});
        return error.Failed;
    }
    var target_buf: std.ArrayList(u8) = .empty;
    defer target_buf.deinit(sa);
    var upload_url: ?[]const u8 = null;
    for (started.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "X-Goog-Upload-URL")) {
            upload_url = h.value;
            break;
        }
    }
    if (upload_url == null) {
        var upload_id: ?[]const u8 = null;
        for (started.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "X-GUploader-UploadID")) {
                upload_id = h.value;
                break;
            }
        }
        const id = upload_id orelse {
            self.setError("the upload names no target", .{});
            return error.Failed;
        };
        try target_buf.print(sa, "{s}?upload_id={s}&upload_protocol=resumable", .{ THUMBNAIL_UPLOAD, id });
        upload_url = target_buf.items;
    }
    const target = upload_url.?;

    var send_headers: std.ArrayList(std.http.Header) = .empty;
    defer send_headers.deinit(sa);
    try musicPageHeaders(self, sa, authed, target, &send_headers);
    try send_headers.append(sa, .{ .name = "X-Goog-Upload-Command", .value = "upload, finalize" });
    try send_headers.append(sa, .{ .name = "X-Goog-Upload-Offset", .value = "0" });

    var sent = doRequest(sa, &authed.http, .POST, target, send_headers.items, image) catch {
        self.setError("cannot send the thumbnail", .{});
        return error.Failed;
    };
    defer freeResponse(sa, &sent);
    if (Authed.hasSetCookie(sent.headers)) {
        authed.ingest(sent.headers, target);
        authed.save();
    }
    if (!isSuccess(sent.status)) {
        self.setError("the thumbnail upload failed with status {d}", .{@intFromEnum(sent.status)});
        return error.Failed;
    }
    var parse_arena = std.heap.ArenaAllocator.init(alloc);
    defer parse_arena.deinit();
    const reply = std.json.parseFromSlice(Value, parse_arena.allocator(), sent.body, .{}) catch {
        self.setError("the thumbnail upload answered no json", .{});
        return error.Failed;
    };
    const blob = nav.strField(&reply, "encryptedBlobId") orelse {
        self.setError("the thumbnail upload answered no blob id", .{});
        return error.Failed;
    };
    return alloc.dupe(u8, blob);
}

/// Port of `YtMusic::rotate_cookies`.
pub fn rotateCookies(self: *YtMusic, alloc: Allocator) Error!void {
    const authed = self.authed orelse {
        self.setError("the session is not signed in", .{});
        return error.Failed;
    };
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(sa);
    try headers.append(sa, .{ .name = "Content-Type", .value = "application/json" });
    try headers.append(sa, .{ .name = "Origin", .value = ROTATE_ORIGIN });
    try headers.append(sa, .{ .name = "User-Agent", .value = Client.music.userAgent() });
    authed.mutex.lockUncancelable(self.io);
    const cookie_header = try authed.store.cookieHeaderFor(sa, ROTATE_URL, @intCast(util.unixSeconds(self.io)));
    authed.mutex.unlock(self.io);
    if (cookie_header.len > 0) try headers.append(sa, .{ .name = "Cookie", .value = cookie_header });

    var response = doRequest(sa, &authed.http, .POST, ROTATE_URL, headers.items, ROTATE_BODY) catch {
        self.setError("cannot reach the cookie rotation endpoint", .{});
        return error.Failed;
    };
    defer freeResponse(sa, &response);
    var set_cookies: std.ArrayList([]const u8) = .empty;
    defer set_cookies.deinit(sa);
    valuesInto(sa, response.headers, "set-cookie", &set_cookies) catch {};
    std.log.debug("ytmusic: RotateCookies: {d}, {d} cookies set", .{ @intFromEnum(response.status), set_cookies.items.len });
    if (set_cookies.items.len > 0) {
        authed.ingest(response.headers, ROTATE_URL);
        authed.save();
    }
    if (!isSuccess(response.status)) {
        self.setError("cookie rotation failed with status {d}", .{@intFromEnum(response.status)});
        return error.Failed;
    }
}

/// The guest http client's `HttpGet` adapter for deobf's downloads.
fn guestGet(ptr: *anyopaque, alloc: Allocator, url: []const u8) Allocator.Error!?[]u8 {
    const self: *YtMusic = @ptrCast(@alignCast(ptr));
    var response = doRequest(alloc, &self.http, .GET, url, &.{}, null) catch return null;
    defer freeResponse(alloc, &response);
    if (!isSuccess(response.status)) return null;
    const duped = try alloc.dupe(u8, response.body);
    return duped;
}

pub fn httpGet(self: *YtMusic) deobf.HttpGet {
    return .{ .ptr = self, .getFn = guestGet };
}

/// Fetches and caches the `visitorData` a signed-out client sends.
/// Port of `YtMusic::visitor` (returns an owned copy allocated with `alloc`).
pub fn visitor(self: *YtMusic, alloc: Allocator) Error![]u8 {
    self.visitor_mutex.lockUncancelable(self.io);
    if (self.visitor_value) |held| {
        const copy = alloc.dupe(u8, held) catch {
            self.visitor_mutex.unlock(self.io);
            return error.OutOfMemory;
        };
        self.visitor_mutex.unlock(self.io);
        return copy;
    }
    self.visitor_mutex.unlock(self.io);

    const issued = fetchVisitor(self);
    if (issued.len == 0) return alloc.dupe(u8, "");
    self.visitor_mutex.lockUncancelable(self.io);
    defer self.visitor_mutex.unlock(self.io);
    if (self.visitor_value) |held| {
        self.alloc.free(issued);
        return alloc.dupe(u8, held);
    }
    self.visitor_value = issued;
    return alloc.dupe(u8, issued);
}

fn fetchVisitor(self: *YtMusic) []u8 {
    const headers = [_]std.http.Header{.{ .name = "User-Agent", .value = Client.vision_os.userAgent() }};
    var response = doRequest(self.alloc, &self.http, .GET, VISITOR_URL, &headers, null) catch {
        std.log.warn("ytmusic: cannot fetch a visitor id, using an empty one", .{});
        return self.alloc.dupe(u8, "") catch @as([]u8, &.{});
    };
    defer freeResponse(self.alloc, &response);
    if (scanVisitorToken(response.body)) |token| {
        std.log.debug("ytmusic: visitor id {s}", .{token});
        return self.alloc.dupe(u8, token) catch @as([]u8, &.{});
    }
    std.log.warn("ytmusic: no visitor id in {s}", .{VISITOR_URL});
    return self.alloc.dupe(u8, "") catch @as([]u8, &.{});
}

/// Uses `issued` as the visitor id instead of fetching one. Port of
/// `YtMusic::adopt_visitor`.
pub fn adoptVisitor(self: *YtMusic, issued: []const u8) void {
    const duped = self.alloc.dupe(u8, issued) catch return;
    self.visitor_mutex.lockUncancelable(self.io);
    defer self.visitor_mutex.unlock(self.io);
    if (self.visitor_value) |old| self.alloc.free(old);
    self.visitor_value = duped;
}

fn flagsFresh(self: *YtMusic, now: std.Io.Timestamp) ?bool {
    if (self.flags_value) |flags| {
        const age = now.nanoseconds - flags.at.nanoseconds;
        if (flags.read and age < FLAGS_KEEP_NS) return flags.content_bound;
        if (!flags.read and age < FLAGS_RETRY_NS) return false;
    }
    return null;
}

/// Whether stream tokens are bound to the video. Port of
/// `YtMusic::content_bound`.
fn contentBound(self: *YtMusic, alloc: Allocator) bool {
    {
        self.flags_mutex.lockUncancelable(self.io);
        defer self.flags_mutex.unlock(self.io);
        if (flagsFresh(self, util.monotonicNow(self.io))) |bound| return bound;
    }
    const http_client: *std.http.Client = if (self.authed) |a| &a.http else &self.http;
    const headers = [_]std.http.Header{
        .{ .name = "User-Agent", .value = Client.music.userAgent() },
        .{ .name = "Accept-Language", .value = "en-US,en;q=0.9" },
    };
    var response = doRequest(alloc, http_client, .GET, MUSIC_URL, &headers, null) catch |err| {
        std.log.warn("ytmusic: cannot read {s}: {s}", .{ MUSIC_URL, @errorName(err) });
        storeFlags(self, .{ .content_bound = false, .read = false, .at = util.monotonicNow(self.io) });
        return false;
    };
    defer freeResponse(alloc, &response);
    if (!isSuccess(response.status)) {
        std.log.warn("ytmusic: {s} answered {d}", .{ MUSIC_URL, @intFromEnum(response.status) });
        storeFlags(self, .{ .content_bound = false, .read = false, .at = util.monotonicNow(self.io) });
        return false;
    }
    const bound = contentBoundIn(alloc, response.body);
    std.log.debug("ytmusic: stream tokens are {s} to the video", .{if (bound) "bound" else "not bound"});
    storeFlags(self, .{ .content_bound = bound, .read = true, .at = util.monotonicNow(self.io) });
    return bound;
}

fn storeFlags(self: *YtMusic, flags: Flags) void {
    self.flags_mutex.lockUncancelable(self.io);
    defer self.flags_mutex.unlock(self.io);
    self.flags_value = flags;
}

/// The signed-in account's data sync id. Port of `YtMusic::data_sync_id`.
fn dataSyncId(self: *YtMusic, alloc: Allocator) ?[]u8 {
    {
        self.data_sync_mutex.lockUncancelable(self.io);
        defer self.data_sync_mutex.unlock(self.io);
        if (self.data_sync_done) {
            if (self.data_sync_value) |held| return alloc.dupe(u8, held) catch null;
            return null;
        }
    }
    const authed = self.authed orelse return null;
    const headers = [_]std.http.Header{
        .{ .name = "User-Agent", .value = Client.music.userAgent() },
        .{ .name = "Accept-Language", .value = "en-US,en;q=0.9" },
    };
    var response = doRequest(alloc, &authed.http, .GET, HOME_URL, &headers, null) catch {
        markDataSyncDone(self, null);
        return null;
    };
    defer freeResponse(alloc, &response);
    var found: ?[]u8 = null;
    if (isSuccess(response.status)) {
        if (scanDataSyncId(response.body)) |id| {
            found = alloc.dupe(u8, id) catch null;
            if (found) |held| std.log.debug("ytmusic: data sync id {s}", .{held});
        }
    }
    markDataSyncDone(self, found);
    if (found) |held| {
        const copy = alloc.dupe(u8, held) catch return held;
        alloc.free(held);
        return copy;
    }
    return null;
}

fn markDataSyncDone(self: *YtMusic, value: ?[]u8) void {
    self.data_sync_mutex.lockUncancelable(self.io);
    defer self.data_sync_mutex.unlock(self.io);
    self.data_sync_done = true;
    self.data_sync_value = value;
}

/// The binding a stream token is minted for: the account's data sync id
/// when signed in, the visitor id when not. Port of `session_binding`.
pub fn sessionBinding(self: *YtMusic, alloc: Allocator) Error!?[]u8 {
    if (self.authed != null) {
        if (dataSyncId(self, alloc)) |held| return held;
        return null;
    }
    const held = try visitor(self, alloc);
    if (held.len == 0) {
        alloc.free(held);
        return null;
    }
    return held;
}

/// The binding for one video's stream: the video id when tokens are
/// content-bound, else the session binding. Port of `stream_binding`.
pub fn streamBinding(self: *YtMusic, alloc: Allocator, video_id: []const u8) Error!?[]u8 {
    if (contentBound(self, alloc)) {
        const duped = try alloc.dupe(u8, video_id);
        return duped;
    }
    return sessionBinding(self, alloc);
}

fn solverDetailString(self: *YtMusic, detail: *const deobf.Unreadable) void {
    self.setError("player {s} cannot be read: {s}", .{ detail.id, detail.reason });
}

/// Starts the solver in a detached thread when the slot is idle. The
/// thread settles the slot (ready or unreadable) and broadcasts.
fn kickSolverStart(self: *YtMusic) void {
    self.solver_mutex.lockUncancelable(self.io);
    if (self.solver_state != .idle) {
        self.solver_mutex.unlock(self.io);
        return;
    }
    self.solver_state = .starting;
    self.solver_mutex.unlock(self.io);
    if (!util.supports_threads) {
        // Single-threaded target: run the start inline; it settles the slot.
        runSolverStart(self);
        return;
    }
    const thread = std.Thread.spawn(.{ .stack_size = 64 * 1024 * 1024 }, runSolverStart, .{self}) catch {
        self.solver_mutex.lockUncancelable(self.io);
        self.solver_state = .idle;
        self.solver_cond.broadcast(self.io);
        self.solver_mutex.unlock(self.io);
        return;
    };
    thread.detach();
}

fn runSolverStart(self: *YtMusic) void {
    const alloc = self.alloc;
    var known_copy: ?deobf.Unreadable = null;
    self.solver_mutex.lockUncancelable(self.io);
    if (self.solver_unreadable) |d| known_copy = d;
    self.solver_mutex.unlock(self.io);

    var detail: ?deobf.Unreadable = null;
    const http = httpGet(self);
    const script = deobf.fetch(self.io, alloc, &http, self.player_cache, if (known_copy) |*k| k else null, &detail) catch |err| {
        reportFailure("solver_fetch", err);
        settleSolver(self, null, if (err == error.Unreadable) detail else null);
        return;
    };
    const started_solver = deobf.Solver.start(alloc, self.io, script, self.player_cache, &detail) catch |err| {
        alloc.free(script.id);
        alloc.free(script.code);
        reportFailure("solver_start", err);
        settleSolver(self, null, if (err == error.Unreadable) detail else null);
        return;
    };
    alloc.free(script.id);
    alloc.free(script.code);
    settleSolver(self, started_solver, null);
}

fn settleSolver(self: *YtMusic, started: ?*deobf.Solver, detail: ?deobf.Unreadable) void {
    self.solver_mutex.lockUncancelable(self.io);
    defer self.solver_mutex.unlock(self.io);
    if (started) |s| {
        self.solver_ptr = s;
        self.solver_state = .ready;
    } else if (detail) |d| {
        if (self.solver_unreadable) |old| {
            self.alloc.free(old.id);
            self.alloc.free(old.reason);
        }
        self.solver_unreadable = d;
        self.solver_at = util.monotonicNow(self.io);
        self.solver_state = .unreadable;
    } else {
        self.solver_state = .idle;
    }
    self.solver_cond.broadcast(self.io);
}

fn solverUnreadableFresh(self: *YtMusic) ?deobf.Unreadable {
    if (self.solver_state != .unreadable) return null;
    const age = util.monotonicNow(self.io).nanoseconds - self.solver_at.nanoseconds;
    if (age >= PLAYER_RECHECK_NS) return null;
    return self.solver_unreadable;
}

/// The deobfuscator, starting it when needed and waiting for it to be
/// ready. Port of `YtMusic::solver`.
pub fn solver(self: *YtMusic) Error!*deobf.Solver {
    self.solver_mutex.lockUncancelable(self.io);
    while (true) {
        switch (self.solver_state) {
            .ready => {
                const held = self.solver_ptr.?;
                self.solver_mutex.unlock(self.io);
                return held;
            },
            .starting => {
                self.solver_cond.waitUncancelable(self.io, &self.solver_mutex);
            },
            else => break,
        }
    }
    if (solverUnreadableFresh(self)) |detail| {
        self.solver_mutex.unlock(self.io);
        solverDetailString(self, &detail);
        return error.Failed;
    }
    self.solver_mutex.unlock(self.io);
    kickSolverStart(self);
    self.solver_mutex.lockUncancelable(self.io);
    while (self.solver_state == .starting) {
        self.solver_cond.waitUncancelable(self.io, &self.solver_mutex);
    }
    const state = self.solver_state;
    const held_ptr = self.solver_ptr;
    const detail = self.solver_unreadable;
    self.solver_mutex.unlock(self.io);
    return switch (state) {
        .ready => held_ptr.?,
        .unreadable => blk: {
            if (detail) |d| solverDetailString(self, &d);
            break :blk error.Failed;
        },
        else => blk: {
            self.setError("the deobfuscator is gone", .{});
            break :blk error.Failed;
        },
    };
}

/// The deobfuscator when it is ready within SOLVER_WAIT, starting it in
/// the background otherwise. Port of `YtMusic::solver_soon`.
pub fn solverSoon(self: *YtMusic) Error!*deobf.Solver {
    self.solver_mutex.lockUncancelable(self.io);
    if (self.solver_state == .ready) {
        const held = self.solver_ptr.?;
        self.solver_mutex.unlock(self.io);
        return held;
    }
    if (solverUnreadableFresh(self)) |detail| {
        self.solver_mutex.unlock(self.io);
        solverDetailString(self, &detail);
        return error.Failed;
    }
    self.solver_mutex.unlock(self.io);
    kickSolverStart(self);
    const deadline = util.monotonicNow(self.io).nanoseconds + SOLVER_WAIT_NS;
    while (util.monotonicNow(self.io).nanoseconds < deadline) {
        self.solver_mutex.lockUncancelable(self.io);
        const state = self.solver_state;
        const held_ptr = self.solver_ptr;
        const detail = self.solver_unreadable;
        self.solver_mutex.unlock(self.io);
        switch (state) {
            .ready => return held_ptr.?,
            .unreadable => {
                if (detail) |d| solverDetailString(self, &d);
                return error.Failed;
            },
            else => {},
        }
        std.Io.sleep(self.io, .fromMilliseconds(5), .awake) catch {};
    }
    self.solver_mutex.lockUncancelable(self.io);
    const state = self.solver_state;
    const held_ptr = self.solver_ptr;
    self.solver_mutex.unlock(self.io);
    if (state == .ready) return held_ptr.?;
    self.setError("the deobfuscator is still starting", .{});
    return error.Failed;
}

/// Waits for a running solver start to settle (deinit safety).
fn waitSolverSettled(self: *YtMusic) void {
    self.solver_mutex.lockUncancelable(self.io);
    defer self.solver_mutex.unlock(self.io);
    while (self.solver_state == .starting) {
        self.solver_cond.waitUncancelable(self.io, &self.solver_mutex);
    }
}

test "seed parses a pasted cookie header" {
    const alloc = std.testing.allocator;
    var store = CookieStore.init(alloc);
    defer store.deinit();
    store.seed("SAPISID=secret123; SID=abc", 1000);
    try std.testing.expectEqualStrings("secret123", store.sapisid(1000).?);
    const header = try store.cookieHeaderFor(alloc, "https://music.youtube.com/", 1000);
    defer alloc.free(header);
    try std.testing.expect(std.mem.indexOf(u8, header, "SAPISID=secret123") != null);
    try std.testing.expect(std.mem.indexOf(u8, header, "SID=abc") != null);
}

test "host only cookie is seeded for __Host- names" {
    const alloc = std.testing.allocator;
    var store = CookieStore.init(alloc);
    defer store.deinit();
    store.seed("__Host-PSID=xyz", 1000);
    try std.testing.expectEqual(@as(usize, 1), store.cookies.items.len);
    try std.testing.expect(store.cookies.items[0].host_only);
    try std.testing.expectEqualStrings("music.youtube.com", store.cookies.items[0].domain);
}

test "sapisid prefers SAPISID over the 3P cookie" {
    const alloc = std.testing.allocator;
    var store = CookieStore.init(alloc);
    defer store.deinit();
    store.seed("__Secure-3PAPISID=three; SAPISID=one", 1000);
    try std.testing.expectEqualStrings("one", store.sapisid(1000).?);
}

test "expired cookies do not match" {
    const alloc = std.testing.allocator;
    var store = CookieStore.init(alloc);
    defer store.deinit();
    try store.insertRaw("A=1; Domain=youtube.com; Path=/; Secure; Max-Age=10", "www.youtube.com", "/", true, 1000);
    const early = try store.cookieHeaderFor(alloc, "https://music.youtube.com/", 1005);
    defer alloc.free(early);
    try std.testing.expect(std.mem.indexOf(u8, early, "A=1") != null);
    const late = try store.cookieHeaderFor(alloc, "https://music.youtube.com/", 5000);
    defer alloc.free(late);
    try std.testing.expect(late.len == 0);
}

test "max-age zero deletes the cookie" {
    const alloc = std.testing.allocator;
    var store = CookieStore.init(alloc);
    defer store.deinit();
    store.seed("SID=abc", 1000);
    try store.insertRaw("SID=; Domain=youtube.com; Path=/; Secure; Max-Age=0", "music.youtube.com", "/", true, 1001);
    const header = try store.cookieHeaderFor(alloc, "https://music.youtube.com/", 1001);
    defer alloc.free(header);
    try std.testing.expect(header.len == 0);
}

test "sid hash format" {
    const alloc = std.testing.allocator;
    const hash = try sidHash(alloc, 123, "secret", "https://music.youtube.com");
    defer alloc.free(hash);
    try std.testing.expect(std.mem.startsWith(u8, hash, "123_"));
    try std.testing.expectEqual(@as(usize, 44), hash.len);
    const again = try sidHash(alloc, 123, "secret", "https://music.youtube.com");
    defer alloc.free(again);
    try std.testing.expectEqualStrings(hash, again);
}

test "scans visitor token" {
    try std.testing.expectEqualStrings("CgZ0ZXN0dG9rZW4td2l0aC1jaGFycw", scanVisitorToken("x \"CgZ0ZXN0dG9rZW4td2l0aC1jaGFycw\" y").?);
    try std.testing.expect(scanVisitorToken("no token here") == null);
    try std.testing.expect(scanVisitorToken("\"Cgshort\"") == null);
}

test "scans data sync id" {
    try std.testing.expectEqualStrings("abc123", scanDataSyncId("{\"DATASYNC_ID\":\"abc123\"}").?);
    try std.testing.expect(scanDataSyncId("{}") == null);
}

test "content bound in player configs" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const page = "\"WEB_PLAYER_CONTEXT_CONFIGS\":[{\"serializedExperimentFlags\":\"a=1&html5_generate_content_po_token=true&html5_generate_content_po_token=false\"}]";
    try std.testing.expect(!contentBoundIn(a, page));
    const page2 = "\"WEB_PLAYER_CONTEXT_CONFIGS\":[{\"serializedExperimentFlags\":\"html5_generate_content_po_token=true\"}]";
    try std.testing.expect(contentBoundIn(a, page2));
    try std.testing.expect(!contentBoundIn(a, "nothing here"));
}

test "cookie json round trip and private write" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try std.process.currentPathAlloc(io, a);
    const path = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "client-test", "cookies.json" });
    try writePrivate(io, a, path, "{\"hello\":\"world\"}");
    const body = util.readFileAbsolute(io, a, path).?;
    try std.testing.expectEqualStrings("{\"hello\":\"world\"}", body);

    var store = CookieStore.init(alloc);
    defer store.deinit();
    store.seed("SAPISID=zzz; SID=qqq", 2000);
    const value = try store.toValue(a);
    var restored = CookieStore.init(alloc);
    defer restored.deinit();
    try std.testing.expect(restored.fromValue(&value));
    try std.testing.expectEqualStrings("zzz", restored.sapisid(2000).?);
}

test "anonymous client defaults" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    const api = try YtMusic.anonymous(alloc, io);
    defer api.deinit();
    try std.testing.expect(!api.isAuthenticated());
    try std.testing.expectEqualStrings("en", api.lang());
    try std.testing.expectEqualStrings("US", api.region());
    try std.testing.expectEqual(@as(usize, 0), api.authuser);
    const user = api.asUser(2);
    try std.testing.expectEqual(@as(usize, 2), user.authuser);
}

test "persistCookies honors an explicit path" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const alloc = std.testing.allocator;
    const cwd = try std.process.currentPathAlloc(io, alloc);
    defer alloc.free(cwd);
    const path = try std.fs.path.join(alloc, &.{ cwd, ".zig-cache", "cookie-test", "cookies.json" });
    defer alloc.free(path);

    const first = try YtMusic.withCookies(alloc, io, "SAPISID=firstvalue");
    _ = first.persistCookies(path);
    first.authed.?.save();
    first.deinit();

    // The file's cookies replace the pasted ones (mobile apps pass an
    // explicit sandbox path; there is no home-dir default).
    const second = try YtMusic.withCookies(alloc, io, "SAPISID=pastedvalue");
    defer second.deinit();
    _ = second.persistCookies(path);
    const now: i64 = @intCast(util.unixSeconds(io));
    try std.testing.expectEqualStrings("firstvalue", second.authed.?.store.sapisid(now).?);
}
