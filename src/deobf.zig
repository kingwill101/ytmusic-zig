//! Mechanical port of `src/deobf.rs`. rquickjs became the vendored
//! zig-quickjs-ng bindings (`quickjs.Runtime`/`Context`/`Value`); the tokio
//! job channel became a mutex/condition queue served by a worker thread;
//! regex-lite scans became hand-rolled scanners. `anyhow` `Unreadable`
//! errors become `error.Unreadable` plus an out-param detail struct.

const std = @import("std");
const quickjs = @import("qjs.zig");
const nav = @import("nav.zig");
const util = @import("util.zig");

const Allocator = std.mem.Allocator;

const PRELUDE: []const u8 = @embedFile("prelude.js");
const MERIYAH: []const u8 = @embedFile("meriyah.js");
const ASTRING: []const u8 = @embedFile("astring.js");
const SOLVER_SRC: []const u8 = @embedFile("solver.js");

const IFRAME_URL = "https://www.youtube.com/iframe_api";
/// The build of the player script the solver reads, as a path under
/// `/s/player/{id}/`. Matches the Rust `VARIANT`.
const VARIANT = "tv-player-ias.vflset/tv-player-ias.js";
/// QuickJS logical stack cap. Wasm C frames are larger than native
/// ones, so prelude eval needs a bigger cap there (wasm binaries
/// also need a matching real stack — see `stack_size` in build.zig).
const JS_STACK: usize = if (util.supports_threads) 16 * 1024 * 1024 else 64 * 1024 * 1024;
const OS_STACK: usize = 64 * 1024 * 1024;
const MEMORY: usize = 512 * 1024 * 1024;

pub const Error = error{
    Unreadable,
    HttpFailed,
    NoPlayer,
    NoTimestamp,
    SolverGone,
    ThreadFailed,
} || Allocator.Error;

/// The script of the player YouTube serves now. Strings are borrowed:
/// they must outlive any `Solver` started from this script (callers use a
/// per-response arena, as in Rust's owned `String`s).
pub const Script = struct {
    id: []const u8,
    sts: u32,
    code: []const u8,
    prepared: bool,
};

/// A player script this solver cannot turn into working signature and n
/// functions, and why.
pub const Unreadable = struct {
    id: []const u8,
    reason: []const u8,
};

pub const Solved = struct {
    sig: ?[]u8 = null,
    n: ?[]u8 = null,
};

pub const SolveResult = union(enum) {
    ok: Solved,
    failed: []const u8,
};

/// Minimal HTTP GET the deobfuscator needs, supplied by the client layer.
/// Returns the body allocated with `alloc`, or null on any failure
/// (transport error or non-success status), mirroring the Rust checks.
pub const HttpGet = struct {
    ptr: *anyopaque,
    getFn: *const fn (ptr: *anyopaque, alloc: Allocator, url: []const u8) Allocator.Error!?[]u8,

    pub fn get(self: *const HttpGet, alloc: Allocator, url: []const u8) Allocator.Error!?[]u8 {
        return self.getFn(self.ptr, alloc, url);
    }
};

/// The 8-hex-digit hash of the JS bundle + player variant. Port of
/// `deobf::bundle()`: SHA-1 over the four embedded sources and `VARIANT`,
/// first 4 bytes hex. Computed per call (only cache reads/writes pay it).
pub fn bundleHash(alloc: Allocator) Allocator.Error![8]u8 {
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(PRELUDE);
    hasher.update(MERIYAH);
    hasher.update(ASTRING);
    hasher.update(SOLVER_SRC);
    hasher.update(VARIANT);
    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    var out: [8]u8 = undefined;
    const hex = try util.hexLower(alloc, digest[0..4]);
    defer alloc.free(hex);
    @memcpy(&out, hex[0..8]);
    return out;
}

const Kept = struct {
    id: []const u8,
    sts: u32,
    bundle: []const u8,
    code: []const u8,
    unreadable: ?[]const u8,
};

fn keptFromValue(alloc: Allocator, v: *const nav.Value) ?Kept {
    const id = nav.strField(v, "id") orelse return null;
    const code = nav.strField(v, "code") orelse return null;
    const bundle = nav.strField(v, "bundle") orelse return null;
    return .{
        .id = alloc.dupe(u8, id) catch return null,
        .sts = @intCast(nav.u64Field(v, "sts") orelse 0),
        .bundle = alloc.dupe(u8, bundle) catch return null,
        .code = alloc.dupe(u8, code) catch return null,
        .unreadable = if (nav.strField(v, "unreadable")) |reason| alloc.dupe(u8, reason) catch null else null,
    };
}

fn kept(cache_path: ?[]const u8, id: []const u8, io: std.Io, alloc: Allocator) ?Kept {
    const path = cache_path orelse return null;
    const body = util.readFileAbsolute(io, alloc, path) orelse return null;
    defer alloc.free(body);
    // `alloc` must be an arena: the parsed Value's backings are not freed.
    const doc = std.json.parseFromSlice(nav.Value, alloc, body, .{}) catch return null;
    const kept_value = keptFromValue(alloc, &doc.value) orelse return null;
    if (!std.mem.eql(u8, kept_value.id, id)) {
        std.log.debug("deobf: the cache holds player {s}, wanted {s}", .{ kept_value.id, id });
        return null;
    }
    const want_bundle = bundleHash(alloc) catch return null;
    if (!std.mem.eql(u8, kept_value.bundle, &want_bundle)) {
        std.log.debug("deobf: the cache was written by solver bundle {s}, this is {s}", .{ kept_value.bundle, &want_bundle });
        return null;
    }
    return kept_value;
}

