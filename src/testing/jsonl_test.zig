//! The JSON Lines sink: its records in slog's shape, read back by strand whatever bytes their fields
//! hold, and its file opened again by its path after a rotation.
const std = @import("std");
const testing = std.testing;
const expect = @import("shakedown").expect;
const blackbox = @import("blackbox");
const JsonlSink = @import("blackbox_jsonl").JsonlSink;
const strand = @import("strand");
const shakedown = @import("shakedown");
const gen = shakedown.gen;
const Disk = @import("Disk.zig");

/// A line from `"level"` on: what does not change from run to run.
fn afterTime(line: []const u8) []const u8 {
    const start = std.mem.find(u8, line, "\",\"level\"").?;
    return line[start + 2 ..];
}

test "jsonl: a record as one JSON line in slog's shape" {
    const io = testing.io;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    logger.scoped(.http).info(io, "answered", .{ .status = 200, .path = "/a \"b\"\n", .ok = true, .nothing = null, .ratio = 0.5, .neg = -3 });
    const line = out.written();
    try testing.expect(std.mem.startsWith(u8, line, "{\"time\":\""));
    try testing.expectEqualStrings("\"level\":\"INFO\",\"scope\":\"http\",\"msg\":\"answered\",\"status\":200,\"path\":\"/a \\\"b\\\"\\n\",\"ok\":true,\"nothing\":null,\"ratio\":0.5,\"neg\":-3}\n", afterTime(line));
    // The time is RFC 3339's, as the text sink writes it.
    const parsed = try strand.json.parseStdValue(testing.allocator, line[0 .. line.len - 1], .{});
    defer parsed.deinit();
    const time = parsed.value.object.get("time").?.string;
    try testing.expect(time.len >= 20 and time[10] == 'T' and time[time.len - 1] == 'Z');
}

test "jsonl: ids in hex at their full width, a span's scope, and a message's bytes escaped" {
    var bytes: [blackbox.Record.header_bytes]u8 = undefined;
    const site = blackbox.Site.of(.warn, .db, "slow\x01\"");
    blackbox.Record.writeHeader(&bytes, .{
        .site = site,
        .at = @import("almanac").Timestamp.fromRaw(1_700_000_000_123_000_000),
        .trace = try blackbox.TraceId.fromRaw(0xabc),
        .span = try blackbox.SpanId.fromRaw(0xff),
        .scope = "pool",
    }, blackbox.Record.header_bytes, 0);
    const record = blackbox.Record.read(&bytes);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try @import("blackbox_jsonl").render(&out.writer, &record, .{});
    try testing.expectEqualStrings("{\"time\":\"2023-11-14T22:13:20.123Z\",\"level\":\"WARN\",\"scope\":\"pool\",\"msg\":\"slow\\u0001\\\"\",\"trace\":\"00000000000000000000000000000abc\",\"span\":\"00000000000000ff\"}\n", out.written());
}

test "jsonl: a call's place as slog writes one, and a field named source beside it" {
    const io = testing.io;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.db);
    const here = @src();
    log.at(here).warn(io, "slow", .{ .source = "replica" });
    var span = log.at(here).span(io, .info, "query", .{});
    span.at(here).info(io, "row", .{});
    var child = span.at(here).child(io, "fetch", .{});
    child.end(io);
    span.end(io);
    log.info(io, "nowhere", .{ .source = "replica" });
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    for (0..4) |n| {
        const parsed = try strand.json.parseStdValue(testing.allocator, lines.next().?, .{});
        defer parsed.deinit();
        const source = parsed.value.object.get("source").?.object;
        try testing.expectEqualStrings(here.file, source.get("file").?.string);
        try testing.expectEqualStrings(here.fn_name, source.get("function").?.string);
        try expect.equal(@as(i64, here.line), source.get("line").?.integer);
        if (n == 0) try testing.expectEqualStrings("replica", parsed.value.object.get("source_2").?.string);
    }
    const parsed = try strand.json.parseStdValue(testing.allocator, lines.next().?, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("replica", parsed.value.object.get("source").?.string);
}

