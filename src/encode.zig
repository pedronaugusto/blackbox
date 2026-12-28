//! The field encoder: the fields of a call, an anonymous struct, as a compact binary form copied
//! into a record. Each field is its name (the address and length of the name the compiler made),
//! a kind and its value; strings and `format` output are copied in, since what they borrow may not
//! outlive the call. Encoding takes two passes over the values: `measure` finds each text's full
//! length, `put` writes them, cutting texts in order once a record's limit is reached and leaving
//! out the fields that no longer fit even so, so a record's size is known before it is written into
//! a queue and is never past the limit.
//!
//! A call's fields may come in parts: those bound to its logger, or a span's, encoded already, then its own.
//! They are one encoding, measured and cut together.
//!
//! A secret is refused at compile time: aegis's `Secret(T)`, `SecretBytes`, and any type holding
//! one, named by the field's path.
const std = @import("std");
const aegis = @import("aegis");
const almanac = @import("almanac");

/// A value's kind in the encoded form.
pub const Kind = enum(u8) { int, uint, float, bool, text, null };

/// Name address, name length, kind.
pub const name_bytes = 8 + 2 + 1;
/// A text's length and its cut mark, before its bytes.
pub const text_header = 4 + 1;

/// What a value is written as.
const Form = enum { int, uint, float, bool, string, formatted, tag, error_name, instant, wide, null, optional };

fn formOf(comptime T: type) Form {
    return switch (@typeInfo(T)) {
        .bool => .bool,
        .comptime_int => .wide,
        .int => |info| if (info.bits > 64) .wide else if (info.signedness == .signed) .int else .uint,
        .comptime_float, .float => .float,
        .null, .void => .null,
        .optional => .optional,
        .error_set => .error_name,
        .@"enum" => if (@hasDecl(T, "aegis_scalar")) aegisForm(T) else if (@hasDecl(T, "format")) .formatted else .tag,
        .@"struct", .@"union", .@"opaque" => if (@hasDecl(T, "format")) .formatted else @compileError(unsupported(T)),
        .pointer => |info| switch (info.size) {
            .slice => if (info.child == u8) .string else @compileError(unsupported(T)),
            .one => switch (@typeInfo(info.child)) {
                .array => |array| if (array.child == u8) .string else @compileError(unsupported(T)),
                else => formOf(info.child),
            },
            else => @compileError(unsupported(T)),
        },
        .array => |info| if (info.child == u8) .string else @compileError(unsupported(T)),
        else => @compileError(unsupported(T)),
    };
}

fn unsupported(comptime T: type) []const u8 {
    return "blackbox: a field of type " ++ @typeName(T) ++ " is not a scalar, a string, an enum, an error, an optional of one, or a type with format";
}

fn aegisForm(comptime T: type) Form {
    return switch (T.aegis_scalar.kind) {
        .count, .id, .nonzero, .counter => if (@bitSizeOf(T.Representation) > 64) .wide else if (@typeInfo(T.Representation).int.signedness == .signed) .int else .uint,
        .instant => if (T.aegis_scalar.clock == .real) .instant else if (@bitSizeOf(T.Representation) > 64) .wide else .int,
        else => if (@hasDecl(T, "format")) .formatted else .tag,
    };
}

/// A field's value as it is encoded: a number literal as a 64-bit integer of its sign or a float,
/// a pointer as what it points at.
inline fn normal(raw: anytype) Normal(@TypeOf(raw), if (@TypeOf(raw) == comptime_int) raw < 0 else false) {
    const T = @TypeOf(raw);
    if (T == comptime_int or T == comptime_float) return raw;
    return deref(raw);
}

fn Normal(comptime T: type, comptime negative: bool) type {
    if (T == comptime_int) return if (negative) i64 else u64;
    if (T == comptime_float) return f64;
    return Deref(T);
}

/// The value a pointer field points at, a pointer to an array of bytes kept as it is.
fn deref(value: anytype) Deref(@TypeOf(value)) {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .pointer => |info| if (info.size == .one and @typeInfo(info.child) != .array) deref(value.*) else value,
        else => value,
    };
}

