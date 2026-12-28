//! A record as a sink reads it, and the encoded form a queue holds: a fixed header (its length, its
//! site's address, the wall-clock time, the trace and span ids, the field count, the scope of a
//! span's record) and the encoded fields.
const Record = @This();
const std = @import("std");
const expect = @import("shakedown").expect;
const aegis = @import("aegis");
const almanac = @import("almanac");
const Site = @import("Site.zig");
const Level = @import("level.zig").Level;
const ids = @import("ids.zig");
const encode = @import("encode.zig");

site: *const Site,
/// When the record was made, by the wall clock (`Io.Clock.real`).
at: almanac.Timestamp,
level: Level,
/// The scope: the site's, or for a record made through a span, the span's.
scope: []const u8,
trace: ?ids.TraceId,
span: ?ids.SpanId,
/// Whether the trace is to be recorded, as the service that began it said (`TraceContext.sampled`); true for a
/// trace begun here and for a record in none.
sampled: bool,
/// What a span's own record, written when it ends, says of it beyond its fields; null for every other record.
ended: ?Ended,
/// The encoded fields.
payload: []const u8,
count: u16,

/// A span that ended, as numbers: for a sink that writes spans in a form of their own. A line shows the first
/// two as the fields `duration` and `parent`, which `fields` ends with and `given` does not.
pub const Ended = struct {
    /// Its duration in nanoseconds, on the monotonic clock.
    took: aegis.units.Duration(.nanosecond, u64),
    parent: ?ids.SpanId,
    kind: Kind,
    status: Status,

    /// What part it played in a call between services, as OpenTelemetry names them.
    pub const Kind = enum(u8) {
        /// Work within the program.
        internal,
        /// A request it was sent.
        server,
        /// A request it made.
        client,
        /// A message it put in a queue.
        producer,
        /// A message it took from one.
        consumer,
    };

    /// How it went, as OpenTelemetry names it.
    pub const Status = enum(u8) {
        /// Nothing was said.
        unset,
        /// It went well, by the program's own judgement.
        ok,
        err,
    };

    /// Its encoded form, after the record's fields.
    const bytes = 8 + 8 + 1 + 1;
};

/// The header's bytes: length (4), site (8), time (12), flags (4), trace (16), span (8), field count (2), the
/// scope's length (2) and address (8).
pub const header_bytes = 64;

/// What a record says beyond its fields.
pub const Head = struct {
    site: *const Site,
    at: almanac.Timestamp,
    trace: ?ids.TraceId = null,
    span: ?ids.SpanId = null,
    sampled: bool = true,
    /// Whether `Ended` follows the fields.
    ended: bool = false,
    /// A scope other than the site's: a span's, whose records' sites have none of their own.
    scope: ?[]const u8 = null,
};

/// What a header says in a bit.
const Flags = packed struct(u32) {
    unsampled: bool = false,
    ended: bool = false,
    unused: u30 = 0,
};

/// The bytes `writeEnded` writes.
pub const ended_bytes = Ended.bytes;

/// Writes a span's end after its record's fields, for a header whose `Head.ended` says so.
pub fn writeEnded(dest: *[ended_bytes]u8, ended: Ended) void {
    std.mem.writeInt(u64, dest[0..8], ended.took.raw(), .little);
    std.mem.writeInt(u64, dest[8..16], if (ended.parent) |p| p.raw() else 0, .little);
    dest[16] = @backingInt(ended.kind);
    dest[17] = @backingInt(ended.status);
}

fn readEnded(bytes: *const [ended_bytes]u8) Ended {
    return .{
        .took = .fromRaw(std.mem.readInt(u64, bytes[0..8], .little)),
        .parent = ids.SpanId.fromRaw(std.mem.readInt(u64, bytes[8..16], .little)) catch null,
        .kind = @fromBackingInt(bytes[16]),
        .status = @fromBackingInt(bytes[17]),
    };
}

