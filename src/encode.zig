//! The field encoder: the fields of a call, an anonymous struct, as a compact binary form copied
//! into a record. Each field is its name (the address and length of the name the compiler made),
//! a kind and its value; strings and `format` output are copied in, since what they borrow may not
//! outlive the call. Encoding takes two passes over the values: `measure` finds each text's full
//! length, `put` writes them, cutting texts in order once a record's limit is reached and leaving
//! out the fields that no longer fit even so, so a record's size is known before it is written into
//! a queue and is never past the limit.
//!
//! A struct or a tagged union with no `format` is an object, whose members are fields as a call's are; a tuple,
//! an array or a slice is a list. Either is written as a text is, its length and its cut mark before its bytes,
//! so what holds for a text's length holds for its. What does not fit is left out from the first member that
//! does not.
//!
//! A call's fields may come in parts: those bound to its logger, or a span's, encoded already, then its own.
//! They are one encoding, measured and cut together.
//!
//! A secret is refused at compile time: aegis's `Secret(T)`, `SecretBytes`, and any type holding
//! one, named by the field's path.
const std = @import("std");
const aegis = @import("aegis");
const almanac = @import("almanac");
const Stack = @import("Stack.zig");

/// A value's kind in the encoded form.
pub const Kind = enum(u8) { int, uint, float, bool, text, null, object, list, stack };

/// Name address, name length, kind.
pub const name_bytes = 8 + 2 + 1;
/// A text's length and its cut mark, before its bytes; an object's and a list's too.
pub const text_header = 4 + 1;
/// A return address in a stack trace.
const frame_bytes = 8;
/// How deep objects and lists go: one inside this many others is written empty, marked cut. A type that points
/// at itself has no depth of its own.
pub const max_depth = 16;

/// What a value is written as.
const Form = enum { int, uint, float, bool, string, formatted, tag, error_name, instant, wide, null, optional, object, list, stack };

fn formOf(comptime T: type) Form {
    if (T == Stack) return .stack;
    return switch (@typeInfo(T)) {
        .bool => .bool,
        .comptime_int => .wide,
        .int => |info| if (info.bits > 64) .wide else if (info.signedness == .signed) .int else .uint,
        .comptime_float, .float => .float,
        .null, .void => .null,
        .optional => .optional,
        .error_set => .error_name,
        .@"enum" => if (@hasDecl(T, "aegis_scalar")) aegisForm(T) else if (@hasDecl(T, "format")) .formatted else .tag,
        .@"struct" => |info| if (@hasDecl(T, "format")) .formatted else if (info.is_tuple) .list else .object,
        .@"union" => |info| if (@hasDecl(T, "format")) .formatted else if (info.tag_type != null) .object else @compileError(unsupported(T)),
        .@"opaque" => if (@hasDecl(T, "format")) .formatted else @compileError(unsupported(T)),
        .pointer => |info| switch (info.size) {
            .slice => if (info.child == u8) .string else .list,
            .one => switch (@typeInfo(info.child)) {
                .array => |array| if (array.child == u8) .string else .list,
                else => formOf(info.child),
            },
            else => @compileError(unsupported(T)),
        },
        .array => |info| if (info.child == u8) .string else .list,
        else => @compileError(unsupported(T)),
    };
}

