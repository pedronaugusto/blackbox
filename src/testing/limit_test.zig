//! A callsite's limit, and the records kept for an error, through a logger. What is written
//! or kept is at info or above, which every build mode's compile-time floor admits.
const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const blackbox = @import("../blackbox.zig");
const Logger = blackbox.Logger;

/// The messages a sink was given, a comma after each.
const Messages = struct {
    sink: blackbox.Sink = .{ .vtable = &.{ .write = write, .flush = flush } },
    buffer: [4096]u8 = undefined,
    used: usize = 0,

    fn write(sink: *blackbox.Sink, _: std.Io, record: *const blackbox.Record) blackbox.Sink.WriteError!void {
        const m: *Messages = @alignCast(@fieldParentPtr("sink", sink));
        var w: std.Io.Writer = .fixed(m.buffer[m.used..]);
        try w.writeAll(record.message().bytes);
        var it = record.fields();
        while (it.next()) |field| if (std.mem.eql(u8, field.name, "n") or std.mem.eql(u8, field.name, "left_out")) try w.print(" {d}", .{field.value.uint});
        try w.writeByte(',');
        m.used += w.end;
    }

    fn flush(_: *blackbox.Sink, _: std.Io) blackbox.Sink.WriteError!void {}

    fn text(m: *const Messages) []const u8 {
        return m.buffer[0..m.used];
    }
};

test "limit: a callsite's first records in a period, then what was left out before the next one's" {
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var a: Messages = .{};
    var logger: Logger = try .init(testing.allocator, &.{&a.sink}, .{ .limit = .{ .first = 2 } });
    defer logger.deinit(io);
    const log = logger.scoped(.http);
    // From the start of a period, wherever the clock begins.
    clock.advanceTo(.{ .nanoseconds = @divFloor(clock.read(.awake).nanoseconds, std.time.ns_per_s) * std.time.ns_per_s + std.time.ns_per_s });
    for (0..5) |n| log.info(io, "again", .{ .n = n });
    // Another callsite, one above the limit's level, and a span are no part of it.
    log.info(io, "other", .{});
    for (0..3) |_| log.warn(io, "warned", .{});
    for (0..3) |_| {
        var span = log.span(io, .info, "span", .{});
        span.end(io);
    }
    try testing.expectEqualStrings("again 0,again 1,other,warned,warned,warned,span,span,span,", a.text());
    try expect.equal(@as(u64, 3), logger.status().limited.raw());
    a.used = 0;
    clock.advance(.fromSeconds(1));
    log.info(io, "again", .{ .n = 9 });
    try testing.expectEqualStrings("records left out 3,again 9,", a.text());
}

test "limit: tasks at one callsite write what one task would, and every record is written or counted" {
    var clock: shakedown.Clock = .init(testing.io, .{});
    const io = clock.io();
    var a: Messages = .{};
    var logger: Logger = try .init(testing.allocator, &.{&a.sink}, .{ .limit = .{ .first = 5 } });
    defer logger.deinit(io);
    var group: std.Io.Group = .init;
    defer group.cancel(testing.io);
    for (0..4) |_| group.async(testing.io, many, .{ &logger, io });
    try group.await(testing.io);
    // The clock stands still, so all of them are in one period.
    try expect.equal(@as(usize, 5), std.mem.count(u8, a.text(), "many"));
    try expect.equal(@as(u64, 4 * 100 - 5), logger.status().limited.raw());
}

fn many(logger: *Logger, io: std.Io) std.Io.Cancelable!void {
    for (0..100) |_| logger.scoped(.http).info(io, "many", .{});
}

test "keep: records below the level come before the error, once, and to the sinks that take it" {
    const io = testing.io;
    var a: Messages = .{};
    var quiet: Messages = .{};
    var logger: Logger = try .init(testing.allocator, &.{ &a.sink, &quiet.sink }, .{ .level = .warn, .keep = .{ .level = .info } });
    defer logger.deinit(io);
    try logger.setSinkLevels(1, .{ .default = null });
    const log = logger.scoped(.http);
    try testing.expect(log.enabled(.info) and !log.enabled(.debug));
    log.info(io, "kept", .{ .n = @as(u64, 1) });
    log.debug(io, "below what is kept", .{});
    log.warn(io, "written", .{});
    var span = log.span(io, .info, "work", .{});
    span.end(io);
    log.warn(io, "not yet", .{});
    try testing.expectEqualStrings("written,not yet,", a.text());
    log.err(io, "failed", .{});
    log.err(io, "again", .{});
    try testing.expectEqualStrings("written,not yet,kept 1,work,failed,again,", a.text());
    try testing.expectEqualStrings("", quiet.text());
    // And when the program asks.
    a.used = 0;
    log.info(io, "asked for", .{});
    logger.writeKept(io);
    logger.writeKept(io);
    try testing.expectEqualStrings("asked for,", a.text());
}

test "keep: the newest that fit, whole, whatever their lengths" {
    const io = testing.io;
    var a: Messages = .{};
    // The smallest there is: twice the longest record.
    var logger: Logger = try .init(testing.allocator, &.{&a.sink}, .{ .level = .warn, .max_record = .literal("1KiB"), .keep = .{ .level = .info, .bytes = .literal("1B") } });
    defer logger.deinit(io);
    const log = logger.scoped(.http);
    const filler: [900]u8 = @splat('x');
    for (0..200) |n| log.info(io, "k", .{ .n = n, .filler = filler[0 .. (n * 37) % filler.len] });
    log.err(io, "failed", .{});
    // The last ones, in order and with none missing between.
    var expected: [4096]u8 = undefined;
    const count = std.mem.count(u8, a.text(), "k ");
    try testing.expect(count >= 1 and count < 200);
    var w: std.Io.Writer = .fixed(&expected);
    for (200 - count..200) |n| try w.print("k {d},", .{n});
    try w.writeAll("failed,");
    try testing.expectEqualStrings(w.buffered(), a.text());
}

test "keep: through a queue, and with a scope of its own level" {
    const io = testing.io;
    var a: Messages = .{};
    {
        var logger: Logger = try .init(testing.allocator, &.{&a.sink}, .{ .delivery = .{ .queued = .{} }, .keep = .{ .level = .info } });
        defer logger.deinit(io);
        try logger.start(io);
        try logger.setLevels(.{ .default = .info, .scopes = &.{.{ .name = "db", .level = null }} });
        logger.scoped(.db).info(io, "off, and kept", .{});
        logger.scoped(.http).err(io, "failed", .{});
    }
    try testing.expectEqualStrings("off, and kept,failed,", a.text());
}

test "limit and keep: running out of memory leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, made, .{});
}

fn made(gpa: std.mem.Allocator) !void {
    var a: Messages = .{};
    var logger: Logger = try .init(gpa, &.{&a.sink}, .{ .limit = .{ .first = 1 }, .keep = .{} });
    logger.deinit(testing.io);
}
