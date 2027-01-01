//! The logger: run-time levels, sinks, and delivery, synchronous or queued (Core.zig holds the
//! machinery). A logger does not move once a drain or a producer holds it.
//!
//! Queued delivery needs a drain. `start` runs it on a task the logger owns, which `stop` or
//! `deinit` ends; a program that wants the task to itself runs `drain` on one and ends it.
const Logger = @This();
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const Level = @import("level.zig").Level;
const Levels = @import("Levels.zig");
const Sink = @import("Sink.zig");
const Core = @import("Core.zig");
const Producer = @import("Producer.zig");
const scoped_ = @import("scoped.zig");

pub const Options = Core.Options;
pub const Delivery = Core.Delivery;
pub const Queued = Core.Queued;
pub const Records = Core.Records;
pub const Status = Core.Status;
pub const SinkStatus = Core.SinkStatus;
pub const Limit = @import("Limiter.zig").Limit;
pub const Keep = @import("Kept.zig").Keep;
pub const Tail = @import("Tail.zig").Options;

core: Core,
/// Private: the task `start` made, until `stop` joins it.
drainer: ?Io.Future(void) = null,

/// `gpa` is used until `deinit`, by the tasks that make producers too: a logger whose producers several
/// threads make takes one that is safe for them.
pub fn init(gpa: Allocator, sinks: []const *Sink, options: Options) error{OutOfMemory}!Logger {
    return .{ .core = try .init(gpa, sinks, options) };
}

/// Stops the drain the logger started, then frees. Asserts every producer was released, and that a
/// drain the program runs on a task of its own has ended.
pub fn deinit(logger: *Logger, io: Io) void {
    logger.stop(io);
    logger.core.deinit(io);
}

/// Starts the drain on a task the logger owns. Does nothing under `.sync`. The logger does not move
/// after it. Called once. With `error.ConcurrencyUnavailable` no drain runs, and records render at
/// the call.
pub fn start(logger: *Logger, io: Io) Io.ConcurrentError!void {
    switch (logger.core.options.delivery) {
        .sync => return,
        .queued => {},
    }
    aegis.assert.invariant(logger.drainer == null, "blackbox: a logger is started once");
    logger.drainer = try io.concurrent(Core.drain, .{ &logger.core, io });
}

/// Ends that task once it has rendered what is queued. Later records render at the call. Does nothing
/// when the logger started no drain, or has stopped it.
///
/// Other tasks may go on logging meanwhile: the drain finishes the turn it is in, takes one last turn
/// and ends. A turn renders what the shared queue and the producers' rings held as it began, and one
/// record of the drops when there were any, so `stop` waits for at most twice their capacity in
/// records and two of those, and for a report to the other sinks each time a sink begins to fail. A
/// record logged once the last turn has begun renders at its call, after those logged before it
/// through the same queue or producer.
pub fn stop(logger: *Logger, io: Io) void {
    const drainer = if (logger.drainer) |*future| future else return;
    drainer.cancel(io);
    logger.drainer = null;
}

/// The calls of one scope.
pub fn scoped(logger: *Logger, comptime scope: @EnumLiteral()) scoped_.Scoped(scope) {
    return .{ .target = .{ .core = &logger.core }, .bound = {} };
}

/// The lowest level written from now on, in every scope: `setLevels` with no scope apart.
pub fn setLevel(logger: *Logger, level: Level) void {
    logger.core.setLevels(null, .{ .default = level }) catch |err| switch (err) {
        error.TooManyScopes => aegis.assert.never("blackbox: no scope was named"),
    };
}

/// The levels written from now on, by scope; a scope they do not name has the level they give for every
/// scope. Any task may change them while others log: no call waits for it, and a call at that moment finds each
/// scope at its old level or its new one. `levels` is not kept. More scopes than `Options.max_scope_levels`
/// are refused, and nothing is changed. The compile-time floors stand below them all.
pub fn setLevels(logger: *Logger, levels: Levels) error{TooManyScopes}!void {
    return logger.core.setLevels(null, levels);
}

/// The levels sink `index` takes from now on, of what the logger's levels let through; every one until this
/// is called. A record no sink takes costs its call no more than one that is off. A queued record is judged
/// as it is rendered.
pub fn setSinkLevels(logger: *Logger, index: usize, levels: Levels) error{TooManyScopes}!void {
    aegis.assert.invariant(index < logger.core.slots.len, "blackbox: the logger has no sink of this index");
    return logger.core.setLevels(index, levels);
}

/// A ring of the calling task's own, of `capacity` bytes (at least twice `max_record`, which a
/// smaller one is rounded up to), which the drain reads with no lock. The task logs through it and
/// hands it on as it hands on a span; `release` gives it back. `gpa` holds the ring, and is not used once
/// `release` has returned.
pub fn producer(logger: *Logger, io: Io, gpa: Allocator, capacity: aegis.units.Bytes(u32)) error{OutOfMemory}!Producer {
    return .{ .ring = try logger.core.addRing(io, gpa, capacity) };
}

/// The drain itself, for a program that runs it on a task of its own; that program ends it. Renders
/// queued records until canceled; then renders what was queued, marks itself stopped (later calls
/// render at the call) and returns, within the bound `stop` states.
pub fn drain(logger: *Logger, io: Io) Io.Cancelable!void {
    logger.core.drain(io);
    // It returns only once canceled.
    return error.Canceled;
}

/// Renders what is queued now, then flushes every sink.
pub fn flush(logger: *Logger, io: Io) void {
    logger.core.flush(io);
}

/// Writes the records kept for an error (`Options.keep`) now, after what is queued, and keeps them no more: for a
/// failure the program notices without logging one. Nothing when none are kept.
pub fn writeKept(logger: *Logger, io: Io) void {
    logger.core.writeKept(io);
}

/// Writes the newest records (`Options.tail`) as the text sink's lines, the oldest of them first and each of at most
/// 1 KiB, to `writer`: for a panic's or a fault's handler. It allocates nothing, takes no lock and waits for no
/// thread, so it may be called from a signal handler, with any thread stopped anywhere, this one in the middle of a
/// log call too. A record still being encoded is not in it. Nothing without `Options.tail`.
pub fn tail(logger: *const Logger, writer: *Io.Writer) Io.Writer.Error!void {
    return logger.core.writeTail(writer);
}

pub fn status(logger: *const Logger) Status {
    return logger.core.status();
}

/// Sink `index`'s failures, in the order the sinks were given.
pub fn sinkStatus(logger: *const Logger, index: usize) SinkStatus {
    return logger.core.sinkStatus(index);
}
