//! Levels by scope and by sink: what is written, what is asked, and a change while tasks log. What is to be written
//! is at info or above, which every build mode's compile-time floor admits.
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const expect = @import("shakedown").expect;
const blackbox = @import("../blackbox.zig");
const Logger = blackbox.Logger;
const Levels = blackbox.Levels;

/// A text sink over memory of the test's.
const Lines = struct {
    out: std.Io.Writer.Allocating,
    text: blackbox.TextSink,

    fn init(lines: *Lines) void {
        lines.out = .init(testing.allocator);
        lines.text = .init(&lines.out.writer, .{});
    }

    fn deinit(lines: *Lines) void {
        lines.out.deinit();
    }

    fn count(lines: *Lines) usize {
        return std.mem.count(u8, lines.out.written(), "\n");
    }

    fn holds(lines: *Lines, text: []const u8) bool {
        return std.mem.find(u8, lines.out.written(), text) != null;
    }
};

test "levels: a scope's own level, off among them, and what is asked is what is written" {
    const io = testing.io;
    var a: Lines = undefined;
    a.init();
    defer a.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&a.text.sink}, .{ .level = .err });
    defer logger.deinit(io);
    const http = logger.scoped(.http);
    const db = logger.scoped(.db);
    try testing.expect(!http.enabled(.info));
    try logger.setLevels(.{ .default = .err, .scopes = &.{ .{ .name = "http", .level = .info }, .{ .name = "db", .level = null } } });
    try testing.expect(http.enabled(.info));
    try testing.expect(!http.enabled(.debug));
    try testing.expect(!db.enabled(.err));
    try testing.expect(logger.scoped(.other).enabled(.err));
    try testing.expect(!logger.scoped(.other).enabled(.warn));
    http.info(io, "written", .{});
    http.debug(io, "hidden", .{});
    db.err(io, "hidden", .{});
    logger.scoped(.other).warn(io, "hidden", .{});
    logger.scoped(.other).err(io, "written too", .{});
    try expect.equal(@as(usize, 2), a.count());
    // A span and its records are its scope's.
    var span = http.span(io, .info, "request", .{});
    try testing.expect(span.enabled(.info) and !span.enabled(.debug));
    span.info(io, "in it", .{});
    span.end(io);
    try expect.equal(@as(usize, 4), a.count());
    // Back to one level for every scope.
    logger.setLevel(.err);
    try testing.expect(!http.enabled(.warn) and db.enabled(.err));
    http.warn(io, "hidden", .{});
    try expect.equal(@as(usize, 4), a.count());
}

test "levels: a sink takes what its own levels let through, and what none takes is off" {
    const io = testing.io;
    var console: Lines = undefined;
    console.init();
    defer console.deinit();
    var file: Lines = undefined;
    file.init();
    defer file.deinit();
    var logger: Logger = try .init(testing.allocator, &.{ &console.text.sink, &file.text.sink }, .{ .level = .trace });
    defer logger.deinit(io);
    try logger.setSinkLevels(0, .{ .default = .err });
    try logger.setSinkLevels(1, .{ .default = .warn, .scopes = &.{.{ .name = "http", .level = .info }} });
    const http = logger.scoped(.http);
    const db = logger.scoped(.db);
    http.info(io, "a", .{});
    db.warn(io, "b", .{});
    http.err(io, "c", .{});
    try expect.equal(@as(usize, 1), console.count());
    try expect.equal(@as(usize, 3), file.count());
    // The logger's levels let both through; no sink takes them.
    try testing.expect(!db.enabled(.info));
    try testing.expect(!http.enabled(.debug));
    // The logger's levels still stand above a sink's.
    logger.setLevel(.err);
    http.warn(io, "d", .{});
    try testing.expect(!http.enabled(.warn));
    try expect.equal(@as(usize, 3), file.count());
}

test "levels: more scopes than the logger has room for are refused, and nothing changes" {
    const io = testing.io;
    var a: Lines = undefined;
    a.init();
    defer a.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&a.text.sink}, .{ .max_scope_levels = 1 });
    defer logger.deinit(io);
    try logger.setLevels(.{ .default = .warn, .scopes = &.{.{ .name = "http", .level = .info }} });
    try expect.failure(error.TooManyScopes, logger.setLevels(.{ .default = null, .scopes = &.{ .{ .name = "a", .level = .err }, .{ .name = "b", .level = .err } } }));
    try testing.expect(logger.scoped(.http).enabled(.info));
    try testing.expect(logger.scoped(.a).enabled(.warn) and !logger.scoped(.a).enabled(.info));
}

test "levels: a logger's memory runs out at each step" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var out: std.Io.Writer.Discarding = .init(&.{});
            var text: blackbox.TextSink = .init(&out.writer, .{});
            var logger: Logger = try .init(gpa, &.{&text.sink}, .{ .delivery = .{ .queued = .{} } });
            logger.deinit(testing.io);
        }
    }.run, .{});
}

test "levels: a change while tasks log leaves every scope at its old level or its new one" {
    const io = testing.io;
    var a: Lines = undefined;
    a.init();
    defer a.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&a.text.sink}, .{});
    defer logger.deinit(io);
    const always: Levels.Scope = .{ .name = "always", .level = .info };
    try logger.setLevels(.{ .default = .warn, .scopes = &.{always} });
    const Task = struct {
        fn log(l: *Logger, tio: Io) void {
            for (0..200) |_| {
                l.scoped(.always).info(tio, "kept", .{});
                l.scoped(.never).info(tio, "hidden", .{});
            }
        }
    };
    var first = io.async(Task.log, .{ &logger, io });
    defer first.await(io);
    for (0..200) |i| {
        // `always` keeps its cell while others come and go beside it.
        const other: Levels.Scope = .{ .name = if (i % 2 == 0) "even" else "odd", .level = .trace };
        try logger.setLevels(.{ .default = .warn, .scopes = &.{ other, always } });
    }
    first.await(io);
    try expect.equal(@as(usize, 200), a.count());
    try testing.expect(!a.holds("hidden"));
}