test "jsonl: fields bound to a logger come first in its records, its spans' and its producers'" {
    const io = testing.io;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    var tenant = [_]u8{ 'a', 'b' };
    const request = logger.scoped(.http).with(.{ .request = 7, .tenant = @as([]const u8, &tenant) });
    request.info(io, "one", .{ .n = 1 });
    // Borrowed: read as each record is made.
    tenant[0] = 'x';
    const user = request.with(.{ .user = true });
    user.info(io, "two", .{ .request = 8 });
    var span = user.span(io, .info, "work", .{ .tenant = "own" });
    // The span has its copy.
    tenant[0] = 'z';
    span.info(io, "three", .{ .n = 3 });
    var child = span.child(io, "part", .{});
    child.end(io);
    span.end(io);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    for ([_][]const u8{
        "\"msg\":\"one\",\"request\":7,\"tenant\":\"ab\",\"n\":1}",
        "\"msg\":\"two\",\"request\":7,\"tenant\":\"xb\",\"user\":true,\"request_2\":8}",
        "\"msg\":\"three\",\"request\":7,\"tenant\":\"xb\",\"user\":true,\"n\":3,\"trace\":",
        "\"msg\":\"part\",\"request\":7,\"tenant\":\"xb\",\"user\":true,\"duration\":",
        "\"msg\":\"work\",\"request\":7,\"tenant\":\"xb\",\"user\":true,\"tenant_2\":\"own\",\"duration\":",
    }) |expected| {
        const line = lines.next().?;
        const from = std.mem.find(u8, line, "\"msg\"").?;
        try testing.expect(std.mem.startsWith(u8, line[from..], expected));
    }
    const producer = try logger.producer(io, testing.allocator, .literal("4KiB"));
    defer producer.release(io);
    // A type a program can name, to keep one in a struct.
    const Worker = struct { worker: u32 };
    const Kept = struct { log: blackbox.Scoped(.http).With(Worker) };
    const kept: Kept = .{ .log = producer.scoped(.http).with(Worker{ .worker = 2 }) };
    kept.log.info(io, "kept", .{});
    try testing.expect(std.mem.find(u8, out.written(), "\"msg\":\"kept\",\"worker\":2}") != null);
}

test "jsonl: bound fields past a span's buffer are cut in its records, which count as cut" {
    const io = testing.io;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    const long: [blackbox.Span.field_bytes]u8 = @splat('x');
    const log = logger.scoped(.http).with(.{ .id = 1, .long = &long });
    log.info(io, "whole", .{});
    try expect.equal(@as(u64, 0), logger.status().cut.raw());
    var span = log.span(io, .info, "work", .{});
    span.info(io, "in it", .{ .n = 1 });
    span.end(io);
    try expect.equal(@as(u64, 2), logger.status().cut.raw());
}

test "jsonl: objects and lists as JSON's, and what the limit left out marked" {
    const io = testing.io;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{ .max_record = .literal("1KiB") });
    defer logger.deinit(io);
    const log = logger.scoped(.http);
    log.info(io, "in", .{ .request = .{ .method = "GET", .tags = .{ "a", 1, .{ .k = null } } }, .none = struct {}{} });
    try testing.expect(std.mem.endsWith(u8, out.written(), "\"msg\":\"in\",\"request\":{\"method\":\"GET\",\"tags\":[\"a\",1,{\"k\":null}]},\"none\":{}}\n"));
    out.clearRetainingCapacity();
    const long: [200]u64 = @splat(7);
    log.info(io, "long", .{ .o = .{ .items = long, .gone = 1 }, .after = true });
    const parsed = try strand.json.parseStdValue(testing.allocator, std.mem.sliceTo(out.written(), '\n'), .{});
    defer parsed.deinit();
    const o = parsed.value.object.get("o").?.object;
    try testing.expect(o.contains("…") and !o.contains("gone"));
    const items = o.get("items").?.array.items;
    try testing.expect(items.len > 50 and items.len < 201);
    try testing.expectEqualStrings("…", items[items.len - 1].string);
    // The room for a later field is kept.
    try expect.equal(true, parsed.value.object.get("after").?.bool);
    try expect.equal(@as(u64, 1), logger.status().cut.raw());
}

test "jsonl: the caller's names, a member left out, and a field of such a name beside it" {
    const io = testing.io;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{ .names = .{ .time = null, .level = "severity", .scope = null, .msg = "message" } });
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    logger.scoped(.http).info(io, "in", .{ .scope = 1, .msg = 2, .message = 3 });
    try testing.expectEqualStrings("{\"severity\":\"INFO\",\"message\":\"in\",\"scope\":1,\"msg\":2,\"message_2\":3}\n", out.written());
    out.clearRetainingCapacity();
    sink.options.names = .{ .time = null, .level = null, .scope = null, .msg = null };
    logger.scoped(.http).info(io, "in", .{});
    try testing.expectEqualStrings("{}\n", out.written());
}

