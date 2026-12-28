//! The OTLP sink: each body as opentelemetry-proto's JSON form has it, worked out here from the specification, and
//! when batches go, go again and are dropped, against a receiver that answers as it is told.
const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const aegis = @import("aegis");
const blackbox = @import("blackbox");
const strand = @import("strand");
const otlp = @import("blackbox_otlp");
const OtlpSink = otlp.OtlpSink;
const Record = blackbox.Record;

/// A receiver: it keeps what it is sent and gives its answers in turn, the last for ever.
const Receiver = struct {
    answers: []const otlp.Answer = &.{.{ .status = 200 }},
    /// Held by a send while it is set.
    blocked: aegis.Atomic(Gate) = .init(.open),
    calls: aegis.Atomic(Calls) = .init(.fromRaw(0)),
    bodies: std.ArrayList([]const u8) = .empty,
    signals: std.ArrayList(otlp.Signal) = .empty,

    const Gate = enum(u8) { open, shut };
    const Calls = aegis.units.Count(Receiver, u32);

    fn deinit(r: *Receiver) void {
        for (r.bodies.items) |bytes| testing.allocator.free(bytes);
        r.bodies.deinit(testing.allocator);
        r.signals.deinit(testing.allocator);
    }

    fn sender(r: *Receiver) otlp.Sender {
        return .{ .context = r, .send = send };
    }

    fn send(context: *anyopaque, io: std.Io, request: otlp.Request) std.Io.Cancelable!otlp.Answer {
        const r: *Receiver = @ptrCast(@alignCast(context));
        const call = r.bodies.items.len;
        r.keep(request) catch @panic("the test ran out of memory");
        _ = r.calls.fetchAddWrapping(.fromRaw(1), .release);
        while (r.blocked.load(.acquire) == .shut) try io.sleep(.fromMilliseconds(1), .awake);
        return r.answers[@min(call, r.answers.len - 1)];
    }

    fn keep(r: *Receiver, request: otlp.Request) !void {
        const bytes = try testing.allocator.dupe(u8, request.bytes);
        errdefer testing.allocator.free(bytes);
        try r.bodies.append(testing.allocator, bytes);
        try r.signals.append(testing.allocator, request.signal);
    }

    fn waitCalls(r: *Receiver, io: std.Io, count: u32) !void {
        for (0..10_000) |_| {
            if (r.calls.load(.acquire).raw() >= count) return;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.NothingSent;
    }
};

/// A record of `fields`, in `bytes`.
fn recordOf(bytes: []u8, head: Record.Head, fields: anytype, ended: ?Record.Ended) !Record {
    // Through a logger, whose sink copies what it is given: the fields as the encoder writes them.
    var copy: Copy = .{ .bytes = bytes[Record.header_bytes..] };
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&copy.sink}, .{});
    defer logger.deinit(testing.io);
    logger.scoped(.any).info(testing.io, "any", fields);
    var end = Record.header_bytes + copy.used;
    var full = head;
    if (ended) |e| {
        full.ended = true;
        Record.writeEnded(bytes[end..][0..Record.ended_bytes], e);
        end += Record.ended_bytes;
    }
    Record.writeHeader(bytes[0..Record.header_bytes], full, end, copy.count);
    return Record.read(bytes[0..end]);
}

const Copy = struct {
    sink: blackbox.Sink = .{ .vtable = &.{ .write = write, .flush = flush } },
    bytes: []u8,
    used: usize = 0,
    count: u16 = 0,

    fn write(sink: *blackbox.Sink, _: std.Io, record: *const Record) blackbox.Sink.WriteError!void {
        const c: *Copy = @alignCast(@fieldParentPtr("sink", sink));
        @memcpy(c.bytes[0..record.payload.len], record.payload);
        c.used = record.payload.len;
        c.count = record.count;
    }

    fn flush(_: *blackbox.Sink, _: std.Io) blackbox.Sink.WriteError!void {}
};

const at: @FieldType(Record.Head, "at") = .fromRaw(1_544_712_660_300_000_000);

