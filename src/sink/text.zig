//! The text sink: a record as one line in logfmt's shape, after its time, level, scope and message:
//!
//!   2026-11-17T16:32:02.123Z INFO  http: answered status=200 took=1ms200us trace=4bf9… span=00f0…
//!
//! and, for a call that gave its place (`log.at(@src())`), ` source=src/main.zig:42` before the ids.
//!
//! An object is written flat, a field for each of its members, `request.method=GET`, and a list as
//! `[1,2,"a b"]`, an object in it as `{k=1,v="x"}`. Where the record's limit left out members, `…` stands for them.
//!
//! A value is written bare where it can be read back bare, else quoted with `\"`, `\\` and control
//! bytes as `\x..`; a message's control bytes are escaped the same way, so a field cannot forge a
//! line. A text the record's limit cut is followed by `…`, a value's after its quotes. Colour is the
//! caller's terminal mode; blackbox reads no environment.
const std = @import("std");
const aegis = @import("aegis");
const almanac = @import("almanac");
const Sink = @import("../Sink.zig");
const Output = @import("Output.zig");
const LogFile = @import("LogFile.zig");
const Record = @import("../Record.zig");
const encode = @import("../encode.zig");
const ids = @import("../ids.zig");
const Terminal = std.Io.Terminal;

/// Writes each record as one line for a person to read, in colour where the
/// terminal takes it: to a writer of the caller's (`init`), or to a file it
/// opens and appends to (`open`).
pub const TextSink = struct {
    sink: Sink = .{ .vtable = &vtable },
    output: Output,
    options: Options,

    pub const Options = struct {
        /// `std.Io.Terminal.Mode.detect(io, file, NO_COLOR, CLICOLOR_FORCE)` with the environment the
        /// program read.
        color: Terminal.Mode = .no_color,
        /// The zone times are written in; UTC when null.
        zone: ?*const almanac.TimeZone = null,
        /// When the file `open` gives is changed for a new one; never when null. `init` takes none.
        rotation: ?LogFile.Rotation = null,
    };

    const vtable: Sink.VTable = .{ .write = write, .flush = flushSink };

    /// A sink writing to `writer`, which its caller keeps and which outlives it, flushed after each record.
    pub fn init(writer: *std.Io.Writer, options: Options) TextSink {
        aegis.assert.invariant(options.rotation == null, "blackbox: a sink over a writer has no file to rotate");
        return .{ .output = .init(writer), .options = options };
    }

    /// A sink appending to the file at `path` in `dir`, made if it is not there, through `buffer`. The three
    /// are the caller's and outlive the sink, which is used where it was made. The logger flushes it after
    /// each turn of the drain and each record rendered at the call; `deinit` closes the file.
    pub fn open(io: std.Io, dir: std.Io.Dir, path: []const u8, buffer: []u8, options: Options) LogFile.OpenError!TextSink {
        return .{ .output = try .open(io, dir, path, buffer, options.rotation), .options = options };
    }

    /// Hands what the sink holds to the writer's own place or the file, and gives its error. A queued logger is
    /// stopped first.
    pub fn flush(self: *TextSink) std.Io.Writer.Error!void {
        return self.output.flush();
    }

    /// Writes what is left as best it can, then closes a file. Called once the logger no longer writes to the
    /// sink: a record that comes after fails and is counted.
    pub fn deinit(self: *TextSink, io: std.Io) void {
        self.output.deinit(io);
    }

    /// Asks the sink to open its path again before its next record, after another program renamed the file. Any
    /// task may ask.
    pub fn reopen(self: *TextSink) void {
        self.output.reopen();
    }

    /// Why the file's last open failed, while none is open. Read while nothing logs to the sink.
    pub fn openFailure(self: *const TextSink) ?LogFile.OpenError {
        return self.output.openFailure();
    }

    /// Why the file is not rotated, or an old one not deleted, since that last went well. Read while nothing logs
    /// to the sink.
    pub fn rotationFailure(self: *const TextSink) ?LogFile.RotateError {
        return self.output.rotationFailure();
    }

    fn write(sink: *Sink, io: std.Io, record: *const Record) Sink.WriteError!void {
        const self: *TextSink = @alignCast(@fieldParentPtr("sink", sink));
        const whole: Line = .{ .record = record, .options = self.options };
        switch (self.options.color) {
            .no_color, .escape_codes => try self.output.write(io, record.at, whole),
            // Its colours are set on the console between a line's parts.
            .windows_api => try self.output.writeThrough(io, record.at, whole),
        }
        if (self.output.to == .writer) try self.output.flush();
    }

    fn flushSink(sink: *Sink, io: std.Io) Sink.WriteError!void {
        _ = io;
        const self: *TextSink = @alignCast(@fieldParentPtr("sink", sink));
        try self.output.flush();
    }
};

