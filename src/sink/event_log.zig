//! The Windows event log sink: a record as one event of a source, an error's type `Error`, a warning's `Warning` and
//! any other's `Information`. The event's text is the text sink's line without its time and level.
//!
//! An event names a source, and the viewer takes the words around an event's text from a message file the source is
//! registered with. Once for a machine, by an administrator:
//!
//!   New-EventLog -LogName Application -Source shop
//!
//! It registers the message file that comes with Windows' .NET, whose every message is the event's text alone. Of a
//! source that is not registered the events are in the Application log all the same, the text after a line that says
//! its description cannot be found.
const std = @import("std");
const Io = std.Io;
const Writer = Io.Writer;
const Sink = @import("../Sink.zig");
const Record = @import("../Record.zig");
const text = @import("text.zig");
const event_log = @import("../sys.zig").event_log;

/// Writes each record to the Windows event log as one event. Windows.
pub const EventLogSink = struct {
    sink: Sink = .{ .vtable = &vtable },
    gpa: std.mem.Allocator,
    line: Writer.Allocating,
    source: event_log.Source,
    options: Options,
    failure: ?ReportError = null,

    pub const Options = struct {
        /// The name the events are under.
        source: []const u8,
        /// Every event's number. The message file `New-EventLog` registers has a message for each up to 65535.
        id: u16 = 1,
        /// What an event's text holds, as `TextSink`'s option says.
        columns: []const text.Column = &.{ .scope, .message, .fields, .source, .ids },
        /// Whether a stack trace is written as files, lines and functions, as `TextSink`'s option says.
        symbols: bool = false,
    };

    pub const OpenError = event_log.OpenError || error{ OutOfMemory, InvalidUtf8 };
    pub const ReportError = event_log.ReportError || error{OutOfMemory};

    const vtable: Sink.VTable = .{ .write = write, .flush = flush };

    /// A sink to this machine's event log, which `gpa` gives the memory of one event. `Unsupported` on every other
    /// system.
    pub fn open(gpa: std.mem.Allocator, options: Options) OpenError!EventLogSink {
        const name = try std.unicode.utf8ToUtf16LeAllocZ(gpa, options.source);
        defer gpa.free(name);
        return .{ .gpa = gpa, .line = .init(gpa), .source = try .open(name), .options = options };
    }

    /// Called once the logger no longer writes to the sink.
    pub fn deinit(self: *EventLogSink) void {
        self.source.close();
        self.line.deinit();
        self.* = undefined;
    }

    /// Why the last record was lost, until one is written. Read while nothing logs to the sink; the logger counts
    /// every one (`Logger.sinkStatus`).
    pub fn reportFailure(self: *const EventLogSink) ?ReportError {
        return self.failure;
    }

    fn write(sink: *Sink, _: Io, record: *const Record) Sink.WriteError!void {
        const self: *EventLogSink = @alignCast(@fieldParentPtr("sink", sink));
        self.report(record) catch |err| {
            self.failure = err;
            return error.WriteFailed;
        };
        self.failure = null;
    }

    fn report(self: *EventLogSink, record: *const Record) ReportError!void {
        self.line.clearRetainingCapacity();
        text.renderRow(&self.line.writer, record, .{ .columns = self.options.columns, .symbols = self.options.symbols }) catch return error.OutOfMemory;
        const wide = try eventText(self.gpa, self.line.written());
        defer self.gpa.free(wide);
        const kind: event_log.Kind = switch (record.level) {
            .trace, .debug, .info => .information,
            .warn => .warning,
            .err => .err,
        };
        try self.source.report(kind, self.options.id, wide);
    }

    fn flush(_: *Sink, _: Io) Sink.WriteError!void {}
};

/// The longest text an event takes, in UTF-16 units.
const text_max = 31_839;

/// A line as an event's text, cut where it does not fit. The viewer puts a string of the event where it reads a `%`
/// and a digit, in an event's own text as well: that `%` is written `\x25`.
fn eventText(gpa: std.mem.Allocator, line: []const u8) error{OutOfMemory}![:0]u16 {
    var units: std.ArrayList(u16) = .empty;
    defer units.deinit(gpa);
    var at: usize = 0;
    var last: usize = 0;
    while (at < line.len) {
        last = units.items.len;
        // A line the text sink writes is UTF-8; what is not would be a character of its own here.
        const len = @min(std.unicode.utf8ByteSequenceLength(line[at]) catch 1, line.len - at);
        if (line[at] == '%' and at + 1 < line.len and std.ascii.isDigit(line[at + 1])) {
            try units.appendSlice(gpa, &.{ '\\', 'x', '2', '5' });
        } else {
            var pair: [2]u16 = .{ std.unicode.replacement_character, 0 };
            const written = std.unicode.utf8ToUtf16Le(&pair, line[at..][0..len]) catch 1;
            try units.appendSlice(gpa, pair[0..written]);
        }
        if (units.items.len >= text_max) {
            units.shrinkRetainingCapacity(last);
            try units.append(gpa, 0x2026);
            break;
        }
        at += len;
    }
    return units.toOwnedSliceSentinel(gpa, 0);
}

const testing = std.testing;

fn expectText(wanted: []const u8, line: []const u8) !void {
    const units = try eventText(testing.allocator, line);
    defer testing.allocator.free(units);
    const back = try std.unicode.utf16LeToUtf8Alloc(testing.allocator, units);
    defer testing.allocator.free(back);
    try testing.expectEqualStrings(wanted, back);
}

test "an event's text names no string of the event, and is cut whole" {
    try expectText("http: 50\\x251 of 100% \u{1f600}", "http: 50%1 of 100% \u{1f600}");
    try expectText("", "");
    try expectText("a\u{fffd}b\u{fffd}", "a\xffb\xe2\x80");
    const long = try testing.allocator.alloc(u8, 40_000);
    defer testing.allocator.free(long);
    @memset(long, 'a');
    const units = try eventText(testing.allocator, long);
    defer testing.allocator.free(units);
    try testing.expectEqual(text_max, units.len);
    try testing.expectEqual(0x2026, units[units.len - 1]);
}
