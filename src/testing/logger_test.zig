//! Delivery: records at the call and through queues, producers' rings, spans, the `std.log`
//! backend, sinks that fail; and under shakedown's simulated schedules, every record rendered
//! exactly once per sink or counted as dropped, in each producer's order, with the drain stopping
//! at any point.
const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const expect = @import("shakedown").expect;
const blackbox = @import("../blackbox.zig");
const shakedown = @import("shakedown");
const gen = shakedown.gen;
const aegis = @import("aegis");
const Core = @import("../Core.zig");
const Logger = blackbox.Logger;

/// A sink that keeps what each record says, or fails when told to.
const Collect = struct {
    sink: blackbox.Sink = .{ .vtable = &vtable },
    gpa: std.mem.Allocator,
    seen: std.ArrayList(Seen) = .empty,
    lines: std.Io.Writer.Allocating,
    failing: bool = false,
    /// Takes records and fails to hand them on.
    stuck: bool = false,
    /// How many records it had seen when it was last flushed.
    flushed: usize = 0,
    /// How often it was flushed.
    flushes: usize = 0,
    /// How long it takes over a record, if any time.
    takes: ?Io.Duration = null,
    /// Set when it is given a record, if anything waits for one.
    given: ?*Io.Event = null,

    const Seen = struct { task: u64, seq: u64, level: blackbox.Level, message: []const u8, span: ?u64, trace: ?u128 };
    const vtable: blackbox.Sink.VTable = .{ .write = write, .flush = flush };

    fn init(gpa: std.mem.Allocator) Collect {
        return .{ .gpa = gpa, .lines = .init(gpa) };
    }

    fn deinit(c: *Collect) void {
        c.seen.deinit(c.gpa);
        c.lines.deinit();
    }

    fn write(sink: *blackbox.Sink, io: Io, record: *const blackbox.Record) blackbox.Sink.WriteError!void {
        const c: *Collect = @alignCast(@fieldParentPtr("sink", sink));
        if (c.given) |event| event.set(io);
        if (c.takes) |d| io.sleep(d, .awake) catch {};
        if (c.failing) return error.WriteFailed;
        var seen: Seen = .{ .task = 0, .seq = 0, .level = record.level, .message = record.message().bytes, .span = if (record.span) |s| s.raw() else null, .trace = if (record.trace) |t| t.raw() else null };
        var it = record.fields();
        while (it.next()) |f| {
            if (std.mem.eql(u8, f.name, "task")) seen.task = f.value.uint;
            if (std.mem.eql(u8, f.name, "seq")) seen.seq = f.value.uint;
        }
        c.seen.append(c.gpa, seen) catch return error.WriteFailed;
        try @import("../sink/text.zig").render(&c.lines.writer, record, .{});
    }

    fn flush(sink: *blackbox.Sink, io: Io) blackbox.Sink.WriteError!void {
        _ = io;
        const c: *Collect = @alignCast(@fieldParentPtr("sink", sink));
        if (c.stuck) return error.WriteFailed;
        c.flushed = c.seen.items.len;
        c.flushes += 1;
    }

    fn text(c: *Collect) []const u8 {
        return c.lines.written();
    }
};

test "logger: synchronous records pass the run-time level and reach every sink" {
    const io = testing.io;
    var a: Collect = .init(testing.allocator);
    defer a.deinit();
    var b: Collect = .init(testing.allocator);
    defer b.deinit();
    var logger: Logger = try .init(testing.allocator, &.{ &a.sink, &b.sink }, .{ .level = .info });
    defer logger.deinit(io);
    const log = logger.scoped(.http);
    log.debug(io, "hidden", .{});
    log.info(io, "answered", .{ .status = 200 });
    logger.setLevel(.warn);
    log.info(io, "hidden", .{});
    log.warn(io, "slow", .{ .took_ms = 900 });
    try expect.equal(@as(usize, 2), a.seen.items.len);
    try expect.equal(@as(usize, 2), b.seen.items.len);
    try testing.expect(std.mem.find(u8, a.text(), " INFO  http: answered status=200\n") != null);
    try testing.expect(std.mem.find(u8, a.text(), " WARN  http: slow took_ms=900\n") != null);
}

test "logger: a failing sink is counted, reported to the others, and tried again" {
    const io = testing.io;
    var good: Collect = .init(testing.allocator);
    defer good.deinit();
    var bad: Collect = .init(testing.allocator);
    defer bad.deinit();
    bad.failing = true;
    var logger: Logger = try .init(testing.allocator, &.{ &good.sink, &bad.sink }, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.app);
    log.info(io, "one", .{});
    log.info(io, "two", .{});
    try expect.equal(@as(u64, 2), logger.sinkStatus(1).failures.raw());
    try expect.equal(@as(?anyerror, error.WriteFailed), logger.sinkStatus(1).first);
    // The first failure of the run is reported once.
    try expect.equal(@as(usize, 3), good.seen.items.len);
    try testing.expectEqualStrings("sink failed", good.seen.items[1].message);
    bad.failing = false;
    log.info(io, "three", .{});
    try expect.equal(@as(usize, 1), bad.seen.items.len);
}