/// Writes the header of a record of `len` bytes in all, holding `count` fields.
pub fn writeHeader(dest: *[header_bytes]u8, head: Head, len: usize, count: u16) void {
    std.mem.writeInt(u32, dest[0..4], @intCast(len), .little);
    std.mem.writeInt(u64, dest[4..12], @intFromPtr(head.site), .little);
    std.mem.writeInt(i96, dest[12..24], head.at.raw(), .little);
    std.mem.writeInt(u32, dest[24..28], @bitCast(Flags{ .unsampled = !head.sampled, .ended = head.ended }), .little);
    std.mem.writeInt(u128, dest[28..44], if (head.trace) |t| t.raw() else 0, .little);
    std.mem.writeInt(u64, dest[44..52], if (head.span) |s| s.raw() else 0, .little);
    std.mem.writeInt(u16, dest[52..54], count, .little);
    const scope: []const u8 = head.scope orelse "";
    std.mem.writeInt(u16, dest[54..56], @intCast(scope.len), .little);
    std.mem.writeInt(u64, dest[56..64], if (head.scope != null) @intFromPtr(scope.ptr) else 0, .little);
}

/// The length a record's header gives: the record's bytes in all.
pub fn lengthOf(bytes: []const u8) usize {
    return std.mem.readInt(u32, bytes[0..4], .little);
}

/// The time a record's header gives.
pub fn timeOf(bytes: []const u8) almanac.Timestamp {
    return .fromRaw(std.mem.readInt(i96, bytes[12..24], .little));
}

/// The record held in `bytes`, a header and its fields.
pub fn read(bytes: []const u8) Record {
    const len = lengthOf(bytes);
    const site: *const Site = @ptrFromInt(@as(usize, @intCast(std.mem.readInt(u64, bytes[4..12], .little))));
    const trace = std.mem.readInt(u128, bytes[28..44], .little);
    const span = std.mem.readInt(u64, bytes[44..52], .little);
    const scope_address = std.mem.readInt(u64, bytes[56..64], .little);
    const flags: Flags = @bitCast(std.mem.readInt(u32, bytes[24..28], .little));
    const scope_len = std.mem.readInt(u16, bytes[54..56], .little);
    const fields_end = if (flags.ended) len - ended_bytes else len;
    return .{
        .site = site,
        .at = timeOf(bytes),
        .level = site.level,
        .scope = if (scope_address == 0) site.scope else @as([*]const u8, @ptrFromInt(@as(usize, @intCast(scope_address))))[0..scope_len],
        .trace = ids.TraceId.fromRaw(trace) catch null,
        .span = ids.SpanId.fromRaw(span) catch null,
        .sampled = !flags.unsampled,
        .ended = if (flags.ended) readEnded(bytes[fields_end..][0..ended_bytes]) else null,
        .payload = bytes[header_bytes..fields_end],
        .count = std.mem.readInt(u16, bytes[52..54], .little),
    };
}

/// The record's message: its site's, or for a `std.log` record the text formatted at the call, which
/// the record's limit may have cut.
pub fn message(record: *const Record) encode.Text {
    const none: encode.Text = .{ .bytes = "", .cut = false };
    if (!record.site.formatted) return .{ .bytes = record.site.message, .cut = false };
    var it: encode.Iterator = .{ .bytes = record.payload, .left = record.count };
    const first = it.next() orelse return none;
    return switch (first.value) {
        .text => |t| t,
        else => none,
    };
}

/// The record's fields in the order they were given; a `std.log` record's message is not one.
pub fn fields(record: *const Record) encode.Iterator {
    var it: encode.Iterator = .{ .bytes = record.payload, .left = record.count };
    if (record.site.formatted) _ = it.next();
    return it;
}

/// The fields the program gave: `fields` without the duration and the parent a span's record ends with.
pub fn given(record: *const Record) encode.Iterator {
    var it = record.fields();
    if (record.ended) |ended| it.left -|= 1 + @as(usize, @intFromBool(ended.parent != null));
    return it;
}

