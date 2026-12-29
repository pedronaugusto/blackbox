//! Where a sink that writes a line a record puts them: a writer its caller keeps, or a file it opens and appends
//! to (`LogFile`), whole lines either way (`Lines`). The text and JSON Lines sinks each hold one, and so may a
//! sink of a program's own.
const Output = @This();
const std = @import("std");
const Io = std.Io;
const almanac = @import("almanac");
const Lines = @import("Lines.zig");
const LogFile = @import("LogFile.zig");

to: To,
/// Private: whether the last record's line broke off.
lines: Lines = .{},
/// Private: why `deinit` could not flush the writer.
unflushed: ?LogFile.CloseError = null,

/// The writer, or the file.
pub const To = union(enum) {
    writer: *Io.Writer,
    file: LogFile,
};

/// Lines to `writer`, which its caller keeps.
pub fn init(writer: *Io.Writer) Output {
    return .{ .to = .{ .writer = writer } };
}

/// Lines appended to a file, as `LogFile.open` opens it. Used where it was made: it holds the file's writer.
pub fn open(io: Io, dir: Io.Dir, path: []const u8, buffer: []u8, rotation: ?LogFile.Rotation) LogFile.OpenError!Output {
    return .{ .to = .{ .file = try .open(io, dir, path, buffer, rotation) } };
}

/// Writes `line`, of a record made at `at`, as `Lines.write` does.
pub fn write(o: *Output, io: Io, at: almanac.Timestamp, line: anytype) Io.Writer.Error!void {
    return o.lines.write(try o.target(io, at), line);
}

/// Writes `line` as it goes, as `Lines.writeThrough` does.
pub fn writeThrough(o: *Output, io: Io, at: almanac.Timestamp, line: anytype) Io.Writer.Error!void {
    return o.lines.writeThrough(try o.target(io, at), line);
}

fn target(o: *Output, io: Io, at: almanac.Timestamp) Io.Writer.Error!*Io.Writer {
    return switch (o.to) {
        .writer => |w| w,
        .file => |*f| f.target(io, at, &o.lines),
    };
}

/// Hands what is held to the writer's own place or the file.
pub fn flush(o: *Output) Io.Writer.Error!void {
    return switch (o.to) {
        .writer => |w| w.flush(),
        .file => |*f| f.flush(),
    };
}

/// Closes a file, what is left written to it; a writer is only flushed. `closeFailure` says why, where either could
/// not be. A cancel waits until it is done.
pub fn deinit(o: *Output, io: Io) void {
    switch (o.to) {
        .writer => |w| {
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            o.unflushed = if (w.flush()) |_| null else |err| err;
        },
        .file => |*f| f.deinit(io),
    }
}

/// `LogFile.reopen`; a writer has nothing to open.
pub fn reopen(o: *Output) void {
    switch (o.to) {
        .writer => {},
        .file => |*f| f.reopen(),
    }
}

/// `LogFile.openFailure`; a writer has none.
pub fn openFailure(o: *const Output) ?LogFile.OpenError {
    return switch (o.to) {
        .writer => null,
        .file => |*f| f.openFailure(),
    };
}

/// Why `deinit` could not write what was left; null where it could, and before.
pub fn closeFailure(o: *const Output) ?LogFile.CloseError {
    return switch (o.to) {
        .writer => o.unflushed,
        .file => |*f| f.closeFailure(),
    };
}

/// `LogFile.rotationFailure`; a writer has none.
pub fn rotationFailure(o: *const Output) ?LogFile.RotateError {
    return switch (o.to) {
        .writer => null,
        .file => |*f| f.rotationFailure(),
    };
}
