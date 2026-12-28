//! A producer: a ring of its owner's own, which the drain reads with no lock. Its owner logs
//! through it (`producer.scoped(.http).info(io, ...)`) and hands it on as it hands on a span, never
//! through a thread-local, so a task that moves between threads keeps it.
const Producer = @This();
const std = @import("std");
const Core = @import("Core.zig");
const scoped_ = @import("scoped.zig");

ring: *Core.Ring,

/// The calls of one scope, through this producer's ring.
pub fn scoped(p: Producer, comptime scope: @EnumLiteral()) scoped_.Scoped(scope) {
    return .{ .target = .{ .ring = p.ring }, .bound = {} };
}

/// Gives the ring back: what is queued is rendered, its records among it, and the ring freed when this
/// returns. The producer is not used again.
pub fn release(p: Producer, io: std.Io) void {
    p.ring.core.release(io, p.ring);
}