fn Deref(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |info| if (info.size == .one and @typeInfo(info.child) != .array) Deref(info.child) else T,
        else => T,
    };
}

/// Refuses, at compile time, a type that is or holds an aegis secret, however deep: every struct and
/// union reached from it, through optionals, pointers, arrays and error unions, is looked at once.
pub fn refuseSecrets(comptime T: type, comptime path: []const u8) void {
    comptime {
        @setEvalBranchQuota(10_000_000);
        var held: []const type = if (Container(T)) |C| &.{C} else &.{};
        var paths: []const []const u8 = &.{path};
        var next: usize = 0;
        while (next < held.len) : (next += 1) {
            const C = held[next];
            if (C == aegis.SecretBytes or (@typeInfo(C) == .@"struct" and @hasField(C, "aegis_material")))
                @compileError("blackbox: a secret (" ++ @typeName(C) ++ ") reaches a log only through declassify, with its reason; the field " ++ paths[next] ++ " holds one");
            const names, const types = switch (@typeInfo(C)) {
                .@"struct" => |info| .{ info.field_names, info.field_types },
                .@"union" => |info| .{ info.field_names, info.field_types },
                else => @compileError("Container gives a struct or a union"),
            };
            for (names, types) |name, F| {
                const Inner = Container(F) orelse continue;
                for (held) |Seen| {
                    if (Seen == Inner) break;
                } else {
                    held = held ++ &[_]type{Inner};
                    paths = paths ++ &[_][]const u8{paths[next] ++ "." ++ name};
                }
            }
        }
    }
}

/// The struct or union a value of `T` is, or holds or points at with nothing named in between; null
/// when there is none.
fn Container(comptime T: type) ?type {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => T,
        .optional => |info| Container(info.child),
        .pointer => |info| Container(info.child),
        .array => |info| Container(info.child),
        .error_union => |info| Container(info.payload),
        else => null,
    };
}

/// Fields encoded before: a span's bound ones, given to each of its records. They go in together or not at all.
pub const Prefix = struct {
    bytes: []const u8 = "",
    count: u16 = 0,
    /// Whether they were cut as they were encoded.
    cut: bool = false,
};

/// Two parts of one record's fields, `first`'s before `second`'s. Each is a struct of fields, a `Prefix`, or
/// two parts itself.
pub fn Joined(comptime First: type, comptime Second: type) type {
    return struct {
        first: First,
        second: Second,

        const blackbox_joined = true;
    };
}

/// `first`'s fields and then `second`'s, as one call's.
pub inline fn join(first: anytype, second: anytype) Joined(@TypeOf(first), @TypeOf(second)) {
    return .{ .first = first, .second = second };
}

fn isJoined(comptime Fields: type) bool {
    return @typeInfo(Fields) == .@"struct" and @hasDecl(Fields, "blackbox_joined");
}

/// How many places `Fields` takes in a `Measure`: one a field, and one for a prefix whole.
fn places(comptime Fields: type) usize {
    if (Fields == Prefix) return 1;
    if (isJoined(Fields)) return places(@FieldType(Fields, "first")) + places(@FieldType(Fields, "second"));
    return @typeInfo(Fields).@"struct".field_names.len;
}

