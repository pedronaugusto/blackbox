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
//! The sink writes to any `*Io.Writer`, or to a file it opens and appends to, which it may rotate or open again
//! after another program did (`blackbox.LogFile`).
const std = @import("std");
const aegis = @import("aegis");
const almanac = @import("almanac");
const blackbox = @import("blackbox");
const strand = @import("strand");
const Io = std.Io;
const Sink = blackbox.Sink;
const Record = blackbox.Record;

/// The names of a record's own members, for a reader that wants others than `slog`'s; one that is null is left
/// out of every line. Each differs from the rest, which is the program's to keep.
pub const Names = struct {
    time: ?[]const u8 = "time",
    level: ?[]const u8 = "level",
    scope: ?[]const u8 = "scope",
    msg: ?[]const u8 = "msg",
    source: ?[]const u8 = "source",
    trace: ?[]const u8 = "trace",
    span: ?[]const u8 = "span",
};

/// Writes each record as one JSON object on a line of its own, to a writer or
/// to a file it appends to.
pub const JsonlSink = struct {
    sink: Sink = .{ .vtable = &vtable },
    /// Where the lines go: a writer its caller keeps (`init`), or a file the sink opens by its path and appends
    /// to (`open`).
    output: blackbox.Output,
    options: Options,

    pub const Options = struct {
        /// The names of a record's own members.
        names: Names = .{},
        /// Whether a stack trace is written as files, lines and functions, as `TextSink`'s option says; else as
        /// addresses, `"0x104a2c"`.
        symbols: bool = false,
        /// The zone times are written in; UTC when null.
        zone: ?*const almanac.TimeZone = null,
        /// When the file `open` gives is changed for a new one; never when null. `init` takes none.
        rotation: ?blackbox.LogFile.Rotation = null,
    };

    /// What opening the file fails with.
    pub const OpenError = blackbox.LogFile.OpenError;

    const vtable: Sink.VTable = .{ .write = write, .flush = flushSink };

    /// A sink writing to `writer`, which its caller keeps. The logger flushes it after each turn of
    /// the drain and each record rendered at the call.
    pub fn init(writer: *Io.Writer, options: Options) JsonlSink {
        aegis.assert.invariant(options.rotation == null, "blackbox: a sink over a writer has no file to rotate");
        return .{ .output = .init(writer), .options = options };
    }

    /// A sink appending to the file at `path` in `dir`, created if it is not there, through
    /// `buffer`. `dir`, `path` and `buffer` are the caller's and outlive the sink; `deinit` closes
    /// the file. The sink is used where it was made: it holds the file's writer.
    pub fn open(io: Io, dir: Io.Dir, path: []const u8, buffer: []u8, options: Options) OpenError!JsonlSink {
        return .{ .output = try .open(io, dir, path, buffer, options.rotation), .options = options };
    }

    /// Asks the sink to close its file and open its path again before its next record: after another program
    /// renamed the file. Any task may ask; a sink writing to a writer has nothing to
    /// open, and ignores it, as a closed one does.
    pub fn reopen(self: *JsonlSink) void {
        self.output.reopen();
    }

    /// Why the file's last open failed, while it has none open: its records fail and are counted
    /// (`Logger.sinkStatus`) until an open succeeds, which each record tries. Read while nothing logs to
    /// the sink: a queued logger is stopped first. `Logger.sinkStatus` is for a program still logging.
    pub fn openFailure(self: *const JsonlSink) ?OpenError {
        return self.output.openFailure();
    }

    /// Why the file is not rotated, or an old one not deleted, since that last went well. Read as `openFailure`
    /// is.
    pub fn rotationFailure(self: *const JsonlSink) ?blackbox.LogFile.RotateError {
        return self.output.rotationFailure();
    }

    /// Why `deinit` could not write what was left; null where it could, and before.
    pub fn closeFailure(self: *const JsonlSink) ?blackbox.LogFile.CloseError {
        return self.output.closeFailure();
    }

    /// Hands what the sink holds to the file or the writer. A queued logger is stopped first. With no
    /// file open the sink holds nothing.
    pub fn flush(self: *JsonlSink, io: Io) Io.Writer.Error!void {
        // Each writer holds its own `Io`.
        _ = io;
        return self.output.flush();
    }

    /// Writes what is left, then closes the file; `closeFailure` says why, where it could not be written. A sink
    /// over a writer only flushes it.
    /// Called once the logger no longer writes to it: a record that comes after fails, is counted, and
    /// does not open the file again.
    pub fn deinit(self: *JsonlSink, io: Io) void {
        self.output.deinit(io);
    }

    fn write(sink: *Sink, io: Io, record: *const Record) Sink.WriteError!void {
        const self: *JsonlSink = @alignCast(@fieldParentPtr("sink", sink));
        try self.output.write(io, record.at, Line{ .record = record, .options = self.options });
    }

    /// The logger's flush. A file that is not open has nothing to hand on: a failed open, or a write
    /// after the close, is that write's failure, counted once.
    fn flushSink(sink: *Sink, io: Io) Sink.WriteError!void {
        const self: *JsonlSink = @alignCast(@fieldParentPtr("sink", sink));
        try self.flush(io);
    }
};

