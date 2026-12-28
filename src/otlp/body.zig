//! A request's body in OTLP's JSON form: `ExportLogsServiceRequest` and `ExportTraceServiceRequest` of
//! opentelemetry-proto (collector/logs/v1, collector/trace/v1), as the OTLP specification maps them ("JSON
//! Protobuf Encoding"): member names in lowerCamelCase, a trace's and a span's id in hex, an enum as its number,
//! and a 64-bit integer as a string of its decimal digits, as Protobuf's own JSON form has it.
//!
//! A body is one resource and, in it, a group for each run of records of one scope:
//!
//!   head, group, record, ",", record, "]},", group, record, tail
const std = @import("std");
const blackbox = @import("blackbox");
const jsonl = @import("blackbox_jsonl");
const Writer = std.Io.Writer;
const Record = blackbox.Record;

/// What a request carries, each to a path of its own.
pub const Signal = enum { logs, traces };

/// A name and a text that say something of the program.
pub const Attribute = struct { name: []const u8, value: []const u8 };

/// What ends a body that has a record: its group's list, the group, the list of groups, the resource, the list
/// of resources and the request.
pub const tail = "]}]}]}";

/// A body up to its first group.
pub fn head(w: *Writer, signal: Signal, service: []const u8, attributes: []const Attribute) Writer.Error!void {
    try w.writeAll(switch (signal) {
        .logs => "{\"resourceLogs\":[{\"resource\":{\"attributes\":[",
        .traces => "{\"resourceSpans\":[{\"resource\":{\"attributes\":[",
    });
    try resourceAttribute(w, .{ .name = "service.name", .value = service });
    for (attributes) |attribute| {
        try w.writeByte(',');
        try resourceAttribute(w, attribute);
    }
    try w.writeAll(switch (signal) {
        .logs => "]},\"scopeLogs\":[",
        .traces => "]},\"scopeSpans\":[",
    });
}

fn resourceAttribute(w: *Writer, attribute: Attribute) Writer.Error!void {
    try w.writeAll("{\"key\":");
    try jsonl.writeString(w, attribute.name);
    try w.writeAll(",\"value\":{\"stringValue\":");
    try jsonl.writeString(w, attribute.value);
    try w.writeAll("}}");
}

/// A group of records of `scope`, up to its first.
pub fn group(w: *Writer, signal: Signal, scope: []const u8) Writer.Error!void {
    try w.writeAll("{\"scope\":{\"name\":");
    try jsonl.writeString(w, scope);
    try w.writeAll(switch (signal) {
        .logs => "},\"logRecords\":[",
        .traces => "},\"spans\":[",
    });
}

/// A `LogRecord` (opentelemetry-proto, logs/v1). It was observed as it was made, which the format asks to be said.
pub fn log(w: *Writer, record: *const Record, symbols: bool) Writer.Error!void {
    const at = unixNano(record.at.raw());
    try w.print("{{\"timeUnixNano\":\"{d}\",\"observedTimeUnixNano\":\"{d}\",\"severityNumber\":{d},\"severityText\":\"{s}\",\"body\":{{\"stringValue\":", .{
        at,
        at,
        severity(record.level),
        severityText(record.level),
    });
    try jsonl.writeText(w, record.message());
    try w.writeByte('}');
    try attributesOf(w, record, symbols);
    if (record.trace) |trace| try w.print(",\"flags\":{d},\"traceId\":\"{x:0>32}\"", .{ @intFromBool(record.sampled), trace.raw() });
    if (record.span) |id| try w.print(",\"spanId\":\"{x:0>16}\"", .{id.raw()});
    try w.writeByte('}');
}

/// A `Span` (opentelemetry-proto, trace/v1) of the record of one that `ended`, `trace` and `id` its ids.
pub fn span(w: *Writer, record: *const Record, ended: Record.Ended, trace: blackbox.TraceId, id: blackbox.SpanId, symbols: bool) Writer.Error!void {
    try w.print("{{\"traceId\":\"{x:0>32}\",\"spanId\":\"{x:0>16}\"", .{ trace.raw(), id.raw() });
    if (ended.parent) |parent| try w.print(",\"parentSpanId\":\"{x:0>16}\"", .{parent.raw()});
    try w.print(",\"flags\":{d},\"name\":", .{@intFromBool(record.sampled)});
    try jsonl.writeText(w, record.message());
    const start = unixNano(record.at.raw());
    try w.print(",\"kind\":{d},\"startTimeUnixNano\":\"{d}\",\"endTimeUnixNano\":\"{d}\"", .{ kind(ended.kind), start, start +| ended.took.raw() });
    try attributesOf(w, record, symbols);
    switch (ended.status) {
        .unset => {},
        // STATUS_CODE_OK and STATUS_CODE_ERROR.
        .ok => try w.writeAll(",\"status\":{\"code\":1}"),
        .err => try w.writeAll(",\"status\":{\"code\":2}"),
    }
    try w.writeByte('}');
}

/// `fixed64`: a time before 1970 is 1970, and one past the year 2554 its last.
fn unixNano(nanoseconds: i96) u64 {
    return std.math.lossyCast(u64, nanoseconds);
}

/// `SeverityNumber`: the first of each range.
fn severity(level: blackbox.Level) u8 {
    return switch (level) {
        .trace => 1,
        .debug => 5,
        .info => 9,
        .warn => 13,
        .err => 17,
    };
}

