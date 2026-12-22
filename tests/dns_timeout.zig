const std = @import("std");
const dns = @import("dns");

test "late resolver completion never references a returned lookup queue" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var queue: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&.{});
    const start = std.Io.Clock.awake.now(io);
    try std.testing.expectError(error.NameServerFailure, dns.lookup(io.userdata, try .init("slow.example"), &queue, .{ .port = 443 }));
    try std.testing.expect(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 9000);
    // Allow the simulated Bionic call to return before destroying the test IO.
    try std.Io.sleep(io, .fromSeconds(2), .awake);
}