test "logger: a sink that takes records and fails to hand them on is reported once, until it hands one on" {
    const io = testing.io;
    var good: Collect = .init(testing.allocator);
    defer good.deinit();
    var bad: Collect = .init(testing.allocator);
    defer bad.deinit();
    bad.stuck = true;
    var logger: Logger = try .init(testing.allocator, &.{ &good.sink, &bad.sink }, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.app);
    for (0..3) |_| log.info(io, "r", .{});
    try expect.equal(@as(u64, 3), logger.sinkStatus(1).failures.raw());
    try expect.equal(@as(usize, 4), good.seen.items.len);
    try testing.expectEqualStrings("sink failed", good.seen.items[1].message);
    // Handed on, then stuck again: a new run, and its own report.
    bad.stuck = false;
    log.info(io, "r", .{});
    bad.stuck = true;
    log.info(io, "r", .{});
    try expect.equal(@as(usize, 7), good.seen.items.len);
    // The report is handed on when the call returns, though its sink was flushed before the other failed.
    try expect.equal(@as(usize, 7), good.flushed);
    try testing.expectEqualStrings("sink failed", good.seen.items[6].message);
}

test "logger: a text past max_record is cut, marked and counted" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .max_record = .literal("1KiB") });
    defer logger.deinit(io);
    const long: [3000]u8 = @splat('x');
    logger.scoped(.app).info(io, "long", .{ .body = &long });
    try expect.equal(@as(u64, 1), logger.status().cut.raw());
    try testing.expect(std.mem.endsWith(u8, c.text(), "x\"…\n"));
}

test "logger: a std.log message past max_record ends in … as a field does" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .max_record = .literal("1KiB") });
    defer logger.deinit(io);
    blackbox.std_log.install(&logger);
    defer blackbox.std_log.uninstall();
    const long: [2000]u8 = @splat('x');
    blackbox.std_log.logFn(.info, .lib, "{s}", .{&long});
    blackbox.std_log.logFn(.info, .lib, "{s}", .{long[0..5]});
    try expect.equal(@as(u64, 1), logger.status().cut.raw());
    var lines = std.mem.splitScalar(u8, c.text(), '\n');
    try testing.expect(std.mem.endsWith(u8, lines.next().?, "x…"));
    try testing.expect(std.mem.endsWith(u8, lines.next().?, " lib: xxxxx"));
}

/// `n` fields of a number each.
fn Numbers(comptime n: usize) type {
    @setEvalBranchQuota(100_000);
    var names: [n][]const u8 = undefined;
    for (&names, 0..) |*name, i| name.* = std.fmt.comptimePrint("n{d}", .{i});
    return @Struct(.auto, null, &names, &@splat(u64), &@splat(.{}));
}

test "logger: a call with more fields than max_record holds leaves out the last ones, and counts it" {
    const io = testing.io;
    var numbers: Numbers(60) = undefined;
    inline for (@typeInfo(Numbers(60)).@"struct".field_names, 0..) |name, i| @field(numbers, name) = i;
    for ([_]Logger.Delivery{ .sync, .{ .queued = .{ .capacity = .literal("1KiB"), .when_full = .drop } } }) |to| {
        var c: Collect = .init(testing.allocator);
        defer c.deinit();
        var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .max_record = .literal("1KiB"), .delivery = to });
        defer logger.deinit(io);
        // The drain's state, set by hand: the record queues, and `flush` renders it.
        if (to == .queued) logger.core.state.store(.running, .seq_cst);
        logger.scoped(.app).info(io, "statistics", numbers);
        logger.flush(io);
        logger.core.state.store(.stopped, .seq_cst);
        try expect.equal(@as(usize, 1), c.seen.items.len);
        try expect.equal(@as(u64, 1), logger.status().cut.raw());
        try expect.equal(@as(u64, 0), logger.status().dropped.raw());
        try testing.expect(std.mem.find(u8, c.text(), " n0=0 n1=1 ") != null);
        try testing.expect(std.mem.find(u8, c.text(), " n59=") == null);
    }
}

test "logger: spans carry their ids, late fields, a duration and their parent" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.http);
    var span = log.span(io, .info, "request", .{ .path = "/" });
    span.info(io, "inside", .{});
    var child = span.child(io, "query", .{});
    child.end(io);
    span.record(.{ .status = 200 });
    span.end(io);
    try expect.equal(@as(usize, 3), c.seen.items.len);
    const inside = c.seen.items[0];
    try expect.equal(span.id.raw(), inside.span.?);
    try expect.equal(span.trace_id.raw(), inside.trace.?);
    try expect.equal(span.trace_id.raw(), c.seen.items[1].trace.?);
    const lines = c.text();
    try testing.expect(std.mem.find(u8, lines, "http: inside trace=") != null);
    try testing.expect(std.mem.find(u8, lines, "http: query duration=") != null);
    var digits: [16]u8 = undefined;
    const parent = try std.mem.print(&digits, "{x:0>16}", .{span.id.raw()});
    const given = std.mem.find(u8, lines, " parent=").? + " parent=".len;
    try testing.expectEqualStrings(parent, lines[given..][0..16]);
    try testing.expect(std.mem.find(u8, lines, "http: request path=/ status=200 duration=") != null);
}

test "logger: a span with more fields than its buffer holds keeps the first ones, its duration and its parent" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{});
    defer logger.deinit(io);
    var numbers: Numbers(60) = undefined;
    inline for (@typeInfo(Numbers(60)).@"struct".field_names, 0..) |name, i| @field(numbers, name) = i;
    var span = logger.scoped(.app).span(io, .info, "work", .{});
    var child = span.child(io, "statistics", numbers);
    child.end(io);
    try expect.equal(@as(usize, 1), c.seen.items.len);
    try expect.equal(@as(u64, 1), logger.status().cut.raw());
    const line = c.text();
    try testing.expect(std.mem.find(u8, line, "app: statistics n0=0 n1=1 ") != null);
    try testing.expect(std.mem.find(u8, line, " n59=") == null);
    try testing.expect(std.mem.find(u8, line, " duration=") != null);
    try testing.expect(std.mem.find(u8, line, " parent=") != null);
    span.end(io);
    try expect.equal(@as(u64, 1), logger.status().cut.raw());
}

