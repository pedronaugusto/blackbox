//! A file a sink opens by its path and appends lines to: opened again when told, after another program renamed
//! it, or renamed by the sink itself at a size or a time (`Rotation`).
//!
//! Each time the sink hands on what its buffer holds, that goes to where the file ends then, under the file's
//! advisory lock where one can be had: sinks of several programs may append to one file, and a file cut short
//! goes on from its new end. A file whose last line is unfinished when it is opened, as a program that ended
//! part way through a write leaves it, gets a line break first, so the sink's first record is a line of its own;
//! one the sink may write but not read gets it whatever its last line. A record longer than the buffer goes out
//! in parts, and another sink's may come between.
//!
//! A sink that writes to one ends each line with a line break and has no other in it: that is how the file knows
//! where it may be changed for a new one.
const LogFile = @This();
const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const almanac = @import("almanac");
const Lines = @import("Lines.zig");
const input = @import("input.zig");

dir: aegis.own.Unowned(Io.Dir),
path: []const u8,
buffer: []u8,
rotation: ?Rotation,
state: State,
/// Set by `reopen` from any task; the next write, under the sink's lock, opens the file.
asked: aegis.Atomic(Asked) = .init(.no),

const Asked = enum(u8) { no, yes };

/// When the file is changed for a new one, and how many old ones are kept: at `size`, or once every `every`, or
/// at whichever comes first. One of the two is given.
///
/// The file is renamed to its path, a dot and a number of ten digits, one more than the highest there
/// (`app.log.0000000042`), so the names sort as the files were written. The records are always written to the
/// path itself, in a file with the permissions of the one before as far as the process's umask lets them through.
/// Every line is whole in one file. A program that ends at any moment, between the rename and the
/// new file too, loses nothing it had handed on. Sinks of several programs may rotate one path; they are given
/// the same rotation.
///
/// Where a file cannot be renamed, or a new one made, the sink goes on in the one it has and tries again later:
/// `rotationFailure` says why. A device or a pipe is never rotated.
pub const Rotation = struct {
    /// The most bytes a file takes, past which it goes only for a record longer than this, or than the sink's
    /// buffer, whose parts stay in one file.
    size: ?aegis.units.Bytes(u64) = null,
    /// How long a file takes records for: periods are counted from 1970-01-01 in UTC, so `24h` ends one at
    /// midnight UTC. It is a record's own time that ends a period, so a program that logs nothing rotates
    /// nothing.
    every: ?aegis.units.Duration(.second, u32) = null,
    /// How many old files to keep; null keeps all. The oldest are deleted once the new one is open, so never
    /// the one records go to where it cannot be made: regular files in the path's directory with the name
    /// above and a number this many or more below the newest, and nothing else.
    keep: ?u32,
};

/// Whether the file is open.
pub const State = union(enum) {
    open: Opened,
    /// Why the last open failed. The next record tries again.
    failed: OpenError,
    /// `deinit` closed it: every later record fails, and none opens the file again. Why what was left was not
    /// written, where it was not.
    closed: ?CloseError,
};

/// The file as it is open, owned and closed by the sink, and the writer that appends to it.
pub const Opened = struct {
    file: aegis.own.File,
    writer: Io.File.Writer,
    /// Private: whether the file held something when it was opened and the sink has handed it nothing yet, so
    /// its last line may be unfinished. The first hand-off looks, under the file's lock.
    joins: bool,
    /// Private: null for a file that is not rotated.
    turning: ?Turning,
};

/// What opening the file fails with.
pub const OpenError = Io.File.OpenError || Io.File.LengthError || Io.File.Writer.SeekError;

/// Why what a sink held as it closed was not written: the file's own reason, or `WriteFailed` for a writer of the
/// caller's, which keeps its own.
pub const CloseError = Io.File.Writer.Error || Io.Writer.Error;

/// Why a file was not rotated, or an old one not deleted.
pub const RotateError = OpenError || Io.Dir.OpenError || Io.Dir.RenamePreserveError || input.DeleteError || error{
    /// A file with the last number of ten digits is there.
    NumbersUsedUp,
};

