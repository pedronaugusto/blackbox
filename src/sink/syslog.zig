//! The syslog sink: a record as one message to this machine's syslog daemon, or to one over UDP.
//!
//! To a daemon at a path, in the form its own C library sends it (RFC 3164's):
//!
//!   <14>Nov 17 16:32:02 shop[4711]: http: answered status=200
//!
//! Over UDP, in RFC 5424's, which has the year, the zone and the machine:
//!
//!   <14>1 2026-11-17T16:32:02.123Z web-1 shop 4711 - - http: answered status=200
//!
//! The message is the text sink's line without its time and level, escaped as that is, so it is one line. One longer
//! than the caller's buffer, or than the system takes in one datagram, is cut and ends in `…`.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const Writer = Io.Writer;
const aegis = @import("aegis");
const almanac = @import("almanac");
const Sink = @import("../Sink.zig");
const Record = @import("../Record.zig");
const text = @import("text.zig");
const sending = @import("sending.zig");
const process = @import("../sys/process.zig");
const unix_datagram = @import("../sys/unix_datagram.zig");

const os = builtin.target.os.tag;

/// What part of a system a message is from (RFC 5424, 6.2.1).
pub const Facility = enum(u8) {
    kern = 0,
    user = 1,
    mail = 2,
    daemon = 3,
    auth = 4,
    syslog = 5,
    lpr = 6,
    news = 7,
    uucp = 8,
    cron = 9,
    authpriv = 10,
    ftp = 11,
    local0 = 16,
    local1 = 17,
    local2 = 18,
    local3 = 19,
    local4 = 20,
    local5 = 21,
    local6 = 22,
    local7 = 23,
};

/// The daemon records go to.
pub const Destination = union(enum) {
    /// This machine's, at its system's path: `/dev/log` on Linux, `/var/run/syslog` on macOS, `/var/run/log` on
    /// the BSDs. Windows has none.
    local,
    /// The one listening at a path of its own.
    path: []const u8,
    /// One over UDP, whose port is 514 as a rule. A message it never gets is lost, and nobody is told.
    udp: Io.net.IpAddress,
};

/// Sends each record to a syslog daemon as one message.
pub const SyslogSink = struct {
    sink: Sink = .{ .vtable = &vtable },
    buffer: []u8,
    to: To,
    options: Options,
    failure: ?SendError = null,

    pub const Options = struct {
        /// The program's name, which a daemon's rules go by. Of printable ASCII and at most 48 bytes; what is not
        /// is sent as `_`, and what is past them left out.
        identifier: []const u8,
        to: Destination = .local,
        facility: Facility = .user,
        /// This machine's name in a message over UDP; null says it is not known, and the receiver goes by the
        /// address it came from.
        hostname: ?[]const u8 = null,
        /// The zone a message's time is in; UTC when null. RFC 3164's says none, and is read as the daemon's own.
        zone: ?*const almanac.TimeZone = null,
        /// What follows the program's name, as `TextSink`'s option says.
        columns: []const text.Column = &.{ .scope, .message, .fields, .source, .ids },
        /// Whether a stack trace is written as files, lines and functions, as `TextSink`'s option says.
        symbols: bool = false,
        /// How long a call waits for a daemon on this machine that is behind before its record is lost, and counted.
        patience: sending.Patience = sending.default_patience,
    };

    /// Private: what is open to the daemon.
    pub const To = union(enum) {
        unix: unix_datagram.Sender,
        udp: struct { socket: Socket, address: Io.net.IpAddress },
    };

    /// `NoReceiver`: nothing is at the path. `Unsupported`: `.local` where the system has no syslog.
    pub const OpenError = unix_datagram.OpenError || error{NoReceiver} || Io.net.IpAddress.BindError;
    pub const SendError = unix_datagram.SendError || Io.net.Socket.SendError;

    const vtable: Sink.VTable = .{ .write = write, .flush = flush };

    /// The least a buffer holds, which every receiver takes (RFC 5424, 6.1).
    pub const min_buffer = 480;

    /// A sink that writes each message in `buffer`, the caller's, as long as a message may be: 2 KiB is what RFC 5424
    /// asks every receiver to take. The buffer and `Options`' texts outlive the sink.
    pub fn open(io: Io, buffer: []u8, options: Options) OpenError!SyslogSink {
        aegis.assert.invariant(buffer.len >= min_buffer, "blackbox: a syslog sink's buffer holds 480 bytes at least");
        const to: To = switch (options.to) {
            .local => .{ .unix = try at(io, localPath() orelse return error.Unsupported) },
            .path => |path| .{ .unix = try at(io, path) },
            .udp => |address| udp: {
                const from = anyPort(&address);
                break :udp .{ .udp = .{ .address = address, .socket = .init(try from.bind(io, .{ .mode = .dgram })) } };
            },
        };
        return .{ .buffer = buffer, .to = to, .options = options };
    }

    fn at(io: Io, path: []const u8) OpenError!unix_datagram.Sender {
        try sending.present(io, path);
        return .open(path);
    }

    /// Called once the logger no longer writes to the sink.
    pub fn deinit(self: *SyslogSink, io: Io) void {
        switch (self.to) {
            .unix => |*sender| sender.close(),
            .udp => |*udp| udp.socket.deinit(io),
        }
        self.* = undefined;
    }

    /// Why the last record was lost, until one is sent. Read while nothing logs to the sink; the logger counts every
    /// one (`Logger.sinkStatus`).
    pub fn sendFailure(self: *const SyslogSink) ?SendError {
        return self.failure;
    }

    fn write(sink: *Sink, io: Io, record: *const Record) Sink.WriteError!void {
        const self: *SyslogSink = @alignCast(@fieldParentPtr("sink", sink));
        var message = render(self.buffer, record, self.options, if (self.to == .udp) .rfc5424 else .rfc3164, process.id());
        while (true) {
            self.send(io, message) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.MessageOversize => if (message.len >= 2 * min_buffer) {
                    message = cut(self.buffer, message.len / 2);
                    continue;
                } else return self.lose(err),
                else => return self.lose(err),
            };
            self.failure = null;
            return;
        }
    }

    fn lose(self: *SyslogSink, err: SendError) Sink.WriteError {
        self.failure = err;
        return error.WriteFailed;
    }

    fn send(self: *SyslogSink, io: Io, message: []const u8) SendError!void {
        switch (self.to) {
            .unix => |*sender| try sending.unix(io, sender, .{ .bytes = message }, self.options.patience),
            .udp => |*udp| try udp.socket.borrow().send(io, &udp.address, message),
        }
    }

    fn flush(_: *Sink, _: Io) Sink.WriteError!void {}
};

