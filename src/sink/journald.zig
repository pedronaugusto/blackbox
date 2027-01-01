//! The journald sink: a record as an entry of systemd's journal, each field of it a field of the entry, so
//! `journalctl SCOPE=http STATUS=500` finds it. Over journald's own protocol, a datagram for an entry
//! (systemd's "Native Journal Protocol"), with no library.
//!
//! An entry has `MESSAGE`, `PRIORITY`, `SCOPE`, `TIME` (the record's own, which journald's stamp may follow by a
//! while), `CODE_FILE`, `CODE_LINE` and `CODE_FUNC` for a call that gave its place, `TRACE_ID` and `SPAN_ID`, and
//! the record's fields under their names in capitals, an object's members behind its name: `REQUEST_METHOD`. A field
//! named as one of the sink's own, or that begins as journald lets none, has `F_` before its name.
//!
//! Every value goes with its length, so nothing in one can begin another field.
const std = @import("std");
const Io = std.Io;
const Writer = Io.Writer;
const Sink = @import("../Sink.zig");
const Record = @import("../Record.zig");
const encode = @import("../encode.zig");
const ids = @import("../ids.zig");
const text = @import("text.zig");
const sending = @import("sending.zig");
const unix_datagram = @import("../sys/unix_datagram.zig");

/// Sends each record to systemd's journal as an entry with fields. Linux.
pub const JournaldSink = struct {
    sink: Sink = .{ .vtable = &vtable },
    /// The entry being written, kept for the next.
    entry: Writer.Allocating,
    sender: unix_datagram.Sender,
    options: Options,
    failure: ?SendError = null,

    pub const Options = struct {
        /// What `journalctl -t` finds the entries by; null leaves it to journald, which takes the program's name.
        identifier: ?[]const u8 = null,
        /// Whether a stack trace is written as files, lines and functions, as `TextSink`'s option says.
        symbols: bool = false,
        /// How long a call waits for a journal that is behind before its record is lost, and counted.
        patience: sending.Patience = sending.default_patience,
        /// Where journald listens.
        path: []const u8 = "/run/systemd/journal/socket",
    };

    /// `NoReceiver`: the path is not there, as where systemd is not.
    pub const OpenError = unix_datagram.OpenError || error{NoReceiver} || Io.Cancelable;
    pub const SendError = unix_datagram.SendError || error{OutOfMemory};

    const vtable: Sink.VTable = .{ .write = write, .flush = flush };

    /// A sink to the journal of this machine, which `gpa` gives the memory of one entry. `Options`' texts are the
    /// caller's and outlive it.
    pub fn open(io: Io, gpa: std.mem.Allocator, options: Options) OpenError!JournaldSink {
        try sending.present(io, options.path);
        return .{ .entry = .init(gpa), .sender = try .open(options.path), .options = options };
    }

    /// Called once the logger no longer writes to the sink.
    pub fn deinit(self: *JournaldSink) void {
        self.sender.close();
        self.entry.deinit();
        self.* = undefined;
    }

    /// Why the last record was lost, until one is taken. Read while nothing logs to the sink; the logger counts
    /// every one (`Logger.sinkStatus`).
    pub fn sendFailure(self: *const JournaldSink) ?SendError {
        return self.failure;
    }

    fn write(sink: *Sink, io: Io, record: *const Record) Sink.WriteError!void {
        const self: *JournaldSink = @alignCast(@fieldParentPtr("sink", sink));
        self.send(io, record) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => |e| {
                self.failure = e;
                return error.WriteFailed;
            },
        };
        self.failure = null;
    }

    fn send(self: *JournaldSink, io: Io, record: *const Record) (SendError || Io.Cancelable)!void {
        self.entry.clearRetainingCapacity();
        render(&self.entry, record, self.options) catch return error.OutOfMemory;
        const entry = self.entry.written();
        sending.unix(io, &self.sender, .{ .bytes = entry }, self.options.patience) catch |err| switch (err) {
            // More than a datagram takes, or than the kernel finds room for in one piece.
            error.MessageOversize, error.SystemResources => {
                var file: unix_datagram.File = try .of(entry);
                defer file.close();
                try sending.unix(io, &self.sender, .{ .file = &file }, self.options.patience);
            },
            else => |e| return e,
        };
    }

    fn flush(_: *Sink, _: Io) Sink.WriteError!void {}
};