test "logger: a span joins the trace of the context it is given, and hands it on" {
    const io = testing.io;
    var a: Collect = .init(testing.allocator);
    defer a.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&a.sink}, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.http);
    const header = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-00";
    var span = log.spanUnder(io, .info, "request", .parse(header, "a=b"), .{});
    try expect.equal(@as(u128, 0x0af7651916cd43dd8448eb211c80319c), span.trace_id.raw());
    try expect.equal(@as(u64, 0xb7ad6b7169203331), span.parent.?.raw());
    try testing.expect(!span.sampled);
    var child = span.child(io, "call", .{});
    // What the next service gets: this trace, with the child as its parent.
    const next = child.context();
    try expect.equal(span.trace_id.raw(), next.trace.raw());
    try expect.equal(child.id.raw(), next.parent.raw());
    try testing.expect(!next.sampled);
    try testing.expectEqualStrings("a=b", next.state);
    child.end(io);
    span.end(io);
    try expect.equal(@as(?u128, 0x0af7651916cd43dd8448eb211c80319c), a.seen.items[1].trace);
    try testing.expect(std.mem.find(u8, a.text(), " parent=b7ad6b7169203331 ") != null);
    // A bad header begins a trace.
    var fresh = log.spanUnder(io, .info, "request", .parse("00-no", null), .{});
    try testing.expect(fresh.parent == null and fresh.sampled and fresh.random);
    try testing.expect(fresh.trace_id.raw() != span.trace_id.raw());
    fresh.end(io);
}

test "logger: a span below the floor writes nothing and still carries ids" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{});
    defer logger.deinit(io);
    var span = logger.scoped(.app).span(io, .trace, "quiet", .{});
    var child = span.child(io, "quieter", .{});
    child.end(io);
    span.end(io);
    try expect.equal(span.trace_id.raw(), child.trace_id.raw());
    try expect.equal(span.id.raw(), child.parent.?.raw());
    try expect.equal(@as(usize, 0), c.seen.items.len);
}

test "logger: queued records render through the drain and at the call once it stops" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .delivery = .{ .queued = .{} } });
    defer logger.deinit(io);
    const log = logger.scoped(.app);
    // No drain yet: at the call.
    log.info(io, "before", .{ .seq = 0 });
    try expect.equal(@as(usize, 1), c.seen.items.len);
    var drainer = try io.concurrent(Logger.drain, .{ &logger, io });
    var producer = try logger.producer(io, testing.allocator, .literal("4KiB"));
    for (1..200) |i| {
        if (i % 2 == 0) log.info(io, "shared", .{ .task = 0, .seq = i }) else producer.scoped(.app).info(io, "own", .{ .task = 1, .seq = i });
    }
    producer.release(io);
    try expect.failure(error.Canceled, drainer.cancel(io));
    log.info(io, "after", .{ .seq = 200 });
    try expect.equal(@as(usize, 201), c.seen.items.len);
    var last: [2]u64 = .{ 0, 0 };
    for (c.seen.items[1..200]) |s| {
        try testing.expect(s.seq > last[s.task]);
        last[s.task] = s.seq;
    }
}

test "logger: deinit renders what was queued and joins the drain" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    {
        var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .delivery = .{ .queued = .{} } });
        defer logger.deinit(io);
        try logger.start(io);
        const producer = try logger.producer(io, testing.allocator, .literal("64KiB"));
        defer producer.release(io);
        // Records queue once the drain runs.
        while (!logger.core.draining()) io.sleep(.fromMicroseconds(10), .awake) catch {};
        // The sink is held while they are written, so every one of them is left to the end.
        var held = logger.core.slots[0].sink.acquireUncancelable(io);
        defer held.deinit(io);
        for (0..50) |seq| {
            if (seq % 2 == 0) logger.scoped(.app).info(io, "shared", .{ .task = 0, .seq = seq }) else producer.scoped(.app).info(io, "own", .{ .task = 1, .seq = seq });
        }
        try expect.equal(@as(usize, 0), c.seen.items.len);
    }
    try expect.equal(@as(usize, 50), c.seen.items.len);
    // The drain's last turn handed them on before the logger was freed.
    try expect.equal(@as(usize, 50), c.flushed);
    var next: [2]u64 = .{ 0, 1 };
    for (c.seen.items) |seen| {
        try expect.equal(next[seen.task], seen.seq);
        next[seen.task] += 2;
    }
}

test "logger: a producer's ring is rendered and freed when release returns, the drain running" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    // The drain is slow over the record, and has the ring in hand when it is released.
    c.takes = .fromMilliseconds(20);
    var given: Io.Event = .unset;
    c.given = &given;
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .delivery = .{ .queued = .{} } });
    defer logger.deinit(io);
    try logger.start(io);
    while (!logger.core.draining()) io.sleep(.fromMicroseconds(10), .awake) catch {};
    // The ring's own allocator, gone before the logger is.
    var counting: testing.FailingAllocator = .init(testing.allocator, .{});
    const producer = try logger.producer(io, counting.allocator(), .literal("4KiB"));
    producer.scoped(.app).info(io, "one", .{ .seq = 1 });
    given.waitUncancelable(io);
    producer.scoped(.app).info(io, "two", .{ .seq = 2 });
    producer.release(io);
    try expect.equal(counting.allocations, counting.deallocations);
    logger.stop(io);
    try expect.equal(@as(usize, 2), c.seen.items.len);
    for (c.seen.items, 1..) |seen, seq| try expect.equal(@as(u64, seq), seen.seq);
}

