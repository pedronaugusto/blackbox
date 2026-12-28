//! A span: a name, fields, a parent, start and end times. It is a value passed where it is used
//! (`span.info(io, ...)`, `span.child(...)`), never a thread-local current span, and it is written
//! once, when it ends, with its duration on the monotonic clock. Records logged through it carry its
//! trace and span ids.
//!
//! Its fields, those bound to the logger it is begun from, those given at its start and those `record` adds,
//! are encoded into its own inline buffer, part of the `Span` value; past the buffer texts are cut, fields that do not fit even so are
//! left out, and the record counts as cut. Nothing allocates.
const Span = @This();
const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const almanac = @import("almanac");
const Level = @import("level.zig").Level;
const ids = @import("ids.zig");
const TraceContext = @import("TraceContext.zig");
const Site = @import("Site.zig");
const Record = @import("Record.zig");
const encode = @import("encode.zig");
const Core = @import("Core.zig");
const lowest_floor = @import("options.zig").lowest_floor;

/// The inline buffer's bytes.
pub const field_bytes = 512;
/// A span id's hex digits.
const id_digits = 16;
/// Room kept for the fields `end` adds: the duration's text and the parent's id.
const end_bytes = 2 * (encode.name_bytes + encode.text_header) + 40 + id_digits;

target: Core.Target,
level: Level,
/// The scope of the call that began it.
scope: []const u8,
/// That scope's compile-time floor, which the span's records pass as the scope's do.
floor: Level,
/// Its site; null when its level is below the compile-time floor, and it writes nothing.
site: ?*const Site,
trace_id: ids.TraceId,
id: ids.SpanId,
parent: ?ids.SpanId,
/// Whether its trace is to be recorded; what a span under another service's context has from there, and its
/// children from it.
sampled: bool,
/// Whether the trace id is random, as `TraceContext.random` says.
random: bool,
/// The `tracestate` to hand on, borrowed from the context it began under.
state: []const u8,
/// When it began, by the wall clock: the time its record shows.
start: almanac.Timestamp,
/// When it began, by the monotonic clock: its duration's start.
started: Monotonic,
/// What part it plays in a call between services: `span.kind = .client;` before it ends. An exporter writes it;
/// a line does not.
kind: Record.Ended.Kind = .internal,
/// How it went, `fail` setting it to `.err`. An exporter writes it; a line does not.
status: Record.Ended.Status = .unset,
fields: [field_bytes]u8 = undefined,
used: usize = 0,
/// How many of `used` and `count` are the bound fields, which its records and its children have too.
bound_used: usize = 0,
bound_count: u16 = 0,
bound_cut: bool = false,
count: u16 = 0,
cut: bool = false,
ended: bool = false,

/// The duration a span's record carries.
pub const Duration = aegis.units.Duration(.nanosecond, i96);
/// An instant of the monotonic clock, which a wall-clock step never moves.
pub const Monotonic = aegis.units.Instant(.awake, .nanosecond, i96);

fn monotonic(io: Io) Monotonic {
    return Monotonic.fromTimestamp(Io.Clock.awake.now(io), .exact);
}

/// What a span begins with, beside its fields.
pub const Start = struct {
    level: Level,
    scope: []const u8,
    floor: Level,
    site: ?*const Site,
    /// The trace it joins; null begins one.
    trace_id: ?ids.TraceId = null,
    parent: ?ids.SpanId = null,
    sampled: bool = true,
    /// Of `trace_id`; one begun here is random.
    random: bool = false,
    state: []const u8 = "",
};

/// A span with the fields `bound`, which its records and its children have too, and then `fields`.
pub fn begin(target: Core.Target, io: Io, from: Start, bound: anytype, fields: anytype) Span {
    var span: Span = .{
        .target = target,
        .level = from.level,
        .scope = from.scope,
        .floor = from.floor,
        .site = from.site,
        .trace_id = from.trace_id orelse ids.newTrace(io),
        .id = ids.newSpan(io),
        .parent = from.parent,
        .sampled = from.sampled,
        .random = from.random or from.trace_id == null,
        .state = from.state,
        .start = almanac.now(io),
        .started = monotonic(io),
    };
    // Encoded for a span that writes nothing as well: a record logged through it may.
    span.add(bound, field_bytes - end_bytes);
    span.bound_used = span.used;
    span.bound_count = span.count;
    span.bound_cut = span.cut;
    span.record(fields);
    return span;
}

/// The bound fields as they were encoded, borrowed from the span.
fn boundFields(span: *const Span) encode.Prefix {
    return .{ .bytes = span.fields[0..span.bound_used], .count = span.bound_count, .cut = span.bound_cut };
}

/// Adds fields known only later, written with the span when it ends.
pub fn record(span: *Span, fields: anytype) void {
    if (span.site == null or span.ended) return;
    span.add(fields, field_bytes - end_bytes);
}

/// Says that what the span is of failed: its status is `.err`, and the error a field, `error=Refused`.
pub fn fail(span: *Span, failure: anyerror) void {
    span.status = .err;
    span.record(.{ .@"error" = failure });
}

fn add(span: *Span, fields: anytype, limit: usize) void {
    const m = encode.measure(fields, limit -| span.used);
    const p = encode.put(span.fields[span.used..], fields, &m, limit -| span.used);
    span.used += p.used;
    span.count += p.count;
    span.cut = span.cut or p.cut;
}

/// A span within this one: its trace, this span its parent, its level.
pub fn child(span: *const Span, io: Io, comptime name: []const u8, fields: anytype) Span {
    return span.childAt(io, name, null, fields);
}