/// A record as the line `render` writes.
const Line = struct {
    record: *const Record,
    options: TextSink.Options,

    pub fn writeTo(l: Line, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return render(w, l.record, l.options);
    }
};

/// One record as one line, its newline included.
pub fn render(w: *std.Io.Writer, record: *const Record, options: TextSink.Options) std.Io.Writer.Error!void {
    const t: Terminal = .{ .writer = w, .mode = options.color };
    const offset: ?almanac.Offset = if (options.zone) |zone| zone.offsetAt(record.at) catch null else null;
    try color(t, .dim);
    almanac.text.writeTimestamp(w, record.at, offset) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        else => try w.print("{d}", .{record.at.raw()}),
    };
    try color(t, .reset);
    try w.writeByte(' ');
    try color(t, switch (record.level) {
        .trace => .bright_black,
        .debug => .blue,
        .info => .green,
        .warn => .yellow,
        .err => .red,
    });
    try w.writeAll(record.level.label());
    try color(t, .reset);
    try w.writeByte(' ');
    try w.writeAll(record.scope);
    try w.writeAll(": ");
    const message = record.message();
    try escaped(w, message.bytes);
    if (message.cut) try w.writeAll("…");
    var it = record.fields();
    while (it.next()) |field| try pair(t, .{ .name = field.name }, field.value);
    if (record.site.source) |source| {
        try w.writeAll(" source=");
        try value(w, .{ .text = .{ .bytes = source.file, .cut = false } });
        try w.print(":{d}", .{source.line});
    }
    if (record.trace) |trace| {
        try w.writeAll(" trace=");
        try ids.writeHex(w, trace);
    }
    if (record.span) |span| {
        try w.writeAll(" span=");
        try ids.writeHex(w, span);
    }
    try w.writeByte('\n');
}

/// A colour, or with no colour mode nothing; a colour that cannot be set fails the write.
fn color(t: Terminal, c: Terminal.Color) std.Io.Writer.Error!void {
    t.setColor(c) catch |err| switch (err) {
        error.WriteFailed, error.Canceled, error.Unexpected => return error.WriteFailed,
    };
}

/// A field's name behind those of the objects that hold it.
const Path = struct {
    within: ?*const Path = null,
    name: []const u8,

    fn write(path: Path, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (path.within) |outer| {
            try outer.write(w);
            try w.writeByte('.');
        }
        try key(w, path.name);
    }
};

/// A field, after a space; an object as its members' fields.
fn pair(t: Terminal, path: Path, v: encode.Value) std.Io.Writer.Error!void {
    if (v == .object and v.object.bytes.len > 0) {
        var it = v.object.fields();
        while (it.next()) |member| try pair(t, .{ .within = &path, .name = member.name }, member.value);
        if (!v.object.cut) return;
        try pairName(t, path);
        return t.writer.writeAll("…");
    }
    try pairName(t, path);
    try value(t.writer, v);
}

fn pairName(t: Terminal, path: Path) std.Io.Writer.Error!void {
    try t.writer.writeByte(' ');
    try color(t, .dim);
    try path.write(t.writer);
    try t.writer.writeByte('=');
    try color(t, .reset);
}

fn key(w: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    for (name) |b| try w.writeByte(if (bare(b)) b else '_');
}

/// A value: numbers and booleans as they are, `null`, a text bare where it can be, a list in brackets and an
/// object in braces.
pub fn value(w: *std.Io.Writer, v: encode.Value) std.Io.Writer.Error!void {
    switch (v) {
        .object => |object| {
            try w.writeByte('{');
            var it = object.fields();
            var first = true;
            while (it.next()) |member| : (first = false) {
                if (!first) try w.writeByte(',');
                try key(w, member.name);
                try w.writeByte('=');
                try item(w, member.value);
            }
            if (object.cut) try w.writeAll(if (first) "…" else ",…");
            try w.writeByte('}');
        },
        .list => |list| {
            try w.writeByte('[');
            var it = list.items();
            var first = true;
            while (it.next()) |one| : (first = false) {
                if (!first) try w.writeByte(',');
                try item(w, one);
            }
            if (list.cut) try w.writeAll(if (first) "…" else ",…");
            try w.writeByte(']');
        },
        .int => |n| try w.print("{d}", .{n}),
        .uint => |n| try w.print("{d}", .{n}),
        .float => |f| try w.print("{d}", .{f}),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .null => try w.writeAll("null"),
        .text => |text| {
            if (!text.cut and text.bytes.len > 0 and for (text.bytes) |b| {
                if (!bare(b)) break false;
            } else true) return w.writeAll(text.bytes);
            try quoted(w, text);
        },
    }
}