test "jsonl: DEL and Latin-1's controls are escaped, and read back as they were" {
    const io = testing.io;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    logger.scoped(.http).info(io, "in", .{ .agent = "\u{9b}2J\x7f\u{a0}\u{85}", .stray = "\xe0\u{9b}\xc2" });
    try testing.expect(std.mem.endsWith(u8, out.written(), "\"agent\":\"\\u009b2J\\u007f\u{a0}\\u0085\",\"stray\":\"\u{fffd}\\u009b\u{fffd}\"}\n"));
    const parsed = try strand.json.parseStdValue(testing.allocator, std.mem.sliceTo(out.written(), '\n'), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("\u{9b}2J\x7f\u{a0}\u{85}", parsed.value.object.get("agent").?.string);
}

test "jsonl: a stack trace as a list of texts" {
    const io = testing.io;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    const addresses = [_]usize{ 0x10, 0x20 };
    logger.scoped(.http).info(io, "in", .{ .stack = blackbox.Stack{ .addresses = &addresses, .cut = true }, .none = blackbox.Stack.ofError(null) });
    try testing.expect(std.mem.endsWith(u8, out.written(), "\"stack\":[\"0x10\",\"0x20\",\"…\"],\"none\":null}\n"));
}

test "jsonl: every level by slog's name, TRACE below them, whatever the build's floor" {
    inline for (.{
        .{ blackbox.Level.trace, "TRACE" }, .{ blackbox.Level.debug, "DEBUG" }, .{ blackbox.Level.info, "INFO" },
        .{ blackbox.Level.warn, "WARN" },   .{ blackbox.Level.err, "ERROR" },
    }) |case| {
        // Written as a record's bytes, past the logger: a release build's floor never makes a trace record.
        var bytes: [blackbox.Record.header_bytes]u8 = undefined;
        blackbox.Record.writeHeader(&bytes, .{
            .site = blackbox.Site.of(case[0], .db, "m"),
            .at = @import("almanac").Timestamp.fromRaw(0),
            .scope = "db",
        }, blackbox.Record.header_bytes, 0);
        const record = blackbox.Record.read(&bytes);
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try @import("blackbox_jsonl").render(&out.writer, &record, .{});
        try testing.expectEqualStrings("\"level\":\"" ++ case[1] ++ "\",\"scope\":\"db\",\"msg\":\"m\"}\n", afterTime(out.written()));
    }
}

test "jsonl: spans' ids in hex, and floats JSON has no number for as strings" {
    const io = testing.io;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.db);
    // At info, which every build mode's compile-time floor admits (a release build's is info).
    var span = log.span(io, .info, "query", .{});
    span.info(io, "odd", .{ .nan = std.math.nan(f64), .up = std.math.inf(f64), .down = -std.math.inf(f64) });
    span.end(io);
    const parsed = try strand.json.parseStdValue(testing.allocator, std.mem.sliceTo(out.written(), '\n'), .{});
    defer parsed.deinit();
    const o = parsed.value.object;
    try testing.expectEqualStrings("INFO", o.get("level").?.string);
    try testing.expectEqualStrings("NaN", o.get("nan").?.string);
    try testing.expectEqualStrings("Infinity", o.get("up").?.string);
    try testing.expectEqualStrings("-Infinity", o.get("down").?.string);
    try expect.equal(@as(usize, 32), o.get("trace").?.string.len);
    try expect.equal(@as(usize, 16), o.get("span").?.string.len);
}

test "jsonl: a child span's parent is the text its parent's record has for span" {
    const io = testing.io;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    var span = logger.scoped(.db).span(io, .info, "query", .{});
    // Every digit counts: past what a double holds, and with zeros at its front.
    span.id = try blackbox.SpanId.fromRaw(0x00fedcba98765431);
    var child = span.child(io, "row", .{});
    child.end(io);
    span.end(io);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    const of_child = try strand.json.parseStdValue(testing.allocator, lines.next().?, .{});
    defer of_child.deinit();
    const of_parent = try strand.json.parseStdValue(testing.allocator, lines.next().?, .{});
    defer of_parent.deinit();
    try testing.expectEqualStrings("00fedcba98765431", of_child.value.object.get("parent").?.string);
    try testing.expectEqualStrings(of_parent.value.object.get("span").?.string, of_child.value.object.get("parent").?.string);
}