/// Opens the file at `path` in `dir`, made if it is not there, to append through `buffer`. `dir`, `path` and
/// `buffer` are the caller's and outlive it. A buffer longer than the rotation's size is used up to that.
pub fn open(io: Io, dir: Io.Dir, path: []const u8, buffer: []u8, rotation: ?Rotation) OpenError!LogFile {
    var used = buffer;
    if (rotation) |r| {
        aegis.assert.invariant(r.size != null or r.every != null, "blackbox: a rotation has a size or a period");
        if (r.every) |every| aegis.assert.invariant(every.isPositive(), "blackbox: a rotation's period has some length");
        if (r.size) |size| {
            aegis.assert.invariant(size.compare(.fromRaw(0)) == .gt, "blackbox: a rotation's size is some bytes");
            if (size.compare(.fromRaw(buffer.len)) == .lt) used = buffer[0..@intCast(size.raw())]; // safe: under the buffer's length
        }
    }
    return .{
        .dir = .of(dir),
        .path = path,
        .buffer = used,
        .rotation = rotation,
        .state = .{ .open = try append(io, dir, path, used, rotation) },
    };
}

/// Asks for the file to be closed and its path opened again before the next record, after another program
/// renamed it. Any task may ask. A closed file ignores it.
pub fn reopen(f: *LogFile) void {
    f.asked.store(.yes, .release);
}

/// Why the last open failed, while none is open.
pub fn openFailure(f: *const LogFile) ?OpenError {
    return switch (f.state) {
        .failed => |err| err,
        .open, .closed => null,
    };
}

/// Why the file is not rotated, or an old one not deleted, since the last time that went well.
pub fn rotationFailure(f: *const LogFile) ?RotateError {
    return switch (f.state) {
        .open => |*o| if (o.turning) |*t| t.failure else null,
        .failed, .closed => null,
    };
}

/// Why what was left was not written as `deinit` closed the file; null where it was, and before.
pub fn closeFailure(f: *const LogFile) ?CloseError {
    return switch (f.state) {
        .closed => |why| why,
        .open, .failed => null,
    };
}

/// Hands what is held to the file. With none open nothing is held.
pub fn flush(f: *LogFile) Io.Writer.Error!void {
    switch (f.state) {
        .open => |*o| try o.writer.interface.flush(),
        .failed, .closed => {},
    }
}

/// Writes what is left and closes the file for good; `closeFailure` says why, where it could not be written. A cancel
/// waits: it ends the task's next wait after this one.
pub fn deinit(f: *LogFile, io: Io) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    switch (f.state) {
        .open => |*o| {
            const why: ?CloseError = if (closeFile(o, io)) |_| null else |err| if (o.writer.err) |cause| cause else err;
            f.state = .{ .closed = why };
        },
        .failed => f.state = .{ .closed = null },
        .closed => {},
    }
}

/// Where a record made at `at` goes: the file opened again first if that was asked, or if the last open failed.
/// A closed file stays closed. `lines` is what the sink writes through, whose broken line is an old file's.
pub fn target(f: *LogFile, io: Io, at: almanac.Timestamp, lines: *Lines) Io.Writer.Error!*Io.Writer {
    const asked = f.asked.swap(.no, .acq_rel) == .yes;
    // What the old file holds unwritten goes to it before it closes; a failure there loses that, fails this
    // record so it is counted, and the new file still opens.
    const flushed: Io.Writer.Error!void = switch (f.state) {
        .closed => return error.WriteFailed,
        .failed => {},
        .open => |*o| if (asked) closeFile(o, io) else {
            try begin(o, at);
            return &o.writer.interface;
        },
    };
    const opened = append(io, f.dir.get(), f.path, f.buffer, f.rotation) catch |err| {
        f.state = .{ .failed = err };
        return error.WriteFailed;
    };
    // A line that broke off is the old file's. Where the path names that one still, the first hand-off sees
    // how it ends, as it does for any file.
    lines.torn = false;
    f.state = .{ .open = opened };
    try begin(&f.state.open, at);
    try flushed;
    return &f.state.open.writer.interface;
}

