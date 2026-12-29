//! A file that rotates: every record whole, once and in order over the files, at a size and at a period, after a
//! program that ended in the middle, beside another program, and where the change is refused; and only files the
//! sink named are deleted.
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const blackbox = @import("../blackbox.zig");
const input = @import("../sink/input.zig");
const TextSink = blackbox.TextSink;
const Logger = blackbox.Logger;

const path = "app.log";

/// The path's old files, by number, and then the path itself: what they hold, one after the other.
fn everything(dir: Io.Dir) !struct { text: []u8, old: usize } {
    const io = testing.io;
    const gpa = testing.allocator;
    var numbers: std.ArrayList(u64) = .empty;
    defer numbers.deinit(gpa);
    var it = dir.iterate();
    while (try it.next(io)) |entry| if (input.numberOf(entry.name, path)) |n| try numbers.append(gpa, n);
    std.mem.sort(u64, numbers.items, {}, std.sort.asc(u64));
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (numbers.items) |n| {
        var name: [32]u8 = undefined;
        const text = try dir.readFileAlloc(io, try std.mem.print(&name, path ++ ".{d:0>10}", .{n}), gpa, .limited(1 << 20));
        defer gpa.free(text);
        // Every old file ends with a line.
        try testing.expect(std.mem.endsWith(u8, text, "\n"));
        try out.writer.writeAll(text);
    }
    const text = try dir.readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(text);
    try out.writer.writeAll(text);
    return .{ .text = try out.toOwnedSlice(), .old = numbers.items.len };
}

/// Expects `text` to be lines ending in ` n=0`, ` n=1` and on, `count` of them from `first`.
fn expectCounted(text: []const u8, first: usize, count: usize) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    for (first..first + count) |n| {
        var buffer: [32]u8 = undefined;
        const line = lines.next() orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.startsWith(u8, line, "20"));
        try testing.expect(std.mem.endsWith(u8, line, try std.mem.print(&buffer, " INFO  app: r n={d}", .{n})));
    }
    try testing.expectEqualStrings("", lines.rest());
}

test "rotation: at a size, every record is whole, once and in order, and no file is past it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    var sink: TextSink = try .open(io, tmp.dir, path, &buffer, .{ .rotation = .{ .size = .fromRaw(200), .keep = null } });
    defer sink.deinit(io);
    var logger: Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    for (0..50) |n| logger.scoped(.app).info(io, "r", .{ .n = n });
    const all = try everything(tmp.dir);
    defer testing.allocator.free(all.text);
    try expectCounted(all.text, 0, 50);
    try testing.expect(all.old > 5);
    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| try testing.expect((try tmp.dir.statFile(io, entry.name, .{})).size <= 200);
    // One longer than the size is whole in one file, and the next record goes to another.
    const long: [300]u8 = @splat('x');
    logger.scoped(.app).info(io, "long", .{ .text = &long });
    logger.scoped(.app).info(io, "after", .{});
    const text = try tmp.dir.readFileAlloc(io, path, testing.allocator, .limited(4096));
    defer testing.allocator.free(text);
    try expect.equal(@as(usize, 1), std.mem.count(u8, text, "\n"));
    try testing.expect(std.mem.endsWith(u8, text, " app: after\n"));
    try expect.equal(@as(?blackbox.LogFile.RotateError, null), sink.rotationFailure());
}

test "rotation: a turn of the drain is handed on over as many files as it needs" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    var sink: TextSink = try .open(io, tmp.dir, path, &buffer, .{ .rotation = .{ .size = .fromRaw(300), .keep = null } });
    defer sink.deinit(io);
    var logger: Logger = try .init(testing.allocator, &.{&sink.sink}, .{ .delivery = .{ .queued = .{} } });
    defer logger.deinit(io);
    logger.core.state.store(.running, .seq_cst);
    for (0..40) |n| logger.scoped(.app).info(io, "r", .{ .n = n });
    logger.flush(io);
    logger.core.state.store(.stopped, .seq_cst);
    const all = try everything(tmp.dir);
    defer testing.allocator.free(all.text);
    try expectCounted(all.text, 0, 40);
}