test "jsonl: each member's name is given once, a repeated one with a number after it" {
    const io = testing.io;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.app);
    // A record's own members, and a field that has the first name a repeat would take.
    log.info(io, "own", .{ .level = 3, .level_2 = 4, .msg = "m", .span = 5, .time_2 = 6 });
    try testing.expectEqualStrings("\"level\":\"INFO\",\"scope\":\"app\",\"msg\":\"own\",\"level_3\":3,\"level_2\":4,\"msg_2\":\"m\",\"span\":5,\"time_2\":6}\n", afterTime(out.written()));
    // A field a span was given more than once, one named as what it adds when it ends, and its own ids'.
    out.clearRetainingCapacity();
    var span = log.span(io, .info, "work", .{ .status = 200, .duration = 1, .trace = 2 });
    span.record(.{ .status = 500 });
    span.record(.{ .status = 503, .span = 3 });
    span.end(io);
    const line = out.written();
    try testing.expect(std.mem.find(u8, line, ",\"status\":200,\"duration\":1,\"trace_2\":2,\"status_2\":500,\"status_3\":503,\"span_2\":3,\"duration_2\":\"") != null);
    // Read whole: no name is there twice.
    const parsed = try strand.json.parseStdValue(testing.allocator, line[0 .. line.len - 1], .{});
    defer parsed.deinit();
    try expect.equal(@as(usize, 4 + 7 + 2), parsed.value.object.count());
}

test "jsonl: a text the record's limit cut ends in … inside its string" {
    const io = testing.io;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{ .max_record = .literal("1KiB") });
    defer logger.deinit(io);
    const long: [2000]u8 = @splat('"');
    logger.scoped(.t).info(io, "long", .{ .body = @as([]const u8, &long) });
    try expect.equal(@as(u64, 1), logger.status().cut.raw());
    const line = out.written();
    try expect.equal(@as(usize, 1), std.mem.count(u8, line, "\n"));
    const parsed = try strand.json.parseStdValue(testing.allocator, line[0 .. line.len - 1], .{});
    defer parsed.deinit();
    const body = parsed.value.object.get("body").?.string;
    try testing.expect(std.mem.endsWith(u8, body, "\"…"));
    try testing.expect(body.len > 100 and body.len < 1024);
    for (body[0 .. body.len - "…".len]) |b| try expect.equal(@as(u8, '"'), b);
}

test "jsonl: a std.log message the record's limit cut ends in … too" {
    const io = testing.io;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{ .max_record = .literal("1KiB") });
    defer logger.deinit(io);
    blackbox.std_log.install(&logger);
    defer blackbox.std_log.uninstall();
    const long: [2000]u8 = @splat('x');
    blackbox.std_log.logFn(.info, .lib, "{s}", .{&long});
    const line = out.written();
    const parsed = try strand.json.parseStdValue(testing.allocator, line[0 .. line.len - 1], .{});
    defer parsed.deinit();
    try testing.expect(std.mem.endsWith(u8, parsed.value.object.get("msg").?.string, "x…"));
}

fn readBack(_: void, case: *shakedown.Case) !void {
    const s = case.source;
    const gpa = case.gpa;
    const io = testing.io;
    const bytes = try gpa.alloc(u8, gen.intRange(s, usize, 0, 300));
    _ = gen.bytesInto(s, bytes);
    const words = try gen.string(s, gpa, .{});
    const n = gen.int(s, i64);
    const u = gen.int(s, u64);
    const f = gen.float(s, f64);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var sink: JsonlSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(gpa, &.{&sink.sink}, .{ .max_record = .literal("1KiB") });
    defer logger.deinit(io);
    logger.scoped(.fuzz).info(io, "read back", .{ .bytes = @as([]const u8, bytes), .words = @as([]const u8, words), .n = n, .u = u, .f = f });
    const line = out.written();
    // One line, whatever the bytes.
    try expect.equal(@as(u8, '\n'), line[line.len - 1]);
    for (line[0 .. line.len - 1]) |b| try testing.expect(b >= 0x20);
    const parsed = try strand.json.parseStdValue(gpa, line[0 .. line.len - 1], .{});
    defer parsed.deinit();
    const o = parsed.value.object;
    try testing.expectEqualStrings("read back", o.get("msg").?.string);
    try expect.equal(n, o.get("n").?.integer);
    try expect.equal(u, try unsigned(o.get("u").?));
    try expectFloat(f, o.get("f").?);
    const cut = !logger.status().cut.eql(.fromRaw(0));
    inline for (.{ .{ "bytes", bytes }, .{ "words", words } }) |pair| {
        const got = o.get(pair[0]).?.string;
        try testing.expect(std.unicode.utf8ValidateSlice(got));
        if (!cut and std.unicode.utf8ValidateSlice(pair[1])) try testing.expectEqualStrings(pair[1], got);
    }
}

/// A u64 as std's reader gives it: an integer where it fits an i64, else its digits.
fn unsigned(v: std.json.Value) !u64 {
    return switch (v) {
        .integer => |i| @intCast(i),
        .number_string => |digits| std.fmt.parseInt(u64, digits, 10),
        else => error.TestUnexpectedResult,
    };
}