test "logger: stop twice" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .delivery = .{ .queued = .{} } });
    defer logger.deinit(io);
    // With no drain started there is none to end.
    logger.stop(io);
    try logger.start(io);
    const log = logger.scoped(.app);
    log.info(io, "queued or at the call", .{ .seq = 0 });
    logger.stop(io);
    try expect.equal(@as(usize, 1), c.seen.items.len);
    logger.stop(io);
    // Later records render at the call.
    log.info(io, "at the call", .{ .seq = 1 });
    try expect.equal(@as(usize, 2), c.seen.items.len);
    for (c.seen.items, 0..) |seen, seq| try expect.equal(@as(u64, seq), seen.seq);
}

test "logger: start under sync does nothing" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{});
    defer logger.deinit(io);
    // An Io that has no task to give is never asked for one.
    try logger.start(.failing);
    try testing.expect(logger.drainer == null);
    logger.scoped(.app).info(io, "at the call", .{});
    try expect.equal(@as(usize, 1), c.seen.items.len);
    logger.stop(io);
}

test "logger: a start with no task to run on fails, and records render at the call" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .delivery = .{ .queued = .{} } });
    defer logger.deinit(io);
    try expect.failure(error.ConcurrencyUnavailable, logger.start(.failing));
    logger.scoped(.app).info(io, "at the call", .{});
    try expect.equal(@as(usize, 1), c.seen.items.len);
}

/// A logger started, `between` records logged, and stopped at once; then one more record.
///
/// This one and every simulated run below free their logger inside the simulation, on its `Io`,
/// since the drain is a task of it that no other `Io` can end. A run that ends early drops its
/// tasks where they stand and frees nothing, so what it held is the case's (`Case.gpa`).
const StartStop = struct {
    logger: Logger,
    collect: Collect,
    between: usize,

    fn main(r: *StartStop, io: Io) void {
        defer r.logger.deinit(io);
        r.logger.start(io) catch @panic("no concurrency");
        const log = r.logger.scoped(.sim);
        for (0..r.between) |seq| log.info(io, "r", .{ .task = 0, .seq = seq });
        r.logger.stop(io);
        log.info(io, "r", .{ .task = 0, .seq = r.between });
    }
};

fn startStop(between: usize, case: *shakedown.Case) !void {
    var r: StartStop = .{ .logger = undefined, .collect = .init(case.gpa), .between = between };
    r.logger = try .init(case.gpa, &.{&r.collect.sink}, .{ .delivery = .{ .queued = .{} } });
    const sim = try case.sim(.{});
    try expect.equal(shakedown.Sim.Outcome.finished, sim.run(StartStop.main, .{ &r, sim.io() }));
    try expect.equal(between + 1, r.collect.seen.items.len);
    for (r.collect.seen.items, 0..) |seen, seq| try expect.equal(@as(u64, seq), seen.seq);
    try expect.equal(r.collect.seen.items.len, r.collect.flushed);
}

test "logger: start then stop at once" {
    // On threads, where the task may not have begun when it is canceled.
    const io = testing.io;
    for (0..50) |_| {
        var c: Collect = .init(testing.allocator);
        defer c.deinit();
        var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .delivery = .{ .queued = .{} } });
        defer logger.deinit(io);
        try logger.start(io);
        logger.stop(io);
        logger.scoped(.app).info(io, "at the call", .{});
        try expect.equal(@as(usize, 1), c.seen.items.len);
    }
    // And under every schedule, with nothing logged in between and with a record.
    for ([_]usize{ 0, 1 }) |between| {
        const searched = try shakedown.explore(testing.allocator, between, startStop, .{});
        try testing.expect(searched.complete);
    }
}

/// A task that logs until the drain has ended, faster than the sink takes the records, so the queue
/// holds one whenever the drain looks; and a main task that stops the logger meanwhile.
const Endless = struct {
    logger: Logger,
    collect: Collect,
    own: bool,
    stopped: bool = false,
    logged: u64 = 0,
    dropped: u64 = 0,
    /// The turns that ended between the call of `stop` and its return.
    turns: usize = 0,

    fn main(r: *Endless, io: Io) void {
        defer {
            r.dropped = r.logger.status().dropped.raw();
            r.logger.deinit(io);
        }
        r.logger.start(io) catch @panic("no concurrency");
        while (!r.logger.core.draining()) io.sleep(.fromNanoseconds(1), .awake) catch {};
        var logging = io.concurrent(task, .{ r, io }) catch @panic("no concurrency");
        while (r.collect.seen.items.len < 20) io.sleep(.fromMicroseconds(1), .awake) catch {};
        const before = r.collect.flushes;
        r.logger.stop(io);
        // A record rendered at its call takes the sink some time, so none is flushed before this.
        r.turns = r.collect.flushes - before;
        r.stopped = true;
        logging.await(io);
    }

    fn task(r: *Endless, io: Io) void {
        const producer = if (r.own) r.logger.producer(io, r.collect.gpa, .literal("1KiB")) catch @panic("OOM") else null;
        while (!r.stopped) : (r.logged += 1) {
            if (producer) |p| p.scoped(.sim).info(io, "r", .{ .task = 0, .seq = r.logged }) else r.logger.scoped(.sim).info(io, "r", .{ .task = 0, .seq = r.logged });
            io.sleep(.fromNanoseconds(100), .awake) catch {};
        }
        if (producer) |p| p.release(io);
    }
};

