//! A writer to a disk that fills: it takes `room` bytes, then fails until it is given more.
const Disk = @This();
const std = @import("std");
const Io = std.Io;

room: usize,
taken: Io.Writer.Allocating,
writer: Io.Writer,

pub fn init(gpa: std.mem.Allocator, buffer: []u8, room: usize) Disk {
    return .{ .room = room, .taken = .init(gpa), .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
}

pub fn deinit(d: *Disk) void {
    d.taken.deinit();
}

fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    const d: *Disk = @fieldParentPtr("writer", w);
    if (w.end != 0) return w.consume(try d.take(w.buffered()));
    for (data[0 .. data.len - 1]) |bytes| if (bytes.len != 0) return d.take(bytes);
    return if (splat == 0) 0 else d.take(data[data.len - 1]);
}

/// Takes what there is room for, as a file's write does.
fn take(d: *Disk, bytes: []const u8) Io.Writer.Error!usize {
    if (bytes.len == 0) return 0;
    const n = @min(bytes.len, d.room);
    if (n == 0) return error.WriteFailed;
    try d.taken.writer.writeAll(bytes[0..n]);
    d.room -= n;
    return n;
}
