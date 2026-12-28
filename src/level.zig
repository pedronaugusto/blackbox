//! Levels: `std.log`'s four and `trace` below them.
const std = @import("std");
const expect = @import("shakedown").expect;

/// How much a record matters, lowest first.
pub const Level = enum(u8) {
    trace,
    debug,
    info,
    warn,
    err,

    /// Whether a record at `level` passes `floor`.
    pub fn passes(level: Level, floor: Level) bool {
        return @backingInt(level) >= @backingInt(floor);
    }

    /// `std.log`'s level as blackbox's.
    pub fn fromStd(comptime level: std.log.Level) Level {
        return switch (level) {
            .err => .err,
            .warn => .warn,
            .info => .info,
            .debug => .debug,
        };
    }

    /// The level as a text sink writes it: upper case, five columns wide.
    pub fn label(level: Level) []const u8 {
        return switch (level) {
            .trace => "TRACE",
            .debug => "DEBUG",
            .info => "INFO ",
            .warn => "WARN ",
            .err => "ERROR",
        };
    }

    /// The level a word names, in either case: a level's own name, or `warning` and `error` as other loggers
    /// spell theirs; null for any other word.
    pub fn parse(word: []const u8) ?Level {
        for (std.enums.values(Level)) |level| {
            if (std.ascii.eqlIgnoreCase(word, level.name())) return level;
        }
        if (std.ascii.eqlIgnoreCase(word, "warning")) return .warn;
        if (std.ascii.eqlIgnoreCase(word, "error")) return .err;
        return null;
    }

    /// The level's name as it is here, `info`. The JSON Lines sink writes `slog`'s, `INFO`.
    pub fn name(level: Level) []const u8 {
        return @tagName(level);
    }
};

test "levels order trace below err" {
    try std.testing.expect(Level.err.passes(.warn));
    try std.testing.expect(!Level.trace.passes(.debug));
    try std.testing.expect(Level.info.passes(.info));
    try expect.equal(Level.err, Level.fromStd(.err));
}
