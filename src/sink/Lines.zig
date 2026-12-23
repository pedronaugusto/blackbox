//! Whole lines through a writer, for a sink that writes each record as one. A line goes into the writer's
//! buffer whole or not at all, so a write that fails leaves nothing of its record there. A line longer
//! than the buffer has to go out as it is written; one that breaks off is ended before the next, which so
//! starts a line of its own.
const Lines = @This();
const std = @import("std");
const Io = std.Io;

/// Whether the last line the writer took broke off before its end.
torn: bool = false,

/// Writes `line`, whose `writeTo(w: *Io.Writer)` writes all of it, its line break included, and the
/// same each time it is called: here it may be called again once the buffer has been emptied for it.
pub fn write(lines: *Lines, w: *Io.Writer, line: anytype) Io.Writer.Error!void {
    try lines.mend(w);
    if (fits(w, line)) return;
    if (w.end != 0) {
        try w.flush();
        if (w.end == 0 and fits(w, line)) return;
    }
    return lines.pass(w, line);
}

/// Writes `line` as `write` does, once and as it goes, never held back whole: for one that does more
/// than write, such as setting a console's colours between its parts.
pub fn writeThrough(lines: *Lines, w: *Io.Writer, line: anytype) Io.Writer.Error!void {
    try lines.mend(w);
    return lines.pass(w, line);
}

/// Ends the line that broke off, if one did.
fn mend(lines: *Lines, w: *Io.Writer) Io.Writer.Error!void {
    if (!lines.torn) return;
    try w.writeByte('\n');
    lines.torn = false;
}

/// Writes `line` into what is free of `w`'s buffer, if all of it fits there.
fn fits(w: *Io.Writer, line: anytype) bool {
    var free: Io.Writer = .fixed(w.unusedCapacitySlice());
    line.writeTo(&free) catch |err| switch (err) {
        error.WriteFailed => return false,
    };
    w.advance(free.end);
    return true;
}

fn pass(lines: *Lines, w: *Io.Writer, line: anytype) Io.Writer.Error!void {
    var passed: Passed = .{ .out = w };
    line.writeTo(&passed.writer) catch |err| {
        lines.torn = passed.any;
        return err;
    };
}

/// Hands on what it is given at once, and says whether any of it was taken.
const Passed = struct {
    out: *Io.Writer,
    any: bool = false,
    writer: Io.Writer = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = &.{} },

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Passed = @fieldParentPtr("writer", w);
        const n = try self.out.writeSplat(data, splat);
        if (n != 0) self.any = true;
        return n;
    }

    fn flush(w: *Io.Writer) Io.Writer.Error!void {
        const self: *Passed = @fieldParentPtr("writer", w);
        return self.out.flush();
    }
};