/// A value in a list or in braces: a text always in quotes, since a comma or a bracket in it would end it.
fn item(w: *std.Io.Writer, v: encode.Value) std.Io.Writer.Error!void {
    return if (v == .text) quoted(w, v.text) else value(w, v);
}

fn quoted(w: *std.Io.Writer, text: encode.Text) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (text.bytes) |b| switch (b) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        else => if (b < 0x20 or b == 0x7f) try w.print("\\x{x:0>2}", .{b}) else try w.writeByte(b),
    };
    try w.writeByte('"');
    if (text.cut) try w.writeAll("…");
}

/// Whether a byte may stand in a bare value: printable, and not a space, `=` or `"`.
fn bare(b: u8) bool {
    return b > 0x20 and b != 0x7f and b != '=' and b != '"' and b != '\\';
}

/// A message, its control bytes as `\x..` and backslashes doubled.
fn escaped(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |b| {
        if (b < 0x20 or b == 0x7f) try w.print("\\x{x:0>2}", .{b}) else if (b == '\\') try w.writeAll("\\\\") else try w.writeByte(b);
    }
}

const testing = std.testing;
const expect = @import("shakedown").expect;
const Site = @import("../Site.zig");

fn line(fields: anytype, head: Record.Head, options: TextSink.Options) ![]u8 {
    var bytes: [Record.header_bytes + 512]u8 = undefined;
    const m = encode.measure(fields, 512);
    const p = encode.put(bytes[Record.header_bytes..], fields, &m, 512);
    Record.writeHeader(bytes[0..Record.header_bytes], head, Record.header_bytes + p.used, p.count);
    const r = Record.read(&bytes);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try render(&out.writer, &r, options);
    return out.toOwnedSlice();
}

test "a record as one logfmt line" {
    const at = almanac.Timestamp.fromRaw(1_700_000_000_123_000_000);
    const text = try line(.{ .status = 200, .path = "/a b", .ok = true, .nothing = null }, .{ .site = Site.of(.info, .http, "answered"), .at = at, .span = try ids.SpanId.fromRaw(255) }, .{});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("2023-11-14T22:13:20.123Z INFO  http: answered status=200 path=\"/a b\" ok=true nothing=null span=00000000000000ff\n", text);
}

test "a site's place is written after its fields" {
    const site = comptime Site.located(.info, .http, "answered", .{ .module = "app", .file = "src/my main.zig", .fn_name = "serve", .line = 42, .column = 9 });
    const text = try line(.{ .status = 200 }, .{ .site = site, .at = .fromRaw(0) }, .{});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("1970-01-01T00:00:00Z INFO  http: answered status=200 source=\"src/my main.zig\":42\n", text);
}

test "an object is written flat, and a list in brackets" {
    const site = Site.of(.info, .http, "answered");
    const text = try line(.{
        .request = .{ .method = "GET", .peer = .{ .port = 443 }, .headers = struct {}{} },
        .tags = .{ "a,b", 2, null, .{}, .{ .k = "v w", .n = 1 } },
        .after = true,
    }, .{ .site = site, .at = .fromRaw(0) }, .{});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("1970-01-01T00:00:00Z INFO  http: answered request.method=GET request.peer.port=443 request.headers={} tags=[\"a,b\",2,null,[],{k=\"v w\",n=1}] after=true\n", text);
    // Items past the limit of 512 bytes that `line` sets.
    const long: [80]u64 = @splat(7);
    const cut = try line(.{ .o = .{ .items = long, .gone = 1 } }, .{ .site = site, .at = .fromRaw(0) }, .{});
    defer testing.allocator.free(cut);
    try testing.expect(std.mem.endsWith(u8, cut, ",7,7,…] o=…\n"));
}

test "a field cannot forge a line" {
    const at = almanac.Timestamp.fromRaw(0);
    const site = Site.of(.warn, .default, "bad\ninput");
    const text = try line(.{ .value = "x\n1970-01-01T00:00:00Z ERROR forged=\"yes\"" }, .{ .site = site, .at = at }, .{});
    defer testing.allocator.free(text);
    try expect.equal(@as(usize, 1), std.mem.count(u8, text, "\n"));
    try testing.expectEqualStrings("1970-01-01T00:00:00Z WARN  default: bad\\x0ainput value=\"x\\x0a1970-01-01T00:00:00Z ERROR forged=\\\"yes\\\"\"\n", text);
}

test "colour comes from the caller's mode" {
    const site = Site.of(.err, .db, "down");
    const text = try line(.{}, .{ .site = site, .at = .fromRaw(0) }, .{ .color = .escape_codes });
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "\x1b[31mERROR\x1b[0m") != null);
}