/// The names of the sink's own, which no field of a record's takes.
const own_names = [_][]const u8{ "MESSAGE", "PRIORITY", "SYSLOG_IDENTIFIER", "SCOPE", "TIME", "CODE_FILE", "CODE_LINE", "CODE_FUNC", "TRACE_ID", "SPAN_ID" };

/// The longest name journald takes.
const name_max = 64;

/// One record as one entry.
fn render(entry: *Writer.Allocating, record: *const Record, options: JournaldSink.Options) Writer.Error!void {
    const w = &entry.writer;
    try valueOf(entry, "MESSAGE", .{ .text = record.message() }, options);
    try valueOf(entry, "PRIORITY", .{ .uint = text.priority(record.level) }, options);
    if (options.identifier) |identifier| try valueOf(entry, "SYSLOG_IDENTIFIER", .{ .text = .{ .bytes = identifier, .cut = false } }, options);
    try valueOf(entry, "SCOPE", .{ .text = .{ .bytes = record.scope, .cut = false } }, options);
    const time = try Open.begin(entry, "TIME");
    try text.when(w, record.at, null, false);
    try time.end(entry);
    if (record.site.source) |source| {
        try valueOf(entry, "CODE_FILE", .{ .text = .{ .bytes = source.file, .cut = false } }, options);
        try valueOf(entry, "CODE_LINE", .{ .uint = source.line }, options);
        try valueOf(entry, "CODE_FUNC", .{ .text = .{ .bytes = source.fn_name, .cut = false } }, options);
    }
    if (record.trace) |trace| {
        const open = try Open.begin(entry, "TRACE_ID");
        try ids.writeHex(w, trace);
        try open.end(entry);
    }
    if (record.span) |span| {
        const open = try Open.begin(entry, "SPAN_ID");
        try ids.writeHex(w, span);
        try open.end(entry);
    }
    var it = record.fields();
    while (it.next()) |field| try pair(entry, .{ .name = field.name }, field.value, options);
}

/// A field; an object as its members' fields.
fn pair(entry: *Writer.Allocating, path: Path, v: encode.Value, options: JournaldSink.Options) Writer.Error!void {
    if (v == .object and v.object.bytes.len > 0) {
        var it = v.object.fields();
        while (it.next()) |member| try pair(entry, .{ .within = &path, .name = member.name }, member.value, options);
        if (!v.object.cut) return;
        return valueOf(entry, Name.of(path).slice(), .{ .text = .{ .bytes = "", .cut = true } }, options);
    }
    return valueOf(entry, Name.of(path).slice(), v, options);
}

fn valueOf(entry: *Writer.Allocating, name: []const u8, v: encode.Value, options: JournaldSink.Options) Writer.Error!void {
    const open = try Open.begin(entry, name);
    switch (v) {
        // As it is: its length says where it ends.
        .text => |t| {
            try entry.writer.writeAll(t.bytes);
            if (t.cut) try entry.writer.writeAll("…");
        },
        else => try text.value(&entry.writer, v, options.symbols),
    }
    try open.end(entry);
}

/// A field being written: its name, a line break, the length of its value in 8 bytes, the value, a line break.
const Open = struct {
    /// Where the length goes, from the entry's start: the entry may move as it grows.
    length_at: usize,

    fn begin(entry: *Writer.Allocating, name: []const u8) Writer.Error!Open {
        try entry.writer.writeAll(name);
        try entry.writer.writeByte('\n');
        const at = entry.written().len;
        try entry.writer.writeAll(&@as([8]u8, @splat(0)));
        return .{ .length_at = at };
    }

    fn end(open: Open, entry: *Writer.Allocating) Writer.Error!void {
        const written = entry.written();
        std.mem.writeInt(u64, written[open.length_at..][0..8], written.len - open.length_at - 8, .little);
        try entry.writer.writeByte('\n');
    }
};

/// A field's name behind those of the objects that hold it.
const Path = struct {
    within: ?*const Path = null,
    name: []const u8,
};

