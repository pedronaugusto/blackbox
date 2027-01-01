//! The sinks to the system's own logs, against a receiver of the test's on a socket, and against the log itself
//! where the system lets a test write to it.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const testing = std.testing;
const blackbox = @import("../blackbox.zig");
const unix_datagram = @import("../sys.zig").unix_datagram;

const os = builtin.target.os.tag;

/// A daemon's end: a datagram socket bound at a path in the test's own directory.
const Daemon = struct {
    tmp: std.testing.TmpDir,
    path: []const u8,
    socket: posix.socket_t,

    fn start() !Daemon {
        if (!unix_datagram.available) return error.SkipZigTest;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try testing.allocator.print(".zig-cache/tmp/{s}/log", .{&tmp.sub_path});
        errdefer testing.allocator.free(path);
        const opened = posix.system.socket(posix.AF.UNIX, posix.SOCK.DGRAM, 0);
        if (posix.errno(opened) != .SUCCESS) return error.NoSocket;
        const socket: posix.socket_t = @intCast(opened);
        errdefer _ = posix.system.close(socket);
        var address: posix.sockaddr.un = .{ .path = @splat(0) };
        @memcpy(address.path[0..path.len], path);
        if (posix.errno(posix.system.bind(socket, @ptrCast(&address), @sizeOf(posix.sockaddr.un))) != .SUCCESS) return error.NotBound; // safe: a Unix address is a socket address, its length given
        return .{ .tmp = tmp, .path = path, .socket = socket };
    }

    fn stop(d: *Daemon) void {
        // None was started.
        if (!unix_datagram.available) return;
        _ = posix.system.close(d.socket);
        testing.allocator.free(d.path);
        d.tmp.cleanup();
    }

    /// The datagram that waits.
    fn take(d: *const Daemon, buffer: []u8) ![]const u8 {
        if (!unix_datagram.available) return error.Nothing;
        const got = posix.system.recvfrom(d.socket, buffer.ptr, buffer.len, posix.MSG.DONTWAIT, null, null);
        if (posix.errno(got) != .SUCCESS) return error.Nothing;
        return buffer[0..@intCast(got)];
    }
};

test "a syslog daemon at a path gets each record as a message, and one longer than a datagram cut" {
    const io = testing.io;
    var daemon: Daemon = try .start();
    defer daemon.stop();
    const buffer = try testing.allocator.alloc(u8, 16 << 10);
    defer testing.allocator.free(buffer);
    var sink: blackbox.SyslogSink = try .open(io, buffer, .{ .identifier = "shop", .to = .{ .path = daemon.path } });
    defer sink.deinit(io);
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    var got: [16 << 10]u8 = undefined;
    logger.scoped(.http).warn(io, "slow", .{ .took_ms = 900 });
    const first = try daemon.take(&got);
    try testing.expect(std.mem.startsWith(u8, first, "<12>"));
    try testing.expect(std.mem.endsWith(u8, first, "]: http: slow took_ms=900"));
    // More than Darwin takes in one datagram, and less than Linux does.
    const long: [9000]u8 = @splat('a');
    logger.scoped(.http).info(io, "long", .{ .text = @as([]const u8, &long) });
    const second = try daemon.take(&got);
    try testing.expect(std.mem.startsWith(u8, second, "<14>"));
    try testing.expect(std.mem.endsWith(u8, second, "…") or second.len > long.len);
    try testing.expectEqual(null, sink.sendFailure());
}

test "a daemon that takes nothing for a while loses records, each counted, and gets the next" {
    const io = testing.io;
    var daemon: Daemon = try .start();
    defer daemon.stop();
    var buffer: [1024]u8 = undefined;
    var sink: blackbox.SyslogSink = try .open(io, &buffer, .{ .identifier = "shop", .to = .{ .path = daemon.path }, .patience = .literal("2ms") });
    defer sink.deinit(io);
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.app);
    const full = for (0..100_000) |_| {
        log.info(io, "step", .{});
        if (sink.sendFailure() != null) break true;
    } else false;
    try testing.expect(full);
    try testing.expectEqual(error.WouldBlock, sink.sendFailure().?);
    try testing.expect(logger.sinkStatus(0).failures.raw() > 0);
    var got: [1024]u8 = undefined;
    while (daemon.take(&got)) |_| {} else |_| {}
    log.info(io, "again", .{});
    try testing.expectEqual(null, sink.sendFailure());
}

