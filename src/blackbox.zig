//! blackbox: logging and tracing. Structured records with levels and typed fields, spans, a
//! `std.log` backend, and sinks; delivery at the call or through queues a drain task renders.
const std = @import("std");

pub const Level = @import("level.zig").Level;
pub const Levels = @import("Levels.zig");
pub const TraceId = @import("ids.zig").TraceId;
pub const SpanId = @import("ids.zig").SpanId;
pub const TraceContext = @import("TraceContext.zig");
pub const Logger = @import("Logger.zig");
pub const Scoped = @import("scoped.zig").Scoped;
pub const Producer = @import("Producer.zig");
pub const Span = @import("Span.zig");
pub const Site = @import("Site.zig");
pub const Sink = @import("Sink.zig");
pub const Record = @import("Record.zig");
pub const Field = @import("encode.zig").Field;
pub const Value = @import("encode.zig").Value;
pub const Text = @import("encode.zig").Text;
pub const Object = @import("encode.zig").Object;
pub const List = @import("encode.zig").List;
pub const Stack = @import("Stack.zig");
pub const Frames = @import("encode.zig").Frames;
/// What stands at a stack trace's addresses, for a sink of a program's own.
pub const symbols = @import("sink/symbols.zig");
pub const TextSink = @import("sink/text.zig").TextSink;
pub const Column = @import("sink/text.zig").Column;
/// systemd's journal, an entry with fields for each record.
pub const JournaldSink = @import("sink/journald.zig").JournaldSink;
/// A syslog daemon, on this machine or over UDP.
pub const SyslogSink = @import("sink/syslog.zig").SyslogSink;
/// The Windows event log.
pub const EventLogSink = @import("sink/event_log.zig").EventLogSink;
pub const Lines = @import("sink/Lines.zig");
pub const LogFile = @import("sink/LogFile.zig");
pub const Output = @import("sink/Output.zig");
pub const std_log = @import("std_log.zig");

/// What glint replaces in a program that imports blackbox: `std.log`'s default
/// output, whose records reach none of the sinks, by blackbox's.
pub const lint_rules = .{
    .version = 2,
    .rules = .{
        .{ .id = .BB001, .name = "std.log's default", .kind = .ban, .reads = .replaces, .default = true, .purpose = "a program that imports blackbox routes std.log through its logger, so library records reach the same sinks and are counted" },
    },
    .replaces = .{
        .{ .rule = .BB001, .decl = std.log.defaultLog, .with = std_log.logFn, .why = "std.log's records reach blackbox's sinks and are counted", .door = .{std_log.logFn} },
    },
};

test {
    _ = @import("level.zig");
    _ = @import("Levels.zig");
    _ = @import("Filter.zig");
    _ = @import("options.zig");
    _ = @import("ids.zig");
    _ = @import("TraceContext.zig");
    _ = @import("Site.zig");
    _ = @import("encode.zig");
    _ = @import("Record.zig");
    _ = @import("queue.zig");
    _ = @import("Limiter.zig");
    _ = @import("Tail.zig");
    _ = @import("Kept.zig");
    _ = @import("sink/text.zig");
    _ = @import("sink/input.zig");
    _ = @import("sink/escape.zig");
    _ = @import("sink/symbols.zig");
    _ = @import("sink/journald.zig");
    _ = @import("sink/syslog.zig");
    _ = @import("sink/event_log.zig");
    _ = Stack;
    _ = Logger;
    _ = std_log;
}
