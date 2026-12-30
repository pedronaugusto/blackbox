//! A set of `Levels` as calls read it while it changes: a level for every scope, and a table of 64-bit cells,
//! each a scope's and its level in one word. A reader loads words and takes no lock. The one task changing the
//! filter writes a word a scope and then the level for every other, so a reader finds each scope at its old level
//! or its new one: a scope with no level of its own any more goes to the new level for every scope in its cell,
//! and leaves the cell at the next change, when having none says the same.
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

    /// The same scope's cell at another threshold.
    fn at(cell: Cell, lowest: Threshold) Cell {
        return @fromBackingInt(cell.key() | @backingInt(lowest));
    }

    fn threshold(cell: Cell) Threshold {
        return @fromBackingInt(@truncate(@backingInt(cell)));
    }
};

/// The threshold of every scope with no cell in the low 8 bits, and in the high 56 how many changes there have
/// been: a reader tells a change by the count, since a level may be back at what it was.
const Default = enum(u64) {
    _,

    fn of(lowest: Threshold) Default {
        return @fromBackingInt(@backingInt(lowest));
    }

    /// What follows it: one change more, to `lowest`.
    fn next(default: Default, lowest: Threshold) Default {
        const changes = (@backingInt(default) >> 8) +% 1;
        return @fromBackingInt((changes << 8) | @backingInt(lowest));
    }

    fn threshold(default: Default) Threshold {
        return @fromBackingInt(@truncate(@backingInt(default)));
    }
};