fn store(io: std.Io, alloc: Allocator, path: []const u8, kept_value: *const Kept) !void {
    util.createParentDirs(io, path);
    var obj = try nav.makeObj(alloc);
    defer obj.deinit(alloc);
    try nav.setStr(alloc, &obj, "id", kept_value.id);
    try nav.setU64(alloc, &obj, "sts", kept_value.sts);
    try nav.setStr(alloc, &obj, "bundle", kept_value.bundle);
    try nav.setStr(alloc, &obj, "code", kept_value.code);
    if (kept_value.unreadable) |reason| try nav.setStr(alloc, &obj, "unreadable", reason);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.print(alloc, "{f}", .{std.json.fmt(nav.Value{ .object = obj }, .{})});
    // Rust stores via `path.with_extension("{pid}.tmp")` then renames.
    const temp = try tempPathFor(alloc, path);
    defer alloc.free(temp);
    try util.writeFileAbsolute(io, temp, buf.items);
    std.Io.Dir.renameAbsolute(temp, path, io) catch |err| {
        std.Io.Dir.cwd().deleteFile(io, temp) catch {};
        return err;
    };
}

fn tempPathFor(alloc: Allocator, path: []const u8) Allocator.Error![]u8 {
    // Rust used the pid here; a process-local counter plus thread id
    // keeps temp names unique without an OS-specific call.
    const counter = temp_counter.fetchAdd(1, .monotonic);
    const suffix = try std.fmt.allocPrint(alloc, ".{d}-{d}.tmp", .{ @as(u64, std.Thread.getCurrentId()), counter });
    defer alloc.free(suffix);
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse 0;
    const dot = std.mem.lastIndexOfScalar(u8, path[slash..], '.');
    if (dot) |d| {
        const keep_len = slash + d;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        try out.appendSlice(alloc, path[0..keep_len]);
        try out.appendSlice(alloc, suffix);
        return out.toOwnedSlice(alloc);
    }
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ path, suffix });
}

fn keep(io: std.Io, alloc: Allocator, cache_path: ?[]const u8, script: *const Script, solver_code: []const u8, unreadable_reason: ?[]const u8) void {
    const path = cache_path orelse return;
    const bundle = bundleHash(alloc) catch return;
    const kept_value = Kept{
        .id = script.id,
        .sts = script.sts,
        .bundle = &bundle,
        .code = solver_code,
        .unreadable = unreadable_reason,
    };
    store(io, alloc, path, &kept_value) catch |err| {
        std.log.warn("deobf: cannot cache player {s}: {s}", .{ script.id, @errorName(err) });
    };
}

/// Hand-rolled `player\?/([0-9a-fA-F]{8})\?/` scan (PORTING.md regex list 4).
pub fn playerIdIn(body: []const u8) ?[8]u8 {
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, body, start, "player")) |at| {
        var i = at + "player".len;
        if (i < body.len and body[i] == '\\') i += 1;
        if (i >= body.len or body[i] != '/') {
            start = at + 1;
            continue;
        }
        i += 1;
        if (i + 8 > body.len) return null;
        const hex = body[i .. i + 8];
        for (hex) |c| {
            if (!std.ascii.isHex(c)) {
                start = at + 1;
                break;
            }
        } else {
            var j = i + 8;
            if (j < body.len and body[j] == '\\') j += 1;
            if (j < body.len and body[j] == '/') {
                var out: [8]u8 = undefined;
                @memcpy(&out, hex);
                return out;
            }
            start = at + 1;
            continue;
        }
    }
    return null;
}

/// Hand-rolled `signatureTimestamp:(\d+)` scan (regex list 5).
pub fn signatureTimestamp(code: []const u8) ?u32 {
    const at = std.mem.indexOf(u8, code, "signatureTimestamp:") orelse return null;
    const digits = code[at + "signatureTimestamp:".len ..];
    var end: usize = 0;
    while (end < digits.len and std.ascii.isDigit(digits[end])) end += 1;
    if (end == 0) return null;
    return std.fmt.parseInt(u32, digits[0..end], 10) catch return null;
}

/// Port of `deobf::fetch`. On `error.Unreadable`, `unreadable_out` (when
/// given) holds the detail, strings allocated with `alloc`.
pub fn fetch(io: std.Io, alloc: Allocator, http: *const HttpGet, cache_path: ?[]const u8, known: ?*const Unreadable, unreadable_out: ?*?Unreadable) Error!Script {
    const body = (try http.get(alloc, IFRAME_URL)) orelse return error.HttpFailed;
    defer alloc.free(body);
    const id_bytes = playerIdIn(body) orelse return error.NoPlayer;
    const id = try alloc.dupe(u8, &id_bytes);
    errdefer alloc.free(id);

    if (known) |known_player| {
        if (std.mem.eql(u8, known_player.id, id)) {
            if (unreadable_out) |out| out.* = .{
                .id = try alloc.dupe(u8, known_player.id),
                .reason = try alloc.dupe(u8, known_player.reason),
            };
            return error.Unreadable;
        }
    }
    if (kept(cache_path, id, io, alloc)) |held| {
        if (held.unreadable) |reason| {
            std.log.debug("deobf: the cache says player {s} cannot be read", .{id});
            if (unreadable_out) |out| out.* = .{
                .id = try alloc.dupe(u8, id),
                .reason = try alloc.dupe(u8, reason),
            };
            return error.Unreadable;
        }
        std.log.debug("deobf: player {s} read from the cache, {d} bytes", .{ id, held.code.len });
        return .{ .id = id, .sts = held.sts, .code = held.code, .prepared = true };
    }
    return download(alloc, http, id);
}