/// A float read back: the same number, or for one that is not finite, its name.
fn expectFloat(f: f64, v: std.json.Value) !void {
    if (std.math.isNan(f)) return testing.expectEqualStrings("NaN", v.string);
    if (std.math.isInf(f)) return testing.expectEqualStrings(if (f > 0) "Infinity" else "-Infinity", v.string);
    const got: f64 = switch (v) {
        .float => |g| g,
        .integer => |i| @floatFromInt(i),
        .number_string => |digits| try std.fmt.parseFloat(f64, digits),
        else => return error.TestUnexpectedResult,
    };
    try expect.equal(f, got);
}

test "jsonl: whatever bytes the fields hold, one line strand reads back, numbers and texts as written" {
    try shakedown.check(testing.allocator, {}, readBack, .{ .cases = 500, .seed = 0x15e1 });
}

test "jsonl: a file appended to, opened again by its path after a rotation, and an open that fails counted until one succeeds" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "logs", .default_dir);
    // A file already there is appended to.
    {
        const file = try tmp.dir.createFile(io, "logs/app.jsonl", .{});
        defer file.close(io);
        var w = file.writer(io, &.{});
        try w.interface.writeAll("{\"before\":true}\n");
    }
    var buffer: [256]u8 = undefined;
    var sink: JsonlSink = try .open(io, tmp.dir, "logs/app.jsonl", &buffer, .{});
    defer sink.deinit(io);
    var logger: blackbox.Logger = try .init(gpa, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.app);
    log.info(io, "one", .{});
    // Each record is in the file when its call returns, for a reader following it or a crash.
    {
        const now = try tmp.dir.readFileAlloc(io, "logs/app.jsonl", gpa, .limited(4096));
        defer gpa.free(now);
        try expect.equal(@as(usize, 2), std.mem.count(u8, now, "\n"));
    }
    // Rotated: renamed aside, then the program told.
    try tmp.dir.rename("logs/app.jsonl", tmp.dir, "app.jsonl.1", io);
    sink.reopen();
    log.info(io, "two", .{});
    // Rotated with no directory to open in: records fail and are counted, the cause kept.
    try tmp.dir.rename("logs/app.jsonl", tmp.dir, "app.jsonl.2", io);
    try tmp.dir.deleteTree(io, "logs");
    sink.reopen();
    log.info(io, "lost", .{});
    log.info(io, "lost again", .{});
    try expect.equal(error.FileNotFound, sink.openFailure().?);
    try expect.equal(@as(u64, 2), logger.sinkStatus(0).failures.raw());
    // Each record tries again, and once the directory is back the file opens.
    try tmp.dir.createDir(io, "logs", .default_dir);
    log.info(io, "three", .{});
    try expect.equal(@as(?JsonlSink.OpenError, null), sink.openFailure());
    try sink.flush(io);

    const first = try tmp.dir.readFileAlloc(io, "app.jsonl.1", gpa, .limited(4096));
    defer gpa.free(first);
    try testing.expect(std.mem.startsWith(u8, first, "{\"before\":true}\n{\"time\":"));
    try expect.equal(@as(usize, 2), std.mem.count(u8, first, "\n"));
    try testing.expect(std.mem.find(u8, first, "\"msg\":\"one\"") != null);
    for ([_][2][]const u8{ .{ "app.jsonl.2", "two" }, .{ "logs/app.jsonl", "three" } }) |file| {
        const text = try tmp.dir.readFileAlloc(io, file[0], gpa, .limited(4096));
        defer gpa.free(text);
        try expect.equal(@as(usize, 1), std.mem.count(u8, text, "\n"));
        const parsed = try strand.json.parseStdValue(gpa, text[0 .. text.len - 1], .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(file[1], parsed.value.object.get("msg").?.string);
    }
}

/// How many lines the file at `path` holds.
fn linesOf(dir: std.Io.Dir, path: []const u8) !usize {
    const text = try dir.readFileAlloc(testing.io, path, testing.allocator, .limited(4096));
    defer testing.allocator.free(text);
    return std.mem.count(u8, text, "\n");
}

