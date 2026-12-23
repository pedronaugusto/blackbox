//! The compile-time floors, set in this program's `std_options` as a program sets them, one scope below
//! the default and one above: what a scope writes, its spans and their children write, and no more.
const std = @import("std");
const blackbox = @import("blackbox");

pub const std_options: std.Options = .{
    .log_level = .info,
    .log_scope_levels = &.{ .{ .scope = .http, .level = .debug }, .{ .scope = .quiet, .level = .err } },
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var out: std.Io.Writer.Allocating = .init(init.gpa);
    defer out.deinit();
    var text: blackbox.TextSink = .init(&out.writer, .{});
    // At run time every level passes, so only the floors decide.
    var logger: blackbox.Logger = try .init(init.gpa, &.{&text.sink}, .{ .level = .trace });
    defer logger.deinit(io);
    // Each scope and the levels it writes: std's debug admits trace.
    inline for (.{ .{ .http, 5 }, .{ .db, 3 }, .{ .quiet, 1 } }) |case| {
        const log = logger.scoped(case[0]);
        var span = log.span(io, .err, "work", .{});
        var child = span.child(io, "part", .{});
        inline for (comptime std.enums.values(blackbox.Level)) |level| {
            log.log(io, level, "direct", .{});
            span.log(io, level, "in the span", .{});
            child.log(io, level, "in its child", .{});
        }
        inline for (.{ "direct", "in the span", "in its child" }) |message| {
            const written = std.mem.count(u8, out.written(), " " ++ @tagName(case[0]) ++ ": " ++ message);
            if (written != case[1]) {
                std.debug.print("{s}: \"{s}\" written at {d} levels, not {d}\n", .{ @tagName(case[0]), message, written, case[1] });
                return error.Floor;
            }
        }
        child.end(io);
        span.end(io);
    }
}