fn download(alloc: Allocator, http: *const HttpGet, id: []const u8) Error!Script {
    const url = try std.fmt.allocPrint(alloc, "https://www.youtube.com/s/player/{s}/{s}", .{ id, VARIANT });
    defer alloc.free(url);
    const code = (try http.get(alloc, url)) orelse return error.HttpFailed;
    const sts = signatureTimestamp(code) orelse {
        alloc.free(code);
        return error.NoTimestamp;
    };
    std.log.debug("deobf: player {s}, sts {d}, {d} bytes", .{ id, sts, code.len });
    return .{ .id = id, .sts = sts, .code = code, .prepared = false };
}

extern "c" fn malloc_trim(pad: usize) c_int;

fn release() void {
    if (@import("builtin").target.os.tag == .linux and @import("builtin").target.abi == .gnu) {
        _ = malloc_trim(0);
    }
}

const PREPROCESS =
    \\var __prepared = jsc.default({
    \\  type: "player",
    \\  player: __player,
    \\  requests: [],
    \\  output_preprocessed: true,
    \\});
    \\__player = null;
    \\var __code = __prepared.preprocessed_player;
    \\__prepared = null;
    \\__code
;

const INSTALL =
    \\globalThis.__solvers = { sig: null, n: null };
    \\Function("_result", __solver)(__solvers);
    \\__solver = null;
    \\if (!__solvers.sig && !__solvers.n) {
    \\  throw "the player script yields no solver";
    \\}
;

const RUN =
    \\(function () {
    \\  try {
    \\    return JSON.stringify({
    \\      sig: __sig === null || __sig === undefined ? null : __solvers.sig(__sig),
    \\      n: __n === null || __n === undefined ? null : __solvers.n(__n),
    \\    });
    \\  } catch (error) {
    \\    return JSON.stringify({ error: error instanceof Error ? error.message : String(error) });
    \\  }
    \\})()
;

const EvalOutcome = union(enum) {
    ok: quickjs.Value,
    err: []const u8,
};

fn evalOrReport(ctx: quickjs.Context, alloc: Allocator, source: []const u8, filename: [:0]const u8) EvalOutcome {
    const val = ctx.eval(source, filename, .{});
    if (!val.isException()) return .{ .ok = val };
    const reason = report(ctx, alloc);
    return .{ .err = reason };
}

/// Port of `deobf::report`: exception message if an Error, else the thrown
/// string, else a generic line. Caller owns the returned string.
fn report(ctx: quickjs.Context, alloc: Allocator) []const u8 {
    const exc = ctx.getException();
    defer exc.deinit(ctx);
    const message = exc.getPropertyStr(ctx, "message");
    defer message.deinit(ctx);
    if (message.isString()) {
        if (cStringDup(alloc, ctx, message)) |duped| return duped;
    }
    if (exc.isString()) {
        if (cStringDup(alloc, ctx, exc)) |duped| return duped;
    }
    return alloc.dupe(u8, "the solver threw a value it cannot describe") catch "the solver threw a value it cannot describe";
}

fn cStringDup(alloc: Allocator, ctx: quickjs.Context, val: quickjs.Value) ?[]u8 {
    const got = val.toCStringLen(ctx) orelse return null;
    defer ctx.freeCString(got.ptr);
    return alloc.dupe(u8, got.ptr[0..got.len]) catch null;
}

fn setGlobal(ctx: quickjs.Context, name: [*:0]const u8, val: quickjs.Value) bool {
    const global = ctx.getGlobalObject();
    defer global.deinit(ctx);
    global.setPropertyStr(ctx, name, val) catch return false;
    return true;
}

const Prepared = struct {
    rt: quickjs.Runtime,
    ctx: quickjs.Context,
};

const PrepareResult = union(enum) {
    ok: Prepared,
    unreadable: Unreadable,
};

