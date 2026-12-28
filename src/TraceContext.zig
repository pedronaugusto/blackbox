//! A trace carried between services: W3C Trace Context's `traceparent` and `tracestate` headers, read and
//! written (https://www.w3.org/TR/trace-context/). `parse` gives a context only for a header that keeps the
//! specification's form, so what a stranger sends is either a trace to join or nothing.
const TraceContext = @This();
const std = @import("std");
const aegis = @import("aegis");
const ids = @import("ids.zig");
const shakedown = @import("shakedown");
const expect = shakedown.expect;

/// The trace.
trace: ids.TraceId,
/// The caller's span: the parent of the one begun under this context.
parent: ids.SpanId,
/// Whether the caller may have recorded the trace (`sampled`, 3.2.2.5.1).
sampled: bool,
/// Whether the trace id's last 56 bits were drawn at random (`random-trace-id`, Level 2's 3.2.2.5.2).
random: bool = false,
/// `tracestate`, what each tracing system keeps for itself, handed on as it came; empty when there was none or
/// it was malformed. Borrowed from the header `parse` read.
state: []const u8 = "",

/// `traceparent`'s bytes in version 00: the version, the trace id, the parent id and the flags in hex, with a
/// dash between.
pub const header_len = 2 + 1 + 32 + 1 + 16 + 1 + 2;

/// `tracestate`'s most members (3.3.1.1).
pub const max_state_members = 32;

const flag_sampled: u8 = 0x01;
const flag_random: u8 = 0x02;

/// The context of a request's headers, or null, which begins a new trace: with no `traceparent`, or one that is
/// not of the form (4.3). A version above 00 is read by the parts 00 has, as 3.2.4 asks, and ff is none. The
/// trace id and the parent id are lower-case hex and not zero. A `tracestate` that is malformed is left out and
/// the trace kept. Several `tracestate` headers are one, joined with commas in their order, which is the
/// caller's to do.
///
/// `tracestate`, when given, stays the caller's, and is there as long as a span under this context.
pub fn parse(traceparent: ?[]const u8, tracestate: ?[]const u8) ?TraceContext {
    const header = traceparent orelse return null;
    if (header.len < header_len) return null;
    const version = hex(u8, header[0..2]) orelse return null;
    if (version == 0xff) return null;
    // Version 00 ends here; a later one goes on, if it does, after another dash.
    if (header.len > header_len and (version == 0 or header[header_len] != '-')) return null;
    if (header[2] != '-' or header[35] != '-' or header[52] != '-') return null;
    const trace = hex(u128, header[3..35]) orelse return null;
    const parent = hex(u64, header[36..52]) orelse return null;
    const flags = hex(u8, header[53..55]) orelse return null;
    return .{
        .trace = ids.TraceId.fromRaw(trace) catch return null,
        .parent = ids.SpanId.fromRaw(parent) catch return null,
        .sampled = flags & flag_sampled != 0,
        .random = flags & flag_random != 0,
        .state = if (tracestate) |state| (if (wellFormed(state)) state else "") else "",
    };
}

/// Digits of lower-case hex, exactly as many as `T` has; null for any other byte.
fn hex(comptime T: type, digits: *const [@bitSizeOf(T) / 4]u8) ?T {
    var value: T = 0;
    for (digits) |digit| {
        const nibble: u8 = switch (digit) {
            '0'...'9' => digit - '0',
            'a'...'f' => digit - 'a' + 10,
            else => return null,
        };
        value = (value << 4) | nibble;
    }
    return value;
}

/// Whether `state` is a `tracestate` (3.3.1): at most 32 members between commas, blanks around them passed
/// over and empty ones allowed, each a key and a value, no key twice.
fn wellFormed(state: []const u8) bool {
    var keys: [max_state_members][]const u8 = undefined;
    var count: usize = 0;
    var members = std.mem.splitScalar(u8, state, ',');
    while (members.next()) |raw| {
        const member = std.mem.trim(u8, raw, " \t");
        if (member.len == 0) continue;
        if (count == keys.len) return false;
        const key, const value = std.mem.cutScalar(u8, member, '=') orelse return false;
        if (!isKey(key) or !isValue(value)) return false;
        for (keys[0..count]) |before| if (std.mem.eql(u8, before, key)) return false;
        keys[count] = key;
        count += 1;
    }
    return true;
}

/// A key (3.3.1.3.1): up to 256 of `a` to `z`, digits, `_`, `-`, `*`, `/` and, for a system of many tenants, one
/// `@`, from a letter or a digit.
fn isKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 256) return false;
    if (!std.ascii.isLower(key[0]) and !std.ascii.isDigit(key[0])) return false;
    var ats: usize = 0;
    for (key) |c| switch (c) {
        'a'...'z', '0'...'9', '_', '-', '*', '/' => {},
        '@' => ats += 1,
        else => return false,
    };
    return ats <= 1;
}

/// A value (3.3.1.3.2): up to 256 printable characters of ASCII but `,` and `=`, the last not a space.
fn isValue(value: []const u8) bool {
    if (value.len == 0 or value.len > 256) return false;
    for (value) |c| if (c < 0x20 or c > 0x7e or c == ',' or c == '=') return false;
    return value[value.len - 1] != ' ';
}