test "rotation: at a period, by the records' own time" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var clock: shakedown.Clock = .init(io, .{});
    var buffer: [4096]u8 = undefined;
    var sink: TextSink = try .open(io, tmp.dir, path, &buffer, .{ .rotation = .{ .every = .literal("24h"), .keep = null } });
    defer sink.deinit(io);
    var logger: Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.app);
    const day = 86_400;
    // 2026-01-01T00:00:00Z, then two records in that day, two in the next, one back in the first, one days later.
    const midnight: i96 = 1_767_225_600;
    for ([_]i96{ midnight, midnight + day - 1, midnight + day, midnight + day + 1, midnight + 5, midnight + (7 * day) }, 0..) |seconds, n| {
        clock.stepReal(.fromNanoseconds(seconds * std.time.ns_per_s));
        log.info(clock.io(), "r", .{ .n = n });
    }
    const all = try everything(tmp.dir);
    defer testing.allocator.free(all.text);
    try expectCounted(all.text, 0, 6);
    try expect.equal(@as(usize, 2), all.old);
    const first = try tmp.dir.readFileAlloc(io, path ++ ".0000000001", testing.allocator, .limited(4096));
    defer testing.allocator.free(first);
    try expectCounted(first, 0, 2);
}

test "rotation: the oldest past those to keep are deleted, and nothing the sink did not name" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const others = [_][]const u8{ "app.log.1", "app.log.0000000001x", "app.log.gz", "other.log.0000000001", "app.log.00000000001" };
    for (others) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "kept" });
    try tmp.dir.createDir(io, "app.log.0000000002", .default_dir);
    var buffer: [4096]u8 = undefined;
    var sink: TextSink = try .open(io, tmp.dir, path, &buffer, .{ .rotation = .{ .size = .fromRaw(1), .keep = 2 } });
    defer sink.deinit(io);
    var logger: Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    // A file a record: each after the first renames one, from the number after the directory's.
    for (0..10) |n| logger.scoped(.app).info(io, "r", .{ .n = n });
    try expect.equal(@as(?blackbox.LogFile.RotateError, null), sink.rotationFailure());
    for (others) |name| try tmp.dir.access(io, name, .{});
    try tmp.dir.deleteDir(io, "app.log.0000000002");
    const all = try everything(tmp.dir);
    defer testing.allocator.free(all.text);
    try expect.equal(@as(usize, 2), all.old);
    try expectCounted(all.text, 7, 3);
    try tmp.dir.access(io, "app.log.0000000011", .{});
}

test "rotation: a program that ended between the rename and the new file lost nothing" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const options: TextSink.Options = .{ .rotation = .{ .size = .fromRaw(1), .keep = null } };
    {
        var sink: TextSink = try .open(io, tmp.dir, path, &buffer, options);
        defer sink.deinit(io);
        var logger: Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
        defer logger.deinit(io);
        for (0..2) |n| logger.scoped(.app).info(io, "r", .{ .n = n });
    }
    // What it leaves: the last file renamed, and nothing at the path.
    try tmp.dir.rename(path, tmp.dir, path ++ ".0000000002", io);
    var sink: TextSink = try .open(io, tmp.dir, path, &buffer, options);
    defer sink.deinit(io);
    var logger: Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    for (2..4) |n| logger.scoped(.app).info(io, "r", .{ .n = n });
    // The path renamed while the sink has it open, as by another program that ended there.
    try tmp.dir.rename(path, tmp.dir, path ++ ".0000000004", io);
    logger.scoped(.app).info(io, "r", .{ .n = 4 });
    const all = try everything(tmp.dir);
    defer testing.allocator.free(all.text);
    try expectCounted(all.text, 0, 5);
    try expect.equal(@as(usize, 4), all.old);
}

test "rotation: two sinks on one path follow each other's changes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buffers: [2][4096]u8 = undefined;
    const options: TextSink.Options = .{ .rotation = .{ .size = .fromRaw(150), .keep = null } };
    var a: TextSink = try .open(io, tmp.dir, path, &buffers[0], options);
    defer a.deinit(io);
    var b: TextSink = try .open(io, tmp.dir, path, &buffers[1], options);
    defer b.deinit(io);
    var first: Logger = try .init(testing.allocator, &.{&a.sink}, .{});
    defer first.deinit(io);
    var second: Logger = try .init(testing.allocator, &.{&b.sink}, .{});
    defer second.deinit(io);
    // In no even turn: a run of one, then of two, then of three.
    for (0..60) |n| (if (n % 3 == 0 or n % 7 == 0) &first else &second).scoped(.app).info(io, "r", .{ .n = n });
    const all = try everything(tmp.dir);
    defer testing.allocator.free(all.text);
    try expectCounted(all.text, 0, 60);
    try testing.expect(all.old > 10);
}