/// The full lengths of a call's texts, and the bytes of everything else.
pub fn Measure(comptime Fields: type) type {
    const count = places(Fields);
    return struct {
        /// Every byte that is not a text's own bytes.
        fixed: usize = 0,
        /// Each field's share of `fixed`, or a prefix's whole.
        shares: [count]usize = @splat(0),
        /// Each field's text length in full; zero for a field that is no text.
        texts: [count]usize = @splat(0),

        /// The leading fields that fit within `limit` with their texts cut to nothing, and the
        /// bytes they take so.
        pub fn kept(m: *const @This(), limit: usize) struct { count: u16, fixed: usize } {
            if (m.fixed <= limit) return .{ .count = count, .fixed = m.fixed };
            var fixed: usize = 0;
            for (m.shares, 0..) |share, i| {
                if (share > limit - fixed) return .{ .count = @intCast(i), .fixed = fixed };
                fixed += share;
            }
            return .{ .count = count, .fixed = fixed };
        }

        /// The bytes the fields take within `limit`: in full if they fit, else with their texts
        /// cut in order, and those that do not fit even so left out.
        pub fn size(m: *const @This(), limit: usize) usize {
            const k = m.kept(limit);
            var total = k.fixed;
            var room = limit - k.fixed;
            for (m.texts[0..k.count]) |t| {
                const take = @min(t, room);
                total += take;
                room -= take;
            }
            return total;
        }
    };
}

/// The bytes each field of `fields` takes, its texts in full.
pub fn measure(fields: anytype) Measure(@TypeOf(fields)) {
    var m: Measure(@TypeOf(fields)) = .{};
    measurePart(&m, 0, fields);
    return m;
}

/// Measures one part, whose places in `m` start at `start`.
fn measurePart(m: anytype, comptime start: usize, part: anytype) void {
    const Part = @TypeOf(part);
    if (comptime Part == Prefix) {
        m.shares[start] = part.bytes.len;
        m.fixed += part.bytes.len;
    } else if (comptime isJoined(Part)) {
        measurePart(m, start, part.first);
        measurePart(m, comptime start + places(@FieldType(Part, "first")), part.second);
    } else {
        comptime refuseSecrets(Part, "fields");
        inline for (@typeInfo(Part).@"struct".field_names, start..) |name, i| {
            const v = normal(@field(part, name));
            m.shares[i] = name_bytes + switch (valueBytes(v)) {
                .fixed => |n| n,
                .text => |n| blk: {
                    m.texts[i] = n;
                    break :blk text_header;
                },
            };
            m.fixed += m.shares[i];
        }
    }
}

const Bytes = union(enum) { fixed: usize, text: usize };

fn valueBytes(v: anytype) Bytes {
    const T = @TypeOf(v);
    return switch (comptime formOf(T)) {
        .int, .uint, .float => .{ .fixed = 8 },
        .bool => .{ .fixed = 1 },
        .null => .{ .fixed = 0 },
        .optional => if (v) |inner| valueBytes(deref(inner)) else .{ .fixed = 0 },
        .string => .{ .text = v.len },
        .tag => .{ .text = tagName(v).len },
        .error_name => .{ .text = @errorName(v).len },
        .wide => .{ .text = counted("{d}", wideValue(v)) },
        .formatted => .{ .text = counted("{f}", v) },
        .instant => .{ .text = counted("{f}", Rfc3339(T){ .at = v }) },
    };
}

fn wideValue(v: anytype) WideOf(@TypeOf(v)) {
    const T = @TypeOf(v);
    return if (@typeInfo(T) == .@"enum") v.raw() else v;
}

fn WideOf(comptime T: type) type {
    return if (@typeInfo(T) == .@"enum") T.Representation else T;
}

/// The bytes `v` prints; where its own `format` fails, what it wrote before.
fn counted(comptime format: []const u8, v: anytype) usize {
    var buffer: [64]u8 = undefined;
    var d: std.Io.Writer.Discarding = .init(&buffer);
    // glint-ignore: Z026 -- the writer never fails, so the error is the value's `format`'s, and `printed` meets it too and marks the text cut
    d.writer.print(format, .{v}) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    return @intCast(d.fullCount());
}

fn tagName(v: anytype) []const u8 {
    return std.enums.tagName(@TypeOf(v), v) orelse "(unnamed)";
}

/// An instant of the wall clock, written as RFC 3339 in UTC.
fn Rfc3339(comptime T: type) type {
    return struct {
        at: T,
        pub fn format(r: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            almanac.text.writeTimestamp(w, r.at, null) catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
                else => try w.print("{d}", .{r.at.raw()}),
            };
        }
    };
}

