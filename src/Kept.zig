//! The records below the levels written, kept for an error: encoded as they are logged into a ring that writes over
//! its oldest, and taken out whole when they are asked for.
const Kept = @This();
const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const Level = @import("level.zig").Level;
const queue = @import("queue.zig");

/// Which records are kept, for what, and how many.
pub const Keep = struct {
    /// The lowest level kept, whatever a scope's level; one its compile-time floor leaves out is not there to keep.
    level: Level = .debug,
    /// A record at this level or above is written with the kept ones before it.
    on: Level = .err,
    /// The bytes they may take, the oldest given up for the newest: at least twice `Options.max_record`. As many
    /// again are taken, to write them from while others are kept.
    bytes: aegis.units.Bytes(u32) = .literal("256KiB"),
};

keep: Keep,
ring: aegis.BlockingGuarded(Ring),
/// The ring's other half: what was taken last, read under this lock.
taken: aegis.BlockingGuarded([]u8),

const Ring = struct {
    bytes: []u8,
    head: u64 = 0,
    tail: u64 = 0,
};

/// The records taken out, oldest first; there while `taken` is locked.
pub const Records = struct {
    bytes: []const u8,
    head: u64,
    tail: u64,

    /// The next one's encoding.
    pub fn next(records: *Records) ?[]const u8 {
        if (records.head == records.tail) return null;
        const r = queue.at(records.bytes, records.head);
        records.head = r.after;
        return r.record;
    }
};

/// Room for records of at most `longest` bytes.
pub fn init(gpa: std.mem.Allocator, keep: Keep, longest: usize) error{OutOfMemory}!Kept {
    const size = queue.capacity(keep.bytes.raw(), longest);
    const ring = try gpa.alloc(u8, size);
    errdefer gpa.free(ring);
    return .{ .keep = keep, .ring = .init(.{ .bytes = ring }), .taken = .init(try gpa.alloc(u8, size)) };
}

pub fn deinit(kept: *Kept, gpa: std.mem.Allocator) void {
    gpa.free(kept.ring.teardown().bytes);
    gpa.free(kept.taken.teardown().*);
    kept.* = undefined;
}

/// Keeps a record, over the oldest where there is no room beside them; whether a text of it was cut. A value's
/// `format` runs with the ring locked.
pub fn add(kept: *Kept, io: Io, encoded: anytype) bool {
    const len = encoded.len();
    var guard = kept.ring.acquireUncancelable(io);
    defer guard.deinit(io);
    const ring = guard.value();
    const place = while (true) {
        if (queue.place(ring.bytes.len, ring.head, ring.tail, len)) |p| break p;
        aegis.assert.invariant(ring.head != ring.tail, "blackbox: an empty ring has room for any record");
        ring.head = queue.at(ring.bytes, ring.head).after;
    };
    if (place.skipped) queue.markSkip(ring.bytes, ring.tail);
    const written = encoded.write(ring.bytes[place.offset..][0..len]);
    ring.tail = place.start + queue.aligned(written.used);
    return written.cut;
}

/// Takes every record out, into `half`, what `taken` guards.
pub fn take(kept: *Kept, io: Io, half: *[]u8) Records {
    var guard = kept.ring.acquireUncancelable(io);
    defer guard.deinit(io);
    const ring = guard.value();
    const full = ring.*;
    ring.* = .{ .bytes = half.* };
    half.* = full.bytes;
    return .{ .bytes = full.bytes, .head = full.head, .tail = full.tail };
}
