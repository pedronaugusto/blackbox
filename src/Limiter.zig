//! How many records each callsite may write in a period. A callsite is its `Site`: a level, a scope and a message,
//! and a place in the source where the call gives one. Its count is one 64-bit cell, the period in the high half and
//! the calls in the low, so tasks at one callsite share a cell and take no lock.
const Limiter = @This();
const std = @import("std");
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const Level = @import("level.zig").Level;
const Site = @import("Site.zig");

/// What a callsite may write in each period.
pub const Limit = struct {
    /// Its first so many records are written.
    first: u32,
    /// The period.
    every: aegis.units.Duration(.millisecond, u32) = .literal("1s"),
    /// After those, one record in so many is written; none when 0.
    then: u32 = 0,
    /// The highest level held to it: a record above is always written, and so is a span.
    up_to: Level = .info,
    /// How many callsites are counted, 16 bytes apiece, taken at the logger's `init`. One that finds no room is not
    /// limited.
    callsites: u16 = 1024,
};

/// An instant of the monotonic clock.
pub const Monotonic = aegis.units.Instant(.awake, .nanosecond, i96);

/// What a call is told.
pub const Answer = struct {
    writes: bool,
    /// How many records of the callsite its last period left out, told to the first call after it.
    left_out: u32 = 0,
};

/// A period's number and the calls made in it.
const Count = enum(u64) {
    _,

    fn of(number: u32, calls_: u32) Count {
        return @fromBackingInt((@as(u64, number) << 32) | calls_);
    }

    fn period(count: Count) u32 {
        return @intCast(@backingInt(count) >> 32);
    }

    fn calls(count: Count) u32 {
        return @truncate(@backingInt(count));
    }
};

const Cell = struct {
    site: aegis.Atomic(?*const Site) = .init(null),
    count: aegis.Atomic(Count) = .init(.of(0, 0)),
};

/// How many cells a callsite looks at for its own.
const probes = 16;

limit: Limit,
cells: []Cell,

pub fn init(gpa: std.mem.Allocator, limit: Limit) error{OutOfMemory}!Limiter {
    aegis.assert.invariant(limit.every.isPositive(), "blackbox: a limit's period has some length");
    const cells = try gpa.alloc(Cell, limit.callsites);
    @memset(cells, .{});
    return .{ .limit = limit, .cells = cells };
}

pub fn deinit(limiter: *Limiter, gpa: std.mem.Allocator) void {
    gpa.free(limiter.cells);
    limiter.* = undefined;
}

/// Counts a call at `site` and says whether its record is written.
pub fn ask(limiter: *Limiter, site: *const Site, now: Monotonic) Answer {
    if (!limiter.limit.up_to.passes(site.level)) return .{ .writes = true };
    const cell = limiter.cellOf(site) orelse return .{ .writes = true };
    const period = limiter.periodOf(now);
    var seen = cell.count.load(.monotonic);
    while (true) {
        // A task that read the clock just before the period changed counts in the new one.
        const same = seen.period() == period or seen.period() == period +% 1;
        const count: Count = if (same) .of(seen.period(), seen.calls() +| 1) else .of(period, 1);
        seen = cell.count.cmpxchgWeak(seen, count, .monotonic, .monotonic) orelse return .{
            .writes = limiter.passes(count.calls()),
            .left_out = if (same) 0 else limiter.leftOut(seen.calls()),
        };
    }
}

fn periodOf(limiter: *const Limiter, now: Monotonic) u32 {
    const every = limiter.limit.every.convert(.nanosecond, i96, .exact);
    const number = now.sinceEpoch().ratioFloor(every) catch aegis.assert.never("blackbox: a limit's period has some length");
    return @truncate(@as(u96, @bitCast(number)));
}

/// Whether the period's call `n`, counted from 1, writes its record.
fn passes(limiter: *const Limiter, n: u32) bool {
    if (n <= limiter.limit.first) return true;
    if (limiter.limit.then == 0) return false;
    return (n - limiter.limit.first) % limiter.limit.then == 0;
}

/// How many of a period's `n` calls wrote none.
fn leftOut(limiter: *const Limiter, n: u32) u32 {
    const past = n -| limiter.limit.first;
    return if (limiter.limit.then == 0) past else past - (past / limiter.limit.then);
}

/// The site's cell, taken on its first call; null when every cell it may have is another's.
fn cellOf(limiter: *Limiter, site: *const Site) ?*Cell {
    if (limiter.cells.len == 0) return null;
    const hash = std.hash.int(@as(u64, @intFromPtr(site)));
    for (0..@min(probes, limiter.cells.len)) |i| {
        const cell = &limiter.cells[@intCast((hash +% i) % limiter.cells.len)];
        if (cell.site.load(.monotonic)) |held| {
            if (held == site) return cell;
            continue;
        }
        // Free: this site's, unless another call took it just now, for this site or for another.
        const taken = cell.site.cmpxchgStrong(null, site, .monotonic, .monotonic) orelse return cell;
        if (taken == site) return cell;
    }
    return null;
}

/// `ms` milliseconds on the clock.
fn at(ms: i64) Monotonic {
    return .fromSinceEpoch(aegis.units.Duration(.millisecond, i64).fromRaw(ms).convert(.nanosecond, i96, .exact));
}

test "the first of a period, then one in so many, and what was left out told once" {
    var limiter: Limiter = try .init(std.testing.allocator, .{ .first = 2, .then = 3 });
    defer limiter.deinit(std.testing.allocator);
    const site = Site.of(.info, .http, "limited");
    var written: usize = 0;
    // Calls 1 and 2, then 5 and 8 of ten.
    for (1..11) |n| {
        const answer = limiter.ask(site, at(5_000));
        try expect.equal(n <= 2 or n == 5 or n == 8, answer.writes);
        try expect.equal(@as(u32, 0), answer.left_out);
        written += @intFromBool(answer.writes);
    }
    const next = limiter.ask(site, at(6_000));
    try expect.equal(true, next.writes);
    try expect.equal(@as(u32, @intCast(10 - written)), next.left_out);
    try expect.equal(@as(u32, 0), limiter.ask(site, at(6_001)).left_out);
    // A clock read just before the change counts in the new period.
    try expect.equal(false, limiter.ask(site, at(5_999)).writes);
}

test "a callsite has a count of its own, and a level above the limit none" {
    var limiter: Limiter = try .init(std.testing.allocator, .{ .first = 1 });
    defer limiter.deinit(std.testing.allocator);
    const now = at(1_000);
    try expect.equal(true, limiter.ask(Site.of(.info, .http, "one"), now).writes);
    try expect.equal(false, limiter.ask(Site.of(.info, .http, "one"), now).writes);
    try expect.equal(true, limiter.ask(Site.of(.info, .http, "two"), now).writes);
    for (0..3) |_| try expect.equal(true, limiter.ask(Site.of(.warn, .http, "one"), now).writes);
}

test "a callsite with no room is not limited" {
    var one: Limiter = try .init(std.testing.allocator, .{ .first = 0, .callsites = 1 });
    defer one.deinit(std.testing.allocator);
    try expect.equal(false, one.ask(Site.of(.info, .http, "in"), at(1)).writes);
    try expect.equal(true, one.ask(Site.of(.info, .http, "out"), at(1)).writes);
    try expect.equal(false, one.ask(Site.of(.info, .http, "in"), at(1)).writes);
    var none: Limiter = try .init(std.testing.allocator, .{ .first = 0, .callsites = 0 });
    defer none.deinit(std.testing.allocator);
    try expect.equal(true, none.ask(Site.of(.info, .http, "in"), at(1)).writes);
}
