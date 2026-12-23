//! Whole lines through a writer that fails: none is left in part in its buffer, and one that broke off
//! on its way out is ended before the next.
const std = @import("std");
const testing = std.testing;
const expect = @import("shakedown").expect;
const blackbox = @import("../blackbox.zig");
const Disk = @import("Disk.zig");

/// A line of `n` bytes in two pieces, and its line break.
const Row = struct {
    byte: u8,
    n: usize,

    pub fn writeTo(row: Row, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.splatByteAll(row.byte, row.n / 2);
        try w.splatByteAll(row.byte, row.n - row.n / 2);
        try w.writeByte('\n');
    }
};

test "lines: a line that does not go out leaves none of itself in the buffer" {
    var buffer: [16]u8 = undefined;
    var disk: Disk = .init(testing.allocator, &buffer, 0);
    defer disk.deinit();
    var lines: blackbox.Lines = .{};
    try lines.write(&disk.writer, Row{ .byte = 'a', .n = 9 });
    // Beside the first there is room for a part of it, and nowhere to hand the first on to.
    try expect.failure(error.WriteFailed, lines.write(&disk.writer, Row{ .byte = 'b', .n = 9 }));
    try testing.expectEqualStrings("aaaaaaaaa\n", disk.writer.buffered());
    disk.room = 100;
    try lines.write(&disk.writer, Row{ .byte = 'c', .n = 9 });
    // The buffer was emptied for it: one line each time it is handed on.
    try testing.expectEqualStrings("aaaaaaaaa\n", disk.taken.written());
    try disk.writer.flush();
    try testing.expectEqualStrings("aaaaaaaaa\nccccccccc\n", disk.taken.written());
}

test "lines: one longer than the buffer that breaks off is ended before the next" {
    var buffer: [4]u8 = undefined;
    var disk: Disk = .init(testing.allocator, &buffer, 7);
    defer disk.deinit();
    var lines: blackbox.Lines = .{};
    try expect.failure(error.WriteFailed, lines.write(&disk.writer, Row{ .byte = 'a', .n = 20 }));
    try testing.expect(lines.torn);
    disk.room = 100;
    try lines.write(&disk.writer, Row{ .byte = 'b', .n = 20 });
    try disk.writer.flush();
    var it = std.mem.splitScalar(u8, disk.taken.written(), '\n');
    try expect.equal(@as(?usize, null), std.mem.findNone(u8, it.next().?, "a"));
    try testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbb", it.next().?);
    try testing.expectEqualStrings("", it.next().?);
    try testing.expect(it.next() == null);
}

test "lines: one of which nothing was taken leaves no empty line" {
    var disk: Disk = .init(testing.allocator, &.{}, 0);
    defer disk.deinit();
    var lines: blackbox.Lines = .{};
    try expect.failure(error.WriteFailed, lines.write(&disk.writer, Row{ .byte = 'a', .n = 2 }));
    disk.room = 100;
    try lines.write(&disk.writer, Row{ .byte = 'b', .n = 2 });
    try testing.expectEqualStrings("bb\n", disk.taken.written());
}

test "text sink: records on a disk that fills are whole lines once there is room again" {
    const io = testing.io;
    var buffer: [300]u8 = undefined;
    var disk: Disk = .init(testing.allocator, &buffer, 0);
    defer disk.deinit();
    var sink: blackbox.TextSink = .init(&disk.writer, .{});
    var logger: blackbox.Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.app);
    for (0..20) |n| log.info(io, "full", .{ .n = n });
    disk.room = 10_000;
    log.info(io, "after", .{ .ok = true });
    var it = std.mem.splitScalar(u8, disk.taken.written(), '\n');
    var n: usize = 0;
    while (it.next()) |line| : (n += 1) {
        try expect.equal(@as(usize, 1), std.mem.count(u8, line, " INFO  app: "));
        // Its time from the first byte on, with nothing of another's before it.
        try expect.equal(@as(u8, '-'), line[4]);
        try expect.equal(@as(usize, 2), std.mem.count(u8, line[0..std.mem.find(u8, line, " INFO ").?], "-"));
        if (std.mem.endsWith(u8, line, " app: after ok=true")) break;
    }
    // Those the buffer held, then the one after.
    try testing.expect(n > 0);
    try testing.expectEqualStrings("", it.rest());
}
