//! A stack trace as a field: return addresses, which a record copies as the numbers they are.
//!
//!   log.err(io, "failed", .{ .@"error" = err, .stack = blackbox.Stack.ofError(@errorReturnTrace()) });
//!
//! What stands at an address is for a sink to say, where its options ask for it (`symbols`): it reads the program's
//! debug information, far too slow for a call.
const Stack = @This();
const std = @import("std");

/// The return addresses; borrowed for the call that logs them.
addresses: []const usize,
/// Whether there were more than these.
cut: bool = false,

/// The trace of an error on its way here, `@errorReturnTrace()`, from where it was made. Null where the program
/// keeps none, as it is built or because no error is on its way: the field is null then.
pub fn ofError(trace: ?*const std.lang.StackTrace) ?Stack {
    const t = trace orelse return null;
    // The compiler counts every return and keeps those there is room for.
    const len = @min(t.index, t.instruction_addresses.len);
    return .{ .addresses = t.instruction_addresses[0..len], .cut = t.index > len };
}

/// A trace the program captured, `std.debug.captureCurrentStackTrace(.{}, &buffer)`, from the innermost call.
pub fn of(trace: std.debug.StackTrace) Stack {
    return .{ .addresses = trace.return_addresses, .cut = trace.skipped != .none };
}

test "an error's trace holds what the compiler kept, and says when that is not all" {
    const expect = @import("shakedown").expect;
    try expect.equal(@as(?Stack, null), ofError(null));
    var addresses = [_]usize{ 1, 2, 3 };
    const some: std.lang.StackTrace = .{ .index = 2, .instruction_addresses = &addresses };
    try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, ofError(&some).?.addresses);
    try expect.equal(false, ofError(&some).?.cut);
    const more: std.lang.StackTrace = .{ .index = 9, .instruction_addresses = &addresses };
    try expect.equal(@as(usize, 3), ofError(&more).?.addresses.len);
    try expect.equal(true, ofError(&more).?.cut);
}
