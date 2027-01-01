//! The newest records held for a crash handler (`Options.tail`): which records it has, how they read, and reading
//! them while others write, in the middle of a call and beside threads that stopped in one. Records are at info or
//! above, which every build mode's compile-time floor admits.
const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const blackbox = @import("../blackbox.zig");
const Tail = @import("../Tail.zig");
const Logger = blackbox.Logger;

/// What the tail writes, into `buffer`.
fn read(logger: *const Logger, buffer: []u8) ![]const u8 {
    var w: Io.Writer = .fixed(buffer);
    try logger.tail(&w);
    return w.buffered();
}

test "tail: what was logged, as the text sink writes it, spans and std.log's records too" {
    const io = testing.io;
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: blackbox.TextSink = .init(&out.writer, .{});
    var logger: Logger = try .init(testing.allocator, &.{&sink.sink}, .{ .tail = .{} });
    defer logger.deinit(io);
    var buffer: [16 << 10]u8 = undefined;
    try testing.expectEqualStrings("", try read(&logger, &buffer));
    const log = logger.scoped(.http);
    log.info(io, "listening", .{ .port = 8080, .tls = false });
    var span = log.span(io, .info, "request", .{ .path = "/index.html" });
    span.warn(io, "slow", .{ .took_ms = 900 });
    span.end(io);
    {
        const producer = try logger.producer(io, testing.allocator, .literal("1KiB"));
        defer producer.release(io);
        producer.scoped(.worker).info(io, "step", .{ .list = [_]u8{ 1, 2, 3 } });
    }
    blackbox.std_log.install(&logger);
    blackbox.std_log.logFn(.info, .lib, "opened {s}", .{"settings.json"});
    blackbox.std_log.uninstall();
    try expect.equal(@as(usize, 5), std.mem.count(u8, out.written(), "\n"));
    try testing.expectEqualStrings(out.written(), try read(&logger, &buffer));
    // Reading takes nothing out.
    try testing.expectEqualStrings(out.written(), try read(&logger, &buffer));
}

test "tail: nothing without the option" {
    var logger: Logger = try .init(testing.allocator, &.{}, .{});
    defer logger.deinit(testing.io);
    logger.scoped(.http).info(testing.io, "gone", .{});
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("", try read(&logger, &buffer));
}

test "tail: the newest lines that fit, whole, whatever their lengths" {
    const io = testing.io;
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: blackbox.TextSink = .init(&out.writer, .{});
    var logger: Logger = try .init(testing.allocator, &.{&sink.sink}, .{ .tail = .{ .bytes = .literal("2KiB") } });
    defer logger.deinit(io);
    const filler: [700]u8 = @splat('x');
    var buffer: [2 << 10]u8 = undefined;
    for (0..500) |n| {
        logger.scoped(.http).info(io, "k", .{ .n = n, .filler = filler[0 .. (n * 37) % filler.len] });
        const held = try read(&logger, &buffer);
        const all = out.written();
        try testing.expect(std.mem.endsWith(u8, all, held));
        if (held.len == all.len) continue;
        // It begins where a line does, and the line before it would not have fitted.
        const before = all[0 .. all.len - held.len];
        try testing.expect(held.len > 0 and before[before.len - 1] == '\n');
        const line = before.len - (if (std.mem.findScalarLast(u8, before[0 .. before.len - 1], '\n')) |end| end + 1 else 0);
        try testing.expect(held.len + line > buffer.len);
    }
    try expect.equal(@as(u64, 0), logger.status().not_in_tail.raw());
}

test "tail: a long record is cut there at a kilobyte, and whole in the sinks" {
    const io = testing.io;
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: blackbox.TextSink = .init(&out.writer, .{});
    var logger: Logger = try .init(testing.allocator, &.{&sink.sink}, .{ .tail = .{} });
    defer logger.deinit(io);
    var long: [3000]u8 = undefined;
    for (0..1000) |i| long[i * 3 ..][0..3].* = "€".*;
    var buffer: [16 << 10]u8 = undefined;
    // Around every length at which a record, or the line of one, is cut.
    for (900..1100) |len| {
        out.clearRetainingCapacity();
        const text = long[0 .. len / 3 * 3];
        logger.scoped(.http).info(io, "long", .{ .n = len, .text = text, .after = @as(u8, 7) });
        try testing.expect(std.mem.find(u8, out.written(), text) != null);
        const held = try read(&logger, &buffer);
        const line = if (std.mem.findScalarLast(u8, held[0 .. held.len - 1], '\n')) |before| held[before + 1 ..] else held;
        var start: [32]u8 = undefined;
        try testing.expect(std.mem.find(u8, line, try std.mem.print(&start, " long n={d} ", .{len})) != null);
        try testing.expect(line.len <= 1024 and std.unicode.utf8ValidateSlice(line));
        if (!std.mem.eql(u8, line, out.written())) try testing.expect(std.mem.find(u8, line, "…") != null and line.len > 1000);
        if (len < 930) try testing.expectEqualStrings(out.written(), line);
    }
    out.clearRetainingCapacity();
    logger.scoped(.http).info(io, "longest", .{ .text = &long, .nested = .{ .also = &long } });
    try testing.expect(std.mem.count(u8, out.written(), &long) == 2);
    try expect.equal(@as(u64, 0), logger.status().cut.raw());
}