/// How many of the cells a reader looks at: past them every one is free.
const Used = enum(u32) {
    none = 0,
    _,

    fn of(cells: usize) Used {
        return @fromBackingInt(@intCast(cells)); // safe: twice a u16 at most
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

/// The threshold of a scope with no cell. Stored after the cells of a change, so a reader that finds the new one
/// finds them.
default: aegis.Atomic(Default),
used: aegis.Atomic(Used) = .init(.none),
/// Two for each scope that may have a level of its own (`cellsFor`); the owner's to free.
cells: []aegis.Atomic(Cell),

/// A cell, for the owner to allocate.
pub const Storage = aegis.Atomic(Cell);

/// How many cells a filter takes for `scopes` with a level of their own: as many again are in use by the scopes
/// that had one until the last change.
pub fn cellsFor(scopes: u16) usize {
    return @as(usize, scopes) * 2;
}

/// A filter with one level for every scope, over cells of the caller's.
pub fn init(cells: []Storage, level: ?Level) Filter {
    for (cells) |*cell| cell.* = .init(.free);
    return .{ .default = .init(.of(.of(level))), .cells = cells };
}

/// The threshold of the scope `key` names.
pub fn thresholdOf(filter: *const Filter, key: Key) Threshold {
    while (true) {
        const default = filter.default.load(.acquire);
        if (filter.held(key)) |own| return own;
        // Changed by now: the scope may have had a cell since the first was read, and given it up.
        if (filter.default.load(.monotonic) == default) return default.threshold();
    }
}

/// The threshold in the cell of the scope `key` names, if it has one.
fn held(filter: *const Filter, key: Key) ?Threshold {
    for (filter.cells[0..@backingInt(filter.used.load(.acquire))]) |*cell| {
        const found = cell.load(.acquire);
        if (found.key() == @backingInt(key)) return found.threshold();
    }
    return null;
}

/// Whether any scope has another level than the default's, and the lowest threshold there is. Read by the task
/// that changes the filter.
pub fn extent(filter: *const Filter) struct { scoped: bool, lowest: Threshold } {
    const default = filter.default.load(.monotonic).threshold();
    var lowest = default;
    var scoped = false;
    for (filter.cells) |*cell| {
        const kept = cell.load(.monotonic);
        if (kept == .free or kept.threshold() == default) continue;
        scoped = true;
        lowest = lowest.lower(kept.threshold());
    }
    return .{ .scoped = scoped, .lowest = lowest };
}

/// Changes the filter to `levels`, or with more scopes than there is room for changes nothing. One task at a
/// time.
pub fn set(filter: *Filter, levels: Levels) error{TooManyScopes}!void {
    var distinct: usize = 0;
    for (0..levels.scopes.len) |i| distinct += @intFromBool(isLast(levels.scopes, i));
    if (distinct > filter.cells.len / 2) return error.TooManyScopes;
    const default = filter.default.load(.monotonic);
    const to: Threshold = .of(levels.default);
    // The scopes named no more. One at the level for every scope as it stands needs no cell to stay there; any
    // other goes to the new one in its cell, since with none it would be at the old one until that is stored.
    for (filter.cells) |*cell| {
        const kept = cell.load(.monotonic);
        if (kept == .free or names(levels.scopes, kept)) continue;
        cell.store(if (kept.threshold() == default.threshold()) .free else kept.at(to), .release);
    }
    for (levels.scopes, 0..) |scope, i| {
        if (!isLast(levels.scopes, i)) continue;
        const key = Key.of(scope.name);
        filter.cellFor(key).store(.of(key, .of(scope.level)), .release);
    }
    var used: usize = 0;
    for (filter.cells, 1..) |*cell, n| if (cell.load(.monotonic) != .free) {
        used = n;
    };
    filter.used.store(.of(used), .release);
    filter.default.store(default.next(to), .release);
}

/// Whether no scope after `i` has its name: a scope named twice has the last level.
fn isLast(scopes: []const Levels.Scope, i: usize) bool {
    const key = Key.of(scopes[i].name);
    for (scopes[i + 1 ..]) |after| if (Key.of(after.name) == key) return false;
    return true;
}

/// Whether `cell` is one of the scopes'.
fn names(scopes: []const Levels.Scope, cell: Cell) bool {
    for (scopes) |scope| if (@backingInt(Key.of(scope.name)) == cell.key()) return true;
    return false;
}

/// The cell `key` has, or one in no use.
fn cellFor(filter: *Filter, key: Key) *aegis.Atomic(Cell) {
    var free: ?*aegis.Atomic(Cell) = null;
    for (filter.cells) |*cell| {
        const kept = cell.load(.monotonic);
        if (kept.key() == @backingInt(key)) return cell;
        if (kept == .free and free == null) free = cell;
    }
    return free orelse aegis.assert.never("blackbox: the scopes were counted against the cells");
}

test "a scope has its own threshold, and every other the default's" {
    var cells: [4]Storage = undefined;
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

test "more scopes than there is room for change nothing, and a cell is used again" {
    var cells: [4]Storage = undefined;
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

test "with no scope apart after a change, no scope is looked up, and none after the next is looked for" {
    var cells: [2]Storage = undefined;
    var filter: Filter = .init(&cells, .info);
    try filter.set(.{ .default = .err, .scopes = &.{.{ .name = "a", .level = .debug }} });
    try filter.set(.{ .default = .warn });
    try expect.equal(false, filter.extent().scoped);
    try expect.equal(Threshold.of(.warn), filter.thresholdOf(.of("a")));
    try filter.set(.{ .default = .info });
    try expect.equal(Used.none, filter.used.load(.monotonic));
    try expect.equal(Threshold.of(.info), filter.thresholdOf(.of("a")));
}

test "a level that is back at what it was is a change to a reader that began before" {
    const a: Levels.Scope = .{ .name = "a", .level = .info };
    var cells: [2]Storage = undefined;
    var filter: Filter = .init(&cells, .trace);
    try filter.set(.{ .default = .err, .scopes = &.{a} });
    // What a reader of `a` does, with the changes between its steps: `a` has no cell as it looks, and the level
    // for every other scope, which `a` was at no time held to, is the one it read first.
    const first = filter.default.load(.acquire);
    try filter.set(.{ .default = .trace });
    try filter.set(.{ .default = .debug });
    try expect.equal(@as(?Threshold, null), filter.held(.of("a")));
    try filter.set(.{ .default = .err, .scopes = &.{a} });
    const last = filter.default.load(.monotonic);
    try expect.equal(first.threshold(), last.threshold());
    try std.testing.expect(first != last);
    try expect.equal(Threshold.of(.info), filter.thresholdOf(.of("a")));
}

test "a reader finds a scope at its old level or its new one, as it gets a level of its own and gives it up" {
    const io = std.testing.io;
    const Reader = struct {
        const State = enum(u8) { reading, done };
        filter: *const Filter,
        state: aegis.Atomic(State) = .init(.reading),
        wrong: usize = 0,

        fn run(r: *@This()) void {
            while (r.state.load(.monotonic) == .reading) {
                if (!r.filter.thresholdOf(.of("a")).passes(.info)) r.wrong += 1;
            }
        }
    };
    var cells: [2]Storage = undefined;
    var filter: Filter = .init(&cells, .trace);
    var reader: Reader = .{ .filter = &filter };
    var reading = io.concurrent(Reader.run, .{&reader}) catch return error.SkipZigTest;
    // `a` lets info through at every one of these; the level of every other scope does not at the first.
    for (0..20_000) |_| {
        try filter.set(.{ .default = .err, .scopes = &.{.{ .name = "a", .level = .info }} });
        try filter.set(.{ .default = .trace });
        try filter.set(.{ .default = .debug });
    }
    reader.state.store(.done, .monotonic);
    reading.await(io);
    try expect.equal(@as(usize, 0), reader.wrong);
}