fn childAt(span: *const Span, io: Io, comptime name: []const u8, comptime source: ?std.lang.SourceLocation, fields: anytype) Span {
    const site: ?*const Site = if (span.site == null) null else switch (span.level) {
        inline else => |level| Site.located(level, .span, name, source),
    };
    return begin(span.target, io, .{
        .level = span.level,
        .scope = span.scope,
        .floor = span.floor,
        .site = site,
        .trace_id = span.trace_id,
        .parent = span.id,
        .sampled = span.sampled,
        .random = span.random,
        .state = span.state,
    }, span.boundFields(), fields);
}

pub fn trace(span: *const Span, io: Io, comptime message: []const u8, fields: anytype) void {
    span.log(io, .trace, message, fields);
}
pub fn debug(span: *const Span, io: Io, comptime message: []const u8, fields: anytype) void {
    span.log(io, .debug, message, fields);
}
pub fn info(span: *const Span, io: Io, comptime message: []const u8, fields: anytype) void {
    span.log(io, .info, message, fields);
}
pub fn warn(span: *const Span, io: Io, comptime message: []const u8, fields: anytype) void {
    span.log(io, .warn, message, fields);
}
pub fn err(span: *const Span, io: Io, comptime message: []const u8, fields: anytype) void {
    span.log(io, .err, message, fields);
}

/// Whether a record at `level` logged through the span would be written now, or kept for an error.
pub fn enabled(span: *const Span, comptime level: Level) bool {
    if (comptime !level.passes(lowest_floor)) return false;
    return level.passes(span.floor) and span.target.of().judge(level, span.scope) != .no;
}

/// A record in the span, with its scope, trace and id, unless the scope's floor is above it. A level
/// below every scope's floor is not compiled.
pub fn log(span: *const Span, io: Io, comptime level: Level, comptime message: []const u8, fields: anytype) void {
    span.logAt(io, level, message, null, fields);
}

fn logAt(span: *const Span, io: Io, comptime level: Level, comptime message: []const u8, comptime source: ?std.lang.SourceLocation, fields: anytype) void {
    if (comptime !level.passes(lowest_floor)) return;
    if (!level.passes(span.floor)) return;
    Core.emit(span.target, io, Site.located(level, .span, message, source), .{ .trace = span.trace_id, .span = span.id, .sampled = span.sampled, .scope = span.scope }, encode.join(span.boundFields(), fields));
}

/// What to send with a request made within the span, so that the service it goes to joins the trace: `{f}`
/// writes it as the `traceparent` header, and `state`, where it is not empty, is `tracestate`.
pub fn context(span: *const Span) TraceContext {
    return .{ .trace = span.trace_id, .parent = span.id, .sampled = span.sampled, .random = span.random, .state = span.state };
}

/// The span's calls with the place they are made from, as a scope's `at` gives it:
/// `span.at(@src()).warn(io, "retried", .{})`. It borrows the span.
pub fn at(span: *const Span, comptime place: std.lang.SourceLocation) At(place) {
    return .{ .span = span };
}

/// What `at` returns.
pub fn At(comptime place: std.lang.SourceLocation) type {
    return struct {
        span: *const Span,

        pub fn trace(s: @This(), io: Io, comptime message: []const u8, fields: anytype) void {
            s.log(io, .trace, message, fields);
        }
        pub fn debug(s: @This(), io: Io, comptime message: []const u8, fields: anytype) void {
            s.log(io, .debug, message, fields);
        }
        pub fn info(s: @This(), io: Io, comptime message: []const u8, fields: anytype) void {
            s.log(io, .info, message, fields);
        }
        pub fn warn(s: @This(), io: Io, comptime message: []const u8, fields: anytype) void {
            s.log(io, .warn, message, fields);
        }
        pub fn err(s: @This(), io: Io, comptime message: []const u8, fields: anytype) void {
            s.log(io, .err, message, fields);
        }
        /// A record in the span, as `Span.log` makes it.
        pub fn log(s: @This(), io: Io, comptime level: Level, comptime message: []const u8, fields: anytype) void {
            s.span.logAt(io, level, message, place, fields);
        }
        /// A span within it, as `Span.child` makes it.
        pub fn child(s: @This(), io: Io, comptime name: []const u8, fields: anytype) Span {
            return s.span.childAt(io, name, place, fields);
        }
    };
}

/// Writes the span, its fields, its duration on the monotonic clock and its parent's id, as every id is
/// written: the text the parent's own record has for `span`. Ending twice is a caller's mistake.
pub fn end(span: *Span, io: Io) void {
    aegis.assert.invariant(!span.ended, "blackbox: a span ended twice");
    span.ended = true;
    const site = span.site orelse return;
    const verdict = span.target.of().judge(site.level, span.scope);
    if (verdict == .no) return;
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const passed = span.started.saturatingDurationTo(monotonic(io));
    const took = if (passed.isPositive()) passed else Duration.fromRaw(0);
    span.add(.{ .duration = took }, field_bytes);
    if (span.parent) |parent| {
        var digits: [id_digits]u8 = undefined;
        var w: Io.Writer = .fixed(&digits);
        ids.writeHex(&w, parent) catch |failed| switch (failed) {
            error.WriteFailed => aegis.assert.never("blackbox: a span id is wider than its digits"),
        };
        span.add(.{ .parent = w.buffered() }, field_bytes);
    }
    const raw: Core.Raw = .{
        .head = .{ .site = site, .at = span.start, .trace = span.trace_id, .span = span.id, .sampled = span.sampled, .ended = true, .scope = span.scope },
        .payload = span.fields[0..span.used],
        .count = span.count,
        .cut = span.cut,
        .ended = .{ .took = took.convertClamped(.nanosecond, u64, .exact), .parent = span.parent, .kind = span.kind, .status = span.status },
    };
    Core.deliver(span.target, io, verdict, &raw);
}