/// Writes the context as a `traceparent` of version 00, `header_len` bytes. `state` goes beside it as
/// `tracestate`, where it is not empty.
pub fn format(context: TraceContext, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const flags = (if (context.sampled) flag_sampled else 0) | (if (context.random) flag_random else 0);
    try w.writeAll("00-");
    try ids.writeHex(w, context.trace);
    try w.writeByte('-');
    try ids.writeHex(w, context.parent);
    try w.print("-{x:0>2}", .{flags});
}

const testing = std.testing;

// The specification's own example (3.2.2.1).
const example = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01";

test "the specification's example, both ways" {
    const context = TraceContext.parse(example, "rojo=00f067aa0ba902b7,congo=t61rcWkgMzE").?;
    try expect.equal(@as(u128, 0x0af7651916cd43dd8448eb211c80319c), context.trace.raw());
    try expect.equal(@as(u64, 0xb7ad6b7169203331), context.parent.raw());
    try testing.expect(context.sampled and !context.random);
    try testing.expectEqualStrings("rojo=00f067aa0ba902b7,congo=t61rcWkgMzE", context.state);
    var buffer: [header_len]u8 = undefined;
    try testing.expectEqualStrings(example, try std.mem.print(&buffer, "{f}", .{context}));
}

test "a header that breaks the form begins a new trace" {
    try expect.equal(@as(?TraceContext, null), parse(null, "a=b"));
    for ([_][]const u8{
        "",
        "00",
        example[0 .. example.len - 1],
        example ++ "0",
        // Version 00 has nothing after its flags, and ff is no version.
        example ++ "-00",
        "ff" ++ example[2..],
        "0x" ++ example[2..],
        // Zero ids.
        "00-00000000000000000000000000000000-b7ad6b7169203331-01",
        "00-0af7651916cd43dd8448eb211c80319c-0000000000000000-01",
        // Upper case, other bytes, other separators.
        "00-0AF7651916CD43DD8448EB211C80319C-b7ad6b7169203331-01",
        "00-0af7651916cd43dd8448eb211c80319c-b7ad6b716920333g-01",
        "00-0af7651916cd43dd8448eb211c80319c_b7ad6b7169203331-01",
        "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-+1",
        " " ++ example,
    }) |header| try expect.equal(@as(?TraceContext, null), parse(header, null));
}

test "a later version is read by the parts version 00 has" {
    try testing.expect(parse("cc" ++ example[2..], null) != null);
    try testing.expect(parse("cc" ++ example[2..] ++ "-what the future holds", null) != null);
    try expect.equal(@as(?TraceContext, null), parse("cc" ++ example[2..] ++ ".what", null));
    // Flags no version has yet are passed over, and not written.
    const context = parse(example[0 .. header_len - 2] ++ "fe", null).?;
    try testing.expect(!context.sampled and context.random);
    var buffer: [header_len]u8 = undefined;
    const text = try std.mem.print(&buffer, "{f}", .{context});
    try testing.expectEqualStrings("02", text[header_len - 2 ..]);
}

test "a malformed tracestate is left out and the trace kept" {
    const long: [257]u8 = @splat('a');
    for ([_][]const u8{ "a", "a=", "=b", "A=b", "a=b\n", "a=b=c", "a=\u{e9}", "a@b@c=d", "a=1,a=2", "_a=b", &long ++ "=b", "a=" ++ &long, many(33) }) |state| {
        const context = parse(example, state).?;
        try testing.expectEqualStrings("", context.state);
    }
    for ([_][]const u8{ "", "a=b", "1a=b , \t,c@d=e f", "a_-*/=!~", many(32), long[0..256] ++ "=" ++ long[0..256] }) |state| {
        try testing.expectEqualStrings(state, parse(example, state).?.state);
    }
}

/// `count` members of different keys.
fn many(comptime count: usize) []const u8 {
    return comptime blk: {
        var text: []const u8 = "";
        for (0..count) |i| text = text ++ std.fmt.comptimePrint("k{d}=v,", .{i});
        break :blk text;
    };
}

fn anyHeader(_: void, case: *shakedown.Case) !void {
    // The example with a few bytes of it changed, and then cut somewhere.
    var header: [example.len + 8]u8 = undefined;
    @memcpy(header[0..example.len], example);
    @memset(header[example.len..], '-');
    for (0..shakedown.gen.intRange(case.source, usize, 0, 3)) |_| {
        header[shakedown.gen.intRange(case.source, usize, 0, header.len - 1)] = shakedown.gen.int(case.source, u8);
    }
    const text = header[0..shakedown.gen.intRange(case.source, usize, 0, header.len)];
    const context = parse(text, text) orelse return;
    // What is accepted is written as version 00 and read back the same.
    var buffer: [header_len]u8 = undefined;
    const again = parse(try std.mem.print(&buffer, "{f}", .{context}), context.state).?;
    try testing.expect(again.trace.raw() == context.trace.raw() and again.parent.raw() == context.parent.raw());
    try testing.expectEqualStrings(text[3..52], buffer[3..52]);
}

test "whatever the header, a context or none" {
    try shakedown.check(testing.allocator, {}, anyHeader, .{ .cases = 2000, .seed = 0x7ace });
}