/// What `put` wrote.
pub const Put = struct {
    /// Bytes written, at most the size `measure` gave for the same limit.
    used: usize,
    /// Fields written.
    count: u16,
    /// Whether a text was cut, or a field left out.
    cut: bool,
};

/// Writes `fields` into `dest`, which holds at least `m.size(limit)` bytes, cutting texts in order
/// past `limit` and leaving out the fields past those `m.kept(limit)` keeps.
pub fn put(dest: []u8, fields: anytype, m: *const Measure(@TypeOf(fields)), limit: usize) Put {
    const k = m.kept(limit);
    var writing: Writing = .{ .kept = k.count, .room = limit - k.fixed, .put = .{ .used = 0, .count = 0, .cut = k.count < m.texts.len } };
    putPart(dest, &writing, 0, fields, m);
    return writing.put;
}

/// A `put` as it goes.
const Writing = struct {
    /// The places written, the leading ones.
    kept: u16,
    /// Bytes left for texts.
    room: usize,
    put: Put,
};

/// Writes one part, whose places in `m` start at `start`.
fn putPart(dest: []u8, writing: *Writing, comptime start: usize, part: anytype, m: anytype) void {
    const Part = @TypeOf(part);
    if (comptime Part == Prefix) {
        if (start >= writing.kept) return;
        @memcpy(dest[writing.put.used..][0..part.bytes.len], part.bytes);
        writing.put.used += part.bytes.len;
        writing.put.count += part.count;
        writing.put.cut = writing.put.cut or part.cut;
    } else if (comptime isJoined(Part)) {
        putPart(dest, writing, start, part.first, m);
        putPart(dest, writing, comptime start + places(@FieldType(Part, "first")), part.second, m);
    } else {
        inline for (@typeInfo(Part).@"struct".field_names, start..) |name, i| if (i < writing.kept) {
            const allot = @min(m.texts[i], writing.room);
            writing.room -= allot;
            const r = putField(dest[writing.put.used..], name, normal(@field(part, name)), allot);
            writing.put.used += r.used;
            writing.put.count += 1;
            writing.put.cut = writing.put.cut or r.cut;
        };
    }
}

const Written = struct { used: usize, cut: bool };

/// One field: its name, then its value, a text in at most `allot` bytes.
pub fn putField(dest: []u8, comptime name: []const u8, v: anytype, allot: usize) Written {
    std.mem.writeInt(u64, dest[0..8], @intFromPtr(name.ptr), .little);
    std.mem.writeInt(u16, dest[8..10], @intCast(name.len), .little);
    const r = putValue(dest[name_bytes - 1 ..], v, allot);
    return .{ .used = name_bytes - 1 + r.used, .cut = r.cut };
}

fn putValue(dest: []u8, v: anytype, allot: usize) Written {
    const T = @TypeOf(v);
    switch (comptime formOf(T)) {
        .int => return number(dest, .int, @as(i64, if (@typeInfo(T) == .@"enum") v.raw() else v)),
        .uint => return number(dest, .uint, @as(u64, if (@typeInfo(T) == .@"enum") v.raw() else v)),
        .float => {
            dest[0] = @backingInt(Kind.float);
            std.mem.writeInt(u64, dest[1..9], @bitCast(@as(f64, @floatCast(v))), .little);
            return .{ .used = 9, .cut = false };
        },
        .bool => {
            dest[0] = @backingInt(Kind.bool);
            dest[1] = @intFromBool(v);
            return .{ .used = 2, .cut = false };
        },
        .null => {
            dest[0] = @backingInt(Kind.null);
            return .{ .used = 1, .cut = false };
        },
        .optional => {
            if (v) |inner| return putValue(dest, deref(inner), allot);
            dest[0] = @backingInt(Kind.null);
            return .{ .used = 1, .cut = false };
        },
        // An array's bytes are read where `v` holds them, for as long as this call lasts.
        .string => return text(dest, if (comptime @typeInfo(T) == .array) &v else v, allot),
        .tag => return text(dest, tagName(v), allot),
        .error_name => return text(dest, @errorName(v), allot),
        .wide => return printed(dest, "{d}", wideValue(v), allot),
        .formatted => return printed(dest, "{f}", v, allot),
        .instant => return printed(dest, "{f}", Rfc3339(T){ .at = v }, allot),
    }
}