test "otlp: log records grouped by scope, in the specification's JSON form" {
    const io = testing.io;
    var receiver: Receiver = .{};
    defer receiver.deinit();
    var sink: OtlpSink = try .init(testing.allocator, receiver.sender(), .{ .service = "my.service", .attributes = &.{.{ .name = "service.version", .value = "1.0" }} });
    defer sink.deinit(io);
    var bytes: [3][512]u8 = undefined;
    const site = blackbox.Site.of(.info, .http, "Example log record");
    const records = [_]Record{
        try recordOf(&bytes[0], .{
            .site = site,
            .at = at,
            // The ids of the specification's own examples.
            .trace = try blackbox.TraceId.fromRaw(0x5b8efff798038103d269b633813fc60c),
            .span = try blackbox.SpanId.fromRaw(0xeee19b7ec3c1b174),
        }, .{ .text = "some string", .yes = true, .n = 10, .big = @as(u64, std.math.maxInt(u64)), .ratio = 637.704, .none = null, .many = .{ "many", "values" }, .map = .{ .key = "some \"value\"" }, .nan = std.math.nan(f64) }, null),
        try recordOf(&bytes[1], .{ .site = blackbox.Site.of(.err, .http, "two"), .at = .fromRaw(-1) }, .{}, null),
        try recordOf(&bytes[2], .{ .site = blackbox.Site.of(.trace, .db, "three"), .at = .fromRaw(7), .trace = try blackbox.TraceId.fromRaw(1), .sampled = false }, .{ .a = 1, .a_2 = 2 }, null),
    };
    for (&records) |*record| try sink.sink.write(io, record);
    try expect.equal(@as(u64, 3), sink.status(io).waiting.raw());
    try sink.start(io);
    sink.stop(io);
    try expect.equal(@as(usize, 1), receiver.bodies.items.len);
    try expect.equal(otlp.Signal.logs, receiver.signals.items[0]);
    try testing.expectEqualStrings("{\"resourceLogs\":[{\"resource\":{\"attributes\":[" ++
        "{\"key\":\"service.name\",\"value\":{\"stringValue\":\"my.service\"}},{\"key\":\"service.version\",\"value\":{\"stringValue\":\"1.0\"}}" ++
        "]},\"scopeLogs\":[{\"scope\":{\"name\":\"http\"},\"logRecords\":[" ++
        "{\"timeUnixNano\":\"1544712660300000000\",\"observedTimeUnixNano\":\"1544712660300000000\",\"severityNumber\":9,\"severityText\":\"INFO\",\"body\":{\"stringValue\":\"Example log record\"},\"attributes\":[" ++
        "{\"key\":\"text\",\"value\":{\"stringValue\":\"some string\"}}," ++
        "{\"key\":\"yes\",\"value\":{\"boolValue\":true}}," ++
        "{\"key\":\"n\",\"value\":{\"intValue\":\"10\"}}," ++
        "{\"key\":\"big\",\"value\":{\"stringValue\":\"18446744073709551615\"}}," ++
        "{\"key\":\"ratio\",\"value\":{\"doubleValue\":637.704}}," ++
        "{\"key\":\"none\",\"value\":{}}," ++
        "{\"key\":\"many\",\"value\":{\"arrayValue\":{\"values\":[{\"stringValue\":\"many\"},{\"stringValue\":\"values\"}]}}}," ++
        "{\"key\":\"map\",\"value\":{\"kvlistValue\":{\"values\":[{\"key\":\"key\",\"value\":{\"stringValue\":\"some \\\"value\\\"\"}}]}}}," ++
        "{\"key\":\"nan\",\"value\":{\"doubleValue\":\"NaN\"}}" ++
        "],\"flags\":1,\"traceId\":\"5b8efff798038103d269b633813fc60c\",\"spanId\":\"eee19b7ec3c1b174\"}," ++
        "{\"timeUnixNano\":\"0\",\"observedTimeUnixNano\":\"0\",\"severityNumber\":17,\"severityText\":\"ERROR\",\"body\":{\"stringValue\":\"two\"}}" ++
        "]},{\"scope\":{\"name\":\"db\"},\"logRecords\":[" ++
        "{\"timeUnixNano\":\"7\",\"observedTimeUnixNano\":\"7\",\"severityNumber\":1,\"severityText\":\"TRACE\",\"body\":{\"stringValue\":\"three\"},\"attributes\":[" ++
        "{\"key\":\"a\",\"value\":{\"intValue\":\"1\"}},{\"key\":\"a_2\",\"value\":{\"intValue\":\"2\"}}" ++
        "],\"flags\":0,\"traceId\":\"00000000000000000000000000000001\"}" ++
        "]}]}]}", receiver.bodies.items[0]);
    const status = sink.status(io);
    try expect.equal(@as(u64, 3), status.sent.raw());
    try expect.equal(@as(u64, 0), status.dropped.raw());
    try expect.equal(@as(u64, 0), status.waiting.raw());
}

