//! The newest records, held in memory for the thread that crashed to write (`Options.tail`).
//!
//! Every thread writes into one ring and none waits. A call reserves the next positions by one atomic add, claims
//! each of their granules, copies its record in and marks them done. Each granule has a stamp: whose position it
//! holds and whether that is still being written. So a reader, which may be a signal handler in the middle of a
//! call, knows a record half written, or written over while it was read, and leaves it out. A granule a stopped
//! thread claimed stays as it is, and the others write past it.
const Tail = @This();
const std = @import("std");
const aegis = @import("aegis");
const Level = @import("level.zig").Level;
const Record = @import("Record.zig");
const encode = @import("encode.zig");
const text = @import("sink/text.zig");

pub const Options = struct {
    /// The most bytes `Logger.tail` writes: at least 1 KiB. Four times as many are taken, at `init`.
    bytes: aegis.units.Bytes(u32) = .literal("16KiB"),
    /// The lowest level held, whatever a scope's or a sink's level. A record below the levels written is then
    /// encoded for the tail alone.
    level: Level = .debug,
};

/// The most bytes of a line, its newline included.
pub const line_bytes = 1024;

/// The most bytes a record takes here; a longer one is cut to them.
pub const longest = 9 * Granule.payload;

/// Where a test may look at a record half written (`aegis.points.yield`), as a handler in the middle of a call
/// does. Inert outside a test build.
pub const Point = enum {
    /// A call has claimed its granules and copied the first.
    half_written,
};

const GranuleTag = struct {};
/// A place in the ring, counted in granules and never turned back. The first lap is nobody's, so a stamp of zero is
/// a granule nothing was written to.
const Position = aegis.units.Count(GranuleTag, u64);

fn after(position: Position, granules: usize) Position {
    return position.add(.fromRaw(granules)) catch aegis.assert.never("blackbox: a tail's position is past 64 bits");
}

fn before(position: Position, granules: usize) Position {
    return position.sub(.fromRaw(granules)) catch aegis.assert.never("blackbox: a position before a tail's first");
}

/// Eight bytes of a record.
const Word = enum(u64) { _ };

/// Which position a granule holds, and what of it.
const Stamp = enum(u64) {
    _,

    const State = enum(u2) {
        /// A record's first granule, whole.
        first,
        /// One that goes on with the record before it, or that a call gave back.
        rest,
        /// Being written.
        writing,
    };

    fn of(position: Position, state: State) Stamp {
        return @fromBackingInt((position.raw() << 2) | @backingInt(state));
    }

    /// Whether a call may write `position` over it: it is whole, and older.
    fn free(stamp: Stamp, position: Position) bool {
        const raw = @backingInt(stamp);
        return raw & 3 != @backingInt(State.writing) and Position.fromRaw(raw >> 2).compare(position) == .lt;
    }
};

const Granule = struct {
    stamp: aegis.Atomic(Stamp) = .init(.of(.fromRaw(0), .first)),
    words: [15]aegis.Atomic(Word) = @splat(.init(@fromBackingInt(0))),

    /// What one holds of a record.
    const payload = 15 * @sizeOf(Word);

    /// How many a record of `len` bytes takes.
    fn countFor(len: usize) usize {
        return (len + payload - 1) / payload;
    }

    /// Writes up to `payload` bytes of a record. Each word is released, so a reader who sees one sees the granule
    /// claimed before it.
    fn store(granule: *Granule, from: []const u8) void {
        var i: usize = 0;
        while (i * @sizeOf(Word) < from.len) : (i += 1) {
            const part = from[i * @sizeOf(Word) ..];
            var bytes: [@sizeOf(Word)]u8 = @splat(0);
            const len = @min(part.len, bytes.len);
            @memcpy(bytes[0..len], part[0..len]);
            granule.words[i].store(@fromBackingInt(@as(u64, @bitCast(bytes))), .release);
        }
    }

    fn load(granule: *const Granule, to: *[payload]u8) void {
        for (&granule.words, 0..) |*word, i| {
            const bytes: [@sizeOf(Word)]u8 = @bitCast(@backingInt(word.load(.acquire)));
            to[i * @sizeOf(Word) ..][0..@sizeOf(Word)].* = bytes;
        }
    }
};

comptime {
    if (@sizeOf(Granule) != 128) @compileError("blackbox: a granule is two cache lines");
}

/// How often a call reserves anew where a granule is not to be had: enough to go past the longest record of a
/// stopped thread one granule at a time, and some of a second's.
const attempts = 16;

options: Options,
granules: []Granule,
/// The next position to reserve.
head: aegis.Atomic(Position),

pub fn init(gpa: std.mem.Allocator, options: Options) error{OutOfMemory}!Tail {
    aegis.assert.invariant(options.bytes.compare(.fromRaw(line_bytes)) != .lt, "blackbox: a tail is at least 1 KiB");
    const count = std.math.ceilPowerOfTwoAssert(u64, @as(u64, options.bytes.raw()) * 4 / @sizeOf(Granule));
    const granules = try gpa.alloc(Granule, std.math.cast(usize, count) orelse return error.OutOfMemory);
    @memset(granules, .{});
    return .{ .options = options, .granules = granules, .head = .init(.fromRaw(count)) };
}