test "a daemon that is not there is told of at the opening, and one that goes at the record" {
    const io = testing.io;
    if (!unix_datagram.available) return error.SkipZigTest;
    var buffer: [1024]u8 = undefined;
    try testing.expectError(error.NoReceiver, blackbox.SyslogSink.open(io, &buffer, .{ .identifier = "shop", .to = .{ .path = ".zig-cache/tmp/no-daemon-here" } }));
    try testing.expectError(error.NoReceiver, blackbox.JournaldSink.open(io, testing.allocator, .{ .path = ".zig-cache/tmp/no-daemon-here" }));
    var daemon: Daemon = try .start();
    var sink: blackbox.SyslogSink = blackbox.SyslogSink.open(io, &buffer, .{ .identifier = "shop", .to = .{ .path = daemon.path } }) catch |err| {
        daemon.stop();
        return err;
    };
    defer sink.deinit(io);
    daemon.stop();
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    logger.scoped(.app).info(io, "gone", .{});
    try testing.expectEqual(error.NoReceiver, sink.sendFailure().?);
}

test "over UDP a message is RFC 5424's, to an address of either family" {
    try overUdp(.{ .ip4 = .loopback(0) });
    overUdp(.{ .ip6 = .loopback(0) }) catch |err| switch (err) {
        // A machine without IPv6.
        error.AddressUnavailable, error.AddressFamilyUnsupported => {},
        else => |e| return e,
    };
}

fn overUdp(any: Io.net.IpAddress) !void {
    const io = testing.io;
    const receiver = try any.bind(io, .{ .mode = .dgram });
    defer receiver.close(io);
    var buffer: [2048]u8 = undefined;
    var sink: blackbox.SyslogSink = try .open(io, &buffer, .{ .identifier = "shop", .hostname = "web-1", .facility = .local3, .to = .{ .udp = receiver.address } });
    defer sink.deinit(io);
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    logger.scoped(.http).err(io, "failed", .{ .status = 500 });
    try testing.expectEqual(null, sink.sendFailure());
    var got: [2048]u8 = undefined;
    const message = try receiver.receive(io, &got);
    try testing.expect(std.mem.startsWith(u8, message.data, "<155>1 20"));
    try testing.expect(std.mem.find(u8, message.data, "Z web-1 shop ") != null);
    try testing.expect(std.mem.endsWith(u8, message.data, " - - http: failed status=500"));
}

test "journald gets a record's fields, and in a file those a datagram does not take" {
    const io = testing.io;
    var daemon: Daemon = try .start();
    defer daemon.stop();
    var sink: blackbox.JournaldSink = try .open(io, testing.allocator, .{ .path = daemon.path, .identifier = "shop" });
    defer sink.deinit();
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{ .max_record = .literal("1MiB") });
    defer logger.deinit(io);
    logger.scoped(.http).info(io, "answered", .{ .status = 200 });
    var got: [4096]u8 = undefined;
    const entry = try daemon.take(&got);
    try testing.expect(std.mem.startsWith(u8, entry, "MESSAGE\n\x08\x00\x00\x00\x00\x00\x00\x00answered\nPRIORITY\n"));
    try testing.expect(std.mem.endsWith(u8, entry, "STATUS\n\x03\x00\x00\x00\x00\x00\x00\x00200\n"));
    if (os != .linux) return;
    const long = try testing.allocator.alloc(u8, 900_000);
    defer testing.allocator.free(long);
    @memset(long, 'a');
    logger.scoped(.http).info(io, "long", .{ .text = long });
    try testing.expectEqual(null, sink.sendFailure());
    // An empty datagram, with the file beside it.
    try testing.expectEqual(0, (try daemon.take(&got)).len);
}

test "the Windows event log takes a record, and no other system has one" {
    const io = testing.io;
    var sink = blackbox.EventLogSink.open(testing.allocator, .{ .source = "blackbox tests" }) catch |err| {
        try testing.expect(os != .windows);
        try testing.expectEqual(error.Unsupported, err);
        return;
    };
    defer sink.deinit();
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    logger.scoped(.http).warn(io, "slow", .{ .share = "50%1" });
    try testing.expectEqual(null, sink.reportFailure());
}
