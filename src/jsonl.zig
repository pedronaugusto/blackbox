//! blackbox_jsonl, which `jsonl` in blackbox's build.zig makes: the JSON Lines sink. A record
//! is one JSON object on one line, in the shape Go's `slog` JSON handler writes:
//!
//!   {"time":"2026-11-17T16:32:02.123Z","level":"INFO","scope":"http","msg":"answered","status":200}
//!
//! then its fields as members in their order, `source` with its `function`, `file` and `line`, as `slog` writes it,
//! where the call gave its place (`log.at(@src())`), and `trace` and `span` as hex when it has them. Names
//! and texts are JSON strings as strand writes them (`strand.json.writeString`), bytes that are not
//! UTF-8 each written as U+FFFD, so whatever a field holds, the line is JSON and one line. A text the
//! record's limit cut ends in `…` inside its string, a list it cut in an item `"…"`, and an object in a member
//! `"…":null`. A float that is not finite is the string `NaN`,
//! `Infinity` or `-Infinity`, which JSON has no number for. Each member's name is given once, since a
//! reader keeps one of two alike or refuses the line: a field named as one of the record's own members,
//! or as a field before it (a span given `status` twice), is written with a number after its name,
//! `level_2` for a field `level`.
//!
//! The sink writes to any `*Io.Writer`, or to a file it opens and appends to, which `reopen` opens
//! again by its path: logrotate's convention, where the file is renamed and the program told. Each time
//! the sink hands on what its buffer holds, that goes to where the file ends then, under the file's
//! advisory lock where one can be had: sinks of several programs may append to one file, and a file cut
//! short goes on from its new end. A file whose last line is unfinished when the sink opens it, as a program
//! that ended part way through a write leaves it, gets a line break first, so the sink's first record is a
//! line of its own; one the sink may write but not read gets it whatever its last line. A record longer than
//! the buffer goes out in parts, and another sink's may come between.
const std = @import("std");
const aegis = @import("aegis");
const almanac = @import("almanac");
const blackbox = @import("blackbox");
const strand = @import("strand");
const input = @import("jsonl/input.zig");
const Io = std.Io;
const Sink = blackbox.Sink;
const Record = blackbox.Record;