/// Port of `deobf::prepare`. Strings in the unreadable detail are
/// allocated with `alloc`.
fn prepare(io: std.Io, alloc: Allocator, script: *const Script, cache_path: ?[]const u8) PrepareResult {
    if (script.prepared) {
        std.log.debug("deobf: starting a quickjs runtime for the cached solver", .{});
    } else {
        std.log.debug("deobf: starting a quickjs runtime to preprocess player {s}, this takes seconds", .{script.id});
    }
    const rt = quickjs.Runtime.init() catch {
        return .{ .unreadable = .{ .id = alloc.dupe(u8, script.id) catch @as([]const u8, script.id), .reason = alloc.dupe(u8, "cannot start the js runtime") catch @as([]const u8, "cannot start the js runtime") } };
    };
    errdefer rt.deinit();
    rt.setMaxStackSize(JS_STACK);
    rt.setMemoryLimit(MEMORY);
    const ctx = quickjs.Context.init(rt) catch {
        return .{ .unreadable = .{ .id = alloc.dupe(u8, script.id) catch @as([]const u8, script.id), .reason = alloc.dupe(u8, "cannot build the js context") catch @as([]const u8, "cannot build the js context") } };
    };
    errdefer ctx.deinit();

    const fail = struct {
        fn make(alloc_: Allocator, script_: *const Script, cache_: ?[]const u8, io_: std.Io, reason: []const u8) PrepareResult {
            keep(io_, alloc_, cache_, script_, "", reason);
            return .{ .unreadable = .{
                .id = alloc_.dupe(u8, script_.id) catch @as([]const u8, script_.id),
                .reason = alloc_.dupe(u8, reason) catch @as([]const u8, reason),
            } };
        }
    }.make;

    const source_names = [_][:0]const u8{ "prelude", "meriyah", "astring", "solver" };
    const sources = [_][]const u8{ PRELUDE, MERIYAH, ASTRING, SOLVER_SRC };
    const load_count: usize = if (script.prepared) 1 else 4;
    for (sources[0..load_count], source_names[0..load_count]) |source, name| {
        switch (evalOrReport(ctx, alloc, source, name)) {
            .ok => |val| val.deinit(ctx),
            .err => |reason| {
                defer alloc.free(reason);
                const msg = std.fmt.allocPrint(alloc, "cannot load {s}: {s}", .{ name, reason }) catch reason;
                const result = fail(alloc, script, cache_path, io, msg);
                if (msg.ptr != reason.ptr) alloc.free(msg);
                return result;
            },
        }
    }

    var solver_code: []const u8 = script.code;
    var solver_owned: ?[]u8 = null;
    defer if (solver_owned) |owned| alloc.free(owned);
    if (!script.prepared) {
        if (!setGlobal(ctx, "__player", quickjs.Value.initStringLen(ctx, script.code))) {
            const msg = report(ctx, alloc);
            defer alloc.free(msg);
            const wrapped = std.fmt.allocPrint(alloc, "cannot hand the player script to the solver: {s}", .{msg}) catch msg;
            const result = fail(alloc, script, cache_path, io, wrapped);
            if (wrapped.ptr != msg.ptr) alloc.free(wrapped);
            return result;
        }
        switch (evalOrReport(ctx, alloc, PREPROCESS, "<preprocess>")) {
            .ok => |val| {
                defer val.deinit(ctx);
                solver_owned = cStringDup(alloc, ctx, val);
                if (solver_owned) |owned| solver_code = owned;
            },
            .err => |reason| {
                defer alloc.free(reason);
                const wrapped = std.fmt.allocPrint(alloc, "cannot read the player script: {s}", .{reason}) catch reason;
                const result = fail(alloc, script, cache_path, io, wrapped);
                if (wrapped.ptr != reason.ptr) alloc.free(wrapped);
                return result;
            },
        }
        // cStringDup above loses the JS string if conversion failed; treat
        // a missing solver the way an empty eval result would surface:
        // INSTALL below will fail with no solver installed.
        keep(io, alloc, cache_path, script, solver_code, null);
    }

    if (!setGlobal(ctx, "__solver", quickjs.Value.initStringLen(ctx, solver_code))) {
        const msg = report(ctx, alloc);
        defer alloc.free(msg);
        const wrapped = std.fmt.allocPrint(alloc, "cannot hand the solver to the runtime: {s}", .{msg}) catch msg;
        const result = fail(alloc, script, cache_path, io, wrapped);
        if (wrapped.ptr != msg.ptr) alloc.free(wrapped);
        return result;
    }
    switch (evalOrReport(ctx, alloc, INSTALL, "<install>")) {
        .ok => |val| val.deinit(ctx),
        .err => |reason| {
            defer alloc.free(reason);
            const wrapped = std.fmt.allocPrint(alloc, "cannot install the solver: {s}", .{reason}) catch reason;
            const result = fail(alloc, script, cache_path, io, wrapped);
            if (wrapped.ptr != reason.ptr) alloc.free(wrapped);
            return result;
        },
    }
    rt.runGC();
    return .{ .ok = .{ .rt = rt, .ctx = ctx } };
}

fn firstLine(text: []const u8) []const u8 {
    const nl = std.mem.indexOfScalar(u8, text, '\n') orelse return text;
    return text[0..nl];
}