/// Names that repeat, for a format whose reader keeps one of two alike or refuses them: a field named as one
/// before it, or as a member the format gives every record, has a number after its name.
pub const Repeat = struct {
    /// The most bytes `ending` writes: an underscore and any `usize`.
    pub const max_len = 1 + 20;

    /// What goes after the name of field `index` of `record`: nothing, or where the name was given already
    /// (`taken`, by the format itself, or by a field before it) an underscore and the first number from 2 that
    /// makes it no other field's name and one not given yet.
    pub fn ending(record: *const Record, name: []const u8, index: usize, taken: bool, buffer: *[max_len]u8) []const u8 {
        var repeats: usize = @intFromBool(taken);
        var before = record.fields();
        for (0..index) |_| {
            const field = before.next() orelse break;
            repeats += @intFromBool(std.mem.eql(u8, field.name, name));
        }
        if (repeats == 0) return "";
        var n: usize = 1;
        while (true) {
            n += 1;
            const text = std.mem.print(buffer, "_{d}", .{n}) catch |err| switch (err) {
                error.NoSpaceLeft => aegis.assert.never("blackbox: a number is longer than its digits"),
            };
            if (isField(record, name, text)) continue;
            repeats -= 1;
            if (repeats == 0) return text;
        }
    }

    /// Whether a field of the record is named `name` and `text`, one after the other.
    fn isField(record: *const Record, name: []const u8, text: []const u8) bool {
        var it = record.fields();
        while (it.next()) |field| {
            const rest = std.mem.cutPrefix(u8, field.name, name) orelse continue;
            if (std.mem.eql(u8, rest, text)) return true;
        }
        return false;
    }
};

test "a span's end round trips after its fields" {
    const fields_ = .{ .rows = 12, .duration = "1ms", .parent = "x" };
    var bytes: [header_bytes + 128]u8 = undefined;
    const m = encode.measure(fields_, 128);
    const put = encode.put(bytes[header_bytes..], fields_, &m, 128);
    const ended: Ended = .{ .took = .fromRaw(1_000_000), .parent = try ids.SpanId.fromRaw(9), .kind = .client, .status = .err };
    const fields_end = header_bytes + put.used;
    writeEnded(bytes[fields_end..][0..ended_bytes], ended);
    writeHeader(bytes[0..header_bytes], .{ .site = Site.of(.info, .db, "query"), .at = .fromRaw(0), .ended = true }, fields_end + ended_bytes, put.count);
    const r = read(&bytes);
    try expect.equal(@as(?Ended, ended), r.ended);
    try expect.equal(put.used, r.payload.len);
    var it = r.given();
    try std.testing.expectEqualStrings("rows", it.next().?.name);
    try expect.equal(@as(?encode.Field, null), it.next());
    try expect.equal(true, r.sampled);
}

test "a header round trips" {
    const site = Site.of(.warn, .db, "slow");
    var bytes: [header_bytes + 32]u8 = undefined;
    const fields_ = .{ .rows = 12 };
    const m = encode.measure(fields_, 64);
    const put = encode.put(bytes[header_bytes..], fields_, &m, 64);
    writeHeader(bytes[0..header_bytes], .{ .site = site, .at = .fromRaw(-5), .span = try ids.SpanId.fromRaw(7), .sampled = false }, header_bytes + put.used, put.count);
    const r = read(&bytes);
    try std.testing.expect(r.site == site);
    try expect.equal(Level.warn, r.level);
    try expect.equal(@as(i96, -5), r.at.raw());
    try expect.equal(false, r.sampled);
    try expect.equal(@as(?Ended, null), r.ended);
    try expect.equal(@as(?ids.TraceId, null), r.trace);
    try expect.equal(@as(u64, 7), r.span.?.raw());
    try std.testing.expectEqualStrings("slow", r.message().bytes);
    var it = r.fields();
    try expect.equal(@as(u64, 12), it.next().?.value.uint);
}