fn endless(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const drop = gen.boolean(s);
    var r: Endless = .{ .logger = undefined, .collect = .init(case.gpa), .own = gen.boolean(s) };
    r.collect.takes = .fromMicroseconds(1);
    r.logger = try .init(case.gpa, &.{&r.collect.sink}, .{ .max_record = .literal("1KiB"), .delivery = .{ .queued = .{ .capacity = .literal("1KiB"), .when_full = if (drop) .drop else .block } } });
    // A drain that never ends reaches the step limit.
    const sim = try case.sim(.{ .max_steps = 100_000 });
    try expect.equal(shakedown.Sim.Outcome.finished, sim.run(Endless.main, .{ &r, sim.io() }));
    try testing.expect(r.turns <= 2);
    // Every record once and in order, or counted dropped, those logged beside the stop included.
    var next: u64 = 0;
    var rendered: u64 = 0;
    for (r.collect.seen.items) |seen| {
        if (!std.mem.eql(u8, seen.message, "r")) continue;
        try testing.expect(seen.seq >= next);
        next = seen.seq + 1;
        rendered += 1;
    }
    try expect.equal(r.logged, rendered + r.dropped);
    if (!drop) try expect.equal(@as(u64, 0), r.dropped);
    try expect.equal(r.collect.seen.items.len, r.collect.flushed);
}

test "logger: stop ends within two turns of the drain while a task logs without end" {
    try shakedown.check(testing.allocator, {}, endless, .{ .cases = 64, .seed = 0xe4d1e55 });
}

test "logger: std.log reaches the installed logger, and is counted before" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .level = .debug });
    defer logger.deinit(io);
    blackbox.std_log.install(&logger);
    blackbox.std_log.logFn(.info, .lib, "opened {s} in {d}ms", .{ "file", 3 });
    blackbox.std_log.uninstall();
    const before = logger.status().before_install.raw();
    blackbox.std_log.logFn(.debug, .lib, "with no logger", .{});
    try expect.equal(before + 1, logger.status().before_install.raw());
    try expect.equal(@as(usize, 1), c.seen.items.len);
    try testing.expectEqualStrings("opened file in 3ms", c.seen.items[0].message);
    try testing.expect(std.mem.find(u8, c.text(), " INFO  lib: opened file in 3ms\n") != null);
}

fn logOnce() void {
    blackbox.std_log.logFn(.info, .lib, "from a library's thread", .{});
}

test "logger: uninstall waits for the std.log calls that hold the logger" {
    const io = testing.io;
    var given: Io.Event = .unset;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    c.given = &given;
    c.takes = .fromMilliseconds(50);
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{});
    blackbox.std_log.install(&logger);
    var logging = try io.concurrent(logOnce, .{});
    given.waitUncancelable(io);
    // The other task's call is in the sink: it ends before the logger is let go.
    blackbox.std_log.uninstall();
    const seen = c.seen.items.len;
    const flushed = c.flushed;
    logging.await(io);
    logger.deinit(io);
    try expect.equal(@as(usize, 1), seen);
    try expect.equal(@as(usize, 1), flushed);
}

/// One simulated run: tasks logging through the shared queue or rings of their own, the drain
/// canceled at a point the schedule picks.
const Run = struct {
    logger: Logger,
    collect: Collect,
    tasks: usize,
    per_task: usize,
    rings: u64,
    stop_after: Io.Duration,
    /// Whether the drain runs until every task is done and every record rendered: then nothing
    /// may wait for the drain's stop to be rendered.
    settle: bool,
    /// Records rendered before the drain was canceled.
    before_stop: usize = 0,
    /// Set once the run has looked: a task holds its producer until then, so no release renders for
    /// the drain.
    looked: bool = false,
    /// Records the tasks have written.
    written: usize = 0,
    /// Records the logger counted dropped, read before it was freed.
    dropped: u64 = 0,

    fn main(run: *Run, io: Io) void {
        defer {
            run.dropped = run.logger.status().dropped.raw();
            run.logger.deinit(io);
        }
        var drainer = io.concurrent(Logger.drain, .{ &run.logger, io }) catch @panic("no concurrency");
        var group: Io.Group = .init;
        for (0..run.tasks) |t| group.concurrent(io, task, .{ run, io, t }) catch @panic("no concurrency");
        if (run.settle) {
            // Every record written, none released: what the drain renders now it renders awake.
            var spins: usize = 0;
            while (run.written < run.tasks * run.per_task and spins < 100_000) : (spins += 1)
                io.sleep(.fromMicroseconds(10), .awake) catch {};
            // A second of simulated time is ample for a drain that is awake.
            var waited: usize = 0;
            while (run.collect.seen.items.len < run.tasks * run.per_task and waited < 1000) : (waited += 1)
                io.sleep(.fromMilliseconds(1), .awake) catch {};
            run.before_stop = run.collect.seen.items.len;
            run.looked = true;
            group.await(io) catch {};
            drainer.cancel(io) catch {};
            return;
        }
        io.sleep(run.stop_after, .awake) catch {};
        drainer.cancel(io) catch {};
        group.await(io) catch {};
    }

    fn task(run: *Run, io: Io, t: usize) void {
        const own = (run.rings >> @intCast(t)) & 1 == 1;
        const producer = if (own) run.logger.producer(io, run.collect.gpa, .literal("1KiB")) catch @panic("OOM") else null;
        for (0..run.per_task) |seq| {
            if (producer) |p| p.scoped(.sim).info(io, "r", .{ .task = t, .seq = seq }) else run.logger.scoped(.sim).info(io, "r", .{ .task = t, .seq = seq });
            if (seq % 3 == t % 3) io.sleep(.fromNanoseconds(@intCast(1000 * (seq + 1))), .awake) catch {};
        }
        _ = @atomicRmw(usize, &run.written, .Add, run.per_task, .monotonic);
        if (run.settle) while (!run.looked) io.sleep(.fromMicroseconds(10), .awake) catch {};
        if (producer) |p| p.release(io);
    }
};