/// Port of `deobf::answer`. Result strings are allocated with `alloc`.
fn answer(ctx: quickjs.Context, alloc: Allocator, sig: ?[]const u8, n: ?[]const u8) SolveResult {
    const global = ctx.getGlobalObject();
    defer global.deinit(ctx);
    const sig_val: quickjs.Value = if (sig) |s| quickjs.Value.initStringLen(ctx, s) else quickjs.Value.nullValue(ctx);
    global.setPropertyStr(ctx, "__sig", sig_val) catch {
        const reason = report(ctx, alloc);
        defer alloc.free(reason);
        const wrapped = std.fmt.allocPrint(alloc, "cannot hand the signature to the solver: {s}", .{reason}) catch "cannot hand the signature to the solver";
        return .{ .failed = if (wrapped.ptr == reason.ptr) alloc.dupe(u8, wrapped) catch wrapped else wrapped };
    };
    const n_val: quickjs.Value = if (n) |s| quickjs.Value.initStringLen(ctx, s) else quickjs.Value.nullValue(ctx);
    global.setPropertyStr(ctx, "__n", n_val) catch {
        const reason = report(ctx, alloc);
        defer alloc.free(reason);
        const wrapped = std.fmt.allocPrint(alloc, "cannot hand the n parameter to the solver: {s}", .{reason}) catch "cannot hand the n parameter to the solver";
        return .{ .failed = if (wrapped.ptr == reason.ptr) alloc.dupe(u8, wrapped) catch wrapped else wrapped };
    };
    switch (evalOrReport(ctx, alloc, RUN, "<run>")) {
        .err => |reason| {
            defer alloc.free(reason);
            const wrapped = std.fmt.allocPrint(alloc, "cannot run the solver: {s}", .{reason}) catch reason;
            return .{ .failed = if (wrapped.ptr == reason.ptr) alloc.dupe(u8, wrapped) catch wrapped else wrapped };
        },
        .ok => |val| {
            defer val.deinit(ctx);
            const output = cStringDup(alloc, ctx, val) orelse return .{ .failed = alloc.dupe(u8, "the solver returned a non-string result") catch "the solver returned a non-string result" };
            defer alloc.free(output);
            var scratch = std.heap.ArenaAllocator.init(alloc);
            defer scratch.deinit();
            const sa = scratch.allocator();
            const parsed = std.json.parseFromSlice(nav.Value, sa, output, .{}) catch {
                return .{ .failed = alloc.dupe(u8, "the solver returned a non-json result") catch "the solver returned a non-json result" };
            };
            if (nav.strField(&parsed.value, "error")) |message| {
                const line = firstLine(message);
                const msg = std.fmt.allocPrint(alloc, "the solver failed: {s}", .{line}) catch {
                    return .{ .failed = alloc.dupe(u8, "the solver failed") catch "the solver failed" };
                };
                return .{ .failed = msg };
            }
            var solved = Solved{};
            if (sig != null) {
                const held = nav.strField(&parsed.value, "sig") orelse {
                    return .{ .failed = alloc.dupe(u8, "the solver returned no sig") catch "the solver returned no sig" };
                };
                solved.sig = alloc.dupe(u8, held) catch return .{ .failed = alloc.dupe(u8, "out of memory") catch "out of memory" };
            }
            if (n != null) {
                const held = nav.strField(&parsed.value, "n") orelse {
                    if (solved.sig) |s| alloc.free(s);
                    return .{ .failed = alloc.dupe(u8, "the solver returned no n") catch "the solver returned no n" };
                };
                solved.n = alloc.dupe(u8, held) catch {
                    if (solved.sig) |s| alloc.free(s);
                    return .{ .failed = alloc.dupe(u8, "out of memory") catch "out of memory" };
                };
            }
            return .{ .ok = solved };
        },
    }
}

const Reply = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    done: bool = false,
    result: ?SolveResult = null,
};

const Job = struct {
    sig: ?[]u8,
    n: ?[]u8,
    reply: *Reply,
};

var temp_counter: std.atomic.Value(u32) = .init(0);