test "tail: a level of its own, below the logger's and every sink's, and no record a limit left out" {
    const io = testing.io;
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: blackbox.TextSink = .init(&out.writer, .{});
    var logger: Logger = try .init(testing.allocator, &.{&sink.sink}, .{ .level = .err, .tail = .{ .level = .warn }, .limit = .{ .first = 1, .up_to = .err } });
    defer logger.deinit(io);
    const log = logger.scoped(.http);
    try testing.expect(log.enabled(.warn) and !log.enabled(.info));
    log.warn(io, "held", .{});
    log.info(io, "below", .{});
    for (0..3) |_| log.err(io, "written", .{});
    // Lower in the sinks than in the tail.
    try logger.setLevels(.{ .default = .info });
    log.info(io, "only written", .{});
    var buffer: [16 << 10]u8 = undefined;
    const held = try read(&logger, &buffer);
    try expect.equal(@as(usize, 1), std.mem.count(u8, held, "http: held\n"));
    try expect.equal(@as(usize, 2), std.mem.count(u8, held, "\n"));
    try expect.equal(@as(usize, 1), std.mem.count(u8, held, "http: written\n"));
    try expect.equal(@as(usize, 0), std.mem.count(u8, out.written(), "held"));
    try expect.equal(@as(usize, 1), std.mem.count(u8, out.written(), "only written"));
}

test "tail: a record a full queue dropped is there, and the count of the dropped" {
    const io = testing.io;
    var held_up: HeldUp = .{};
    var logger: Logger = try .init(testing.allocator, &.{&held_up.sink}, .{ .max_record = .literal("1KiB"), .delivery = .{ .queued = .{ .capacity = .literal("2KiB"), .when_full = .drop } }, .tail = .{} });
    defer logger.deinit(io);
    defer held_up.go.set(io);
    try logger.start(io);
    // A record logged before the drain runs is written at the call.
    while (!logger.core.draining()) io.sleep(.fromMicroseconds(10), .awake) catch {};
    const log = logger.scoped(.http);
    log.info(io, "first", .{});
    held_up.given.waitUncancelable(io);
    // The drain stands in the sink, so nothing leaves the queue.
    var n: u32 = 0;
    while (logger.status().dropped.raw() == 0) : (n += 1) log.info(io, "queued", .{ .n = n });
    var buffer: [16 << 10]u8 = undefined;
    var expected: [64]u8 = undefined;
    try testing.expect(std.mem.endsWith(u8, try read(&logger, &buffer), try std.mem.print(&expected, "queued n={d}\n", .{n - 1})));
    held_up.go.set(io);
    logger.stop(io);
    try testing.expect(std.mem.find(u8, try read(&logger, &buffer), "blackbox: records dropped dropped=1\n") != null);
}

/// A sink that waits at its first record.
const HeldUp = struct {
    sink: blackbox.Sink = .{ .vtable = &.{ .write = write, .flush = flush } },
    given: Io.Event = .unset,
    go: Io.Event = .unset,

    fn write(sink: *blackbox.Sink, io: Io, _: *const blackbox.Record) blackbox.Sink.WriteError!void {
        const h: *HeldUp = @alignCast(@fieldParentPtr("sink", sink));
        h.given.set(io);
        h.go.waitUncancelable(io);
    }

    fn flush(_: *blackbox.Sink, _: Io) blackbox.Sink.WriteError!void {}
};