/// Flushes and closes a file; it is closed either way, and the caller sets the next state.
fn closeFile(o: *Opened, io: Io) Io.Writer.Error!void {
    defer o.file.deinit(io);
    return o.writer.interface.flush();
}

/// Before a record of the time `at`: the first of a new period hands on what the buffer holds of the one before,
/// so what goes to the file at once is all of one period.
fn begin(o: *Opened, at: almanac.Timestamp) Io.Writer.Error!void {
    const t = if (o.turning) |*turning| turning else return;
    const period = t.periodOf(at) orelse return;
    if (t.now) |now| if (period <= now) return;
    if (o.writer.interface.end != 0) try o.writer.interface.flush();
    t.now = period;
}

/// A file found at the path, made if it was not there.
const Found = struct {
    file: aegis.own.File,
    /// Whether it held something.
    joins: bool,

    /// `permissions` are those of a file made here. One that rotates is opened to be read as well, empty or not:
    /// Windows says which file a handle has open only to one that may read its attributes.
    fn at(io: Io, dir: Io.Dir, path: []const u8, permissions: Io.File.Permissions, rotates: bool) OpenError!Found {
        const file = try dir.createFile(io, path, .{ .truncate = false, .permissions = permissions });
        errdefer file.close(io);
        const joins = try file.length(io) != 0;
        if (joins or rotates) if (try openReadable(io, dir, path, permissions)) |readable| {
            errdefer readable.close(io);
            const held = joins or try readable.length(io) != 0;
            file.close(io);
            return .{ .file = .init(readable), .joins = held };
        };
        return .{ .file = .init(file), .joins = joins };
    }
};

/// The file at `path`, created if it is not there, owned, with a writer that appends to it.
fn append(io: Io, dir: Io.Dir, path: []const u8, buffer: []u8, rotation: ?Rotation) OpenError!Opened {
    var found = try Found.at(io, dir, path, .default_file, rotation != null);
    errdefer found.file.deinit(io);
    const file = found.file.borrow().*;
    var w = file.writer(io, buffer);
    try w.seekToUnbuffered(try file.length(io));
    w.interface.vtable = &.{ .drain = drainAtEnd };
    var turning: ?Turning = null;
    if (rotation) |r| {
        const stat = try file.stat(io);
        if (stat.kind == .file) {
            turning = .{ .dir = .of(dir), .path = path, .rotation = r, .inode = stat.inode, .permissions = stat.permissions, .period = null };
            turning.?.wrote(stat);
        }
    }
    return .{ .file = found.file.move(), .writer = w, .joins = found.joins, .turning = turning };
}

/// The file at `path` open to be read as well as written, or null where it cannot be, or is no regular
/// file: a pipe open both ways never tells its writer that the reader went.
fn openReadable(io: Io, dir: Io.Dir, path: []const u8, permissions: Io.File.Permissions) Io.Cancelable!?Io.File {
    const file = dir.createFile(io, path, .{ .read = true, .truncate = false, .permissions = permissions }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return null,
    };
    errdefer file.close(io);
    const kind: Io.File.Kind = if (file.stat(io)) |stat| stat.kind else |err| switch (err) {
        error.Canceled => |e| return e,
        else => .unknown,
    };
    if (kind == .file) return file;
    file.close(io);
    return null;
}

/// `Io.File.Writer.drain` at the file's end as it is now, whoever wrote there or cut it short, and in a new file
/// first where the rotation asks for one. The file's lock keeps every other sink out until what goes there is
/// written.
fn drainAtEnd(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    const w: *Io.File.Writer = @alignCast(@fieldParentPtr("interface", io_w));
    const o: *Opened = @alignCast(@fieldParentPtr("writer", w));
    switch (w.mode) {
        .positional, .positional_simple => {},
        // A pipe or a terminal has no positions: what is written comes after what was.
        .streaming, .streaming_simple, .failure => return Io.File.Writer.drain(io_w, data, splat),
    }
    var locked = try lockFile(w);
    defer if (locked) w.file.unlock(w.io);
    const size = io_w.end + Io.Writer.countSplat(data, splat);
    if (o.turning != null) try turn(o, size, &locked);
    w.pos = w.file.length(w.io) catch |err| switch (err) {
        // A stream has no length: what is written comes after what was.
        error.Streaming => return Io.File.Writer.drain(io_w, data, splat),
        else => |e| {
            w.err = e;
            return error.WriteFailed;
        },
    };
    if (o.joins) try endLastLine(o);
    const ends_line = lastByte(io_w.buffered(), data, splat) == '\n';
    const before = w.pos;
    const n = try Io.File.Writer.drain(io_w, data, splat);
    if (o.turning) |*t| {
        const wrote = w.pos -| before;
        if (wrote > 0) {
            t.whole = wrote == size and ends_line;
            t.period = t.now orelse t.period;
        }
    }
    return n;
}