/// One case of the delivery property: its shape drawn from the case, its schedule the case's
/// simulation's, and the core's yield points (`Core.Point`) under the case's driver, so a drain
/// stopping between a call's look at its state and the call's next step is a schedule the case
/// draws, not a thread race.
fn delivery(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const gpa = case.gpa;
    const drop = gen.boolean(s);
    var run: Run = .{
        .logger = undefined,
        .collect = .init(gpa),
        .tasks = gen.intRange(s, usize, 1, 4),
        .per_task = gen.intRange(s, usize, 1, 40),
        .rings = gen.int(s, u64),
        .stop_after = .fromNanoseconds(gen.intRange(s, u32, 0, 200_000)),
        .settle = gen.boolean(s),
    };
    run.logger = try .init(gpa, &.{&run.collect.sink}, .{ .max_record = .literal("1KiB"), .delivery = .{ .queued = .{ .capacity = .literal("1KiB"), .when_full = if (drop) .drop else .block } } });
    const sim = try case.sim(.{ .executor = .threads, .yield_per_million = 200_000 });
    try expect.equal(shakedown.Sim.Outcome.finished, sim.run(Run.main, .{ &run, sim.io() }));
    try expectDelivered(&run, drop);
}

/// What every run delivers: each record once per sink or counted dropped, each task's records in
/// order, and every record handed on.
fn expectDelivered(run: *Run, drop: bool) !void {
    var next: [4]u64 = @splat(0);
    var rendered: usize = 0;
    for (run.collect.seen.items) |seen| {
        if (!std.mem.eql(u8, seen.message, "r")) continue;
        // In order, none twice; with drops, gaps.
        try testing.expect(seen.seq >= next[seen.task]);
        if (!drop) try expect.equal(next[seen.task], seen.seq);
        next[seen.task] = seen.seq + 1;
        rendered += 1;
    }
    try expect.equal(run.tasks * run.per_task, rendered + run.dropped);
    if (!drop) try expect.equal(@as(u64, 0), run.dropped);
    // A running drain renders what is queued without being stopped.
    if (run.settle and !drop) try expect.equal(run.tasks * run.per_task, run.before_stop);
    // Every record was handed on: a sink was flushed after the turn, the call or the owner's
    // rendering that wrote it.
    try expect.equal(run.collect.seen.items.len, run.collect.flushed);
}

test "logger: every record once per sink or counted dropped, each task's order kept, the drain stopping anywhere, and rendered while it runs" {
    try shakedown.check(testing.allocator, {}, delivery, .{ .cases = 256, .seed = 0xb1ac0, .points = &.{aegis.points.list(Core.Point)} });
}

/// The smallest shape of the stop's race, every schedule of it: one task logging two records, through
/// the shared queue or its own ring, while the drain is canceled.
fn stopRace(own: bool, case: *shakedown.Case) !void {
    const gpa = case.gpa;
    var run: Run = .{ .logger = undefined, .collect = .init(gpa), .tasks = 1, .per_task = 2, .rings = @intFromBool(own), .stop_after = .fromNanoseconds(0), .settle = false };
    run.logger = try .init(gpa, &.{&run.collect.sink}, .{ .delivery = .{ .queued = .{} } });
    const sim = try case.sim(.{});
    try expect.equal(shakedown.Sim.Outcome.finished, sim.run(Run.main, .{ &run, sim.io() }));
    try expectDelivered(&run, false);
}

/// The stop's race under the core's yield points. A task logs a few records, through the shared
/// queue or its own ring, and just before its last one wakes the main task, which cancels the
/// drain the next time it runs. Nothing else lets main run before that record is written but a
/// yield at one of the core's points (`Core.Point`), so a case whose point fires puts the cancel
/// and the drain's last turn between the call's look at the drain's state and its next step:
/// the step a missing recheck gets wrong.
const StopRace = struct {
    logger: Logger,
    collect: Collect,
    own: bool,
    records: usize,
    last: Io.Event = .unset,

    fn main(r: *StopRace, io: Io) void {
        defer r.logger.deinit(io);
        var drainer = io.concurrent(Logger.drain, .{ &r.logger, io }) catch @panic("no concurrency");
        while (!r.logger.core.draining()) io.sleep(.fromNanoseconds(1), .awake) catch {};
        var logging = io.concurrent(StopRace.task, .{ r, io }) catch @panic("no concurrency");
        r.last.waitUncancelable(io);
        drainer.cancel(io) catch |err| switch (err) {
            error.Canceled => {},
        };
        logging.await(io);
    }

    fn task(r: *StopRace, io: Io) void {
        const producer = if (r.own) r.logger.producer(io, r.collect.gpa, .literal("1KiB")) catch @panic("OOM") else null;
        for (0..r.records) |seq| {
            if (seq + 1 == r.records) r.last.set(io);
            if (producer) |p| p.scoped(.sim).info(io, "r", .{ .task = 0, .seq = seq }) else r.logger.scoped(.sim).info(io, "r", .{ .task = 0, .seq = seq });
        }
        if (producer) |p| p.release(io);
    }
};