/// Reads the tail wherever a call has written half a record into it, as a crash there would.
const Halfway = struct {
    logger: *const Logger,
    buffer: [16 << 10]u8 = undefined,
    held: usize = 0,
    reached: usize = 0,

    fn driver(h: *Halfway) aegis.points.Driver {
        return .{ .context = h, .vtable = &.{ .fault = fault, .shorten = shorten, .yield = yield, .reached = mark } };
    }

    fn yield(context: *anyopaque, point: aegis.points.Point) void {
        if (!std.mem.eql(u8, point.name, @tagName(Tail.Point.half_written))) return;
        const h: *Halfway = @ptrCast(@alignCast(context));
        h.held = if (read(h.logger, &h.buffer)) |records| records.len else |_| 0;
        h.reached += 1;
    }

    fn fault(_: *anyopaque, _: aegis.points.Point) bool {
        return false;
    }

    fn shorten(_: *anyopaque, _: aegis.points.Point, n: usize) usize {
        return n;
    }

    fn mark(_: *anyopaque, _: aegis.points.Point) void {}
};

test "tail: read in the middle of a call, it has every record before that one" {
    const io = testing.io;
    var logger: Logger = try .init(testing.allocator, &.{}, .{ .tail = .{ .bytes = .literal("1KiB") } });
    defer logger.deinit(io);
    var halfway: Halfway = .{ .logger = &logger };
    const driver = halfway.driver();
    try aegis.points.install(&driver);
    defer aegis.points.uninstall(&driver);
    const filler: [600]u8 = @splat('x');
    var before: [1 << 10]u8 = undefined;
    for (0..100) |n| {
        const held = try read(&logger, &before);
        const len = (n * 61) % filler.len;
        logger.scoped(.http).info(io, "r", .{ .n = n, .filler = filler[0..len] });
        try expect.equal(n + 1, halfway.reached);
        // Whole lines, the newest of those there were; the record being written is over the oldest.
        const seen = halfway.buffer[0..halfway.held];
        try testing.expect(std.mem.endsWith(u8, held, seen));
        if (n > 0) try testing.expect(seen.len > 0);
    }
}

/// What each of the threads below logs: a text that follows from its number, so a line made of two records shows.
fn letters(task: usize, n: usize, buffer: *[400]u8) []const u8 {
    const len = (task * 131 + n * 17) % buffer.len;
    @memset(buffer[0..len], 'a' + @as(u8, @intCast((task * 7 + n) % 26)));
    return buffer[0..len];
}

fn logMany(logger: *Logger, io: Io, task: usize, count: usize) void {
    var buffer: [400]u8 = undefined;
    for (0..count) |n| logger.scoped(.http).info(io, "r", .{ .task = task, .n = n, .text = letters(task, n, &buffer) });
}

test "tail: read while threads log, every line is one record's and each thread's are in order" {
    const io = testing.io;
    const tasks = 4;
    const count = 2000;
    var logger: Logger = try .init(testing.allocator, &.{}, .{ .tail = .{ .bytes = .literal("4KiB") } });
    defer logger.deinit(io);
    var threads: [tasks]Io.Future(void) = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |*thread| thread.cancel(io);
    for (&threads, 0..) |*thread, task| {
        thread.* = try io.concurrent(logMany, .{ &logger, io, task, count });
        started += 1;
    }
    while (try checkLines(&logger) < count - 1) {}
    for (&threads) |*thread| thread.await(io);
    try expect.equal(@as(usize, count - 1), try checkLines(&logger));
}

/// Checks every line, and returns the highest number any thread gave one, or zero.
fn checkLines(logger: *const Logger) !usize {
    var buffer: [4 << 10]u8 = undefined;
    const held = try read(logger, &buffer);
    var next: [4]usize = @splat(0);
    var highest: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, held, '\n');
    while (lines.next()) |line| {
        const fields = line[(std.mem.find(u8, line, "http: r task=") orelse return error.NotALine) + "http: r task=".len ..];
        const task = try std.fmt.parseInt(usize, fields[0..1], 10);
        const end = std.mem.findScalarPos(u8, fields, 4, ' ') orelse return error.NotALine;
        const n = try std.fmt.parseInt(usize, fields["0 n=".len..end], 10);
        var text: [400]u8 = undefined;
        const want = letters(task, n, &text);
        const got = std.mem.trim(u8, fields[end + " text=".len ..], "\"");
        try testing.expectEqualStrings(want, got);
        try testing.expect(n >= next[task]);
        next[task] = n + 1;
        highest = @max(highest, n);
    }
    return highest;
}