test "jsonl: two sinks on one file each append after the other, and after the file is cut short" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][512]u8 = undefined;
    var first: JsonlSink = try .open(io, tmp.dir, "app.jsonl", &buffers[0], .{});
    defer first.deinit(io);
    var second: JsonlSink = try .open(io, tmp.dir, "app.jsonl", &buffers[1], .{});
    defer second.deinit(io);
    var one: blackbox.Logger = try .init(gpa, &.{&first.sink}, .{});
    defer one.deinit(io);
    var two: blackbox.Logger = try .init(gpa, &.{&second.sink}, .{});
    defer two.deinit(io);
    // Each round is two records of each, in turn; the file is cut to nothing after the first.
    for (0..2) |_| {
        for (0..4) |n| {
            const logger = if (n % 2 == 0) &one else &two;
            logger.scoped(.app).info(io, "shared", .{ .n = n });
        }
        const text = try tmp.dir.readFileAlloc(io, "app.jsonl", gpa, .limited(4096));
        defer gpa.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        for (0..4) |n| {
            const parsed = try strand.json.parseStdValue(gpa, lines.next().?, .{});
            defer parsed.deinit();
            try expect.equal(@as(i64, @intCast(n)), parsed.value.object.get("n").?.integer);
        }
        try testing.expectEqualStrings("", lines.rest());
        const cut = try tmp.dir.createFile(io, "app.jsonl", .{});
        cut.close(io);
    }
}

/// Writes the file at `path` as a program that ended part way through a record leaves it.
fn writeCutOff(dir: std.Io.Dir, path: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = "{\"before\":true}\n" ++ cut_off });
}

const cut_off = "{\"time\":\"2026-11-17T16:3";

/// Expects the file at `path` to be what `writeCutOff` wrote, that line ended, then one record of each of
/// `messages`, a line each and nothing between.
fn expectAfterCutOff(dir: std.Io.Dir, path: []const u8, messages: []const []const u8) !void {
    const gpa = testing.allocator;
    const text = try dir.readFileAlloc(testing.io, path, gpa, .limited(4096));
    defer gpa.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    try testing.expectEqualStrings("{\"before\":true}", lines.next().?);
    try testing.expectEqualStrings(cut_off, lines.next().?);
    for (messages) |message| {
        const parsed = try strand.json.parseStdValue(gpa, lines.next() orelse return error.TestUnexpectedResult, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(message, parsed.value.object.get("msg").?.string);
    }
    try testing.expectEqualStrings("", lines.rest());
}

test "jsonl: a file whose last line is unfinished gets a line break before the first record, once, at open and at reopen" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeCutOff(tmp.dir, "app.jsonl");
    var buffers: [2][512]u8 = undefined;
    var first: JsonlSink = try .open(io, tmp.dir, "app.jsonl", &buffers[0], .{});
    defer first.deinit(io);
    // Open on the unfinished line too, and ended by the time it writes.
    var second: JsonlSink = try .open(io, tmp.dir, "app.jsonl", &buffers[1], .{});
    defer second.deinit(io);
    var one: blackbox.Logger = try .init(gpa, &.{&first.sink}, .{});
    defer one.deinit(io);
    var two: blackbox.Logger = try .init(gpa, &.{&second.sink}, .{});
    defer two.deinit(io);
    one.scoped(.app).info(io, "one", .{});
    two.scoped(.app).info(io, "two", .{});
    one.scoped(.app).info(io, "three", .{});
    try expectAfterCutOff(tmp.dir, "app.jsonl", &.{ "one", "two", "three" });

    try tmp.dir.rename("app.jsonl", tmp.dir, "app.jsonl.1", io);
    try writeCutOff(tmp.dir, "app.jsonl");
    first.reopen();
    one.scoped(.app).info(io, "four", .{});
    one.scoped(.app).info(io, "five", .{});
    try expectAfterCutOff(tmp.dir, "app.jsonl", &.{ "four", "five" });
}

test "jsonl: a file that may be written but not read is appended to after a line break" {
    const Permissions = std.Io.File.Permissions;
    if (!@hasDecl(Permissions, "fromMode")) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeCutOff(tmp.dir, "app.jsonl");
    const file = try tmp.dir.openFile(io, "app.jsonl", .{});
    defer file.close(io);
    try file.setPermissions(io, .fromMode(0o200));
    var buffer: [512]u8 = undefined;
    var sink: JsonlSink = try .open(io, tmp.dir, "app.jsonl", &buffer, .{});
    defer sink.deinit(io);
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    logger.scoped(.app).info(io, "one", .{});
    logger.scoped(.app).info(io, "two", .{});
    try file.setPermissions(io, .default_file);
    try expectAfterCutOff(tmp.dir, "app.jsonl", &.{ "one", "two" });
}