test "rotation: where the change is refused the sink goes on in the file it has" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // The last number there is.
    try tmp.dir.writeFile(io, .{ .sub_path = path ++ ".9999999999", .data = "" });
    var buffer: [4096]u8 = undefined;
    var sink: TextSink = try .open(io, tmp.dir, path, &buffer, .{ .rotation = .{ .size = .fromRaw(1), .keep = null } });
    defer sink.deinit(io);
    var logger: Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    for (0..5) |n| logger.scoped(.app).info(io, "r", .{ .n = n });
    try expect.equal(@as(?blackbox.LogFile.RotateError, error.NumbersUsedUp), sink.rotationFailure());
    try expect.equal(@as(u64, 0), logger.sinkStatus(0).failures.raw());
    const text = try tmp.dir.readFileAlloc(io, path, testing.allocator, .limited(4096));
    defer testing.allocator.free(text);
    try expectCounted(text, 0, 5);
    // Another program changes the file after all: the sink follows it, and nothing is wrong any more.
    try tmp.dir.rename(path, tmp.dir, "moved.log", io);
    logger.scoped(.app).info(io, "r", .{ .n = 5 });
    try expect.equal(@as(?blackbox.LogFile.RotateError, null), sink.rotationFailure());
    const after = try tmp.dir.readFileAlloc(io, path, testing.allocator, .limited(4096));
    defer testing.allocator.free(after);
    try expectCounted(after, 5, 1);
}

test "rotation: the new file is no more open to others than the old one" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    (try tmp.dir.createFile(io, path, .{ .permissions = .fromMode(0o600) })).close(io);
    var buffer: [4096]u8 = undefined;
    var sink: TextSink = try .open(io, tmp.dir, path, &buffer, .{ .rotation = .{ .size = .fromRaw(1), .keep = null } });
    defer sink.deinit(io);
    var logger: Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    for (0..3) |n| logger.scoped(.app).info(io, "r", .{ .n = n });
    const stat = try tmp.dir.statFile(io, path, .{});
    try expect.equal(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
    const all = try everything(tmp.dir);
    defer testing.allocator.free(all.text);
    try expect.equal(@as(usize, 2), all.old);
}

test "rotation: no old file is deleted until the new one is open, with none kept too" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var buffer: [4096]u8 = undefined;
    var sink: TextSink = try .open(io, tmp.dir, path, &buffer, .{ .rotation = .{ .size = .fromRaw(1), .keep = 0 } });
    defer sink.deinit(io);
    var logger: Logger = try .init(testing.allocator, &.{&sink.sink}, .{});
    defer logger.deinit(io);
    logger.scoped(.app).info(io, "r", .{ .n = 0 });
    // The file is renamed, and the new one cannot be made: the record goes to the one renamed.
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .dirCreateFile, .n = 1 } }, .fault = .{ .fail = error.ProcessFdQuotaExceeded } }});
    logger.scoped(.app).info(io, "r", .{ .n = 1 });
    try expect.equal(@as(?blackbox.LogFile.RotateError, error.ProcessFdQuotaExceeded), sink.rotationFailure());
    const renamed = try tmp.dir.readFileAlloc(testing.io, path ++ ".0000000001", testing.allocator, .limited(4096));
    defer testing.allocator.free(renamed);
    try expectCounted(renamed, 0, 2);
    // The next record opens the new file, and the old one goes.
    logger.scoped(.app).info(io, "r", .{ .n = 2 });
    try expect.equal(@as(?blackbox.LogFile.RotateError, null), sink.rotationFailure());
    const all = try everything(tmp.dir);
    defer testing.allocator.free(all.text);
    try expectCounted(all.text, 2, 1);
    try expect.equal(@as(usize, 0), all.old);
}
