//! The calls of one scope, on a logger or a producer.
const std = @import("std");
const Io = std.Io;
const Core = @import("Core.zig");
const Level = @import("level.zig").Level;
const Site = @import("Site.zig");
const encode = @import("encode.zig");
const Span = @import("Span.zig");
const TraceContext = @import("TraceContext.zig");
const options = @import("options.zig");

/// The log calls of `scope`, one method a level, writing to the logger or
/// the producer it is made from. A level below the scope's compile-time floor
/// compiles to nothing.
pub fn Scoped(comptime scope: @EnumLiteral()) type {
    return Calls(scope, null, void);
}

/// `Scoped` with a place in the source, which `at` gives, and fields bound to it, which `with` gives.
fn Calls(comptime scope: @EnumLiteral(), comptime source: ?std.lang.SourceLocation, comptime Bound: type) type {
    return struct {
        target: Core.Target,
        /// The fields every record has first, as the caller gave them.
        bound: Bound,

        const floor = options.floor(scope);

        /// These calls with the place they are made from: `log.at(@src()).info(io, "answered", .{})`. The
        /// record's site holds it (`Site.source`), so it costs the call nothing, and each sink writes the
        /// file and the line. Zig gives a function its caller's place only where the caller writes `@src()`.
        pub fn at(s: @This(), comptime place: std.lang.SourceLocation) Calls(scope, place, Bound) {
            return .{ .target = s.target, .bound = s.bound };
        }

        /// The type `with` returns for fields of type `Fields`, for a program that keeps one in a struct.
        pub fn With(comptime Fields: type) type {
            return Calls(scope, source, if (Bound == void) Fields else encode.Joined(Bound, Fields));
        }

        /// These calls with `fields` before each record's own, after any bound before them:
        /// `const log = logger.scoped(.http).with(.{ .request = id });`.
        ///
        /// The value returned holds `fields` as they are given: numbers and arrays by value, a slice or a
        /// pointer as such. What those point at is the caller's, and stays until the last use of the
        /// value; it is read anew for each record, and only for one that is written. A span begun from the
        /// value copies the fields' text, and borrows nothing once it is begun.
        pub fn with(s: @This(), fields: anytype) With(@TypeOf(fields)) {
            comptime encode.refuseSecrets(@TypeOf(fields), "fields");
            return .{ .target = s.target, .bound = if (Bound == void) fields else encode.join(s.bound, fields) };
        }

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

        /// Whether a record at `level` would be written now, or kept for an error: what the calls ask themselves, for a program
        /// that gathers its fields only then. False at compile time below the scope's floor.
        pub fn enabled(s: @This(), comptime level: Level) bool {
            if (comptime !level.passes(floor)) return false;
            return s.target.of().judge(level, @tagName(scope)) != .no;
        }

        /// A record at `level`, unless the scope's compile-time floor is above it. A field's `format`
        /// runs inside the call, with the logger locked: it must not log to that logger, itself or
        /// through `std.log` routed there.
        pub fn log(s: @This(), io: Io, comptime level: Level, comptime message: []const u8, fields: anytype) void {
            if (comptime !level.passes(floor)) return;
            Core.emit(s.target, io, Site.located(level, scope, message, source), .{}, if (Bound == void) fields else encode.join(s.bound, fields));
        }

        /// A span: written with its duration when it ends. Below the scope's floor it still carries
        /// ids, and writes nothing.
        pub fn span(s: @This(), io: Io, comptime level: Level, comptime name: []const u8, fields: anytype) Span {
            return s.spanUnder(io, level, name, null, fields);
        }

        /// A span under another service's, whose context came with its request: in that trace, with that
        /// span its parent. With no context, or a header `TraceContext.parse` refused, it begins a trace:
        /// `log.spanUnder(io, .info, "request", .parse(traceparent, tracestate), .{})`. The context's `state`
        /// is borrowed until the last use of the span and its children.
        pub fn spanUnder(s: @This(), io: Io, comptime level: Level, comptime name: []const u8, context: ?TraceContext, fields: anytype) Span {
            const site: ?*const Site = comptime if (level.passes(floor)) Site.located(level, scope, name, source) else null;
            var start: Span.Start = .{ .level = level, .scope = @tagName(scope), .floor = floor, .site = site };
            if (context) |c| {
                start.trace_id = c.trace;
                start.parent = c.parent;
                start.sampled = c.sampled;
                start.random = c.random;
                start.state = c.state;
            }
            return Span.begin(s.target, io, start, if (Bound == void) .{} else s.bound, fields);
        }
    };
}