test "otlp: a span with its kind, its status and its times, its line's own two fields left out" {
    const io = testing.io;
    var receiver: Receiver = .{};
    defer receiver.deinit();
    var sink: OtlpSink = try .init(testing.allocator, receiver.sender(), .{ .service = "s" });
    defer sink.deinit(io);
    var bytes: [2][512]u8 = undefined;
    const trace = try blackbox.TraceId.fromRaw(0x5b8efff798038103d269b633813fc60c);
    const id = try blackbox.SpanId.fromRaw(0xeee19b7ec3c1b174);
    const head: Record.Head = .{ .site = blackbox.Site.of(.info, .http, "I'm a server span"), .at = at, .trace = trace, .span = id };
    const ended: Record.Ended = .{ .took = .fromRaw(1_000_000_000), .parent = try blackbox.SpanId.fromRaw(0xeee19b7ec3c1b173), .kind = .server, .status = .err };
    const span = try recordOf(&bytes[0], head, .{ .status = 500, .duration = "1s", .parent = "eee19b7ec3c1b173" }, ended);
    try sink.sink.write(io, &span);
    // One of a trace its caller did not sample stays here.
    var unsampled = head;
    unsampled.sampled = false;
    const left_out = try recordOf(&bytes[1], unsampled, .{ .duration = "1s" }, .{ .took = .fromRaw(1), .parent = null, .kind = .internal, .status = .unset });
    try sink.sink.write(io, &left_out);
    try sink.start(io);
    sink.stop(io);
    try expect.equal(@as(usize, 1), receiver.bodies.items.len);
    try testing.expectEqualStrings("{\"resourceSpans\":[{\"resource\":{\"attributes\":[{\"key\":\"service.name\",\"value\":{\"stringValue\":\"s\"}}]},\"scopeSpans\":[" ++
        "{\"scope\":{\"name\":\"http\"},\"spans\":[" ++
        "{\"traceId\":\"5b8efff798038103d269b633813fc60c\",\"spanId\":\"eee19b7ec3c1b174\",\"parentSpanId\":\"eee19b7ec3c1b173\",\"flags\":1," ++
        "\"name\":\"I'm a server span\",\"kind\":2,\"startTimeUnixNano\":\"1544712660300000000\",\"endTimeUnixNano\":\"1544712661300000000\"," ++
        "\"attributes\":[{\"key\":\"status\",\"value\":{\"intValue\":\"500\"}}],\"status\":{\"code\":2}}]}]}]}", receiver.bodies.items[0]);
    try expect.equal(@as(u64, 0), sink.status(io).dropped.raw());
}

