//! A callsite: its level, scope and message, and its place in the source where the program gives it, made once
//! per site at compile time. A record carries the site's address, so nothing about the site is copied or
//! formatted at the call.
const Site = @This();
const std = @import("std");
const Level = @import("level.zig").Level;

level: Level,
/// The scope's name, as `std.log.scoped` names it (`default` when none).
scope: []const u8,
/// The message as written at the site; for a record from `std.log`, its format string.
message: []const u8,
/// Whether the record's first field is its message, formatted at the call (a `std.log` record's).
formatted: bool = false,
/// Where the call is, for a site made through `at(@src())`.
source: ?std.lang.SourceLocation = null,

/// The one site of a level, scope and message: the same three give the same address.
pub fn of(comptime level: Level, comptime scope: @EnumLiteral(), comptime message: []const u8) *const Site {
    return located(level, scope, message, null);
}

/// The one site of a level, scope, message and place in the source, or of no place.
pub fn located(comptime level: Level, comptime scope: @EnumLiteral(), comptime message: []const u8, comptime source: ?std.lang.SourceLocation) *const Site {
    return &struct {
        const site: Site = .{ .level = level, .scope = @tagName(scope), .message = message, .source = source };
    }.site;
}

/// A site whose message is formatted at the call, for `std.log`'s records.
pub fn formattedOf(comptime level: Level, comptime scope: @EnumLiteral(), comptime format: []const u8) *const Site {
    return &struct {
        const site: Site = .{ .level = level, .scope = @tagName(scope), .message = format, .formatted = true };
    }.site;
}

test "one site per level, scope and message" {
    try std.testing.expect(of(.info, .http, "answered") == of(.info, .http, "answered"));
    try std.testing.expect(of(.info, .http, "answered") != of(.warn, .http, "answered"));
    try std.testing.expectEqualStrings("http", of(.info, .http, "answered").scope);
}

test "a site made from its place in the source holds it" {
    const site = located(.info, .http, "answered", @src());
    try std.testing.expect(std.mem.endsWith(u8, site.source.?.file, "Site.zig"));
    try std.testing.expect(site.source.?.line > 1);
    try std.testing.expect(site != of(.info, .http, "answered"));
}