/// Stops threads that have written half a record into the tail, until it is told to let them go on.
const Stopping = struct {
    io: Io,
    logger: *Logger,
    /// Whether the next thread there is to stop.
    armed: std.atomic.Value(bool) = .init(false),
    stopped: Io.Semaphore = .{},
    go: Io.Event = .unset,
    threads: [3]Io.Future(void) = undefined,
    started: usize = 0,

    fn driver(s: *Stopping) aegis.points.Driver {
        return .{ .context = s, .vtable = &.{ .fault = Halfway.fault, .shorten = Halfway.shorten, .yield = yield, .reached = Halfway.mark } };
    }

    fn yield(context: *anyopaque, point: aegis.points.Point) void {
        if (!std.mem.eql(u8, point.name, @tagName(Tail.Point.half_written))) return;
        const s: *Stopping = @ptrCast(@alignCast(context));
        if (!s.armed.swap(false, .acq_rel)) return;
        s.stopped.post(s.io);
        s.go.waitUncancelable(s.io);
    }

    /// Starts a thread that logs the longest record the tail takes, and returns once it stands in the middle of it.
    fn stopOne(s: *Stopping) !void {
        s.armed.store(true, .release);
        s.threads[s.started] = try s.io.concurrent(logLongest, .{ s.logger, s.io });
        s.started += 1;
        s.stopped.waitUncancelable(s.io);
    }

    fn end(s: *Stopping) void {
        s.go.set(s.io);
        for (s.threads[0..s.started]) |*thread| thread.await(s.io);
    }
};

fn logLongest(logger: *Logger, io: Io) void {
    const filler: [1000]u8 = @splat('x');
    logger.scoped(.http).info(io, "longest", .{ .filler = &filler });
}

test "tail: a thread stopped in the middle of the longest record keeps no other out of the smallest tail" {
    const io = testing.io;
    var logger: Logger = try .init(testing.allocator, &.{}, .{ .tail = .{ .bytes = .literal("1KiB") } });
    defer logger.deinit(io);
    var stopping: Stopping = .{ .io = io, .logger = &logger };
    const driver = stopping.driver();
    try aegis.points.install(&driver);
    defer aegis.points.uninstall(&driver);
    defer stopping.end();
    try stopping.stopOne();
    var buffer: [1 << 10]u8 = undefined;
    for (0..1000) |n| {
        logger.scoped(.http).info(io, "r", .{ .n = n });
        var expected: [32]u8 = undefined;
        try testing.expect(std.mem.endsWith(u8, try read(&logger, &buffer), try std.mem.print(&expected, "http: r n={d}\n", .{n})));
    }
    try expect.equal(@as(u64, 0), logger.status().not_in_tail.raw());
}

test "tail: a record no room is found for is counted, and there once the stopped threads have gone on" {
    const io = testing.io;
    var logger: Logger = try .init(testing.allocator, &.{}, .{ .tail = .{ .bytes = .literal("1KiB") } });
    defer logger.deinit(io);
    var stopping: Stopping = .{ .io = io, .logger = &logger };
    const driver = stopping.driver();
    try aegis.points.install(&driver);
    defer aegis.points.uninstall(&driver);
    var buffer: [1 << 10]u8 = undefined;
    {
        defer stopping.end();
        // Three of them have all but a few hundred bytes of the smallest tail there is.
        for (0..3) |_| try stopping.stopOne();
        logLongest(&logger, io);
        try expect.equal(@as(u64, 1), logger.status().not_in_tail.raw());
        try testing.expectEqualStrings("", try read(&logger, &buffer));
    }
    logLongest(&logger, io);
    try expect.equal(@as(u64, 1), logger.status().not_in_tail.raw());
    try expect.equal(@as(usize, 1), std.mem.count(u8, try read(&logger, &buffer), "http: longest"));
}

test "tail: a sink's failure is there" {
    const io = testing.io;
    const Failing = struct {
        fn write(_: *blackbox.Sink, _: Io, _: *const blackbox.Record) blackbox.Sink.WriteError!void {
            return error.WriteFailed;
        }
        fn flush(_: *blackbox.Sink, _: Io) blackbox.Sink.WriteError!void {}
    };
    var failing: blackbox.Sink = .{ .vtable = &.{ .write = Failing.write, .flush = Failing.flush } };
    var logger: Logger = try .init(testing.allocator, &.{&failing}, .{ .tail = .{} });
    defer logger.deinit(io);
    logger.scoped(.http).info(io, "r", .{});
    var buffer: [1 << 10]u8 = undefined;
    const held = try read(&logger, &buffer);
    try testing.expect(std.mem.find(u8, held, "http: r\n") != null);
    try testing.expect(std.mem.find(u8, held, "blackbox: sink failed sink=0 error=WriteFailed\n") != null);
}

test "tail: running out of memory leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, made, .{});
}

fn made(gpa: std.mem.Allocator) !void {
    var logger: Logger = try .init(gpa, &.{}, .{ .keep = .{}, .limit = .{ .first = 1 }, .tail = .{} });
    logger.deinit(testing.io);
}
