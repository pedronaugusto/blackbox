//! What the JSON Lines sink reads of a file it writes: one byte, which it compares and never parses.
const std = @import("std");
const Io = std.Io;

/// Whether the byte of `file` before `at` is a line break; false where it cannot be read.
pub fn endsInBreak(file: Io.File, io: Io, at: u64) Io.Cancelable!bool {
    var last: [1]u8 = undefined;
    const n = file.readPositional(io, &.{&last}, at - 1) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return false,
    };
    return n == 1 and last[0] == '\n';
}