/// Port of `deobf::Solver`: a QuickJS context owned by a worker thread,
/// answering jobs from a queue. Allocate with `start`, free with `deinit`.
pub const Solver = struct {
    io: std.Io,
    alloc: Allocator,
    id: []u8,
    sts: u32,
    thread: ?std.Thread = null,
    /// Single-threaded targets (`util.supports_threads == false`):
    /// the prepared runtime lives here and `solve` answers inline.
    inline_prepared: ?PrepareResult = null,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    queue: std.ArrayList(Job) = .empty,
    closed: bool = false,
    ready_done: bool = false,
    ready_unreadable: ?Unreadable = null,
    ready_failed: bool = false,

    pub fn start(alloc: Allocator, io: std.Io, script: Script, cache_path: ?[]const u8, unreadable_out: ?*?Unreadable) Error!*Solver {
        const self = try alloc.create(Solver);
        var cleaned = false;
        errdefer if (!cleaned) alloc.destroy(self);
        self.* = .{
            .io = io,
            .alloc = alloc,
            .id = try alloc.dupe(u8, script.id),
            .sts = script.sts,
        };
        errdefer if (!cleaned) {
            alloc.free(self.id);
            self.queue.deinit(alloc);
        };
        const cache_dup: ?[]u8 = if (cache_path) |p| try alloc.dupe(u8, p) else null;
        errdefer if (!cleaned) {
            if (cache_dup) |p| alloc.free(p);
        };
        const started_at = util.monotonicNow(io);
        if (util.supports_threads) {
            self.thread = std.Thread.spawn(.{ .stack_size = OS_STACK }, runWorker, .{ self, script, cache_dup }) catch return error.ThreadFailed;
        } else {
            const prepared = prepare(io, alloc, &script, cache_dup);
            if (cache_dup) |p| alloc.free(p);
            prepareToReady(self, prepared);
            if (prepared == .ok) self.inline_prepared = prepared;
        }
        // The worker owns cache_dup now, and the failure paths below clean
        // up via deinit(); the errdefers above must not run again.
        cleaned = true;
        self.mutex.lockUncancelable(io);
        while (!self.ready_done) {
            self.cond.waitUncancelable(io, &self.mutex);
        }
        const unreadable = self.ready_unreadable;
        const failed = self.ready_failed;
        self.mutex.unlock(io);
        if (unreadable) |detail| {
            if (unreadable_out) |out| {
                out.* = .{
                    .id = alloc.dupe(u8, detail.id) catch detail.id,
                    .reason = alloc.dupe(u8, detail.reason) catch detail.reason,
                };
            }
            self.deinit();
            return error.Unreadable;
        }
        if (failed) {
            self.deinit();
            return error.ThreadFailed;
        }
        std.log.debug("deobf: player {s} ready in {d}ms", .{ self.id, @divTrunc(util.monotonicNow(io).nanoseconds - started_at.nanoseconds, std.time.ns_per_ms) });
        return self;
    }

    pub fn deinit(self: *Solver) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        if (self.inline_prepared) |*prepared| {
            // `.unreadable` detail moved to `ready_unreadable` (freed below).
            if (prepared.* == .ok) {
                prepared.ok.ctx.deinit();
                prepared.ok.rt.deinit();
            }
            self.inline_prepared = null;
        }
        for (self.queue.items) |job| {
            if (job.sig) |s| self.alloc.free(s);
            if (job.n) |n| self.alloc.free(n);
            self.alloc.destroy(job.reply);
        }
        self.queue.deinit(self.alloc);
        if (self.ready_unreadable) |detail| {
            self.alloc.free(detail.id);
            self.alloc.free(detail.reason);
        }
        self.alloc.free(self.id);
        const alloc = self.alloc;
        alloc.destroy(self);
    }

    /// Port of `Solver::solve`. Output strings are allocated with `alloc`;
    /// on `.failed` the reason is allocated with `alloc` too.
    pub fn solve(self: *Solver, alloc: Allocator, sig: ?[]const u8, n: ?[]const u8) Allocator.Error!SolveResult {
        if (sig == null and n == null) return .{ .ok = .{} };
        const reply = try alloc.create(Reply);
        errdefer alloc.destroy(reply);
        reply.* = .{};
        var job = Job{
            .sig = if (sig) |s| try alloc.dupe(u8, s) else null,
            .n = null,
            .reply = reply,
        };
        if (n) |s| {
            job.n = alloc.dupe(u8, s) catch |err| {
                if (job.sig) |held| alloc.free(held);
                alloc.destroy(reply);
                return err;
            };
        }
        self.mutex.lockUncancelable(self.io);
        if (self.closed) {
            self.mutex.unlock(self.io);
            if (job.sig) |s| alloc.free(s);
            if (job.n) |s| alloc.free(s);
            alloc.destroy(reply);
            return .{ .failed = try alloc.dupe(u8, "the deobfuscator is gone") };
        }
        var result: SolveResult = undefined;
        if (self.inline_prepared) |*prepared| {
            // Single-threaded target: answer on the caller's thread
            // (mutex still held, so `deinit` cannot free the runtime
            // mid-answer).
            result = answer(prepared.ok.ctx, self.alloc, job.sig, job.n);
            if (job.sig) |s| self.alloc.free(s);
            if (job.n) |s| self.alloc.free(s);
            self.mutex.unlock(self.io);
        } else {
            self.queue.append(self.alloc, job) catch |err| {
                self.mutex.unlock(self.io);
                if (job.sig) |s| alloc.free(s);
                if (job.n) |s| alloc.free(s);
                alloc.destroy(reply);
                return err;
            };
            self.cond.signal(self.io);
            self.mutex.unlock(self.io);

            reply.mutex.lockUncancelable(self.io);
            while (!reply.done) {
                reply.cond.waitUncancelable(self.io, &reply.mutex);
            }
            result = reply.result.?;
            reply.mutex.unlock(self.io);
        }
        // Free worker-owned strings, hand caller-owned copies back.
        var out = result;
        switch (out) {
            .ok => |*solved| {
                if (solved.sig) |s| {
                    const copy = try alloc.dupe(u8, s);
                    self.alloc.free(s);
                    solved.sig = copy;
                }
                if (solved.n) |s| {
                    const copy = try alloc.dupe(u8, s);
                    self.alloc.free(s);
                    solved.n = copy;
                }
            },
            .failed => |*reason| {
                const copy = try alloc.dupe(u8, reason.*);
                self.alloc.free(reason.*);
                reason.* = copy;
            },
        }
        alloc.destroy(reply);
        return out;
    }
};

fn runWorker(self: *Solver, script: Script, cache_path: ?[]const u8) void {
    defer if (cache_path) |p| self.alloc.free(p);
    const prepared = prepare(self.io, self.alloc, &script, cache_path);
    release();
    var ready = prepareToReady(self, prepared);
    _ = &ready;
    switch (prepared) {
        .unreadable => return,
        .ok => |p| {
            defer {
                p.ctx.deinit();
                p.rt.deinit();
            }
            while (true) {
                self.mutex.lockUncancelable(self.io);
                while (self.queue.items.len == 0 and !self.closed) {
                    self.cond.waitUncancelable(self.io, &self.mutex);
                }
                if (self.queue.items.len == 0 and self.closed) {
                    self.mutex.unlock(self.io);
                    break;
                }
                const job = self.queue.orderedRemove(0);
                self.mutex.unlock(self.io);
                const answered = answer(p.ctx, self.alloc, job.sig, job.n);
                if (job.sig) |s| self.alloc.free(s);
                if (job.n) |s| self.alloc.free(s);
                job.reply.mutex.lockUncancelable(self.io);
                job.reply.result = answered;
                job.reply.done = true;
                job.reply.cond.signal(self.io);
                job.reply.mutex.unlock(self.io);
            }
        },
    }
}