/// Takes the file's lock; false where none can be had, on a system without them or a network's file with no
/// lock service: the record is written all the same, at the end as it is.
fn lockFile(w: *Io.File.Writer) Io.Writer.Error!bool {
    w.file.lock(w.io, .exclusive) catch |err| switch (err) {
        error.FileLocksUnsupported, error.SystemResources => return false,
        else => |e| {
            w.err = e;
            return error.WriteFailed;
        },
    };
    return true;
}

/// The last byte of a hand-off: of `data`, its last slice `splat` times, or of what was held before it.
fn lastByte(held: []const u8, data: []const []const u8, splat: usize) ?u8 {
    var i = data.len;
    while (i > 0) {
        i -= 1;
        if (data[i].len == 0 or (i == data.len - 1 and splat == 0)) continue;
        return data[i][data[i].len - 1];
    }
    return if (held.len > 0) held[held.len - 1] else null;
}

/// Ends the last line of a file that held something when it was opened, if it is unfinished or cannot be
/// read, before the sink's first goes after it. The writer is at the file's end.
fn endLastLine(o: *Opened) Io.Writer.Error!void {
    const w = &o.writer;
    const ended = w.pos == 0 or (input.endsInBreak(w.file, w.io, w.pos) catch |e| {
        w.err = e;
        return error.WriteFailed;
    });
    if (!ended) {
        const n = w.file.writePositional(w.io, &.{"\n"}, w.pos) catch |err| switch (err) {
            // A pipe has no last line to end.
            error.Unseekable => 0,
            else => |e| {
                w.err = e;
                return error.WriteFailed;
            },
        };
        w.pos += n;
    }
    o.joins = false;
}

/// Private: a rotated file as it is written.
pub const Turning = struct {
    dir: aegis.own.Unowned(Io.Dir),
    path: []const u8,
    rotation: Rotation,
    /// The open file's, compared with the path's to see whether another program renamed it.
    inode: Io.File.INode,
    /// The open file's, which the next one is made with.
    permissions: Io.File.Permissions,
    /// The period of the last record in the file; null for an empty file, or with no period.
    period: ?i96,
    /// The period of the records being written.
    now: ?i96 = null,
    /// Whether this sink renamed the file and has yet to delete the old ones past those to keep: it waits for
    /// the new file, as the one renamed takes the records until then.
    prunes: bool = false,
    /// Whether the last hand-off ended a line. Only then may the next go to another file.
    whole: bool = true,
    failure: ?RotateError = null,
    /// Hand-offs to let pass before a rotation that failed is tried again, twice as many each time it does.
    wait: u16 = 0,
    waits: u16 = 0,

    /// The period `at` falls in, with one to count.
    fn periodOf(t: *const Turning, at: almanac.Timestamp) ?i96 {
        const every = t.rotation.every orelse return null;
        return at.sinceEpoch().ratioFloor(every.convert(.nanosecond, i96, .exact)) catch aegis.assert.never("blackbox: a rotation's period has some length");
    }

    /// Takes the period of a file that held something from when it was last written.
    fn wrote(t: *Turning, stat: Io.File.Stat) void {
        t.period = if (stat.size == 0) null else t.periodOf(.fromTimestamp(stat.mtime, .exact));
    }

    /// Whether the file is to be changed before `size` bytes more go to it.
    fn due(t: *const Turning, length: u64, size: usize) bool {
        if (length == 0) return false;
        if (t.rotation.size) |most| if (most.compare(.fromRaw(length +| size)) == .lt) return true;
        const period = t.period orelse return false;
        const now = t.now orelse return false;
        return period < now;
    }

    /// The file was changed for another: what failed before is over.
    fn went(t: *Turning) void {
        t.failure = null;
        t.waits = 0;
        t.wait = 0;
    }

    fn failed(t: *Turning, err: RotateError) void {
        t.failure = err;
        t.waits = @min((t.waits * 2) + 1, 1023);
        t.wait = t.waits;
    }
};