fn number(dest: []u8, kind: Kind, v: anytype) Written {
    dest[0] = @backingInt(kind);
    std.mem.writeInt(@TypeOf(v), dest[1..9], v, .little);
    return .{ .used = 9, .cut = false };
}

/// A text's bytes, cut to `allot` at a character's start.
pub fn text(dest: []u8, bytes: []const u8, allot: usize) Written {
    const len = if (bytes.len <= allot) bytes.len else whole(bytes[0..allot]);
    dest[0] = @backingInt(Kind.text);
    std.mem.writeInt(u32, dest[1..5], @intCast(len), .little);
    dest[5] = @intFromBool(len < bytes.len);
    @memcpy(dest[text_header + 1 ..][0..len], bytes[0..len]);
    return .{ .used = 1 + text_header + len, .cut = len < bytes.len };
}

/// The length of `prefix` without a UTF-8 sequence its cut left incomplete at its end.
fn whole(prefix: []const u8) usize {
    var n = prefix.len;
    var back: usize = 0;
    while (n > 0 and back < 4) : (back += 1) {
        const b = prefix[n - 1];
        if (b & 0xc0 != 0x80) {
            // A lead byte: the sequence it starts, if a multi-byte one, must be whole.
            const want: usize = if (b < 0x80) 1 else if (b & 0xe0 == 0xc0) 2 else if (b & 0xf0 == 0xe0) 3 else if (b & 0xf8 == 0xf0) 4 else 1;
            return if (back + 1 >= want) prefix.len else n - 1;
        }
        n -= 1;
    }
    return prefix.len;
}

fn printed(dest: []u8, comptime format: []const u8, v: anytype, allot: usize) Written {
    dest[0] = @backingInt(Kind.text);
    var w: std.Io.Writer = .fixed(dest[1 + text_header ..][0..allot]);
    var cut = false;
    w.print(format, .{v}) catch {
        cut = true;
    };
    var len = w.end;
    if (cut) len = whole(dest[1 + text_header ..][0..len]);
    std.mem.writeInt(u32, dest[1..5], @intCast(len), .little);
    dest[5] = @intFromBool(cut);
    return .{ .used = 1 + text_header + len, .cut = cut };
}

/// A field as a sink reads it.
pub const Field = struct { name: []const u8, value: Value };

/// A field's value.
pub const Value = union(Kind) {
    int: i64,
    uint: u64,
    float: f64,
    bool: bool,
    text: Text,
    null,
};

/// A text value; `cut` when the record's limit cut it, or its `format` failed before its end.
pub const Text = struct { bytes: []const u8, cut: bool };

/// The fields of an encoded payload, in order.
pub const Iterator = struct {
    bytes: []const u8,
    left: u16,

    pub fn next(it: *Iterator) ?Field {
        if (it.left == 0) return null;
        it.left -= 1;
        const b = it.bytes;
        const address: usize = @intCast(std.mem.readInt(u64, b[0..8], .little));
        const len = std.mem.readInt(u16, b[8..10], .little);
        const name = @as([*]const u8, @ptrFromInt(address))[0..len];
        const kind: Kind = @fromBackingInt(@intCast(b[10]));
        const v = b[11..];
        var used: usize = 8;
        const value: Value = switch (kind) {
            .int => .{ .int = std.mem.readInt(i64, v[0..8], .little) },
            .uint => .{ .uint = std.mem.readInt(u64, v[0..8], .little) },
            .float => .{ .float = @bitCast(std.mem.readInt(u64, v[0..8], .little)) },
            .bool => blk: {
                used = 1;
                break :blk .{ .bool = v[0] != 0 };
            },
            .null => blk: {
                used = 0;
                break :blk .null;
            },
            .text => blk: {
                const n = std.mem.readInt(u32, v[0..4], .little);
                used = text_header + n;
                break :blk .{ .text = .{ .bytes = v[text_header..][0..n], .cut = v[4] != 0 } };
            },
        };
        it.bytes = b[name_bytes + used ..];
        return .{ .name = name, .value = value };
    }
};