/// Private: the socket messages go over UDP from.
pub const Socket = aegis.own.OwnedIo(Io.net.Socket, closeSocket);

fn closeSocket(socket: *Io.net.Socket, io: Io) void {
    socket.close(io);
}

fn localPath() ?[]const u8 {
    return switch (os) {
        .linux, .openbsd => "/dev/log",
        .freebsd, .netbsd, .dragonfly => "/var/run/log",
        else => if (os.isDarwin()) "/var/run/syslog" else null,
    };
}

/// Any port of any address of the family `address` is of.
fn anyPort(address: *const Io.net.IpAddress) Io.net.IpAddress {
    return switch (address.*) {
        .ip4 => .{ .ip4 = .unspecified(0) },
        .ip6 => .{ .ip6 = .unspecified(0) },
    };
}

const Form = enum { rfc3164, rfc5424 };

/// What a message that did not fit ends in.
const ellipsis = "…";

/// One record as one message in `buffer`, cut where it does not fit.
fn render(buffer: []u8, record: *const Record, options: SyslogSink.Options, form: Form, pid: u32) []const u8 {
    var w: Writer = .fixed(buffer);
    put(&w, record, options, form, pid) catch return cut(buffer, buffer.len);
    return w.buffered();
}

/// The message in `buffer`, no longer than `len`, its end marked. No character is cut in half.
fn cut(buffer: []u8, len: usize) []const u8 {
    var end = len - ellipsis.len;
    while (end > 0 and buffer[end] & 0xc0 == 0x80) end -= 1;
    @memcpy(buffer[end..][0..ellipsis.len], ellipsis);
    return buffer[0 .. end + ellipsis.len];
}

/// RFC 3164's time, as the C library writes it: a day under ten has a space before it.
const local_time: almanac.Pattern(almanac.DateTime, .write) = .literal("%b %e %T ");

fn put(w: *Writer, record: *const Record, options: SyslogSink.Options, form: Form, pid: u32) Writer.Error!void {
    try w.print("<{d}>", .{@as(u32, @backingInt(options.facility)) * 8 + text.priority(record.level)});
    const offset: almanac.Offset = if (options.zone) |zone| zone.offsetAt(record.at) catch .utc else .utc;
    switch (form) {
        .rfc3164 => {
            // A time past the calendar's years is left out: the daemon gives a message without one its own.
            const civil: ?almanac.DateTime = if (almanac.instant.toDateTime(record.at, offset)) |at| at else |err| switch (err) {
                error.OutOfRange => null,
            };
            if (civil) |at| try w.print("{f}", .{local_time.of(at, .{})});
            try identifier(w, options.identifier);
            try w.print("[{d}]: ", .{pid});
        },
        .rfc5424 => {
            try w.writeAll("1 ");
            // Six digits of a second are what it takes.
            const at = record.at.floor(.literal("1us"));
            almanac.text.writeTimestamp(w, at, if (options.zone == null) null else offset) catch |err| switch (err) {
                error.WriteFailed => return error.WriteFailed,
                else => try w.writeByte('-'),
            };
            try w.writeByte(' ');
            try printable(w, options.hostname orelse "", 255);
            try w.writeByte(' ');
            try identifier(w, options.identifier);
            try w.print(" {d} - - ", .{pid});
        },
    }
    try text.renderRow(w, record, .{ .columns = options.columns, .zone = options.zone, .symbols = options.symbols });
}