fn stopRaceAtPoints(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    var r: StopRace = .{ .logger = undefined, .collect = .init(case.gpa), .own = gen.boolean(s), .records = gen.intRange(s, usize, 1, 3) };
    r.logger = try .init(case.gpa, &.{&r.collect.sink}, .{ .delivery = .{ .queued = .{} } });
    const sim = try case.sim(.{});
    try expect.equal(shakedown.Sim.Outcome.finished, sim.run(StopRace.main, .{ &r, sim.io() }));
    try expect.equal(r.records, r.collect.seen.items.len);
    for (r.collect.seen.items, 0..) |seen, seq| try expect.equal(@as(u64, seq), seen.seq);
    try expect.equal(r.collect.seen.items.len, r.collect.flushed);
}

test "logger: a drain stopping at a call's yield point strands and reorders nothing" {
    try shakedown.check(testing.allocator, {}, stopRaceAtPoints, .{ .cases = 1024, .seed = 0x5709, .points = &.{aegis.points.list(Core.Point)} });
}

test "logger: under every schedule of a stop beside a call, no record is stranded or reordered" {
    for ([_]bool{ false, true }) |own| {
        const searched = try shakedown.explore(testing.allocator, own, stopRace, .{});
        try testing.expect(searched.complete);
    }
}

test "logger: a turn renders every ring's records in time order" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .delivery = .{ .queued = .{} } });
    defer logger.deinit(io);
    // The drain's state, set by hand: records queue, and `flush` renders them in one turn.
    logger.core.state.store(.running, .seq_cst);
    const a = try logger.producer(io, testing.allocator, .literal("4KiB"));
    const b = try logger.producer(io, testing.allocator, .literal("4KiB"));
    for (0..30) |seq| {
        switch (seq % 3) {
            0 => a.scoped(.t).info(io, "r", .{ .task = 0, .seq = seq }),
            1 => b.scoped(.t).info(io, "r", .{ .task = 1, .seq = seq }),
            else => logger.scoped(.t).info(io, "r", .{ .task = 2, .seq = seq }),
        }
        io.sleep(.fromMicroseconds(50), .awake) catch {};
    }
    try expect.equal(@as(usize, 0), c.seen.items.len);
    logger.flush(io);
    try expect.equal(@as(usize, 30), c.seen.items.len);
    for (c.seen.items, 0..) |seen, seq| try expect.equal(@as(u64, seq), seen.seq);
    logger.core.state.store(.stopped, .seq_cst);
    a.release(io);
    b.release(io);
}

test "logger: a full queue drops and counts, and says so in a record of its own" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .max_record = .literal("1KiB"), .delivery = .{ .queued = .{ .capacity = .literal("1KiB"), .when_full = .drop } } });
    defer logger.deinit(io);
    logger.core.state.store(.running, .seq_cst);
    const ring = try logger.producer(io, testing.allocator, .literal("1KiB"));
    const body: [300]u8 = @splat('b');
    for (0..10) |seq| {
        logger.scoped(.t).info(io, "r", .{ .task = 0, .seq = seq, .body = &body });
        ring.scoped(.t).info(io, "r", .{ .task = 1, .seq = seq, .body = &body });
    }
    const dropped = logger.status().dropped.raw();
    try testing.expect(dropped > 0);
    logger.flush(io);
    var rendered: usize = 0;
    var reported: ?u64 = null;
    for (c.seen.items) |seen| {
        if (std.mem.eql(u8, seen.message, "records dropped")) reported = seen.seq else rendered += 1;
    }
    try expect.equal(@as(usize, 20), rendered + dropped);
    try testing.expect(reported != null);
    logger.core.state.store(.stopped, .seq_cst);
    ring.release(io);
}

test "logger: a ring rendered empty takes the longest record next, wherever the last one ended" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .max_record = .literal("1KiB"), .delivery = .{ .queued = .{ .capacity = .literal("1KiB"), .when_full = .drop } } });
    defer logger.deinit(io);
    // The drain's state, set by hand: records queue, and `flush` renders them in one turn.
    logger.core.state.store(.running, .seq_cst);
    const ring = try logger.producer(io, testing.allocator, .literal("1KiB"));
    const body: [2000]u8 = @splat('b');
    for ([_]usize{ 300, 700, 2000, 10, 2000, 500, 2000 }) |len| {
        logger.scoped(.t).info(io, "shared", .{ .body = body[0..len] });
        ring.scoped(.t).info(io, "own", .{ .body = body[0..len] });
        logger.flush(io);
    }
    try expect.equal(@as(u64, 0), logger.status().dropped.raw());
    try expect.equal(@as(usize, 14), c.seen.items.len);
    logger.core.state.store(.stopped, .seq_cst);
    ring.release(io);
}