fn unsupported(comptime T: type) []const u8 {
    return "blackbox: a field of type " ++ @typeName(T) ++ " is not a scalar, a string, an enum, an error, a type with format, or a struct, a tagged union, a list or an optional of those";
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

        /// Private: what `isJoined` knows this type by. `@hasDecl` finds a public declaration alone.
        pub const blackbox_joined = true;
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

/// The bytes each field of `fields` takes, its texts in full. An object or a list longer than `limit`, the
/// most the record may take, is measured only until it is past it.
pub fn measure(fields: anytype, limit: usize) Measure(@TypeOf(fields)) {
    var m: Measure(@TypeOf(fields)) = .{};
    measurePart(&m, 0, fields, limit);
    return m;
}

/// Measures one part, whose places in `m` start at `start`.
fn measurePart(m: anytype, comptime start: usize, part: anytype, limit: usize) void {
    const Part = @TypeOf(part);
    if (comptime Part == Prefix) {
        m.shares[start] = part.bytes.len;
        m.fixed += part.bytes.len;
    } else if (comptime isJoined(Part)) {
        measurePart(m, start, part.first, limit);
        measurePart(m, comptime start + places(@FieldType(Part, "first")), part.second, limit);
    } else {
        comptime refuseSecrets(Part, "fields");
        inline for (@typeInfo(Part).@"struct".field_names, start..) |name, i| {
            const v = normal(@field(part, name));
            m.shares[i] = name_bytes + switch (valueBytes(v, 0, limit)) {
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

/// A value's bytes past its kind, `depth` objects and lists deep. One of those is measured until past `most`.
fn valueBytes(v: anytype, depth: u8, most: usize) Bytes {
    const T = @TypeOf(v);
    return switch (comptime formOf(T)) {
        .int, .uint, .float => .{ .fixed = 8 },
        .bool => .{ .fixed = 1 },
        .null => .{ .fixed = 0 },
        .optional => if (v) |inner| valueBytes(deref(inner), depth, most) else .{ .fixed = 0 },
        .string => .{ .text = v.len },
        .stack => .{ .text = v.addresses.len *| frame_bytes },
        .tag => .{ .text = tagName(v).len },
        .error_name => .{ .text = @errorName(v).len },
        .wide => .{ .text = counted("{d}", wideValue(v)) },
        .formatted => .{ .text = counted("{f}", v) },
        .instant => .{ .text = counted("{f}", Rfc3339(T){ .at = v }) },
        .object, .list => blk: {
            var measuring: Measuring = .{ .depth = depth + 1, .most = most };
            if (depth < max_depth) members(v, &measuring);
            break :blk .{ .text = measuring.total };
        },
    };
}

/// Gives each member of an object, with its name, or of a list, to `to.member`, until it returns false.
fn members(v: anytype, to: anytype) void {
    switch (@typeInfo(@TypeOf(v))) {
        .@"struct" => |info| inline for (info.field_names) |name| {
            if (!to.member(if (info.is_tuple) null else name, normal(@field(v, name)))) return;
        },
        .@"union" => switch (v) {
            inline else => |payload, tag| _ = to.member(@tagName(tag), normal(payload)),
        },
        else => for (v) |item| {
            if (!to.member(null, normal(item))) return;
        },
    }
}

/// Adds up the bytes of an object's or a list's members.
const Measuring = struct {
    total: usize = 0,
    most: usize,
    depth: u8,

    fn member(m: *Measuring, comptime name: ?[]const u8, v: anytype) bool {
        const head: usize = if (name != null) name_bytes else 1;
        m.total +|= head + switch (valueBytes(v, m.depth, m.most - m.total)) {
            .fixed => |n| n,
            .text => |n| text_header +| n,
        };
        return m.total <= m.most;
    }
};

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
    d.writer.print(format, .{v}) catch |err| switch (err) {
        // The writer never fails: the value's own `format` did, and `printed` meets that too and marks the text cut.
        error.WriteFailed => return @intCast(d.fullCount()),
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
    return putMember(dest, name, v, allot, 0);
}

/// A field, `depth` objects and lists deep.
fn putMember(dest: []u8, comptime name: []const u8, v: anytype, allot: usize, depth: u8) Written {
    std.mem.writeInt(u64, dest[0..8], @intFromPtr(name.ptr), .little);
    std.mem.writeInt(u16, dest[8..10], @intCast(name.len), .little);
    const r = putValue(dest[name_bytes - 1 ..], v, allot, depth);
    return .{ .used = name_bytes - 1 + r.used, .cut = r.cut };
}

fn putValue(dest: []u8, v: anytype, allot: usize, depth: u8) Written {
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
            if (v) |inner| return putValue(dest, deref(inner), allot, depth);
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
        .stack => return putStack(dest, v, allot),
        .object => return putNested(dest, .object, v, allot, depth),
        .list => return putNested(dest, .list, v, allot, depth),
    }
}

/// An object or a list in at most `allot` bytes: its members up to the first that does not fit.
fn putNested(dest: []u8, kind: Kind, v: anytype, allot: usize, depth: u8) Written {
    var filling: Filling = .{ .dest = dest[1 + text_header ..][0..allot], .depth = depth + 1 };
    if (depth < max_depth) members(v, &filling) else filling.short = true;
    dest[0] = @backingInt(kind);
    std.mem.writeInt(u32, dest[1..5], @intCast(filling.at), .little);
    dest[5] = @intFromBool(filling.short);
    return .{ .used = 1 + text_header + filling.at, .cut = filling.short or filling.cut };
}

/// Writes an object's or a list's members into its bytes.
const Filling = struct {
    dest: []u8,
    at: usize = 0,
    depth: u8,
    /// Whether a member was left out.
    short: bool = false,
    /// Whether one written was cut.
    cut: bool = false,

    fn member(f: *Filling, comptime name: ?[]const u8, v: anytype) bool {
        const share = (if (name != null) name_bytes else 1) + fixedBytes(v);
        const dest = f.dest[f.at..];
        if (share > dest.len) {
            f.short = true;
            return false;
        }
        const r = if (name) |n| putMember(dest, n, v, dest.len - share, f.depth) else putValue(dest, v, dest.len - share, f.depth);
        f.at += r.used;
        f.cut = f.cut or r.cut;
        return true;
    }
};

/// A value's bytes past its kind with its text cut to nothing.
fn fixedBytes(v: anytype) usize {
    return switch (comptime formOf(@TypeOf(v))) {
        .int, .uint, .float => 8,
        .bool => 1,
        .null => 0,
        .optional => if (v) |inner| fixedBytes(deref(inner)) else 0,
        .string, .tag, .error_name, .wide, .formatted, .instant, .object, .list, .stack => text_header,
    };
}

/// A stack trace's addresses, as many as `allot` bytes hold.
fn putStack(dest: []u8, stack: Stack, allot: usize) Written {
    const kept = @min(stack.addresses.len, allot / frame_bytes);
    const short = kept < stack.addresses.len;
    dest[0] = @backingInt(Kind.stack);
    std.mem.writeInt(u32, dest[1..5], @intCast(kept * frame_bytes), .little);
    dest[5] = @intFromBool(short or stack.cut);
    for (stack.addresses[0..kept], 0..) |address, i| {
        std.mem.writeInt(u64, dest[1 + text_header + (i * frame_bytes) ..][0..frame_bytes], address, .little);
    }
    return .{ .used = 1 + text_header + (kept * frame_bytes), .cut = short };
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
pub fn whole(prefix: []const u8) usize {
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
    object: Object,
    list: List,
    stack: Frames,
};

/// A text value; `cut` when the record's limit cut it, or its `format` failed before its end.
pub const Text = struct { bytes: []const u8, cut: bool };

/// An object: a struct's fields, or a tagged union's one. `cut` when the record's limit left out members at
/// its end, or it was past `max_depth`.
pub const Object = struct {
    /// Private: the members' encoding.
    bytes: []const u8,
    cut: bool,

    /// Its members in their order.
    pub fn fields(object: Object) Iterator {
        return .{ .bytes = object.bytes, .left = std.math.maxInt(usize) };
    }
};

/// A list: a tuple's, an array's or a slice's items. `cut` as an object's.
pub const List = struct {
    /// Private: the items' encoding.
    bytes: []const u8,
    cut: bool,

    /// Its items in their order.
    pub fn items(list: List) Items {
        return .{ .bytes = list.bytes };
    }

    /// The items not given yet.
    pub const Items = struct {
        /// Private: their encoding.
        bytes: []const u8,

        pub fn next(it: *Items) ?Value {
            if (it.bytes.len == 0) return null;
            const r = Read.of(it.bytes);
            it.bytes = it.bytes[r.used..];
            return r.value;
        }
    };
};

/// A stack trace's return addresses (`Stack`). `cut` when there were more, before the record's limit or past it.
pub const Frames = struct {
    /// Private: the addresses' encoding.
    bytes: []const u8,
    cut: bool,

    /// The next address, taken off.
    pub fn next(frames: *Frames) ?u64 {
        if (frames.bytes.len == 0) return null;
        const address = std.mem.readInt(u64, frames.bytes[0..frame_bytes], .little);
        frames.bytes = frames.bytes[frame_bytes..];
        return address;
    }
};

/// The fields of an encoded payload, in order.
pub const Iterator = struct {
    bytes: []const u8,
    /// How many at most; an object's end with its bytes.
    left: usize,

    pub fn next(it: *Iterator) ?Field {
        if (it.left == 0 or it.bytes.len == 0) return null;
        it.left -= 1;
        const b = it.bytes;
        const address: usize = @intCast(std.mem.readInt(u64, b[0..8], .little));
        const len = std.mem.readInt(u16, b[8..10], .little);
        const name = @as([*]const u8, @ptrFromInt(address))[0..len];
        const r = Read.of(b[name_bytes - 1 ..]);
        it.bytes = b[name_bytes - 1 + r.used ..];
        return .{ .name = name, .value = r.value };
    }
};

/// A value read from its encoding, and the bytes that took.
const Read = struct {
    value: Value,
    used: usize,

    /// The value at the start of `b`, its kind first.
    fn of(b: []const u8) Read {
        const kind: Kind = @fromBackingInt(@intCast(b[0]));
        const v = b[1..];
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
            .text, .object, .list, .stack => blk: {
                const n = std.mem.readInt(u32, v[0..4], .little);
                used = text_header + n;
                const bytes = v[text_header..][0..n];
                const cut = v[4] != 0;
                break :blk switch (kind) {
                    .text => .{ .text = .{ .bytes = bytes, .cut = cut } },
                    .object => .{ .object = .{ .bytes = bytes, .cut = cut } },
                    .list => .{ .list = .{ .bytes = bytes, .cut = cut } },
                    .stack => .{ .stack = .{ .bytes = bytes, .cut = cut } },
                    else => aegis.assert.never("blackbox: the kinds are those above"),
                };
            },
        };
        return .{ .value = value, .used = 1 + used };
    }
};

const testing = std.testing;
const expect = @import("shakedown").expect;

fn roundTrip(fields: anytype, limit: usize, buffer: []u8) Iterator {
    const m = measure(fields, limit);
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

test "a stack trace is its addresses, as many as fit" {
    var buffer: [256]u8 = undefined;
    const addresses = [_]usize{ 0x1000, 0x2000, 0x3000 };
    const none: ?Stack = null;
    const fields = .{ .stack = Stack{ .addresses = &addresses }, .none = none, .n = 1 };
    var whole_ = roundTrip(fields, 256, &buffer);
    var frames = whole_.next().?.value.stack;
    try expect.equal(false, frames.cut);
    for (addresses) |address| try expect.equal(@as(?u64, address), frames.next());
    try expect.equal(@as(?u64, null), frames.next());
    try expect.equal(Value.null, whole_.next().?.value);
    // Room for two addresses and a half: two, marked, and the fields after them.
    const m = measure(fields, 256);
    var short = roundTrip(fields, m.fixed + (2 * frame_bytes) + 4, &buffer);
    var some = short.next().?.value.stack;
    try expect.equal(true, some.cut);
    try expect.equal(@as(?u64, 0x1000), some.next());
    try expect.equal(@as(?u64, 0x2000), some.next());
    try expect.equal(@as(?u64, null), some.next());
    try expect.equal(Value.null, short.next().?.value);
    try expect.equal(@as(u64, 1), short.next().?.value.uint);
}

test "texts past the limit are cut in order, at a character's start, and marked" {
    var buffer: [256]u8 = undefined;
    const fields = .{ .a = "0123456789", .b = "caf\u{e9}s", .c = "zz" };
    const m = measure(fields, 512);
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
    const m = measure(fields, 512);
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
    const m = measure(fields, 512);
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
    const bm = measure(bound, before.len);
    const bp = put(&before, bound, &bm, before.len);
    const prefix: Prefix = .{ .bytes = before[0..bp.used], .count = bp.count };
    const own = .{ .status = @as(u64, 200) };
    var buffer: [256]u8 = undefined;
    const whole_ = join(join(prefix, .{ .n = true }), own);
    const m = measure(whole_, 512);
    var it = roundTrip(whole_, 256, &buffer);
    for ([_][]const u8{ "request", "tenant", "n", "status" }) |name| try testing.expectEqualStrings(name, it.next().?.name);
    try expect.equal(@as(?Field, null), it.next());
    // One byte short of the last field, then of the prefix.
    try expect.equal(@as(u16, 3), put(&buffer, whole_, &m, m.fixed - 1).count);
    const none = put(&buffer, whole_, &m, prefix.bytes.len - 1);
    try expect.equal(@as(u16, 0), none.count);
    try testing.expect(none.cut);
}

test "structs, unions and lists are nested values" {
    const Peer = union(enum) { local, remote: struct { host: []const u8, port: u16 } };
    const At = struct { peer: Peer, tags: []const []const u8, maybe: ?*const [2]i8, pair: struct { bool, f32 } };
    const at: At = .{
        .peer = .{ .remote = .{ .host = "a.example", .port = 443 } },
        .tags = &.{ "x", "" },
        .maybe = &.{ -1, 2 },
        .pair = .{ true, 0.5 },
    };
    var buffer: [512]u8 = undefined;
    var it = roundTrip(.{ .at = at, .none = struct {}{}, .after = 1 }, 512, &buffer);
    var members_ = it.next().?.value.object.fields();
    const peer = members_.next().?;
    try testing.expectEqualStrings("peer", peer.name);
    var one = peer.value.object.fields();
    const remote = one.next().?;
    try testing.expectEqualStrings("remote", remote.name);
    try expect.equal(@as(?Field, null), one.next());
    var host = remote.value.object.fields();
    try testing.expectEqualStrings("a.example", host.next().?.value.text.bytes);
    try expect.equal(@as(u64, 443), host.next().?.value.uint);
    var tags = members_.next().?.value.list.items();
    try testing.expectEqualStrings("x", tags.next().?.text.bytes);
    try testing.expectEqualStrings("", tags.next().?.text.bytes);
    try expect.equal(@as(?Value, null), tags.next());
    var maybe = members_.next().?.value.list.items();
    try expect.equal(@as(i64, -1), maybe.next().?.int);
    var pair = members_.next().?.value.list.items();
    try expect.equal(true, pair.next().?.bool);
    try expect.equal(@as(f64, 0.5), pair.next().?.float);
    const none = it.next().?.value.object;
    try testing.expect(!none.cut);
    try expect.equal(@as(usize, 0), none.bytes.len);
    try expect.equal(@as(u64, 1), it.next().?.value.uint);
}

test "a nested value past any limit keeps its first members whole, and is marked" {
    var buffer: [512]u8 = undefined;
    const items: [6]u64 = .{ 0, 1, 2, 3, 4, 5 };
    const fields = .{ .o = .{ .name = "abcdef", .items = @as([]const u64, &items), .last = true } };
    const full = measure(fields, 512);
    try expect.equal(put(&buffer, fields, &full, 512).used, full.fixed + full.texts[0]);
    for (0..full.fixed + full.texts[0] + 1) |limit| {
        const m = measure(fields, limit);
        const size = m.size(limit);
        try testing.expect(size <= limit);
        const r = put(buffer[0..size], fields, &m, limit);
        try testing.expect(r.used <= size);
        try expect.equal(limit < full.fixed + full.texts[0], r.cut);
        var it: Iterator = .{ .bytes = buffer[0..r.used], .left = r.count };
        const o = (it.next() orelse continue).value.object;
        var inside = o.fields();
        var seen: usize = 0;
        while (inside.next()) |field| : (seen += 1) switch (field.value) {
            .text => |t| try testing.expect(std.mem.startsWith(u8, "abcdef", t.bytes) and t.cut == (t.bytes.len < 6)),
            .list => |l| {
                var list = l.items();
                var n: u64 = 0;
                while (list.next()) |item| : (n += 1) try expect.equal(n, item.uint);
                try expect.equal(n < 6, l.cut);
            },
            .bool => |b| try testing.expect(b),
            else => return error.TestUnexpectedResult,
        };
        try expect.equal(seen < 3, o.cut);
    }
}

test "a value that holds itself ends at the greatest depth" {
    const Node = struct { up: ?*const @This(), n: u8 };
    var node: Node = .{ .up = null, .n = 1 };
    node.up = &node;
    var buffer: [4096]u8 = undefined;
    var it = roundTrip(.{ .node = &node }, buffer.len, &buffer);
    var depth: usize = 0;
    var at = it.next().?.value.object;
    while (!at.cut) : (depth += 1) {
        var inside = at.fields();
        at = inside.next().?.value.object;
    }
    try expect.equal(@as(usize, max_depth), depth);
    try expect.equal(@as(usize, 0), at.bytes.len);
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