/// How often a hand-off looks again at which file it goes to: more than once only where other programs rotate
/// the same path at that moment.
const max_turns = 4;

/// Changes the open file for the one its path names, where another program renamed it, or renames it and makes a
/// new one, where the rotation says so. With the file's lock held as `locked` says, and the new file's after. What
/// fails leaves the file that is open.
fn turn(o: *Opened, size: usize, locked: *bool) Io.Writer.Error!void {
    const w = &o.writer;
    const io = w.io;
    const t = &o.turning.?;
    // A cancel waits: between the rename and the new file is no place to stop.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    for (0..max_turns) |_| {
        if (!t.whole) return;
        const named: ?Io.File.INode = if (t.dir.get().statFile(io, t.path, .{})) |stat| stat.inode else |err| switch (err) {
            error.FileNotFound => null,
            else => |e| return t.failed(e),
        };
        if (named != null and named.? == t.inode) {
            const length = w.file.length(io) catch |err| return t.failed(err);
            if (!t.due(length, size)) return;
            if (t.wait > 0) {
                t.wait -= 1;
                return;
            }
            rename(t, io) catch |err| return t.failed(err);
            t.prunes = true;
        }
        var found = Found.at(io, t.dir.get(), t.path, t.permissions, true) catch |err| return t.failed(err);
        const stat = found.file.borrow().stat(io) catch |err| {
            found.file.deinit(io);
            return t.failed(err);
        };
        if (locked.*) w.file.unlock(io);
        locked.* = false;
        o.file.deinit(io);
        o.file = found.file.move();
        w.file = o.file.borrow().*;
        o.joins = found.joins;
        t.inode = stat.inode;
        t.permissions = stat.permissions;
        t.went();
        t.wrote(stat);
        locked.* = try lockFile(w);
        if (t.prunes) {
            t.prunes = false;
            prune(t, io) catch |err| {
                t.failure = err;
            };
        }
    }
}

/// The path's directory, to be read, and its name there.
fn directory(t: *const Turning, io: Io) Io.Dir.OpenError!Io.Dir {
    return t.dir.get().openDir(io, Io.Dir.path.dirname(t.path) orelse ".", .{ .iterate = true });
}

/// Renames the file to its name and the number after the highest there. Never over another file: a number taken
/// meanwhile is passed over.
fn rename(t: *const Turning, io: Io) RotateError!void {
    const dir = try directory(t, io);
    defer dir.close(io);
    const base = Io.Dir.path.basename(t.path);
    var number = (try input.newest(io, dir, base)) orelse 0;
    var buffer: [Io.Dir.max_name_bytes]u8 = undefined;
    for (0..max_turns) |_| {
        if (number >= input.last_number) return error.NumbersUsedUp;
        number += 1;
        const name = std.mem.print(&buffer, "{s}.{d:0>10}", .{ base, number }) catch |err| switch (err) {
            error.NoSpaceLeft => return error.NameTooLong,
        };
        return dir.renamePreserve(base, dir, name, io) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => |e| return e,
        };
    }
    return error.PathAlreadyExists;
}

/// Deletes the old files past those to keep.
fn prune(t: *const Turning, io: Io) RotateError!void {
    const keep = t.rotation.keep orelse return;
    const dir = try directory(t, io);
    defer dir.close(io);
    const base = Io.Dir.path.basename(t.path);
    const highest = (try input.newest(io, dir, base)) orelse return;
    return input.deleteBelow(io, dir, base, (highest + 1) -| keep);
}