/// Writes each record as one JSON object on a line of its own, to a writer or
/// to a file it appends to and can open again after a log rotation.
pub const JsonlSink = struct {
    sink: Sink = .{ .vtable = &vtable },
    output: Output,
    options: Options,
    /// Private: whether the last record's line broke off.
    lines: blackbox.Lines = .{},
    /// Set by `reopen` from any task; the next write, under the sink's lock, opens the file.
    asked: aegis.Atomic(Asked) = .init(.no),

    pub const Options = struct {
        /// The zone times are written in; UTC when null.
        zone: ?*const almanac.TimeZone = null,
    };

    const Asked = enum(u8) { no, yes };

    /// Where the sink writes: a writer its caller keeps (`init`), or a file the sink opens by its
    /// path and appends to (`open`).
    pub const Output = union(enum) {
        writer: *Io.Writer,
        file: Appended,
    };

    /// A file the sink opened and appends to.
    pub const Appended = struct {
        dir: aegis.own.Unowned(Io.Dir),
        path: []const u8,
        buffer: []u8,
        state: State,

        pub const State = union(enum) {
            open: Opened,
            /// Why the last open failed. The next record tries again.
            failed: OpenError,
            /// `deinit` closed it: every later record fails, and none opens the file again.
            closed,
        };
    };

    /// The file the sink has open, which it owns and closes, and the writer that appends to it.
    pub const Opened = struct {
        file: aegis.own.File,
        writer: Io.File.Writer,
        /// Private: whether the file held something when it was opened and the sink has handed it nothing
        /// yet, so its last line may be unfinished. The first hand-off looks, under the file's lock.
        joins: bool,
    };

    /// What opening the file fails with.
    pub const OpenError = Io.File.OpenError || Io.File.LengthError || Io.File.Writer.SeekError;

    const vtable: Sink.VTable = .{ .write = write, .flush = flushSink };

    /// A sink writing to `writer`, which its caller keeps. The logger flushes it after each turn of
    /// the drain and each record rendered at the call.
    pub fn init(writer: *Io.Writer, options: Options) JsonlSink {
        return .{ .output = .{ .writer = writer }, .options = options };
    }

    /// A sink appending to the file at `path` in `dir`, created if it is not there, through
    /// `buffer`. `dir`, `path` and `buffer` are the caller's and outlive the sink; `deinit` closes
    /// the file. The sink is used where it was made: it holds the file's writer.
    pub fn open(io: Io, dir: Io.Dir, path: []const u8, buffer: []u8, options: Options) OpenError!JsonlSink {
        return .{
            .output = .{ .file = .{ .dir = .of(dir), .path = path, .buffer = buffer, .state = .{ .open = try append(io, dir, path, buffer) } } },
            .options = options,
        };
    }

    /// Asks the sink to close its file and open its path again before its next record: after the
    /// file was renamed for rotation. Any task may ask; a sink writing to a writer has nothing to
    /// open, and ignores it, as a closed one does.
    pub fn reopen(self: *JsonlSink) void {
        self.asked.store(.yes, .release);
    }

    /// Why the file's last open failed, while it has none open: its records fail and are counted
    /// (`Logger.sinkStatus`) until an open succeeds, which each record tries. Read while nothing logs to
    /// the sink: a queued logger is stopped first. `Logger.sinkStatus` is for a program still logging.
    pub fn openFailure(self: *const JsonlSink) ?OpenError {
        return switch (self.output) {
            .writer => null,
            .file => |*f| switch (f.state) {
                .failed => |err| err,
                .open, .closed => null,
            },
        };
    }

    /// Hands what the sink holds to the file or the writer. A queued logger is stopped first. With no
    /// file open the sink holds nothing.
    pub fn flush(self: *JsonlSink, io: Io) Io.Writer.Error!void {
        // Each writer holds its own `Io`.
        _ = io;
        switch (self.output) {
            .writer => |w| try w.flush(),
            .file => |*f| switch (f.state) {
                .open => |*o| try o.writer.interface.flush(),
                .failed, .closed => {},
            },
        }
    }

    /// Writes what is left as best it can, then closes the file. A sink over a writer only flushes it.
    /// Called once the logger no longer writes to it: a record that comes after fails, is counted, and
    /// does not open the file again.
    pub fn deinit(self: *JsonlSink, io: Io) void {
        // glint-ignore: Z026 -- `flush` is where a program reads this error; the file closes all the same
        self.flush(io) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        switch (self.output) {
            .writer => {},
            .file => |*f| {
                switch (f.state) {
                    .open => |*o| o.file.deinit(io),
                    .failed, .closed => {},
                }
                f.state = .closed;
            },
        }
    }

    fn write(sink: *Sink, io: Io, record: *const Record) Sink.WriteError!void {
        const self: *JsonlSink = @fieldParentPtr("sink", sink);
        try self.lines.write(try self.target(io), Line{ .record = record, .options = self.options });
    }

    /// The logger's flush. A file that is not open has nothing to hand on: a failed open, or a write
    /// after the close, is that write's failure, counted once.
    fn flushSink(sink: *Sink, io: Io) Sink.WriteError!void {
        const self: *JsonlSink = @fieldParentPtr("sink", sink);
        try self.flush(io);
    }

    /// Where a record goes now: the file opened again first if that was asked, or if the last open
    /// failed. A closed file stays closed.
    fn target(self: *JsonlSink, io: Io) Io.Writer.Error!*Io.Writer {
        switch (self.output) {
            .writer => |w| return w,
            .file => |*f| {
                const asked = self.asked.swap(.no, .acq_rel) == .yes;
                // What the old file holds unwritten goes to it before it closes; a failure there
                // loses that, fails this record so it is counted, and the new file still opens.
                const flushed: Io.Writer.Error!void = switch (f.state) {
                    .closed => return error.WriteFailed,
                    .failed => {},
                    .open => |*o| if (asked) closeFile(o, io) else return &o.writer.interface,
                };
                const opened = append(io, f.dir.get(), f.path, f.buffer) catch |err| {
                    f.state = .{ .failed = err };
                    return error.WriteFailed;
                };
                // A line that broke off is the old file's. Where the path names that one still, the first
                // hand-off sees how it ends, as it does for any file.
                self.lines.torn = false;
                f.state = .{ .open = opened };
                try flushed;
                return &f.state.open.writer.interface;
            },
        }
    }
};

/// Flushes and closes a file; it is closed either way, and the caller sets the sink's next state.
fn closeFile(o: *JsonlSink.Opened, io: Io) Io.Writer.Error!void {
    defer o.file.deinit(io);
    return o.writer.interface.flush();
}

/// The file at `path`, created if it is not there, owned, with a writer that appends to it.
fn append(io: Io, dir: Io.Dir, path: []const u8, buffer: []u8) JsonlSink.OpenError!JsonlSink.Opened {
    var file = try dir.createFile(io, path, .{ .truncate = false });
    errdefer file.close(io);
    const joins = try file.length(io) != 0;
    if (joins) if (try openReadable(io, dir, path)) |readable| {
        file.close(io);
        file = readable;
    };
    var w = file.writer(io, buffer);
    try w.seekToUnbuffered(try file.length(io));
    w.interface.vtable = &.{ .drain = drainAtEnd };
    return .{ .file = .init(file), .writer = w, .joins = joins };
}