const Repeat = blackbox.Record.Repeat;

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
    const names = options.names;
    var object: Object = .{ .w = w };
    if (names.time) |name| {
        try object.member(name, "");
        const offset: ?almanac.Offset = if (options.zone) |zone| zone.offsetAt(record.at) catch null else null;
        try w.writeByte('"');
        almanac.text.writeTimestamp(w, record.at, offset) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            else => try w.print("{d}", .{record.at.raw()}),
        };
        try w.writeByte('"');
    }
    if (names.level) |name| {
        try object.member(name, "");
        try w.print("\"{s}\"", .{levelName(record.level)});
    }
    if (names.scope) |name| {
        try object.member(name, "");
        try writeString(w, record.scope);
    }
    if (names.msg) |name| {
        try object.member(name, "");
        try writeText(w, record.message());
    }
    var it = record.fields();
    var index: usize = 0;
    while (it.next()) |field| : (index += 1) {
        try fieldName(&object, record, names, field.name, index);
        try value(w, field.value, options.symbols);
    }
    if (record.site.source) |source| if (names.source) |name| {
        try object.member(name, "");
        try w.writeAll("{\"function\":");
        try writeString(w, source.fn_name);
        try w.writeAll(",\"file\":");
        try writeString(w, source.file);
        try w.print(",\"line\":{d}}}", .{source.line});
    };
    if (record.trace) |trace| if (names.trace) |name| {
        try object.member(name, "");
        try w.print("\"{x:0>32}\"", .{trace.raw()});
    };
    if (record.span) |span| if (names.span) |name| {
        try object.member(name, "");
        try w.print("\"{x:0>16}\"", .{span.raw()});
    };
    try w.writeAll(if (object.first) "{}\n" else "}\n");
}

/// An object as its members are written.
const Object = struct {
    w: *Io.Writer,
    first: bool = true,

    /// A member's name, `name` and `ending`, which needs no escape, up to its value.
    fn member(object: *Object, name: []const u8, ending: []const u8) Io.Writer.Error!void {
        try object.w.writeByte(if (object.first) '{' else ',');
        object.first = false;
        try writeStringThen(object.w, name, ending);
        try object.w.writeByte(':');
    }
};

/// The name of field `index` as a member: `name`, or where the record has given that already, `name` with
/// the first number after it that is no other field's name and not given yet.
fn fieldName(object: *Object, record: *const Record, names: Names, name: []const u8, index: usize) Io.Writer.Error!void {
    var buffer: [Repeat.max_len]u8 = undefined;
    return object.member(name, Repeat.ending(record, name, index, isOwn(record, names, name), &buffer));
}