test "jsonl: flush hands the file what the sink holds, and deinit writes what is left and closes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [blackbox.Record.header_bytes]u8 = undefined;
    blackbox.Record.writeHeader(&bytes, .{ .site = blackbox.Site.of(.info, .t, "held"), .at = .fromRaw(0) }, blackbox.Record.header_bytes, 0);
    const record = blackbox.Record.read(&bytes);
    var buffer: [1024]u8 = undefined;
    var sink: JsonlSink = try .open(io, tmp.dir, "app.jsonl", &buffer, .{});
    defer sink.deinit(io);
    // Past the logger, which would flush: the record waits in the sink's buffer.
    try sink.sink.write(io, &record);
    try expect.equal(@as(usize, 0), try linesOf(tmp.dir, "app.jsonl"));
    try sink.flush(io);
    try expect.equal(@as(usize, 1), try linesOf(tmp.dir, "app.jsonl"));
    try sink.sink.write(io, &record);
    sink.deinit(io);
    try expect.equal(@as(usize, 2), try linesOf(tmp.dir, "app.jsonl"));
    try testing.expect(sink.output.to.file.state == .closed);
    try expect.equal(@as(?blackbox.LogFile.CloseError, null), sink.closeFailure());
}

/// Closes `sink` on a task that is canceled, and has yet to end for it.
fn closeCanceled(io: std.Io, sink: *JsonlSink) std.Io.Cancelable!void {
    if (io.sleep(.fromSeconds(600), .awake)) |_| return else |err| switch (err) {
        error.Canceled => io.recancel(),
    }
    sink.deinit(io);
    return io.checkCancel();
}

test "jsonl: deinit on a canceled task writes what is left, and the cancel is the task's still" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [blackbox.Record.header_bytes]u8 = undefined;
    blackbox.Record.writeHeader(&bytes, .{ .site = blackbox.Site.of(.info, .t, "held"), .at = .fromRaw(0) }, blackbox.Record.header_bytes, 0);
    const record = blackbox.Record.read(&bytes);
    var buffer: [1024]u8 = undefined;
    var sink: JsonlSink = try .open(io, tmp.dir, "app.jsonl", &buffer, .{});
    defer sink.deinit(io);
    try sink.sink.write(io, &record);
    var closing = try io.concurrent(closeCanceled, .{ io, &sink });
    try testing.expectError(error.Canceled, closing.cancel(io));
    try expect.equal(@as(?blackbox.LogFile.CloseError, null), sink.closeFailure());
    try expect.equal(@as(usize, 1), try linesOf(tmp.dir, "app.jsonl"));
}

test "jsonl: closeFailure says why deinit could not write what was left" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var bytes: [blackbox.Record.header_bytes]u8 = undefined;
    blackbox.Record.writeHeader(&bytes, .{ .site = blackbox.Site.of(.info, .t, "held"), .at = .fromRaw(0) }, blackbox.Record.header_bytes, 0);
    const record = blackbox.Record.read(&bytes);
    var buffer: [1024]u8 = undefined;
    var sink: JsonlSink = try .open(io, tmp.dir, "app.jsonl", &buffer, .{});
    defer sink.deinit(io);
    try sink.sink.write(io, &record);
    try expect.equal(@as(?blackbox.LogFile.CloseError, null), sink.closeFailure());
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1 } }, .fault = .{ .fail = error.NoSpaceLeft } }});
    sink.deinit(io);
    try expect.equal(@as(?blackbox.LogFile.CloseError, error.NoSpaceLeft), sink.closeFailure());
    // A second close keeps the reason.
    sink.deinit(io);
    try expect.equal(@as(?blackbox.LogFile.CloseError, error.NoSpaceLeft), sink.closeFailure());
}

test "jsonl: flush returns the writer's error, and deinit over a writer only flushes it" {
    const io = testing.io;
    var bytes: [blackbox.Record.header_bytes]u8 = undefined;
    blackbox.Record.writeHeader(&bytes, .{ .site = blackbox.Site.of(.info, .t, "held"), .at = .fromRaw(0) }, blackbox.Record.header_bytes, 0);
    const record = blackbox.Record.read(&bytes);
    var buffer: [1024]u8 = undefined;
    // Room for the record, and nowhere to hand it on to.
    var full: std.Io.Writer = .failing;
    full.buffer = &buffer;
    var stuck: JsonlSink = .init(&full, .{});
    try stuck.sink.write(io, &record);
    try expect.failure(error.WriteFailed, stuck.flush(io));
    stuck.deinit(io);
    try expect.equal(@as(?blackbox.LogFile.CloseError, error.WriteFailed), stuck.closeFailure());

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "kept.jsonl", .{});
    defer file.close(io);
    var held: [1024]u8 = undefined;
    var w = file.writer(io, &held);
    var sink: JsonlSink = .init(&w.interface, .{});
    try sink.sink.write(io, &record);
    try expect.equal(@as(usize, 0), try linesOf(tmp.dir, "kept.jsonl"));
    sink.deinit(io);
    try expect.equal(@as(usize, 1), try linesOf(tmp.dir, "kept.jsonl"));
    // The writer is its caller's, and its file still open.
    try w.interface.writeAll("{}\n");
    try w.interface.flush();
    try expect.equal(@as(usize, 2), try linesOf(tmp.dir, "kept.jsonl"));
}

