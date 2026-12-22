//! Android uses Bionic's network-aware resolver. Zig's Linux resolver
//! otherwise looks for /etc/resolv.conf and defaults to loopback DNS.
const std = @import("std");
const Io = std.Io;
const Host = Io.net.HostName;
const c = @cImport({
    // Zig translate-c rejects Bionic nullability on array parameters.
    @cDefine("_Nonnull", "");
    @cDefine("_Nullable", "");
    @cInclude("netdb.h");
    @cInclude("netinet/in.h");
});

// Bionic has no cancellable getaddrinfo. A timed-out call retains only its
// own inputs and output until it returns, never the caller's stack or queue.
const Request = struct {
    refs: std.atomic.Value(u8) = .init(2),
    done: Io.Event = .unset,
    io: Io,
    name: [Host.max_len + 1]u8 = undefined,
    hints: c.struct_addrinfo = std.mem.zeroes(c.struct_addrinfo),
    list: [*c]c.struct_addrinfo = null,
    result: c_int = undefined,

    fn release(self: *Request) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.list != null) c.freeaddrinfo(self.list);
        std.heap.page_allocator.destroy(self);
    }

    fn run(self: *Request) void {
        defer self.release();
        defer _ = active.fetchSub(1, .release);
        self.result = c.getaddrinfo(&self.name, null, &self.hints, &self.list);
        self.done.set(self.io);
    }
};

var active: std.atomic.Value(usize) = .init(0);

pub fn lookup(userdata: ?*anyopaque, host: Host, results: *Io.Queue(Host.LookupResult), options: Host.LookupOptions) Host.LookupError!void {
    const threaded: *Io.Threaded = @ptrCast(@alignCast(userdata));
    const io = threaded.io();
    defer results.close(io);
    try io.checkCancel();
    const req = std.heap.page_allocator.create(Request) catch return error.SystemResources;
    req.* = .{ .io = io };
    defer req.release();
    @memcpy(req.name[0..host.bytes.len], host.bytes);
    req.name[host.bytes.len] = 0;
    req.hints.ai_family = if (options.family) |f| switch (f) {
        .ip4 => c.AF_INET,
        .ip6 => c.AF_INET6,
    } else c.AF_UNSPEC;
    req.hints.ai_socktype = c.SOCK_STREAM;
    if (options.canonical_name_buffer != null) req.hints.ai_flags = c.AI_CANONNAME;
    if (active.fetchAdd(1, .acq_rel) >= 16) {
        _ = active.fetchSub(1, .release);
        req.release();
        return error.SystemResources;
    }
    const worker = std.Thread.spawn(.{}, Request.run, .{req}) catch {
        _ = active.fetchSub(1, .release);
        req.release();
        return error.SystemResources;
    };
    worker.detach();
    req.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(8) } }) catch |err| switch (err) {
        error.Timeout => return error.NameServerFailure,
        error.Canceled => return error.Canceled,
    };
    const list = req.list;
    switch (req.result) {
        0 => {},
        c.EAI_NONAME, c.EAI_NODATA => return error.UnknownHostName,
        c.EAI_MEMORY => return error.SystemResources,
        c.EAI_FAMILY => return error.AddressFamilyUnsupported,
        else => return error.NameServerFailure,
    }
    if (list == null) return error.NoAddressReturned;

    var node = list;
    var found = false;
    while (node != null) : (node = node.*.ai_next) {
        const info = node.*;
        if (info.ai_addr == null) continue;
        const address: Io.net.IpAddress = switch (info.ai_family) {
            c.AF_INET => blk: {
                const a: *const std.posix.sockaddr.in = @ptrCast(@alignCast(info.ai_addr));
                break :blk .{ .ip4 = .{ .bytes = @bitCast(a.addr), .port = options.port } };
            },
            c.AF_INET6 => blk: {
                const a: *const std.posix.sockaddr.in6 = @ptrCast(@alignCast(info.ai_addr));
                break :blk .{ .ip6 = .{ .bytes = a.addr, .port = options.port, .interface = .{ .index = a.scope_id } } };
            },
            else => continue,
        };
        try emit(io, results, .{ .address = address });
        found = true;
    }
    if (!found) return error.NoAddressReturned;
    if (options.canonical_name_buffer) |out| {
        const raw = list.*.ai_canonname;
        const canonical = if (raw != null) Host.init(std.mem.span(raw)) catch host else host;
        @memcpy(out[0..canonical.bytes.len], canonical.bytes);
        try emit(io, results, .{ .canonical_name = .{ .bytes = out[0..canonical.bytes.len] } });
    }
}

fn emit(io: Io, results: *Io.Queue(Host.LookupResult), value: Host.LookupResult) Host.LookupError!void {
    results.putOne(io, value) catch |err| switch (err) {
        error.Closed => unreachable, // Only lookup closes this queue.
        else => |e| return e,
    };
}
