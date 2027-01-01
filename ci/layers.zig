//! Source layers, lowest first. Every production source has one place.
const gantry = @import("gantry");

pub const layers: []const gantry.rules.Layer = &.{
    .{ .name = "system", .patterns = &.{ "src/sys.zig", "src/sys/unix_datagram.zig", "src/sys/event_log.zig", "src/sys/process.zig" } },
    .{ .name = "vocabulary", .patterns = &.{ "src/level.zig", "src/ids.zig", "src/options.zig", "src/Levels.zig", "src/Filter.zig", "src/TraceContext.zig" } },
    .{ .name = "record", .patterns = &.{ "src/Site.zig", "src/Stack.zig", "src/encode.zig", "src/Record.zig", "src/queue.zig", "src/Kept.zig", "src/Limiter.zig" } },
    .{ .name = "sink", .patterns = &.{ "src/Sink.zig", "src/sink/Lines.zig", "src/sink/input.zig", "src/sink/LogFile.zig", "src/sink/Output.zig", "src/sink/escape.zig", "src/sink/symbols.zig", "src/sink/text.zig", "src/sink/sending.zig", "src/sink/journald.zig", "src/sink/syslog.zig", "src/sink/event_log.zig" } },
    .{ .name = "core", .patterns = &.{ "src/Tail.zig", "src/Core.zig" } },
    .{ .name = "trace", .patterns = &.{"src/Span.zig"} },
    .{ .name = "calls", .patterns = &.{ "src/scoped.zig", "src/Producer.zig" } },
    .{ .name = "logger", .patterns = &.{ "src/Logger.zig", "src/std_log.zig" } },
    .{ .name = "root", .patterns = &.{"src/blackbox.zig"} },
    // blackbox_jsonl: a module of its own over blackbox's, which it reaches by its name.
    .{ .name = "jsonl", .patterns = &.{"src/jsonl.zig"} },
    // blackbox_otlp: over blackbox's module and blackbox_jsonl's strings and numbers, by their names.
    .{ .name = "otlp", .patterns = &.{ "src/otlp/body.zig", "src/otlp.zig" } },
    // blackbox_chronicle: over blackbox's module and blackbox_jsonl's renderer, by their names.
    .{ .name = "chronicle", .patterns = &.{"src/chronicle.zig"} },
};

pub const entries: []const []const u8 = &.{};

pub const modules: []const gantry.NamedModule = &.{
    .{ .name = "blackbox", .path = "src/blackbox.zig" },
    .{ .name = "blackbox_jsonl", .path = "src/jsonl.zig" },
    .{ .name = "blackbox_otlp", .path = "src/otlp.zig" },
    .{ .name = "blackbox_chronicle", .path = "src/chronicle.zig" },
};

const package_references = [_]gantry.rules.ReferenceRule{
    .{
        .name = "named dependencies",
        .unresolved_only = true,
        .except_targets = &.{ "std", "aegis", "almanac", "shakedown", "builtin", "blackbox", "blackbox_jsonl", "blackbox_otlp", "blackbox_chronicle", "chronicle", "strand", "rejection_options" },
    },
    .{ .name = "source siblings", .suffix = ".zig", .relative = true, .except_targets = &.{"src/**"} },
};

/// A family package is reached through its module name, never by a path into it.
pub const references: []const gantry.rules.ReferenceRule = &package_references;

/// Every production source, so a file added without a layer is refused.
pub const required = [_][]const u8{
    "src/level.zig",
    "src/ids.zig",
    "src/options.zig",
    "src/Levels.zig",
    "src/Filter.zig",
    "src/TraceContext.zig",
    "src/Site.zig",
    "src/Stack.zig",
    "src/encode.zig",
    "src/Record.zig",
    "src/queue.zig",
    "src/Kept.zig",
    "src/Limiter.zig",
    "src/Sink.zig",
    "src/sink/Lines.zig",
    "src/sink/input.zig",
    "src/sink/LogFile.zig",
    "src/sink/Output.zig",
    "src/sink/escape.zig",
    "src/sink/symbols.zig",
    "src/sink/text.zig",
    "src/sink/sending.zig",
    "src/sink/journald.zig",
    "src/sink/syslog.zig",
    "src/sink/event_log.zig",
    "src/Tail.zig",
    "src/sys.zig",
    "src/sys/unix_datagram.zig",
    "src/sys/event_log.zig",
    "src/sys/process.zig",
    "src/Core.zig",
    "src/scoped.zig",
    "src/Logger.zig",
    "src/Producer.zig",
    "src/Span.zig",
    "src/std_log.zig",
    "src/blackbox.zig",
    "src/jsonl.zig",
    "src/otlp/body.zig",
    "src/otlp.zig",
    "src/chronicle.zig",
};