/// The file at `path` open to be read as well as written, or null where it cannot be, or is no regular
/// file: a pipe open both ways never tells its writer that the reader went.
fn openReadable(io: Io, dir: Io.Dir, path: []const u8) Io.Cancelable!?Io.File {
    const file = dir.createFile(io, path, .{ .read = true, .truncate = false }) catch |err| switch (err) {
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

/// `Io.File.Writer.drain` at the file's end as it is now, whoever wrote there or cut it short. The
/// file's lock keeps every other sink out until what goes there is written.
fn drainAtEnd(io_w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    const w: *Io.File.Writer = @alignCast(@fieldParentPtr("interface", io_w));
    switch (w.mode) {
        .positional, .positional_simple => {},
        // A pipe or a terminal has no positions: what is written comes after what was.
        .streaming, .streaming_simple, .failure => return Io.File.Writer.drain(io_w, data, splat),
    }
    const locked = if (w.file.lock(w.io, .exclusive)) |_| true else |err| switch (err) {
        // Where no lock can be had, on a system without them or a network's file with no lock service,
        // the record is written all the same, at the end as it is.
        error.FileLocksUnsupported, error.SystemResources => false,
        else => |e| {
            w.err = e;
            return error.WriteFailed;
        },
    };
    defer if (locked) w.file.unlock(w.io);
    w.pos = w.file.length(w.io) catch |err| switch (err) {
        // A stream has no length: what is written comes after what was.
        error.Streaming => return Io.File.Writer.drain(io_w, data, splat),
        else => |e| {
            w.err = e;
            return error.WriteFailed;
        },
    };
    const opened: *JsonlSink.Opened = @alignCast(@fieldParentPtr("writer", w));
    if (opened.joins) try endLastLine(opened);
    return Io.File.Writer.drain(io_w, data, splat);
}

/// Ends the last line of a file that held something when it was opened, if it is unfinished or cannot be
/// read, before the sink's first goes after it. The writer is at the file's end.
fn endLastLine(o: *JsonlSink.Opened) Io.Writer.Error!void {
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

/// A record as the line `render` writes.
const Line = struct {
    record: *const Record,
    options: JsonlSink.Options,

    pub fn writeTo(line: Line, w: *Io.Writer) Io.Writer.Error!void {
        return render(w, line.record, line.options);
    }
};

/// One record as one JSON line, its newline included.
pub fn render(w: *Io.Writer, record: *const Record, options: JsonlSink.Options) Io.Writer.Error!void {
    try w.writeAll("{\"time\":\"");
    const offset: ?almanac.Offset = if (options.zone) |zone| zone.offsetAt(record.at) catch null else null;
    almanac.text.writeTimestamp(w, record.at, offset) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        else => try w.print("{d}", .{record.at.raw()}),
    };
    try w.writeAll("\",\"level\":\"");
    try w.writeAll(levelName(record.level));
    try w.writeAll("\",\"scope\":");
    try string(w, record.scope);
    try w.writeAll(",\"msg\":");
    try text(w, record.message());
    var it = record.fields();
    var index: usize = 0;
    while (it.next()) |field| : (index += 1) {
        try w.writeByte(',');
        try memberName(w, record, field.name, index);
        try w.writeByte(':');
        try value(w, field.value);
    }
    if (record.site.source) |source| {
        try w.writeAll(",\"source\":{\"function\":");
        try string(w, source.fn_name);
        try w.writeAll(",\"file\":");
        try string(w, source.file);
        try w.print(",\"line\":{d}}}", .{source.line});
    }
    if (record.trace) |trace| {
        try w.writeAll(",\"trace\":\"");
        try w.print("{x:0>32}", .{trace.raw()});
        try w.writeByte('"');
    }
    if (record.span) |span| {
        try w.writeAll(",\"span\":\"");
        try w.print("{x:0>16}", .{span.raw()});
        try w.writeByte('"');
    }
    try w.writeAll("}\n");
}

/// The name of field `index` as a member: `name`, or where the record has given that already, `name` with
/// the first number after it that is no other field's name and not given yet.
fn memberName(w: *Io.Writer, record: *const Record, name: []const u8, index: usize) Io.Writer.Error!void {
    var given: usize = @intFromBool(isOwn(record, name));
    var before = record.fields();
    for (0..index) |_| {
        const field = before.next() orelse break;
        given += @intFromBool(std.mem.eql(u8, field.name, name));
    }
    if (given == 0) return string(w, name);
    // An underscore and any `usize`.
    var buffer: [1 + 20]u8 = undefined;
    var n: usize = 1;
    while (true) {
        n += 1;
        const ending = std.mem.print(&buffer, "_{d}", .{n}) catch |err| switch (err) {
            error.NoSpaceLeft => aegis.assert.never("blackbox: a number is longer than its digits"),
        };
        if (isField(record, name, ending)) continue;
        given -= 1;
        if (given == 0) return stringThen(w, name, ending);
    }
}

/// Whether `name` is one of the members the record has beside its fields.
fn isOwn(record: *const Record, name: []const u8) bool {
    for ([_][]const u8{ "time", "level", "scope", "msg" }) |own| if (std.mem.eql(u8, name, own)) return true;
    if (record.site.source != null and std.mem.eql(u8, name, "source")) return true;
    if (record.trace != null and std.mem.eql(u8, name, "trace")) return true;
    return record.span != null and std.mem.eql(u8, name, "span");
}

/// Whether a field of the record is named `name` and `ending`, one after the other.
fn isField(record: *const Record, name: []const u8, ending: []const u8) bool {
    var it = record.fields();
    while (it.next()) |field| {
        if (std.mem.startsWith(u8, field.name, name) and std.mem.eql(u8, field.name[name.len..], ending)) return true;
    }
    return false;
}

/// A level as `slog` names its own, and `TRACE` below them.
fn levelName(level: blackbox.Level) []const u8 {
    return switch (level) {
        .trace => "TRACE",
        .debug => "DEBUG",
        .info => "INFO",
        .warn => "WARN",
        .err => "ERROR",
    };
}

/// A value as a JSON member's.
fn value(w: *Io.Writer, v: blackbox.Value) Io.Writer.Error!void {
    switch (v) {
        .int => |n| try w.print("{d}", .{n}),
        .uint => |n| try w.print("{d}", .{n}),
        .float => |f| {
            if (std.math.isNan(f)) return w.writeAll("\"NaN\"");
            if (std.math.isInf(f)) return w.writeAll(if (f > 0) "\"Infinity\"" else "\"-Infinity\"");
            strand.json.write(w, f, .{}) catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
                else => aegis.assert.never("blackbox: strand spells every finite float"),
            };
        },
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .null => try w.writeAll("null"),
        .text => |t| try text(w, t),
        // A struct's names differ from each other already.
        .object => |object| {
            try w.writeByte('{');
            var it = object.fields();
            var first = true;
            while (it.next()) |member| : (first = false) {
                if (!first) try w.writeByte(',');
                try string(w, member.name);
                try w.writeByte(':');
                try value(w, member.value);
            }
            if (object.cut) try w.writeAll(if (first) "\"…\":null" else ",\"…\":null");
            try w.writeByte('}');
        },
        .list => |list| {
            try w.writeByte('[');
            var it = list.items();
            var first = true;
            while (it.next()) |item| : (first = false) {
                if (!first) try w.writeByte(',');
                try value(w, item);
            }
            if (list.cut) try w.writeAll(if (first) "\"…\"" else ",\"…\"");
            try w.writeByte(']');
        },
    }
}

/// A text as one JSON string, one that was cut ending in `…`.
fn text(w: *Io.Writer, t: blackbox.Text) Io.Writer.Error!void {
    return if (t.cut) stringThen(w, t.bytes, "…") else string(w, t.bytes);
}

/// `bytes` and `ending`, which needs no escape, as one JSON string: the content as strand escapes it,
/// without its quotes, then the ending inside them.
fn stringThen(w: *Io.Writer, bytes: []const u8, ending: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    var inside: Inside = .{ .out = w };
    try string(&inside.writer, bytes);
    try w.writeAll(ending);
    try w.writeByte('"');
}

/// `bytes` as one JSON string, each byte that is not UTF-8 as U+FFFD.
fn string(w: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    strand.json.writeString(w, bytes, .replace) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        error.InvalidUtf8 => aegis.assert.never("blackbox: a string written with .replace is never refused"),
    };
}

/// A writer handing on what it is given but for its first byte and its last: a JSON string's
/// content, without the quotes `writeString` puts round it. Unbuffered, so every byte reaches
/// `drain`; the last is held until another comes, and dropped at the end.
const Inside = struct {
    out: *Io.Writer,
    started: bool = false,
    held: ?u8 = null,
    writer: Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Inside = @fieldParentPtr("writer", w);
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.take(bytes);
            n += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.take(last);
        return n + last.len * splat;
    }

    fn take(self: *Inside, given: []const u8) Io.Writer.Error!void {
        var bytes = given;
        if (!self.started and bytes.len > 0) {
            self.started = true;
            bytes = bytes[1..];
        }
        if (bytes.len == 0) return;
        if (self.held) |b| try self.out.writeByte(b);
        try self.out.writeAll(bytes[0 .. bytes.len - 1]);
        self.held = bytes[bytes.len - 1];
    }
};