fn identifier(w: *Writer, name: []const u8) Writer.Error!void {
    try printable(w, name, 48);
}

/// `name` as printable ASCII without a space, at most `most` of it, and `-` for none.
fn printable(w: *Writer, name: []const u8, most: usize) Writer.Error!void {
    if (name.len == 0) return w.writeByte('-');
    for (name[0..@min(name.len, most)]) |byte| try w.writeByte(if (byte > ' ' and byte < 0x7f) byte else '_');
}

const testing = std.testing;
const Site = @import("../Site.zig");
const encode = @import("../encode.zig");

fn rendered(buffer: []u8, fields: anytype, options: SyslogSink.Options, form: Form) []const u8 {
    return renderedAt(buffer, .fromRaw(1_699_351_330_123_456_789), fields, options, form);
}

fn renderedAt(buffer: []u8, at: almanac.Timestamp, fields: anytype, options: SyslogSink.Options, form: Form) []const u8 {
    var bytes: [Record.header_bytes + 2048]u8 = undefined;
    const m = encode.measure(fields, 2048);
    const p = encode.put(bytes[Record.header_bytes..], fields, &m, 2048);
    Record.writeHeader(bytes[0..Record.header_bytes], .{ .site = Site.of(.warn, .http, "slow"), .at = at }, Record.header_bytes + p.used, p.count);
    const record = Record.read(&bytes);
    return render(buffer, &record, options, form, 4711);
}

test "a message in the form of a daemon's own machine, and in RFC 5424's" {
    var buffer: [512]u8 = undefined;
    try testing.expectEqualStrings("<28>Nov  7 10:02:10 my_shop[4711]: http: slow n=1", rendered(&buffer, .{ .n = 1 }, .{ .identifier = "my shop", .facility = .daemon }, .rfc3164));
    try testing.expectEqualStrings("<132>1 2023-11-07T10:02:10.123456Z - shop 4711 - - http: slow n=1", rendered(&buffer, .{ .n = 1 }, .{ .identifier = "shop", .facility = .local0 }, .rfc5424));
    try testing.expectEqualStrings("<12>1 2023-11-07T10:02:10.123456Z web-1 shop 4711 - - http: slow to=\"a\\x0a<0>b\"", rendered(&buffer, .{ .to = "a\n<0>b" }, .{ .identifier = "shop", .hostname = "web-1" }, .rfc5424));
    // A name of nothing is none: the parts are told by their place.
    try testing.expectEqualStrings("<12>1 2023-11-07T10:02:10.123456Z - - 4711 - - http: slow", rendered(&buffer, .{}, .{ .identifier = "", .hostname = "" }, .rfc5424));
}

test "a message whose time no calendar has is sent without one" {
    var buffer: [512]u8 = undefined;
    const at: almanac.Timestamp = .fromRaw(std.math.maxInt(i96));
    try testing.expectEqualStrings("<12>shop[4711]: http: slow", renderedAt(&buffer, at, .{}, .{ .identifier = "shop" }, .rfc3164));
    try testing.expectEqualStrings("<12>1 - - shop 4711 - - http: slow", renderedAt(&buffer, at, .{}, .{ .identifier = "shop" }, .rfc5424));
}

test "a message past its buffer is cut between two characters, and says so" {
    var buffer: [SyslogSink.min_buffer]u8 = undefined;
    const long: [600][2]u8 = @splat("\u{e9}".*);
    const whole = rendered(&buffer, .{ .to = @as([]const u8, std.mem.asBytes(&long)) }, .{ .identifier = "shop" }, .rfc3164);
    try testing.expect(whole.len > buffer.len - 4 and whole.len <= buffer.len);
    try testing.expect(std.mem.endsWith(u8, whole, "\u{e9}…"));
    try testing.expect(std.unicode.utf8ValidateSlice(whole));
    const half = cut(&buffer, whole.len / 2);
    try testing.expect(half.len <= whole.len / 2);
    try testing.expect(std.unicode.utf8ValidateSlice(half));
}