fn severityText(level: blackbox.Level) []const u8 {
    return switch (level) {
        .trace => "TRACE",
        .debug => "DEBUG",
        .info => "INFO",
        .warn => "WARN",
        .err => "ERROR",
    };
}

/// `SpanKind`.
fn kind(of: Record.Ended.Kind) u8 {
    return switch (of) {
        .internal => 1,
        .server => 2,
        .client => 3,
        .producer => 4,
        .consumer => 5,
    };
}

/// The names OpenTelemetry's semantic conventions have for a place in the source.
const file_name = "code.file.path";
const line_name = "code.line.number";
const function_name = "code.function.name";

/// `attributes`: the record's place in the source, then the fields the program gave, no name twice (the
/// specification has a receiver do what it likes with one that is). Nothing where there are none.
fn attributesOf(w: *Writer, record: *const Record, symbols: bool) Writer.Error!void {
    var first = true;
    if (record.site.source) |source| {
        try w.writeAll(",\"attributes\":[{\"key\":\"" ++ file_name ++ "\",\"value\":{\"stringValue\":");
        try jsonl.writeString(w, source.file);
        try w.print("}}}},{{\"key\":\"" ++ line_name ++ "\",\"value\":{{\"intValue\":\"{d}\"}}}}", .{source.line});
        try w.writeAll(",{\"key\":\"" ++ function_name ++ "\",\"value\":{\"stringValue\":");
        try jsonl.writeString(w, source.fn_name);
        try w.writeAll("}}");
        first = false;
    }
    var it = record.given();
    var index: usize = 0;
    while (it.next()) |field| : (index += 1) {
        try w.writeAll(if (first) ",\"attributes\":[" else ",");
        first = false;
        var buffer: [Record.Repeat.max_len]u8 = undefined;
        try w.writeAll("{\"key\":");
        try jsonl.writeStringThen(w, field.name, Record.Repeat.ending(record, field.name, index, isPlace(record, field.name), &buffer));
        try w.writeAll(",\"value\":");
        try value(w, field.value, symbols);
        try w.writeByte('}');
    }
    if (!first) try w.writeByte(']');
}

fn isPlace(record: *const Record, name: []const u8) bool {
    if (record.site.source == null) return false;
    for ([_][]const u8{ file_name, line_name, function_name }) |own| if (std.mem.eql(u8, name, own)) return true;
    return false;
}

/// An `AnyValue` (opentelemetry-proto, common/v1); null is one with no member. What the record's limit cut is
/// marked as in JSON Lines.
fn value(w: *Writer, v: blackbox.Value, symbols: bool) Writer.Error!void {
    switch (v) {
        .int => |n| try w.print("{{\"intValue\":\"{d}\"}}", .{n}),
        // `intValue` is an `int64`: a larger one keeps its digits as a text.
        .uint => |n| if (n <= std.math.maxInt(i64)) try w.print("{{\"intValue\":\"{d}\"}}", .{n}) else try w.print("{{\"stringValue\":\"{d}\"}}", .{n}),
        .float => |f| {
            try w.writeAll("{\"doubleValue\":");
            try jsonl.writeFloat(w, f);
            try w.writeByte('}');
        },
        .bool => |b| try w.writeAll(if (b) "{\"boolValue\":true}" else "{\"boolValue\":false}"),
        .null => try w.writeAll("{}"),
        .text => |text| {
            try w.writeAll("{\"stringValue\":");
            try jsonl.writeText(w, text);
            try w.writeByte('}');
        },
        .stack => |stack| {
            try w.writeAll("{\"arrayValue\":{\"values\":[");
            var frames = stack;
            var first = true;
            while (frames.next()) |address| : (first = false) {
                var buffer: [blackbox.symbols.max_len]u8 = undefined;
                try w.writeAll(if (first) "{\"stringValue\":" else ",{\"stringValue\":");
                try jsonl.writeString(w, blackbox.symbols.text(&buffer, address, symbols));
                try w.writeByte('}');
            }
            if (stack.cut) try w.writeAll(if (first) "{\"stringValue\":\"…\"}" else ",{\"stringValue\":\"…\"}");
            try w.writeAll("]}}");
        },
        .object => |object| {
            try w.writeAll("{\"kvlistValue\":{\"values\":[");
            var it = object.fields();
            var first = true;
            while (it.next()) |member| : (first = false) {
                try w.writeAll(if (first) "{\"key\":" else ",{\"key\":");
                try jsonl.writeString(w, member.name);
                try w.writeAll(",\"value\":");
                try value(w, member.value, symbols);
                try w.writeByte('}');
            }
            if (object.cut) try w.writeAll(if (first) "{\"key\":\"…\",\"value\":{}}" else ",{\"key\":\"…\",\"value\":{}}");
            try w.writeAll("]}}");
        },
        .list => |list| {
            try w.writeAll("{\"arrayValue\":{\"values\":[");
            var it = list.items();
            var first = true;
            while (it.next()) |item| : (first = false) {
                if (!first) try w.writeByte(',');
                try value(w, item, symbols);
            }
            if (list.cut) try w.writeAll(if (first) "{\"stringValue\":\"…\"}" else ",{\"stringValue\":\"…\"}");
            try w.writeAll("]}}");
        },
    }
}