const FAKE_PLAYER =
    \\(function() {
    \\  class Wrap {
    \\    constructor(params) { this.params = params; }
    \\    xform() {
    \\      this.params.set("s", (this.params.get("s") || "").split("").reverse().join(""));
    \\      this.params.set("n", (this.params.get("n") || "").toUpperCase());
    \\    }
    \\    set(key, value) { this.params.set(key, String(value)); }
    \\    get(key) { return this.params.get(key); }
    \\    clone() { return this; }
    \\  }
    \\  buildUrl = function(base, key, value) {
    \\    var params = new Map();
    \\    var wrapped = new Wrap(params);
    \\    if (value !== undefined) { wrapped.set(key, value); }
    \\    wrapped.set("alr", "yes");
    \\    return wrapped;
    \\  };
    \\}).call(this);
;

fn fakeScript() Script {
    return .{ .id = "test", .sts = 1, .code = FAKE_PLAYER, .prepared = false };
}

fn brokenScript() Script {
    return .{ .id = "broken", .sts = 1, .code = "var x=1", .prepared = false };
}

fn writeCache(io: std.Io, alloc: Allocator, path: []const u8, bundle_value: []const u8) !void {
    var obj = try nav.makeObj(alloc);
    try nav.setStr(alloc, &obj, "id", "b1558f06");
    try nav.setU64(alloc, &obj, "sts", 20675);
    try nav.setStr(alloc, &obj, "bundle", bundle_value);
    try nav.setStr(alloc, &obj, "code", "var x=1");
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.print(alloc, "{f}", .{std.json.fmt(nav.Value{ .object = obj }, .{})});
    try util.writeFileAbsolute(io, path, buf.items);
}

fn testCachePath(alloc: Allocator, io: std.Io, name: []const u8) ![]u8 {
    const cwd = try std.process.currentPathAlloc(io, alloc);
    return std.fs.path.join(alloc, &.{ cwd, ".zig-cache", "deobf-test", name });
}

test "bundle is stable and short" {
    const alloc = std.testing.allocator;
    const first = try bundleHash(alloc);
    const second = try bundleHash(alloc);
    try std.testing.expectEqual(first, second);
}

test "reads signature timestamp" {
    const code = "referer:document.location.toString(),signatureTimestamp:20675},a=g.Bd()";
    try std.testing.expectEqual(@as(?u32, 20675), signatureTimestamp(code));
}

test "missing signature timestamp" {
    try std.testing.expectEqual(@as(?u32, null), signatureTimestamp("var a=1"));
}

test "reads player id" {
    const body = "x player\\/0d2d49a1\\/ y";
    try std.testing.expectEqualStrings("0d2d49a1", &playerIdIn(body).?);
}

test "takes a cache from this bundle" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try testCachePath(a, io, "match.json");
    const bundle = try bundleHash(a);
    try writeCache(io, a, path, &bundle);
    const found = kept(path, "b1558f06", io, a).?;
    try std.testing.expectEqual(@as(u32, 20675), found.sts);
}

test "ignores a cache from another bundle" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try testCachePath(a, io, "stale.json");
    try writeCache(io, a, path, "deadbeef");
    try std.testing.expect(kept(path, "b1558f06", io, a) == null);
}

test "ignores a cache for another player" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try testCachePath(a, io, "other.json");
    const bundle = try bundleHash(a);
    try writeCache(io, a, path, &bundle);
    try std.testing.expect(kept(path, "0d2d49a1", io, a) == null);
}

test "solves against a fake player" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    const solver = try Solver.start(alloc, io, fakeScript(), null, null);
    defer solver.deinit();
    try std.testing.expectEqualStrings("test", solver.id);
    const solved = try solver.solve(alloc, "abc", "xy");
    defer switch (solved) {
        .ok => |done| {
            if (done.sig) |s| alloc.free(s);
            if (done.n) |n| alloc.free(n);
        },
        .failed => |reason| alloc.free(reason),
    };
    try std.testing.expect(solved == .ok);
    try std.testing.expectEqualStrings("cba", solved.ok.sig.?);
    try std.testing.expectEqualStrings("XY", solved.ok.n.?);
}

test "solves one side only" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    const solver = try Solver.start(alloc, io, fakeScript(), null, null);
    defer solver.deinit();
    const solved = try solver.solve(alloc, null, "xy");
    defer switch (solved) {
        .ok => |done| {
            if (done.sig) |s| alloc.free(s);
            if (done.n) |n| alloc.free(n);
        },
        .failed => |reason| alloc.free(reason),
    };
    try std.testing.expect(solved == .ok);
    try std.testing.expect(solved.ok.sig == null);
    try std.testing.expectEqualStrings("XY", solved.ok.n.?);
}

test "reuses one context" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    const solver = try Solver.start(alloc, io, fakeScript(), null, null);
    defer solver.deinit();
    for (0..3) |_| {
        const solved = try solver.solve(alloc, "abc", null);
        defer switch (solved) {
            .ok => |done| {
                if (done.sig) |s| alloc.free(s);
            },
            .failed => |reason| alloc.free(reason),
        };
        try std.testing.expect(solved == .ok);
        try std.testing.expectEqualStrings("cba", solved.ok.sig.?);
    }
}

test "nothing to solve" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    const solver = try Solver.start(alloc, io, fakeScript(), null, null);
    defer solver.deinit();
    const solved = try solver.solve(alloc, null, null);
    try std.testing.expect(solved == .ok);
    try std.testing.expect(solved.ok.sig == null and solved.ok.n == null);
}

