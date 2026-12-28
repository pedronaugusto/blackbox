//! What a sink reads of the files it writes: a file's last byte, compared and never parsed, and the names in a
//! file's directory, of which only those the sink gives are looked at further.
const std = @import("std");
const Io = std.Io;
const expect = @import("shakedown").expect;

/// Whether the byte of `file` before `at` is a line break; false where it cannot be read.
pub fn endsInBreak(file: Io.File, io: Io, at: u64) Io.Cancelable!bool {
    var last: [1]u8 = undefined;
    const n = file.readPositional(io, &.{&last}, at - 1) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return false,
    };
    return n == 1 and last[0] == '\n';
}

/// The digits of a rotated file's number, after its path's name and a dot.
pub const digits = 10;
/// The last number they hold.
pub const last_number = 9_999_999_999;

/// The number `name` has as a rotated file of `base`: `base`, a dot and exactly ten digits. Null for any other
/// name.
pub fn numberOf(name: []const u8, base: []const u8) ?u64 {
    const rest = std.mem.cutPrefix(u8, name, base) orelse return null;
    if (rest.len != 1 + digits or rest[0] != '.') return null;
    var number: u64 = 0;
    for (rest[1..]) |digit| {
        if (!std.ascii.isDigit(digit)) return null;
        number = (number * 10) + (digit - '0');
    }
    return number;
}

/// The highest number a file of `base` in `dir` has; null when there is none.
pub fn newest(io: Io, dir: Io.Dir, base: []const u8) Io.Dir.Iterator.Error!?u64 {
    var highest: ?u64 = null;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const number = numberOf(entry.name, base) orelse continue;
        if (highest == null or number > highest.?) highest = number;
    }
    return highest;
}

/// What `deleteBelow` fails with.
pub const DeleteError = Io.Dir.Iterator.Error || Io.Dir.DeleteFileError || Io.Dir.StatFileError;

/// Deletes the files of `base` in `dir` whose number is under `kept`: regular files with a name the sink gave
/// and no other.
pub fn deleteBelow(io: Io, dir: Io.Dir, base: []const u8, kept: u64) DeleteError!void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const number = numberOf(entry.name, base) orelse continue;
        if (number >= kept) continue;
        const kind = if (entry.kind != .unknown) entry.kind else (dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        }).kind;
        if (kind != .file) continue;
        dir.deleteFile(io, entry.name) catch |err| switch (err) {
            // Another program that rotates the same file deleted it.
            error.FileNotFound => {},
            else => |e| return e,
        };
    }
}

test "only a path's own name, a dot and ten digits is a rotated file's" {
    try expect.equal(@as(?u64, 42), numberOf("app.log.0000000042", "app.log"));
    try expect.equal(@as(?u64, last_number), numberOf("app.log.9999999999", "app.log"));
    for ([_][]const u8{ "app.log", "app.log.", "app.log.1", "app.log.000000004", "app.log.00000000042", "app.log.000000004x", "app.log-0000000042", "app.log.+000000042", "b.log.0000000042", "0000000042", "" }) |name| {
        try expect.equal(@as(?u64, null), numberOf(name, "app.log"));
    }
}