test "otlp: a program's records and spans, over a logger with a drain" {
    const io = testing.io;
    var receiver: Receiver = .{};
    defer receiver.deinit();
    var sink: OtlpSink = try .init(testing.allocator, receiver.sender(), .{ .service = "s" });
    defer sink.deinit(io);
    try sink.start(io);
    var trace: u128 = 0;
    {
        var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{ .delivery = .{ .queued = .{} } });
        defer logger.deinit(io);
        try logger.start(io);
        const log = logger.scoped(.http);
        var span = log.span(io, .info, "request", .{ .path = "/" });
        span.kind = .server;
        span.at(@src()).info(io, "cache", .{ .hit = false });
        span.fail(error.Refused);
        trace = span.trace_id.raw();
        span.end(io);
    }
    sink.stop(io);
    try expect.equal(@as(usize, 2), receiver.bodies.items.len);
    for (receiver.bodies.items, receiver.signals.items) |bytes, signal| {
        const parsed = try strand.json.parseStdValue(testing.allocator, bytes, .{});
        defer parsed.deinit();
        const resource = parsed.value.object.get(if (signal == .logs) "resourceLogs" else "resourceSpans").?.array.items[0];
        const group = resource.object.get(if (signal == .logs) "scopeLogs" else "scopeSpans").?.array.items[0];
        const one = group.object.get(if (signal == .logs) "logRecords" else "spans").?.array.items[0].object;
        var hex: [32]u8 = undefined;
        try testing.expectEqualStrings(try std.mem.print(&hex, "{x:0>32}", .{trace}), one.get("traceId").?.string);
        const attributes = one.get("attributes").?.array.items;
        if (signal == .logs) {
            try testing.expectEqualStrings("code.file.path", attributes[0].object.get("key").?.string);
            try testing.expectEqualStrings("hit", attributes[attributes.len - 1].object.get("key").?.string);
        } else {
            try expect.equal(@as(i64, 2), one.get("kind").?.integer);
            try expect.equal(@as(i64, 2), one.get("status").?.object.get("code").?.integer);
            try expect.equal(@as(usize, 2), attributes.len);
            try testing.expectEqualStrings("Refused", attributes[1].object.get("value").?.object.get("stringValue").?.string);
        }
    }
}

const soon: OtlpSink.Options.Time = .literal("1ms");

test "otlp: a batch the receiver could not take goes again, and one it refuses does not" {
    const io = testing.io;
    var receiver: Receiver = .{ .answers = &.{ .{ .status = 503 }, .{ .status = null }, .{ .status = 200 }, .{ .status = 400 }, .{ .status = 200 } } };
    defer receiver.deinit();
    var sink: OtlpSink = try .init(testing.allocator, receiver.sender(), .{ .service = "s", .every = soon, .retry_first = soon, .retry_most = soon });
    defer sink.deinit(io);
    try sink.start(io);
    var bytes: [512]u8 = undefined;
    const record = try recordOf(&bytes, .{ .site = blackbox.Site.of(.info, .http, "one"), .at = at }, .{}, null);
    try sink.sink.write(io, &record);
    try receiver.waitCalls(io, 3);
    try sink.sink.write(io, &record);
    try receiver.waitCalls(io, 4);
    sink.stop(io);
    // The first three are one body, sent three times; the refused one was sent once.
    try expect.equal(@as(usize, 4), receiver.bodies.items.len);
    for (receiver.bodies.items[1..3]) |again| try testing.expectEqualStrings(receiver.bodies.items[0], again);
    const status = sink.status(io);
    try expect.equal(@as(u64, 1), status.sent.raw());
    try expect.equal(@as(u64, 1), status.dropped.raw());
    try expect.equal(@as(?u16, 400), status.failure.?.status);
}

test "otlp: a batch goes again after the statuses the specification lists, and after no other" {
    const io = testing.io;
    for ([_]u16{ 408, 429, 502, 503, 504, 301, 400, 401, 404, 413, 500, 501, 505 }, 0..) |status, i| {
        const again = i < 5;
        var receiver: Receiver = .{ .answers = &.{ .{ .status = status }, .{ .status = 200 } } };
        defer receiver.deinit();
        var sink: OtlpSink = try .init(testing.allocator, receiver.sender(), .{ .service = "s", .every = soon, .retry_first = soon, .retry_most = soon });
        defer sink.deinit(io);
        var bytes: [512]u8 = undefined;
        const record = try recordOf(&bytes, .{ .site = blackbox.Site.of(.info, .http, "one"), .at = at }, .{}, null);
        try sink.start(io);
        try sink.sink.write(io, &record);
        try receiver.waitCalls(io, if (again) 2 else 1);
        sink.stop(io);
        try expect.equal(@as(usize, if (again) 2 else 1), receiver.bodies.items.len);
        try expect.equal(@as(u64, @intFromBool(again)), sink.status(io).sent.raw());
        try expect.equal(@as(u64, @intFromBool(!again)), sink.status(io).dropped.raw());
    }
}