test "rejects a player it cannot read" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var detail: ?Unreadable = null;
    try std.testing.expectError(error.Unreadable, Solver.start(alloc, io, brokenScript(), null, &detail));
    try std.testing.expect(detail != null);
    defer {
        alloc.free(detail.?.id);
        alloc.free(detail.?.reason);
    }
    try std.testing.expect(std.mem.indexOf(u8, detail.?.reason, "unexpected structure") != null);
}

test "remembers a player it cannot read" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try testCachePath(a, io, "unreadable.json");
    var detail: ?Unreadable = null;
    try std.testing.expectError(error.Unreadable, Solver.start(alloc, io, brokenScript(), path, &detail));
    defer {
        alloc.free(detail.?.id);
        alloc.free(detail.?.reason);
    }
    const found = kept(path, "broken", io, a).?;
    try std.testing.expect(found.unreadable != null);
    try std.testing.expect(std.mem.indexOf(u8, found.unreadable.?, "unexpected structure") != null);
}

test "prepared cache script solves" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try testCachePath(a, io, "prepared.json");
    // First start preprocesses and caches the solver code.
    const first = try Solver.start(a, io, fakeScript(), path, null);
    first.deinit();
    // Second start reads the cached (prepared) code back.
    const held = kept(path, "test", io, a).?;
    try std.testing.expect(held.unreadable == null);
    try std.testing.expect(held.code.len > 0);
    const second = try Solver.start(alloc, io, .{ .id = "test", .sts = 1, .code = held.code, .prepared = true }, null, null);
    defer second.deinit();
    const solved = try second.solve(alloc, "abc", "xy");
    defer switch (solved) {
        .ok => |done| {
            if (done.sig) |s| alloc.free(s);
            if (done.n) |n| alloc.free(n);
        },
        .failed => |reason| alloc.free(reason),
    };
    try std.testing.expect(solved == .ok);
    try std.testing.expectEqualStrings("cba", solved.ok.sig.?);
}

const LiveHttp = struct {
    client: std.http.Client,
    decompress: [66000]u8 = undefined,

    fn get(ptr: *anyopaque, alloc: Allocator, url: []const u8) Allocator.Error!?[]u8 {
        const self: *LiveHttp = @ptrCast(@alignCast(ptr));
        var aw = std.Io.Writer.Allocating.init(alloc);
        defer aw.deinit();
        const result = self.client.fetch(.{
            .location = .{ .url = url },
            .response_writer = &aw.writer,
            .decompress_buffer = &self.decompress,
        }) catch return null;
        if (result.status != .ok) return null;
        return aw.toOwnedSlice() catch return null;
    }
};

fn liveSolver(io: std.Io, alloc: Allocator, http: *const HttpGet, id: []const u8) !*Solver {
    const script = try download(alloc, http, id);
    // `Solver.start` borrows `script.code` during prepare (it blocks
    // until the worker settles), so the caller frees it afterwards —
    // same ownership as client.zig's runSolverStart.
    errdefer alloc.free(script.code);
    const solver = try Solver.start(alloc, io, script, null, null);
    alloc.free(script.code);
    return solver;
}

test "live: solves a player with prototype helpers" {
    if (std.c.getenv("YTMUSIC_LIVE") == null) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var live = LiveHttp{ .client = .{ .allocator = alloc, .io = io } };
    defer live.client.deinit();
    try util.installCaBundle(&live.client, alloc, io);
    const http = HttpGet{ .ptr = &live, .getFn = LiveHttp.get };
    const solver = try liveSolver(io, alloc, &http, "92eef845");
    defer solver.deinit();
    const solved = try solver.solve(alloc, null, "rYKKd90cGmViBQaX");
    defer switch (solved) {
        .ok => |done| {
            if (done.sig) |s| alloc.free(s);
            if (done.n) |n| alloc.free(n);
        },
        .failed => |reason| alloc.free(reason),
    };
    try std.testing.expect(solved == .ok);
    try std.testing.expectEqualStrings("3tU2ya-IJqhNt", solved.ok.n.?);
}

test "live: solves the current player" {
    if (std.c.getenv("YTMUSIC_LIVE") == null) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var live = LiveHttp{ .client = .{ .allocator = alloc, .io = io } };
    defer live.client.deinit();
    try util.installCaBundle(&live.client, alloc, io);
    const http = HttpGet{ .ptr = &live, .getFn = LiveHttp.get };
    const body = (try http.get(alloc, IFRAME_URL)).?;
    defer alloc.free(body);
    const id_bytes = playerIdIn(body).?;
    const solver = try liveSolver(io, alloc, &http, &id_bytes);
    defer solver.deinit();
    const signature = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    const solved = try solver.solve(alloc, signature, "rYKKd90cGmViBQaX");
    defer switch (solved) {
        .ok => |done| {
            if (done.sig) |s| alloc.free(s);
            if (done.n) |n| alloc.free(n);
        },
        .failed => |reason| alloc.free(reason),
    };
    try std.testing.expect(solved == .ok);
    const sig = solved.ok.sig.?;
    try std.testing.expect(sig.len > 0 and !std.mem.eql(u8, sig, signature));
    const n = solved.ok.n.?;
    try std.testing.expect(n.len > 0 and !std.mem.eql(u8, n, "rYKKd90cGmViBQaX"));
}

fn prepareToReady(self: *Solver, prepared: PrepareResult) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    switch (prepared) {
        .ok => self.ready_done = true,
        .unreadable => |detail| {
            self.ready_unreadable = detail;
            self.ready_done = true;
        },
    }
    self.cond.broadcast(self.io);
}