/// A name as journald takes one: capitals, digits and `_`, the first a capital, 64 at most.
const Name = struct {
    bytes: [name_max]u8 = undefined,
    len: usize = 0,

    fn of(path: Path) Name {
        var name: Name = .{};
        name.add(path);
        const written = name.slice();
        const taken = for (own_names) |own| {
            if (std.mem.eql(u8, own, written)) break true;
        } else false;
        if (!taken and written.len > 0 and std.ascii.isUpper(written[0])) return name;
        var behind: Name = .{};
        behind.put("F_");
        behind.put(written);
        return behind;
    }

    fn add(name: *Name, path: Path) void {
        if (path.within) |outer| {
            name.add(outer.*);
            name.put("_");
        }
        name.put(path.name);
    }

    fn put(name: *Name, bytes: []const u8) void {
        for (bytes[0..@min(bytes.len, name_max - name.len)]) |byte| {
            name.bytes[name.len] = if (std.ascii.isAlphanumeric(byte)) std.ascii.toUpper(byte) else '_';
            name.len += 1;
        }
    }

    fn slice(name: *const Name) []const u8 {
        return name.bytes[0..name.len];
    }
};

const testing = std.testing;
const Site = @import("../Site.zig");

test "a name is one journald takes, and none of the sink's own" {
    const request: Path = .{ .name = "request" };
    try testing.expectEqualStrings("STATUS", Name.of(.{ .name = "status" }).slice());
    try testing.expectEqualStrings("REQUEST_CONTENT_TYPE", Name.of(.{ .within = &request, .name = "content-type" }).slice());
    try testing.expectEqualStrings("F_MESSAGE", Name.of(.{ .name = "message" }).slice());
    try testing.expectEqualStrings("F__PID", Name.of(.{ .name = "_pid" }).slice());
    try testing.expectEqualStrings("F_2ND", Name.of(.{ .name = "2nd" }).slice());
    try testing.expectEqualStrings("F_", Name.of(.{ .name = "" }).slice());
    try testing.expectEqual(name_max, Name.of(.{ .name = &@as([90]u8, @splat('a')) }).slice().len);
}

test "an entry's fields each say their length, whatever a value holds" {
    const site = comptime Site.located(.warn, .http, "slow", .{ .module = "app", .file = "src/a.zig", .fn_name = "serve", .line = 42, .column = 9 });
    var bytes: [Record.header_bytes + 512]u8 = undefined;
    const fields = .{ .status = 200, .path = "/a\nPRIORITY=0", .request = .{ .method = "GET" }, .tags = .{ 1, "x" } };
    const m = encode.measure(fields, 512);
    const p = encode.put(bytes[Record.header_bytes..], fields, &m, 512);
    Record.writeHeader(bytes[0..Record.header_bytes], .{ .site = site, .at = .fromRaw(0), .span = try ids.SpanId.fromRaw(255) }, Record.header_bytes + p.used, p.count);
    const record = Record.read(&bytes);
    var entry: Writer.Allocating = .init(testing.allocator);
    defer entry.deinit();
    try render(&entry, &record, .{ .identifier = "shop" });
    const wanted = [_][2][]const u8{
        .{ "MESSAGE", "slow" },              .{ "PRIORITY", "4" },          .{ "SYSLOG_IDENTIFIER", "shop" }, .{ "SCOPE", "http" },
        .{ "TIME", "1970-01-01T00:00:00Z" }, .{ "CODE_FILE", "src/a.zig" }, .{ "CODE_LINE", "42" },           .{ "CODE_FUNC", "serve" },
        .{ "SPAN_ID", "00000000000000ff" },  .{ "STATUS", "200" },          .{ "PATH", "/a\nPRIORITY=0" },    .{ "REQUEST_METHOD", "GET" },
        .{ "TAGS", "[1,\"x\"]" },
    };
    var rest: []const u8 = entry.written();
    for (wanted) |field| {
        const name_end = std.mem.findScalar(u8, rest, '\n').?;
        try testing.expectEqualStrings(field[0], rest[0..name_end]);
        const len: usize = @intCast(std.mem.readInt(u64, rest[name_end + 1 ..][0..8], .little));
        try testing.expectEqualStrings(field[1], rest[name_end + 9 ..][0..len]);
        try testing.expectEqual('\n', rest[name_end + 9 + len]);
        rest = rest[name_end + 10 + len ..];
    }
    try testing.expectEqual(0, rest.len);
}