const testing = std.testing;
const expect = @import("shakedown").expect;

fn roundTrip(fields: anytype, limit: usize, buffer: []u8) Iterator {
    const m = measure(fields);
    const size = m.size(limit);
    const r = put(buffer[0..size], fields, &m, limit);
    aegis.assert.invariant(r.used <= size, "put writes no more than measure gave");
    return .{ .bytes = buffer[0..r.used], .left = r.count };
}

test "every kind round trips" {
    const Colour = enum { red, green };
    const Took = aegis.units.Duration(.nanosecond, i64);
    var buffer: [1024]u8 = undefined;
    const name: []const u8 = "/index.html";
    const missing: ?u32 = null;
    var code: [40]u8 = undefined;
    for (&code, 'A'..) |*b, c| b.* = @intCast(c);
    var tag: ?[4]u8 = null;
    tag = code[0..4].*;
    var it = roundTrip(.{
        .status = 200,
        .delta = @as(i32, -7),
        .ratio = @as(f32, 0.5),
        .ok = true,
        .path = name,
        .literal = "lit",
        .colour = Colour.green,
        .failure = error.Refused,
        .missing = missing,
        .present = @as(?u8, 9),
        .took = Took.fromRaw(1_200_000),
        .wide = @as(u128, 1) << 100,
        .negative = -5,
        .code = code,
        .tag = tag,
    }, 1024, &buffer);
    try expect.equal(@as(u64, 200), it.next().?.value.uint);
    try expect.equal(@as(i64, -7), it.next().?.value.int);
    try expect.equal(@as(f64, 0.5), it.next().?.value.float);
    try expect.equal(true, it.next().?.value.bool);
    const path = it.next().?;
    try testing.expectEqualStrings("path", path.name);
    try testing.expectEqualStrings("/index.html", path.value.text.bytes);
    try testing.expectEqualStrings("lit", it.next().?.value.text.bytes);
    try testing.expectEqualStrings("green", it.next().?.value.text.bytes);
    try testing.expectEqualStrings("Refused", it.next().?.value.text.bytes);
    try expect.equal(Value.null, it.next().?.value);
    try expect.equal(@as(u64, 9), it.next().?.value.uint);
    try testing.expectEqualStrings("1ms200us", it.next().?.value.text.bytes);
    try testing.expectEqualStrings("1267650600228229401496703205376", it.next().?.value.text.bytes);
    try expect.equal(@as(i64, -5), it.next().?.value.int);
    // An array of bytes given by value, and an optional one.
    try testing.expectEqualStrings(&code, it.next().?.value.text.bytes);
    try testing.expectEqualStrings("ABCD", it.next().?.value.text.bytes);
    try expect.equal(@as(?Field, null), it.next());
}

test "texts past the limit are cut in order, at a character's start, and marked" {
    var buffer: [256]u8 = undefined;
    const fields = .{ .a = "0123456789", .b = "caf\u{e9}s", .c = "zz" };
    const m = measure(fields);
    // Room for the fixed bytes and 13 text bytes: a whole, then b cut inside its é.
    var it = roundTrip(fields, m.fixed + 14, &buffer);
    const a = it.next().?.value.text;
    try testing.expectEqualStrings("0123456789", a.bytes);
    try testing.expect(!a.cut);
    const b = it.next().?.value.text;
    try testing.expectEqualStrings("caf", b.bytes);
    try testing.expect(b.cut);
    const c = it.next().?.value.text;
    try testing.expectEqualStrings("", c.bytes);
    try testing.expect(c.cut);
}