test "jsonl: records on a disk that fills are whole lines once there is room again" {
    const io = testing.io;
    const gpa = testing.allocator;
    var buffer: [512]u8 = undefined;
    var disk: Disk = .init(gpa, &buffer, 0);
    defer disk.deinit();
    var sink: JsonlSink = .init(&disk.writer, .{});
    var logger: blackbox.Logger = try .init(gpa, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.app);
    // The buffer holds the first few; the disk takes none.
    for (0..20) |n| log.info(io, "full", .{ .n = n });
    disk.room = 10_000;
    log.info(io, "after", .{});
    var lines = std.mem.splitScalar(u8, disk.taken.written(), '\n');
    var last: i64 = -1;
    while (lines.next()) |line| {
        const parsed = try strand.json.parseStdValue(gpa, line, .{});
        defer parsed.deinit();
        if (std.mem.eql(u8, "after", parsed.value.object.get("msg").?.string)) break;
        const n = parsed.value.object.get("n").?.integer;
        try testing.expect(n > last);
        last = n;
    }
    try testing.expect(last > 0);
    try testing.expectEqualStrings("", lines.rest());
}

test "jsonl: a record longer than the buffer that breaks off does not take the next one with it" {
    const io = testing.io;
    const gpa = testing.allocator;
    var buffer: [64]u8 = undefined;
    var disk: Disk = .init(gpa, &buffer, 100);
    defer disk.deinit();
    var sink: JsonlSink = .init(&disk.writer, .{});
    var logger: blackbox.Logger = try .init(gpa, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    const body: [200]u8 = @splat('b');
    logger.scoped(.app).info(io, "broken off", .{ .body = &body });
    try testing.expect(logger.sinkStatus(0).failures.compare(.fromRaw(0)) == .gt);
    disk.room = 10_000;
    logger.scoped(.app).info(io, "after", .{ .body = &body });
    var lines = std.mem.splitScalar(u8, disk.taken.written(), '\n');
    try testing.expect(std.mem.find(u8, lines.next().?, "\"broken off\"") != null);
    const parsed = try strand.json.parseStdValue(gpa, lines.next().?, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("after", parsed.value.object.get("msg").?.string);
    try testing.expectEqualStrings("", lines.rest());
}

test "jsonl: a write after deinit's close fails and creates no file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [1024]u8 = undefined;
    var sink: JsonlSink = try .open(io, tmp.dir, "app.jsonl", &buffer, .{});
    defer sink.deinit(io);
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.app);
    log.info(io, "one", .{});
    try expect.equal(@as(u64, 0), logger.sinkStatus(0).failures.raw());
    sink.deinit(io);
    try tmp.dir.deleteFile(io, "app.jsonl");
    // Neither a late record nor one after `reopen` opens the file again, and each is counted.
    log.info(io, "late", .{});
    sink.reopen();
    log.info(io, "later", .{});
    try expect.equal(@as(u64, 2), logger.sinkStatus(0).failures.raw());
    try expect.failure(error.FileNotFound, tmp.dir.access(io, "app.jsonl", .{}));
    // Closed is not a failed open, and holds nothing to flush.
    try expect.equal(@as(?JsonlSink.OpenError, null), sink.openFailure());
    try sink.flush(io);
}

test "jsonl: a sink closed after its open failed stays closed" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "logs", .default_dir);
    var buffer: [1024]u8 = undefined;
    var sink: JsonlSink = try .open(io, tmp.dir, "logs/app.jsonl", &buffer, .{});
    defer sink.deinit(io);
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    try tmp.dir.rename("logs/app.jsonl", tmp.dir, "app.jsonl.1", io);
    try tmp.dir.deleteTree(io, "logs");
    sink.reopen();
    logger.scoped(.app).info(io, "lost", .{});
    try expect.equal(error.FileNotFound, sink.openFailure().?);
    sink.deinit(io);
    try expect.equal(@as(?JsonlSink.OpenError, null), sink.openFailure());
    // The directory is back, where a sink still open would make the file.
    try tmp.dir.createDir(io, "logs", .default_dir);
    logger.scoped(.app).info(io, "late", .{});
    try expect.equal(@as(u64, 2), logger.sinkStatus(0).failures.raw());
    try expect.failure(error.FileNotFound, tmp.dir.access(io, "logs/app.jsonl", .{}));
}
