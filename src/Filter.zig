//! A set of `Levels` as calls read it while it changes: a level for every scope, and a table of 64-bit cells,
//! each a scope's and its level in one word. A reader loads words and takes no lock; the one task changing the
//! filter writes a word a scope, so a reader finds each scope at its old level or its new one.
const Filter = @This();
const std = @import("std");
const aegis = @import("aegis");
const expect = @import("shakedown").expect;
const Level = @import("level.zig").Level;
const Levels = @import("Levels.zig");

/// The lowest level written: a `Level`'s number, or one past them all for none.
pub const Threshold = enum(u8) {
    off = level_count,
    _,

    pub fn of(level: ?Level) Threshold {
        return if (level) |l| @fromBackingInt(@backingInt(l)) else .off;
    }

    pub fn passes(threshold: Threshold, level: Level) bool {
        return @backingInt(level) >= @backingInt(threshold);
    }

    pub fn lower(a: Threshold, b: Threshold) Threshold {
        return if (@backingInt(a) < @backingInt(b)) a else b;
    }

    pub fn higher(a: Threshold, b: Threshold) Threshold {
        return if (@backingInt(a) > @backingInt(b)) a else b;
    }
};

const level_count = @typeInfo(Level).@"enum".field_names.len;

/// A scope's key in the high 56 bits and its threshold in the low 8; zero for a cell in no use.
const Cell = enum(u64) {
    free = 0,
    _,

    fn of(scope: Key, lowest: Threshold) Cell {
        return @fromBackingInt(@backingInt(scope) | @backingInt(lowest));
    }

    fn key(cell: Cell) u64 {
        return @backingInt(cell) & ~@as(u64, 0xff);
    }
};

/// A scope as a cell names it: 56 bits of its name's hash, never zero, with the low 8 clear.
pub const Key = enum(u64) {
    _,

    pub fn of(scope: []const u8) Key {
        const high = std.hash.Wyhash.hash(0, scope) & ~@as(u64, 0xff);
        return @fromBackingInt(if (high == 0) 0x100 else high);
    }
};

/// The threshold of a scope with no cell.
default: aegis.Atomic(Threshold),
/// Room for every scope that may have a level of its own; the owner's to free.
cells: []aegis.Atomic(Cell),

/// A filter with one level for every scope, over cells of the caller's.
pub fn init(cells: []aegis.Atomic(Cell), level: ?Level) Filter {
    for (cells) |*cell| cell.* = .init(.free);
    return .{ .default = .init(.of(level)), .cells = cells };
}

/// A cell, for the owner to allocate.
pub const Storage = aegis.Atomic(Cell);

/// The threshold of the scope `key` names.
pub fn thresholdOf(filter: *const Filter, key: Key) Threshold {
    for (filter.cells) |*cell| {
        const held = cell.load(.monotonic);
        if (held.key() == @backingInt(key)) return @fromBackingInt(@truncate(@backingInt(held)));
    }
    return filter.default.load(.monotonic);
}

/// Whether any scope has a level of its own, and the lowest threshold there is. Read by the task that changes
/// the filter.
pub fn extent(filter: *const Filter) struct { scoped: bool, lowest: Threshold } {
    var lowest = filter.default.load(.monotonic);
    var scoped = false;
    for (filter.cells) |*cell| {
        const held = cell.load(.monotonic);
        if (held == .free) continue;
        scoped = true;
        lowest = lowest.lower(@fromBackingInt(@truncate(@backingInt(held))));
    }
    return .{ .scoped = scoped, .lowest = lowest };
}

/// Changes the filter to `levels`, or with more scopes than there are cells changes nothing. One task at a
/// time.
pub fn set(filter: *Filter, levels: Levels) error{TooManyScopes}!void {
    var distinct: usize = 0;
    for (levels.scopes, 0..) |scope, i| {
        const key = Key.of(scope.name);
        for (levels.scopes[0..i]) |before| {
            if (Key.of(before.name) == key) break;
        } else distinct += 1;
    }
    if (distinct > filter.cells.len) return error.TooManyScopes;
    // The scopes named no more first: their cells are what the new ones may need.
    for (filter.cells) |*cell| {
        const held = cell.load(.monotonic);
        if (held == .free) continue;
        for (levels.scopes) |scope| {
            if (@backingInt(Key.of(scope.name)) == held.key()) break;
        } else cell.store(.free, .monotonic);
    }
    for (levels.scopes) |scope| {
        const key = Key.of(scope.name);
        filter.cellFor(key).store(.of(key, .of(scope.level)), .monotonic);
    }
    filter.default.store(.of(levels.default), .monotonic);
}

/// The cell `key` has, or one in no use.
fn cellFor(filter: *Filter, key: Key) *aegis.Atomic(Cell) {
    var free: ?*aegis.Atomic(Cell) = null;
    for (filter.cells) |*cell| {
        const held = cell.load(.monotonic);
        if (held.key() == @backingInt(key)) return cell;
        if (held == .free and free == null) free = cell;
    }
    return free orelse aegis.assert.never("blackbox: the scopes were counted against the cells");
}

test "a scope has its own threshold, and every other the default's" {
    var cells: [2]Storage = undefined;
    var filter: Filter = .init(&cells, .info);
    try expect.equal(false, filter.extent().scoped);
    try filter.set(.{ .default = .warn, .scopes = &.{ .{ .name = "http", .level = .trace }, .{ .name = "db", .level = null } } });
    try std.testing.expect(filter.thresholdOf(.of("http")).passes(.trace));
    try std.testing.expect(!filter.thresholdOf(.of("db")).passes(.err));
    try std.testing.expect(filter.thresholdOf(.of("other")).passes(.warn));
    try std.testing.expect(!filter.thresholdOf(.of("other")).passes(.info));
    try expect.equal(true, filter.extent().scoped);
    try expect.equal(Threshold.of(.trace), filter.extent().lowest);
}

test "more scopes than cells change nothing, and a cell is used again" {
    var cells: [2]Storage = undefined;
    var filter: Filter = .init(&cells, .info);
    const a: Levels.Scope = .{ .name = "a", .level = .debug };
    const b: Levels.Scope = .{ .name = "b", .level = .debug };
    const c: Levels.Scope = .{ .name = "c", .level = .err };
    try filter.set(.{ .scopes = &.{ a, b } });
    try expect.failure(error.TooManyScopes, filter.set(.{ .default = .err, .scopes = &.{ a, b, c } }));
    try std.testing.expect(filter.thresholdOf(.of("a")).passes(.debug));
    try std.testing.expect(filter.thresholdOf(.of("z")).passes(.info));
    // One given twice is one scope, at the last level.
    try filter.set(.{ .scopes = &.{ b, c, .{ .name = "b", .level = .warn } } });
    try std.testing.expect(!filter.thresholdOf(.of("b")).passes(.info));
    try std.testing.expect(!filter.thresholdOf(.of("c")).passes(.warn));
    try std.testing.expect(!filter.thresholdOf(.of("a")).passes(.debug));
}