test "logger: a ring the drain left behind is rendered first, in order, once it stops" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .delivery = .{ .queued = .{} } });
    defer logger.deinit(io);
    const ring = try logger.producer(io, testing.allocator, .literal("4KiB"));
    // Written while a drain ran, which stopped without seeing them.
    logger.core.state.store(.running, .seq_cst);
    for (0..3) |seq| ring.scoped(.t).info(io, "r", .{ .task = 0, .seq = seq });
    logger.core.state.store(.stopped, .seq_cst);
    ring.scoped(.t).info(io, "r", .{ .task = 0, .seq = 3 });
    try expect.equal(@as(usize, 4), c.seen.items.len);
    for (c.seen.items, 0..) |seen, seq| try expect.equal(@as(u64, seq), seen.seq);
    ring.release(io);
}

test "logger: a record a stopped drain left in a ring is rendered by flush, and by release" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .delivery = .{ .queued = .{} } });
    defer logger.deinit(io);
    const a = try logger.producer(io, testing.allocator, .literal("4KiB"));
    const b = try logger.producer(io, testing.allocator, .literal("4KiB"));
    // Written while a drain ran, which stopped without seeing them; neither producer writes again.
    logger.core.state.store(.running, .seq_cst);
    a.scoped(.t).info(io, "r", .{ .task = 0, .seq = 0 });
    b.scoped(.t).info(io, "r", .{ .task = 1, .seq = 0 });
    logger.core.state.store(.stopped, .seq_cst);
    try expect.equal(@as(usize, 0), c.seen.items.len);
    // Every record written before flush is called is rendered when it returns.
    logger.flush(io);
    try expect.equal(@as(usize, 2), c.seen.items.len);
    a.release(io);
    // Shutdown renders everything written: a released producer's records, before deinit.
    logger.core.state.store(.running, .seq_cst);
    b.scoped(.t).info(io, "r", .{ .task = 1, .seq = 1 });
    logger.core.state.store(.stopped, .seq_cst);
    b.release(io);
    try expect.equal(@as(usize, 3), c.seen.items.len);
    // What the owner rendered at its release was handed on.
    try expect.equal(@as(usize, 3), c.flushed);
    try expect.equal(@as(u64, 1), c.seen.items[2].seq);
}

test "logger: a call after the drain stopped renders what the shared queue still holds first" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .delivery = .{ .queued = .{} } });
    defer logger.deinit(io);
    // Queued while a drain ran, which stopped before its last turn took it.
    logger.core.state.store(.running, .seq_cst);
    logger.scoped(.t).info(io, "r", .{ .task = 0, .seq = 0 });
    logger.core.state.store(.stopped, .seq_cst);
    logger.scoped(.t).info(io, "r", .{ .task = 0, .seq = 1 });
    try expect.equal(@as(usize, 2), c.seen.items.len);
    for (c.seen.items, 0..) |seen, seq| try expect.equal(@as(u64, seq), seen.seq);
}

test "logger: a turn that renders only the record of drops still hands it on" {
    const io = testing.io;
    var c: Collect = .init(testing.allocator);
    defer c.deinit();
    var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .delivery = .{ .queued = .{ .when_full = .drop } } });
    defer logger.deinit(io);
    var drainer = try io.concurrent(Logger.drain, .{ &logger, io });
    defer drainer.cancel(io) catch |err| switch (err) {
        error.Canceled => {},
    };
    // A drop with nothing queued: the next turn the drain takes renders the report alone.
    logger.core.countDropped();
    var seen: usize = 0;
    var flushed: usize = 0;
    for (0..2000) |_| {
        logger.core.wake(io);
        io.sleep(.fromMilliseconds(1), .awake) catch {};
        var sink = logger.core.slots[0].sink.acquireUncancelable(io);
        defer sink.deinit(io);
        seen = c.seen.items.len;
        flushed = c.flushed;
        if (seen == 1 and flushed == 1) break;
    }
    try expect.equal(@as(usize, 1), seen);
    try expect.equal(@as(usize, 1), flushed);
}

fn stress(logger: *Logger, io: Io, t: usize, own: bool) void {
    const producer = if (own) logger.producer(io, testing.allocator, .literal("1KiB")) catch @panic("OOM") else null;
    for (0..300) |seq| {
        if (producer) |p| p.scoped(.stress).info(io, "r", .{ .task = t, .seq = seq }) else logger.scoped(.stress).info(io, "r", .{ .task = t, .seq = seq });
    }
    if (producer) |p| p.release(io);
}

test "logger: under threads, every record once and in each task's order, the drain stopped mid-way" {
    // The races between one atomic and the next that a simulated schedule cannot reach, run on
    // real threads (and under ThreadSanitizer by `bay hardened-tsan`).
    const io = testing.io;
    for (0..4) |round| {
        var c: Collect = .init(testing.allocator);
        defer c.deinit();
        var logger: Logger = try .init(testing.allocator, &.{&c.sink}, .{ .max_record = .literal("1KiB"), .delivery = .{ .queued = .{ .capacity = .literal("2KiB") } } });
        defer logger.deinit(io);
        var drainer = try io.concurrent(Logger.drain, .{ &logger, io });
        var group: Io.Group = .init;
        for (0..6) |t| try group.concurrent(io, stress, .{ &logger, io, t, (t + round) % 2 == 0 });
        io.sleep(.fromMicroseconds(@intCast(200 * round)), .awake) catch {};
        drainer.cancel(io) catch |err| switch (err) {
            error.Canceled => {},
        };
        try group.await(io);
        var next: [6]u64 = @splat(0);
        for (c.seen.items) |seen| {
            try expect.equal(next[seen.task], seen.seq);
            next[seen.task] += 1;
        }
        for (next) |n| try expect.equal(@as(u64, 300), n);
    }
}