pub fn deinit(tail: *Tail, gpa: std.mem.Allocator) void {
    gpa.free(tail.granules);
    tail.* = undefined;
}

fn at(tail: *const Tail, position: Position) *Granule {
    return &tail.granules[@intCast(position.raw() & (tail.granules.len - 1))];
}

/// Holds an encoded record of at most `longest` bytes, over the oldest; false where no attempt found room.
pub fn add(tail: *Tail, record: []const u8) bool {
    const count = Granule.countFor(record.len);
    for (0..attempts) |_| {
        const first = tail.head.fetchAddWrapping(.fromRaw(count), .monotonic);
        if (!tail.claim(first, count)) continue;
        for (0..count) |i| {
            const from = record[i * Granule.payload ..];
            tail.at(after(first, i)).store(from[0..@min(from.len, Granule.payload)]);
            if (i == 0) aegis.points.yield(Point.half_written);
        }
        for (0..count) |i| {
            const position = after(first, i);
            tail.at(position).stamp.store(.of(position, if (i == 0) .first else .rest), .release);
        }
        return true;
    }
    return false;
}

/// Claims the granules of `count` positions from `first`, or none: one may still be another call's, a lap behind,
/// or a later one's, a lap ahead.
fn claim(tail: *Tail, first: Position, count: usize) bool {
    for (0..count) |i| {
        const position = after(first, i);
        const granule = tail.at(position);
        const was = granule.stamp.load(.monotonic);
        if (was.free(position) and granule.stamp.cmpxchgStrong(was, .of(position, .writing), .acquire, .monotonic) == null) continue;
        for (0..i) |claimed| tail.at(after(first, claimed)).stamp.store(.of(after(first, claimed), .rest), .release);
        return false;
    }
    return true;
}

/// The record that begins at `position`, copied into `to`; null where none does, or it is not whole.
fn copy(tail: *const Tail, position: Position, to: *[longest]u8) ?[]const u8 {
    if (tail.at(position).stamp.load(.acquire) != Stamp.of(position, .first)) return null;
    tail.at(position).load(to[0..Granule.payload]);
    const len = Record.lengthOf(to);
    // What was read may be two records' parts, so the length is not trusted before the stamps are seen again.
    if (len < Record.header_bytes or len > longest) return null;
    const count = Granule.countFor(len);
    for (1..count) |i| {
        const next = after(position, i);
        if (tail.at(next).stamp.load(.acquire) != Stamp.of(next, .rest)) return null;
        tail.at(next).load(to[i * Granule.payload ..][0..Granule.payload]);
    }
    for (0..count) |i| {
        const again = after(position, i);
        if (tail.at(again).stamp.load(.monotonic) != Stamp.of(again, if (i == 0) .first else .rest)) return null;
    }
    return to[0..len];
}

/// The newest records as lines, the oldest of them first: as many as fit in `Options.bytes`.
pub fn write(tail: *const Tail, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const end = tail.head.load(.acquire);
    const oldest = before(end, tail.granules.len);
    var line: [line_bytes]u8 = undefined;
    var room = tail.options.bytes;
    var from = end;
    while (from.compare(oldest) == .gt) {
        const position = before(from, 1);
        if (tail.lineAt(position, &line)) |found| room = less(room, found) orelse break;
        from = position;
    }
    // The ring may have moved on since: what is gone is left out, and what was only now finished may not fit.
    room = tail.options.bytes;
    while (from.compare(end) == .lt) : (from = after(from, 1)) {
        const written = tail.lineAt(from, &line) orelse continue;
        room = less(room, written) orelse break;
        try w.writeAll(written);
    }
}

/// What is left of `room` after `line`; null where it does not fit.
fn less(room: aegis.units.Bytes(u32), line: []const u8) ?aegis.units.Bytes(u32) {
    return room.sub(.fromRaw(@intCast(line.len))) catch |err| switch (err) {
        error.Overflow, error.Underflow => null,
    };
}

/// The record that begins at `position` as a line, cut at `line_bytes`.
fn lineAt(tail: *const Tail, position: Position, line: *[line_bytes]u8) ?[]const u8 {
    var bytes: [longest]u8 = undefined;
    const record = Record.read(tail.copy(position, &bytes) orelse return null);
    const mark = "…\n";
    var w: std.Io.Writer = .fixed(line);
    text.render(&w, &record, .{}) catch |err| switch (err) {
        error.WriteFailed => {
            const end = encode.whole(w.buffered()[0..@min(w.end, line.len - mark.len)]);
            line[end..][0..mark.len].* = mark.*;
            return line[0 .. end + mark.len];
        },
    };
    return w.buffered();
}