test "a formatted value past the limit is cut and marked" {
    const Took = aegis.units.Duration(.nanosecond, i64);
    var buffer: [256]u8 = undefined;
    const fields = .{ .took = Took.fromRaw(1_200_000) };
    const m = measure(fields);
    var it = roundTrip(fields, m.fixed + 3, &buffer);
    const took = it.next().?.value.text;
    try testing.expectEqualStrings("1ms", took.bytes);
    try testing.expect(took.cut);
}

test "a format that fails leaves what it wrote, marked cut, and the fields after it" {
    const Failing = struct {
        pub fn format(_: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll("part");
            return error.WriteFailed;
        }
    };
    var buffer: [256]u8 = undefined;
    var it = roundTrip(.{ .value = Failing{}, .after = 1 }, 256, &buffer);
    const value = it.next().?.value.text;
    try testing.expectEqualStrings("part", value.bytes);
    try testing.expect(value.cut);
    try expect.equal(@as(u64, 1), it.next().?.value.uint);
}

test "fields that do not fit the limit are left out, and the rest marked cut" {
    var buffer: [256]u8 = undefined;
    const fields = .{ .a = @as(u64, 1), .b = "bb", .c = @as(u64, 3), .d = true };
    const m = measure(fields);
    try expect.equal(m.fixed, m.shares[0] + m.shares[1] + m.shares[2] + m.shares[3]);
    for (0..m.fixed + 3) |limit| {
        const size = m.size(limit);
        try testing.expect(size <= limit);
        const r = put(buffer[0..size], fields, &m, limit);
        try expect.equal(size, r.used);
        try expect.equal(limit < m.fixed + 2, r.cut);
        // The leading ones, each whole but for its text.
        var it: Iterator = .{ .bytes = buffer[0..r.used], .left = r.count };
        for (0..r.count) |i| try testing.expectEqualStrings(&.{"abcd"[i]}, it.next().?.name);
        try expect.equal(@as(?Field, null), it.next());
        try expect.equal(limit >= m.fixed, r.count == 4);
    }
    try expect.equal(@as(u16, 1), put(&buffer, fields, &m, m.shares[0] + m.shares[1] - 1).count);
}

test "parts are one encoding, a prefix kept whole or left out" {
    var before: [64]u8 = undefined;
    const bound = .{ .request = @as(u64, 7), .tenant = "acme" };
    const bm = measure(bound);
    const bp = put(&before, bound, &bm, before.len);
    const prefix: Prefix = .{ .bytes = before[0..bp.used], .count = bp.count };
    const own = .{ .status = @as(u64, 200) };
    var buffer: [256]u8 = undefined;
    const whole_ = join(join(prefix, .{ .n = true }), own);
    const m = measure(whole_);
    var it = roundTrip(whole_, 256, &buffer);
    for ([_][]const u8{ "request", "tenant", "n", "status" }) |name| try testing.expectEqualStrings(name, it.next().?.name);
    try expect.equal(@as(?Field, null), it.next());
    // One byte short of the last field, then of the prefix.
    try expect.equal(@as(u16, 3), put(&buffer, whole_, &m, m.fixed - 1).count);
    const none = put(&buffer, whole_, &m, prefix.bytes.len - 1);
    try expect.equal(@as(u16, 0), none.count);
    try testing.expect(none.cut);
}

test "an instant of the wall clock is written as RFC 3339" {
    var buffer: [256]u8 = undefined;
    const at = almanac.Timestamp.fromRaw(1_700_000_000_123_000_000);
    var it = roundTrip(.{ .at = at }, 256, &buffer);
    try testing.expectEqualStrings("2023-11-14T22:13:20.123Z", it.next().?.value.text.bytes);
}

/// A type of many: each points at two more, down to `last`, and at itself.
fn Branching(comptime at: usize, comptime last: usize) type {
    return if (at > last) u8 else struct { up: ?*const @This(), left: *const Branching(2 * at, last), right: *const Branching(2 * at + 1, last) };
}

test "a type that reaches hundreds of others, and itself, is looked through" {
    comptime refuseSecrets(Branching(1, 255), "fields");
}
