//! The `std.log` backend: every library that logs through `std.log` reaches the logger's sinks.
//! std's `logFn` has no context, so the logger is reached through one atomic pointer the program
//! sets: `install` before the first record, `uninstall` before the logger's `deinit`. `uninstall`
//! waits for the calls that hold the logger, so once it returns no thread's `std.log` reaches it.
//! Before `install` and after `uninstall` a record goes to stderr through `std.log.defaultLog` and is
//! counted, and the logger's `status` reports the count.
//!
//! `std.log` has no `Io` of its own: records are made with `std.Options.debug_io`, as
//! `std.log.defaultLog` does. The logger's locks and its drain's wait are shared between that `Io` and
//! the one the program logs with, so each must wake what waits in the other, as any two
//! `std.Io.Threaded` do. A program on an `Io` that keeps its waiters to itself sets
//! `std_options_debug_io`, in its root file, to one that wakes them.
const std = @import("std");
const aegis = @import("aegis");
const Logger = @import("Logger.zig");
const Core = @import("Core.zig");
const Site = @import("Site.zig");
const Level = @import("level.zig").Level;

const CallTag = struct {};
const Calls = aegis.units.Count(CallTag, u32);

var installed: aegis.Atomic(?*Logger) = .init(null);
/// The calls that hold the installed logger, or are about to see that there is none.
var calls: aegis.Atomic(Calls) = .init(.fromRaw(0));

/// Routes `std.log` to `logger`, once no call holds one installed before it.
pub fn install(logger: *Logger) void {
    uninstall();
    installed.store(logger, .seq_cst);
}

/// Routes `std.log` back to stderr, and waits for the calls that hold the logger to return. Not called
/// from within a `std.log` call: a sink, or a value's `format`.
pub fn uninstall() void {
    installed.store(null, .seq_cst);
    while (true) {
        const holding = calls.load(.seq_cst);
        if (holding.eql(.fromRaw(0))) return;
        calls.waitUncancelable(std.Options.debug_io, holding);
    }
}

/// The installed logger, held until `release`; null, and nothing held, when there is none.
fn hold() ?*Logger {
    if (installed.load(.monotonic) == null) return null;
    // Counted, then looked at again: `uninstall` clears the logger, then looks at the count, so a call
    // it did not count finds the logger gone.
    _ = calls.fetchAddWrapping(.fromRaw(1), .seq_cst);
    return installed.load(.seq_cst) orelse {
        release();
        return null;
    };
}

fn release() void {
    const before = calls.fetchSubWrapping(.fromRaw(1), .seq_cst);
    // `uninstall` waits only once it has cleared the logger.
    if (before.eql(.fromRaw(1)) and installed.load(.seq_cst) == null) calls.wake(std.Options.debug_io, std.math.maxInt(u32));
}

/// `std_options.logFn`.
pub fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime text: []const u8, args: anytype) void {
    const logger = hold() orelse {
        _ = Core.before_install.fetchAddWrapping(.fromRaw(1), .monotonic);
        std.log.defaultLog(level, scope, text, args);
        return;
    };
    defer release();
    const site = comptime Site.formattedOf(Level.fromStd(level), scope, text);
    Core.emit(.{ .core = &logger.core }, std.Options.debug_io, site, .{}, .{ .message = Formatted(text, @TypeOf(args)){ .args = args } });
}

/// A `std.log` call's message, formatted when the record is encoded.
fn Formatted(comptime text: []const u8, comptime Args: type) type {
    return struct {
        args: Args,
        pub fn format(f: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print(text, f.args);
        }
    };
}