/// Whether `name` is one of the members the record has beside its fields.
fn isOwn(record: *const Record, names: Names, name: []const u8) bool {
    for ([_]?[]const u8{
        names.time,
        names.level,
        names.scope,
        names.msg,
        if (record.site.source != null) names.source else null,
        if (record.trace != null) names.trace else null,
        if (record.span != null) names.span else null,
    }) |own| if (own) |o| if (std.mem.eql(u8, name, o)) return true;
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
fn value(w: *Io.Writer, v: blackbox.Value, symbols: bool) Io.Writer.Error!void {
    switch (v) {
        .int => |n| try w.print("{d}", .{n}),
        .uint => |n| try w.print("{d}", .{n}),
        .float => |f| try writeFloat(w, f),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .null => try w.writeAll("null"),
        .text => |t| try writeText(w, t),
        .stack => |stack| {
            try w.writeByte('[');
            var frames = stack;
            var first = true;
            while (frames.next()) |address| : (first = false) {
                if (!first) try w.writeByte(',');
                var buffer: [blackbox.symbols.max_len]u8 = undefined;
                try writeString(w, blackbox.symbols.text(&buffer, address, symbols));
            }
            if (stack.cut) try w.writeAll(if (first) "\"…\"" else ",\"…\"");
            try w.writeByte(']');
        },
        // A struct's names differ from each other already.
        .object => |object| {
            try w.writeByte('{');
            var it = object.fields();
            var first = true;
            while (it.next()) |member| : (first = false) {
                if (!first) try w.writeByte(',');
                try writeString(w, member.name);
                try w.writeByte(':');
                try value(w, member.value, symbols);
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
                try value(w, item, symbols);
            }
            if (list.cut) try w.writeAll(if (first) "\"…\"" else ",\"…\"");
            try w.writeByte(']');
        },
    }
}

/// A float as a JSON number, or as the string `NaN`, `Infinity` or `-Infinity`, which JSON has no number for.
pub fn writeFloat(w: *Io.Writer, f: f64) Io.Writer.Error!void {
    if (std.math.isNan(f)) return w.writeAll("\"NaN\"");
    if (std.math.isInf(f)) return w.writeAll(if (f > 0) "\"Infinity\"" else "\"-Infinity\"");
    strand.json.write(w, f, .{}) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        else => aegis.assert.never("blackbox: strand spells every finite float"),
    };
}

/// A text as one JSON string, one that was cut ending in `…`.
pub fn writeText(w: *Io.Writer, t: blackbox.Text) Io.Writer.Error!void {
    return if (t.cut) writeStringThen(w, t.bytes, "…") else writeString(w, t.bytes);
}

/// `bytes` and `ending`, which needs no escape, as one JSON string: the content as strand escapes it,
/// without its quotes, then the ending inside them. DEL and the control characters of Latin-1, which JSON lets
/// stand, are written `\u00..`: a terminal the line is read in would act on them.
pub fn writeStringThen(w: *Io.Writer, bytes: []const u8, ending: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    var rest = bytes;
    while (findControl(rest)) |found| {
        try inside(w, rest[0..found.at]);
        try w.print("\\u00{x:0>2}", .{found.character});
        rest = rest[found.at + found.len ..];
    }
    try inside(w, rest);
    try w.writeAll(ending);
    try w.writeByte('"');
}

/// `bytes` as one JSON string, each byte that is not UTF-8 as U+FFFD.
pub fn writeString(w: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    return writeStringThen(w, bytes, "");
}

/// The first DEL or control character of Latin-1. In UTF-8 the second is 0xc2 and the character itself, and no
/// other character has an 0xc2 in it, so a text is never parted inside one.
fn findControl(bytes: []const u8) ?struct { at: usize, len: usize, character: u8 } {
    for (bytes, 0..) |byte, i| {
        if (byte == 0x7f) return .{ .at = i, .len = 1, .character = byte };
        if (byte != 0xc2 or i + 1 == bytes.len) continue;
        const next = bytes[i + 1];
        if (next >= 0x80 and next <= 0x9f) return .{ .at = i, .len = 2, .character = next };
    }
    return null;
}

/// `bytes` as the inside of a JSON string.
fn inside(w: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    var within: Inside = .{ .out = w };
    strand.json.writeString(&within.writer, bytes, .replace) catch |err| switch (err) {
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
