//! The byte rings records are queued in: the shared queue's, behind its lock, and each producer's,
//! which one task writes and the drain reads with no lock. A position counts every byte ever
//! written (it never wraps in practice: 2^64 bytes); its offset in the ring is the position modulo
//! the capacity. A record is whole at one offset, 8-byte aligned: one that would run past the end
//! of the ring leaves a zero length word there, and the reader skips to the ring's start.
const std = @import("std");
const expect = @import("shakedown").expect;
const Record = @import("Record.zig");

pub const alignment = 8;

/// A record's bytes in a ring, rounded up to the alignment.
pub fn aligned(len: usize) usize {
    return std.mem.alignForward(usize, len, alignment);
}

/// The bytes of a ring asked to be `asked` long, for records of at most `longest`. Twice the longest
/// at least: an empty ring then has room for any record wherever its end falls, since what is
/// skipped before the end is shorter than the record that did not fit there.
pub fn capacity(asked: usize, longest: usize) usize {
    return @max(aligned(asked), 2 * aligned(longest));
}

/// Where a record goes: from `start` (after a skip from `tail` when the end of the ring is too
/// short) to `end`.
pub const Place = struct {
    start: u64,
    end: u64,
    /// The offset of `start`.
    offset: usize,
    /// Whether the ring's end was skipped, leaving a zero length word at the tail's offset.
    skipped: bool,
};

/// Where a record of `len` bytes goes in a ring of `size` bytes read up to `head` and written up to
/// `tail`; null when it does not fit now.
pub fn place(size: usize, head: u64, tail: u64, len: usize) ?Place {
    const need = aligned(len);
    if (need > size) return null;
    const offset: usize = @intCast(tail % size);
    const skip: usize = if (size - offset >= need) 0 else size - offset;
    const start = tail + skip;
    const end = start + need;
    if (end - head > size) return null;
    return .{ .start = start, .end = end, .offset = if (skip == 0) offset else 0, .skipped = skip != 0 };
}

/// Marks the end of the ring as skipped at `tail`.
pub fn markSkip(bytes: []u8, tail: u64) void {
    const offset: usize = @intCast(tail % bytes.len);
    std.mem.writeInt(u32, bytes[offset..][0..4], 0, .little);
}

/// The record at `head`, and the position after it; `head` must be short of the tail.
pub fn at(bytes: []const u8, head: u64) struct { record: []const u8, after: u64 } {
    var pos = head;
    var offset: usize = @intCast(pos % bytes.len);
    if (std.mem.readInt(u32, bytes[offset..][0..4], .little) == 0) {
        pos += bytes.len - offset;
        offset = 0;
    }
    const len = Record.lengthOf(bytes[offset..]);
    return .{ .record = bytes[offset..][0..len], .after = pos + aligned(len) };
}

test "records stay whole across the ring's end" {
    var ring: [64]u8 = undefined;
    var head: u64 = 0;
    var tail: u64 = 0;
    // 24-byte records: the third does not fit before the end and starts at the ring's start.
    var written: usize = 0;
    var read: usize = 0;
    for (0..10) |round| {
        while (place(ring.len, head, tail, 20)) |p| {
            if (p.skipped) markSkip(&ring, tail);
            std.mem.writeInt(u32, ring[p.offset..][0..4], 20, .little);
            ring[p.offset + 4] = @truncate(written);
            tail = p.end;
            written += 1;
        }
        _ = round;
        const r = at(&ring, head);
        try expect.equal(@as(usize, 20), r.record.len);
        try expect.equal(@as(u8, @truncate(read)), r.record[4]);
        head = r.after;
        read += 1;
    }
    try std.testing.expect(written > 10);
}

test "an empty ring takes a record of any length up to the longest, wherever its end falls" {
    for ([_]usize{ 24, 48, 61, 64 }) |longest| {
        const size = capacity(0, longest);
        var at_offset: u64 = 0;
        while (at_offset < size) : (at_offset += alignment) {
            for (1..longest + 1) |len| try std.testing.expect(place(size, at_offset, at_offset, len) != null);
        }
    }
    // A ring asked to be longer is as long as asked, to the alignment.
    try expect.equal(@as(usize, 1000), capacity(995, 64));
}

test "a record longer than the ring never fits" {
    try expect.equal(@as(?Place, null), place(64, 0, 0, 65));
}