test "otlp: a receiver that is gone holds up no record, and memory stays what it was" {
    const io = testing.io;
    var receiver: Receiver = .{ .blocked = .init(.shut) };
    defer receiver.deinit();
    const stop_within: OtlpSink.Options.Time = .literal("20ms");
    var sink: OtlpSink = try .init(testing.allocator, receiver.sender(), .{ .service = "s", .batch_bytes = .literal("1KiB"), .every = soon, .stop_within = stop_within });
    defer sink.deinit(io);
    try sink.start(io);
    var bytes: [512]u8 = undefined;
    const record = try recordOf(&bytes, .{ .site = blackbox.Site.of(.info, .http, "one"), .at = at }, .{}, null);
    try sink.sink.write(io, &record);
    try receiver.waitCalls(io, 1);
    // The task waits in the sender: the buffer fills, and what finds no room is dropped and counted.
    var written: u64 = 0;
    while (written < 1000) : (written += 1) sink.sink.write(io, &record) catch |err| {
        try expect.equal(@as(anyerror, error.WriteFailed), err);
        break;
    };
    try testing.expect(written > 0 and written < 1000);
    try expect.equal(@as(u64, 1), sink.status(io).dropped.raw());
    try expect.equal(written + 1, sink.status(io).waiting.raw());
    // `stop` ends in its time, the sender canceled and the rest counted.
    sink.stop(io);
    const status = sink.status(io);
    try expect.equal(@as(u64, 0), status.sent.raw());
    try expect.equal(@as(u64, 0), status.waiting.raw());
    try expect.equal(written + 2, status.dropped.raw());
    try testing.expectError(error.WriteFailed, sink.sink.write(io, &record));
}

test "otlp: a receiver that never answers is given up on, and stop sends a waiting batch once more" {
    const io = testing.io;
    var receiver: Receiver = .{ .answers = &.{.{ .status = 503, .retry_after = .fromRaw(3600) }} };
    defer receiver.deinit();
    var bytes: [512]u8 = undefined;
    const record = try recordOf(&bytes, .{ .site = blackbox.Site.of(.info, .http, "one"), .at = at }, .{}, null);
    // An hour is past the time a batch may be sent again: it is dropped at once.
    {
        var sink: OtlpSink = try .init(testing.allocator, receiver.sender(), .{ .service = "s", .every = soon });
        defer sink.deinit(io);
        try sink.start(io);
        try sink.sink.write(io, &record);
        for (0..10_000) |_| {
            if (sink.status(io).dropped.raw() == 1) break;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        try expect.equal(@as(u64, 1), sink.status(io).dropped.raw());
        try expect.equal(@as(usize, 1), receiver.bodies.items.len);
    }
    // Within the time, it waits; `stop` does not wait for it.
    var sink: OtlpSink = try .init(testing.allocator, receiver.sender(), .{ .service = "s", .every = soon, .give_up = .literal("2h") });
    defer sink.deinit(io);
    try sink.start(io);
    try sink.sink.write(io, &record);
    try receiver.waitCalls(io, 2);
    sink.stop(io);
    try expect.equal(@as(usize, 3), receiver.bodies.items.len);
    try expect.equal(@as(u64, 1), sink.status(io).dropped.raw());
}

test "otlp: a buffer smaller than a body's own ends is refused, and running out of memory leaks nothing" {
    var receiver: Receiver = .{};
    defer receiver.deinit();
    try testing.expectError(error.BatchTooSmall, OtlpSink.init(testing.allocator, receiver.sender(), .{ .service = "s", .batch_bytes = .literal("64B") }));
    try testing.checkAllAllocationFailures(testing.allocator, made, .{receiver.sender()});
}

fn made(gpa: std.mem.Allocator, sender: otlp.Sender) !void {
    var sink: OtlpSink = try .init(gpa, sender, .{ .service = "s", .batch_bytes = .literal("1KiB") });
    sink.deinit(testing.io);
}
