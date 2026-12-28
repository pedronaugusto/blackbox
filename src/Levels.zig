//! Which levels are written: one for every scope, and others for some. A logger has one of these and each
//! sink has one, and both are changed while the program logs (`Logger.setLevels`, `Logger.setSinkLevels`).
//! `parse` reads one from text such as `info,http=debug,db=off`, for a setting or an environment variable.
const Levels = @This();
const std = @import("std");
const expect = @import("shakedown").expect;
const Level = @import("level.zig").Level;

/// The lowest level written in a scope that `scopes` does not name; null writes nothing there.
default: ?Level = .info,
/// The scopes with a level of their own. A scope named twice has the last level given.
scopes: []const Scope = &.{},

/// One scope's level.
pub const Scope = struct {
    /// The scope's name: `http` for `logger.scoped(.http)`, `default` for `std.log`'s own.
    name: []const u8,
    /// The lowest level written; null writes nothing.
    level: ?Level,
};

/// What `parse` refuses.
pub const ParseError = error{
    /// A level that is none of `trace`, `debug`, `info`, `warn`, `warning`, `err`, `error` and `off`.
    UnknownLevel,
    /// A scope with no name before its `=`.
    MissingScope,
    /// More scopes than the buffer holds.
    TooManyScopes,
};

/// Where `parse` stopped.
pub const Problem = struct {
    /// The part of the text it refused.
    text: []const u8 = "",
};

/// The levels `text` gives: parts set apart by commas, each a level for every scope (`info`) or a scope's own
/// (`http=debug`), `off` for none. Letters are taken in either case in a level, spaces around a name or a level
/// are passed over, and so is an empty part. With no level for every scope that is `.info`; given twice, the
/// last counts.
///
/// The names are slices of `text` and `buffer` holds the scopes, so both are kept for as long as the result
/// is used, which `setLevels` does only until it returns. `problem`, when given, is set to the part refused.
pub fn parse(text: []const u8, buffer: []Scope, problem: ?*Problem) ParseError!Levels {
    var levels: Levels = .{};
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |raw| {
        const part = trimmed(raw);
        if (part.len == 0) continue;
        errdefer if (problem) |p| {
            p.text = part;
        };
        const scope, const level_text = std.mem.cutScalar(u8, part, '=') orelse {
            levels.default = try levelOf(part);
            continue;
        };
        const name = trimmed(scope);
        if (name.len == 0) return error.MissingScope;
        const level = try levelOf(trimmed(level_text));
        if (count == buffer.len) return error.TooManyScopes;
        buffer[count] = .{ .name = name, .level = level };
        count += 1;
    }
    levels.scopes = buffer[0..count];
    return levels;
}

fn trimmed(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

/// A level, or null for `off`.
fn levelOf(text: []const u8) error{UnknownLevel}!?Level {
    if (std.ascii.eqlIgnoreCase(text, "off")) return null;
    return Level.parse(text) orelse error.UnknownLevel;
}

/// Writes the levels as `parse` reads them back: `info,http=debug,db=off`.
pub fn format(levels: Levels, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll(textOf(levels.default));
    for (levels.scopes) |scope| try w.print(",{s}={s}", .{ scope.name, textOf(scope.level) });
}

fn textOf(level: ?Level) []const u8 {
    return if (level) |l| l.name() else "off";
}

test "a text gives a level for every scope and others for some" {
    var buffer: [4]Scope = undefined;
    const levels = try parse("warn, http=DEBUG,db = off ,,default=error,", &buffer, null);
    try expect.equal(@as(?Level, .warn), levels.default);
    try expect.equal(@as(usize, 3), levels.scopes.len);
    try std.testing.expectEqualStrings("http", levels.scopes[0].name);
    try expect.equal(@as(?Level, .debug), levels.scopes[0].level);
    try std.testing.expectEqualStrings("db", levels.scopes[1].name);
    try expect.equal(@as(?Level, null), levels.scopes[1].level);
    try std.testing.expectEqualStrings("default", levels.scopes[2].name);
    try expect.equal(@as(?Level, .err), levels.scopes[2].level);
}

test "a text with no level for every scope leaves info, and off turns every scope off" {
    var buffer: [1]Scope = undefined;
    try expect.equal(@as(?Level, .info), (try parse("", &buffer, null)).default);
    try expect.equal(@as(?Level, .info), (try parse("http=trace", &buffer, null)).default);
    try expect.equal(@as(?Level, null), (try parse("off", &buffer, null)).default);
}

test "a text that is not levels is refused, and the part is named" {
    var buffer: [1]Scope = undefined;
    var problem: Problem = .{};
    try expect.failure(error.UnknownLevel, parse("info,http=loud", &buffer, &problem));
    try std.testing.expectEqualStrings("http=loud", problem.text);
    try expect.failure(error.UnknownLevel, parse("http=", &buffer, &problem));
    try expect.failure(error.UnknownLevel, parse("a=b=info", &buffer, &problem));
    try expect.failure(error.MissingScope, parse(" =info", &buffer, &problem));
    try expect.failure(error.TooManyScopes, parse("a=info,b=info", &buffer, &problem));
    try std.testing.expectEqualStrings("b=info", problem.text);
}

test "levels are written as they are read" {
    var buffer: [2]Scope = undefined;
    var out: [64]u8 = undefined;
    const text = try std.mem.print(&out, "{f}", .{try parse("info,http=debug,db=off", &buffer, null)});
    try std.testing.expectEqualStrings("info,http=debug,db=off", text);
}
