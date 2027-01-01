//! The core: run-time levels, sinks, and delivery, synchronous or queued.
//!
//! Synchronous delivery encodes a record into the core's scratch buffer and renders it to each
//! sink at the call. Queued delivery copies the encoded record into a bounded ring, the shared
//! queue behind its lock or a producer's own ring with none, and `drain`, which runs on a task of its
//! own, renders them: at each turn it takes what every ring holds and renders it in time order, each
//! ring's own order kept. Before `drain` starts and after it stops, a queued call
//! renders synchronously, so a call never waits for a drain that is not coming and nothing is left
//! in a ring.
//!
//! Locks, in the order they are taken: the consumer (one turn at a time), the shared queue, the
//! scratch buffer, the kept records taken out, those being kept, then a sink's own. A log call never fails and never returns an error: a sink's
//! failure is counted, reported as a record to the other sinks, and the sink tried again at the
//! next record. A log call blocks cancellation for its own length, so a canceled task never
//! leaves half a record; the cancellation stays pending for its next cancellation point.
//!
//! A value's `format` runs once to be measured and again as its record is written, that time under the
//! queue's or the scratch buffer's lock; with a tail, as it is written for the tail, under none, and for a record
//! longer than the tail takes, four times in all. A sink runs under its own, so neither ever logs to the
//! logger it is called by, nor through `std.log` routed there.
const Core = @This();
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const almanac = @import("almanac");
const Level = @import("level.zig").Level;
const Levels = @import("Levels.zig");
const Filter = @import("Filter.zig");
const ids = @import("ids.zig");
const Site = @import("Site.zig");
const Sink = @import("Sink.zig");
const Record = @import("Record.zig");
const encode = @import("encode.zig");
const queue = @import("queue.zig");
const Kept = @import("Kept.zig");
const Limiter = @import("Limiter.zig");
const Tail = @import("Tail.zig");

pub const Options = struct {
    /// The lowest level written, in every scope and to every sink. `Logger.setLevels` gives a scope a level
    /// of its own, and `Logger.setSinkLevels` a sink.
    level: Level = .info,
    delivery: Delivery = .sync,
    /// The most scopes with a level of their own at once, for the logger and for each sink: sixteen bytes
    /// apiece, taken at `init`.
    max_scope_levels: u16 = 32,
    /// A record's most bytes: longer texts are cut, and fields that do not fit even so left out, the
    /// record counted as cut. At least 1 KiB.
    max_record: aegis.units.Bytes(u32) = .literal("16KiB"),
    /// How many records each callsite writes in a period; no limit when null.
    limit: ?Limiter.Limit = null,
    /// The records below the levels written to keep for an error; none when null.
    keep: ?Kept.Keep = null,
    /// The newest records to hold for a crash handler (`Logger.tail`); none when null.
    tail: ?Tail.Options = null,
};

pub const Delivery = union(enum) { sync, queued: Queued };

pub const Queued = struct {
    /// The shared queue's bytes: at least twice `max_record`, which a smaller one is rounded up to.
    capacity: aegis.units.Bytes(u32) = .literal("1MiB"),
    /// What a call does when its ring is full: wait for the drain, or drop the record and count it.
    when_full: enum { block, drop } = .block,
};

/// Counts of records, apart from every other count.
pub const RecordTag = struct {};
pub const Records = aegis.units.Count(RecordTag, u64);

/// What a core has counted.
pub const Status = struct {
    /// Records dropped because a ring was full (`when_full = .drop`).
    dropped: Records,
    /// Records with a text cut, or a field left out, at `max_record`.
    cut: Records,
    /// Records `Options.limit` left out.
    limited: Records,
    /// Records the tail has not, each place tried being a stopped thread's.
    not_in_tail: Records,
    /// Records logged through `std.log` before a core was installed.
    before_install: Records,
};

/// One sink's failures.
pub const SinkStatus = struct {
    failures: Records,
    /// The first failure's error, if any.
    first: ?anyerror,
};

/// Records logged through `std.log` with no logger installed: the `std.log` backend counts them.
pub var before_install: aegis.Atomic(Records) = .init(.fromRaw(0));

/// Where a test may make delivery let another task run (`aegis.points.yield`): between a call's
/// look at the drain's state and the step that acts on it, where a drain stopping in between is
/// what the locked recheck and the producer's second look are for. Inert outside a test build.
pub const Point = enum {
    /// A call found the drain running and has not yet taken the shared queue's lock.
    queued_after_state_check,
    /// A producer found the drain running and has not yet published its record.
    ring_after_state_check,
};

/// What becomes of a record.
pub const Verdict = enum {
    /// Nothing.
    no,
    /// It is written.
    write,
    /// It is kept for an error (`Options.keep`).
    keep,
    /// Only the tail holds it (`Options.tail`).
    tail,
};

const DrainState = enum(u8) { idle, running, stopped };
const Sleep = enum(u8) { awake, asleep };
const ErrorCode = enum(u16) { none = 0, _ };
/// Whether a sink fails. One that failed is `recovering` once it takes a record, which it may only have
/// buffered, and `healthy` once it has handed that on.
const Health = enum(u8) { healthy, failing, recovering };
/// Whether a sink holds a record of blackbox's own, written since it was last flushed.
const Own = enum(u8) { none, unflushed };

/// What a call compares its level with: the lowest level some scope and some sink let through, doubled, and
/// one more where a call at that level or above still has to be looked up (`judge`). A record is off by one
/// load, one compare and one branch whatever is set.
const Gate = enum(u8) {
    _,

    fn of(lowest: Filter.Threshold, looks_up: bool) Gate {
        return @fromBackingInt((@backingInt(lowest) * 2) + @intFromBool(looks_up));
    }

    /// Whether a record at `level` may be written. Of a gate twice some threshold, or one more, twice the
    /// level and one more is at least that only where the level is at least the threshold.
    inline fn opens(gate: Gate, level: Level) bool {
        return (@backingInt(level) * 2) + 1 >= @backingInt(gate);
    }

    inline fn looksUp(gate: Gate) bool {
        return @backingInt(gate) & 1 != 0;
    }
};

/// A sink, its levels and its record of failures.
const Slot = struct {
    sink: aegis.BlockingGuarded(*Sink),
    filter: Filter,
    /// Its filter's gate: what a record is compared with as it is rendered.
    gate: aegis.Atomic(Gate),
    failures: aegis.Atomic(Records) = .init(.fromRaw(0)),
    first: aegis.Atomic(ErrorCode) = .init(.none),
    health: aegis.Atomic(Health) = .init(.healthy),
    own: aegis.Atomic(Own) = .init(.none),
};

/// The shared queue and the rings the drain reads.
const Shared = struct {
    bytes: []u8,
    head: u64 = 0,
    tail: u64 = 0,
    rings: std.ArrayList(*Ring) = .empty,
};

/// The drain's side: a copy of the shared queue taken at each turn, and each source's place.
const Consumer = struct {
    local: []u8,
    sources: std.ArrayList(Source) = .empty,
    released: std.ArrayList(*Ring) = .empty,
};

/// Which turn is taken. The drain's last marks the drain stopped at the instant it takes the records,
/// so it renders what the rings held then, and every later record renders at its call.
const Turn = enum { ordinary, last };

/// Records to render in a turn: the shared queue's copy, or a producer's ring up to the tail seen.
const Source = struct {
    ring: ?*Ring,
    bytes: []const u8,
    head: u64,
    tail: u64,
};

gpa: Allocator,
slots: []Slot,
options: Options,
/// What a call reads.
gate: aegis.Atomic(Gate),
filter: Filter,
/// Taken by a change of levels, never by a call.
changing: aegis.Guarded(void) = .init({}),
/// The filters' cells, the core's and then each slot's.
cells: []Filter.Storage,
scratch: aegis.BlockingGuarded([]u8),
shared: aegis.BlockingGuarded(Shared),
consumer: aegis.BlockingGuarded(Consumer),
/// The drain waits on it for records.
work: aegis.Condition = .init(),
/// A call waits on it for room in a full ring.
room: aegis.Condition = .init(),
state: aegis.Atomic(DrainState) = .init(.idle),
sleep: aegis.Atomic(Sleep) = .init(.awake),
dropped: aegis.Atomic(Records) = .init(.fromRaw(0)),
dropped_reported: aegis.Atomic(Records) = .init(.fromRaw(0)),
cut: aegis.Atomic(Records) = .init(.fromRaw(0)),
limited: aegis.Atomic(Records) = .init(.fromRaw(0)),
not_in_tail: aegis.Atomic(Records) = .init(.fromRaw(0)),
limiter: ?Limiter,
kept: ?Kept,
tail: ?Tail,

pub fn init(gpa: Allocator, sinks: []const *Sink, options: Options) error{OutOfMemory}!Core {
    aegis.assert.invariant(options.max_record.compare(.literal("1KiB")) != .lt, "blackbox: max_record is at least 1 KiB");
    const slots = try gpa.alloc(Slot, sinks.len);
    errdefer gpa.free(slots);
    const each = Filter.cellsFor(options.max_scope_levels);
    const cells = try gpa.alloc(Filter.Storage, each * (sinks.len + 1));
    errdefer gpa.free(cells);
    for (slots, sinks, 1..) |*slot, sink, i| slot.* = .{
        .sink = .init(sink),
        .filter = .init(cells[i * each ..][0..each], .trace),
        .gate = .init(.of(.of(.trace), false)),
    };
    const scratch = try gpa.alloc(u8, options.max_record.raw());
    errdefer gpa.free(scratch);
    const queue_bytes: usize = switch (options.delivery) {
        .sync => 0,
        .queued => |q| queue.capacity(q.capacity.raw(), options.max_record.raw()),
    };
    const ring = try gpa.alloc(u8, queue_bytes);
    errdefer gpa.free(ring);
    const local = try gpa.alloc(u8, queue_bytes);
    errdefer gpa.free(local);
    // The shared queue is always a source of the drain's turns.
    var sources: std.ArrayList(Source) = try .initCapacity(gpa, 1);
    errdefer sources.deinit(gpa);
    var limiter: ?Limiter = if (options.limit) |limit| try Limiter.init(gpa, limit) else null;
    errdefer if (limiter) |*l| l.deinit(gpa);
    var kept: ?Kept = if (options.keep) |keep| try Kept.init(gpa, keep, options.max_record.raw()) else null;
    errdefer if (kept) |*k| k.deinit(gpa);
    const tail: ?Tail = if (options.tail) |t| try Tail.init(gpa, t) else null;
    var core: Core = .{
        .gpa = gpa,
        .slots = slots,
        .options = options,
        .gate = .init(.of(.of(options.level), false)),
        .filter = .init(cells[0..each], options.level),
        .cells = cells,
        .scratch = .init(scratch),
        .shared = .init(.{ .bytes = ring }),
        .consumer = .init(.{ .local = local, .sources = sources }),
        .limiter = limiter,
        .kept = kept,
        .tail = tail,
    };
    core.gate = .init(core.gateNow());
    return core;
}

/// Frees the core. Asserts the drain is not running and every producer was released.
pub fn deinit(core: *Core, io: Io) void {
    _ = io;
    aegis.assert.invariant(core.state.load(.acquire) != .running, "blackbox: the core's drain still runs at deinit");
    const shared = core.shared.teardown();
    aegis.assert.invariant(shared.rings.items.len == 0, "blackbox: a producer was not released before deinit");
    shared.rings.deinit(core.gpa);
    core.gpa.free(shared.bytes);
    const consumer = core.consumer.teardown();
    consumer.sources.deinit(core.gpa);
    consumer.released.deinit(core.gpa);
    core.gpa.free(consumer.local);
    core.gpa.free(core.scratch.teardown().*);
    if (core.limiter) |*limiter| limiter.deinit(core.gpa);
    if (core.kept) |*kept| kept.deinit(core.gpa);
    if (core.tail) |*tail| tail.deinit(core.gpa);
    core.gpa.free(core.slots);
    core.gpa.free(core.cells);
    core.* = undefined;
}

/// Changes the logger's levels, or sink `index`'s. A call meanwhile finds each scope at its old level or its
/// new one.
pub fn setLevels(core: *Core, sink: ?usize, levels: Levels) error{TooManyScopes}!void {
    var changing = core.changing.acquire();
    defer changing.deinit();
    const filter = if (sink) |index| &core.slots[index].filter else &core.filter;
    try filter.set(levels);
    if (sink) |index| {
        const extent = filter.extent();
        core.slots[index].gate.store(.of(extent.lowest, extent.scoped), .monotonic);
    }
    core.gate.store(core.gateNow(), .monotonic);
}

/// The calls' gate for the filters as they are: a record passes the logger's and some sink's, so it is at the
/// lowest either lets through at least. With no scope apart that is the whole answer.
fn gateNow(core: *const Core) Gate {
    const own = core.filter.extent();
    var lowest = own.lowest;
    var looks_up = own.scoped;
    if (core.slots.len > 0) {
        var sinks: Filter.Threshold = .off;
        for (core.slots) |*slot| {
            const extent = slot.filter.extent();
            sinks = sinks.lower(extent.lowest);
            looks_up = looks_up or extent.scoped;
        }
        lowest = lowest.higher(sinks);
    }
    // A record below the levels may be kept or held in the tail, and one within them past its callsite's limit.
    if (core.kept) |*kept| lowest = lowest.lower(.of(kept.keep.level));
    if (core.tail) |*tail| lowest = lowest.lower(.of(tail.options.level));
    return .of(lowest, looks_up or core.kept != null or core.tail != null or core.limiter != null);
}

/// What becomes of a record at `level` in `scope`, as things are now and before any limit: the one answer for a
/// call that logs and for one that asks.
pub inline fn judge(core: *const Core, level: Level, scope: []const u8) Verdict {
    const gate = core.gate.load(.monotonic);
    if (!gate.opens(level)) return .no;
    if (!gate.looksUp()) return .write;
    return core.lookUp(level, scope);
}

/// The answer where the level alone does not give it.
fn lookUp(core: *const Core, level: Level, scope: []const u8) Verdict {
    @branchHint(.unlikely);
    if (core.admitsIn(level, scope)) return .write;
    if (core.kept) |*kept| if (level.passes(kept.keep.level)) return .keep;
    if (core.tail) |*tail| if (level.passes(tail.options.level)) return .tail;
    return .no;
}

/// The answer where a scope has a level of its own: the logger's for the scope, then any sink's.
fn admitsIn(core: *const Core, level: Level, scope: []const u8) bool {
    const key: Filter.Key = .of(scope);
    if (!core.filter.thresholdOf(key).passes(level)) return false;
    for (core.slots) |*slot| if (slot.filter.thresholdOf(key).passes(level)) return true;
    return core.slots.len == 0;
}

/// Whether a sink's own levels take a record.
fn takes(slot: *const Slot, level: Level, scope: []const u8) bool {
    const gate = slot.gate.load(.monotonic);
    if (!gate.opens(level)) return false;
    return !gate.looksUp() or slot.filter.thresholdOf(.of(scope)).passes(level);
}

/// A ring of a task's own, of `capacity` bytes (at least twice `max_record`, which a smaller one is
/// rounded up to), which the drain reads with no lock.
pub fn addRing(core: *Core, io: Io, gpa: Allocator, capacity: aegis.units.Bytes(u32)) error{OutOfMemory}!*Ring {
    const r = try Ring.create(core, gpa, queue.capacity(capacity.raw(), core.options.max_record.raw()));
    errdefer r.destroy();
    // Room for the drain's view of it is made before the drain can see it.
    var consumer = core.consumer.acquireUncancelable(io);
    defer consumer.deinit(io);
    var shared = core.shared.acquireUncancelable(io);
    defer shared.deinit(io);
    const count = shared.value().rings.items.len + 1;
    try consumer.value().sources.ensureTotalCapacity(core.gpa, count + 1);
    try consumer.value().released.ensureTotalCapacity(core.gpa, count);
    try shared.value().rings.append(core.gpa, r);
    return r;
}

pub fn status(core: *const Core) Status {
    return .{
        .dropped = core.dropped.load(.monotonic),
        .cut = core.cut.load(.monotonic),
        .limited = core.limited.load(.monotonic),
        .not_in_tail = core.not_in_tail.load(.monotonic),
        .before_install = before_install.load(.monotonic),
    };
}

/// Sink `index`'s failures, in the order the sinks were given.
pub fn sinkStatus(core: *const Core, index: usize) SinkStatus {
    const slot = &core.slots[index];
    const code = slot.first.load(.monotonic);
    return .{
        .failures = slot.failures.load(.monotonic),
        .first = if (code == .none) null else @errorFromInt(@backingInt(code)),
    };
}

/// Where a call's record goes: the core (the shared queue when queued), or a producer's ring.
pub const Target = union(enum) {
    core: *Core,
    ring: *Ring,

    pub fn of(target: Target) *Core {
        return switch (target) {
            .core => |c| c,
            .ring => |r| r.core,
        };
    }
};

/// What a call adds to its site.
pub const Context = struct {
    trace: ?ids.TraceId = null,
    span: ?ids.SpanId = null,
    sampled: bool = true,
    scope: ?[]const u8 = null,
};

/// One call: its record encoded and delivered, if its level is on.
pub fn emit(target: Target, io: Io, site: *const Site, context: Context, fields: anytype) void {
    const core = target.of();
    // `judge`, its scope looked at only where the gate asks for it.
    const gate = core.gate.load(.monotonic);
    if (!gate.opens(site.level)) return;
    var verdict: Verdict = .write;
    if (gate.looksUp()) {
        verdict = core.lookUp(site.level, context.scope orelse site.scope);
        if (verdict == .no or (verdict == .write and !withinLimit(target, io, site, context))) return;
    }
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const head: Record.Head = .{ .site = site, .at = almanac.now(io), .trace = context.trace, .span = context.span, .sampled = context.sampled, .scope = context.scope };
    const m = encode.measure(fields, core.payloadLimit());
    const encoded: Encoded(@TypeOf(fields)) = .{ .head = head, .fields = fields, .measure = &m, .limit = core.payloadLimit() };
    deliver(target, io, verdict, &encoded);
}

/// Whether the callsite may write another record in this period; one that may not is counted. The first call of a
/// period says, before its own record, how many the last one left out.
fn withinLimit(target: Target, io: Io, site: *const Site, context: Context) bool {
    const core = target.of();
    const limiter = if (core.limiter) |*limiter| limiter else return true;
    const answer = limiter.ask(site, .fromTimestamp(Io.Clock.awake.now(io), .exact));
    if (!answer.writes) _ = core.limited.fetchAddWrapping(.fromRaw(1), .monotonic);
    if (answer.left_out > 0) {
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        const fields = .{ .message = site.message, .left_out = answer.left_out };
        const m = encode.measure(fields, core.payloadLimit());
        const encoded: Encoded(@TypeOf(fields)) = .{
            .head = .{ .site = leftOutSite(site.level), .at = almanac.now(io), .scope = context.scope orelse site.scope },
            .fields = fields,
            .measure = &m,
            .limit = core.payloadLimit(),
        };
        deliver(target, io, .write, &encoded);
    }
    return answer.writes;
}

/// The site of a record that says how many a limit left out, at their level.
fn leftOutSite(level: Level) *const Site {
    return switch (level) {
        inline else => |l| Site.of(l, .blackbox, "records left out"),
    };
}

/// A record ready to write (`len`, `write` and `cutInto`), to where its verdict and its target's delivery take it.
/// The caller has blocked cancellation.
pub fn deliver(target: Target, io: Io, verdict: Verdict, encoded: anytype) void {
    if (target.of().tail) |*tail| {
        @branchHint(.unlikely);
        if (encoded.head.site.level.passes(tail.options.level)) return holdAndSend(target, io, verdict, tail, encoded);
    }
    send(target, io, verdict, encoded);
}

/// Into the tail first, before any lock is taken: a record that then waits for a full queue, is dropped by one, or
/// waits behind a sink that hangs is there already. One longer than the tail takes is encoded for it apart.
noinline fn holdAndSend(target: Target, io: Io, verdict: Verdict, tail: *Tail, encoded: anytype) void {
    var bytes: [Tail.longest]u8 = undefined;
    if (encoded.len() > bytes.len) {
        target.of().hold(tail, bytes[0..encoded.cutInto(&bytes)]);
        return send(target, io, verdict, encoded);
    }
    const w = encoded.write(&bytes);
    target.of().hold(tail, bytes[0..w.used]);
    const written: Written = .{ .bytes = bytes[0..w.used], .cut = w.cut };
    send(target, io, verdict, &written);
}

fn hold(core: *Core, tail: *Tail, record: []const u8) void {
    if (!tail.add(record)) _ = core.not_in_tail.fetchAddWrapping(.fromRaw(1), .monotonic);
}

/// The newest records the tail holds, as lines.
pub fn writeTail(core: *const Core, w: *Io.Writer) Io.Writer.Error!void {
    if (core.tail) |*tail| try tail.write(w);
}

/// To the sinks or to the kept records, as the verdict says.
fn send(target: Target, io: Io, verdict: Verdict, encoded: anytype) void {
    const core = target.of();
    if (verdict != .write) {
        @branchHint(.unlikely);
        if (verdict != .keep) return;
        const kept = if (core.kept) |*kept| kept else return;
        if (kept.add(io, encoded)) core.countCut();
        return;
    }
    switch (core.options.delivery) {
        .sync => core.renderNow(io, encoded),
        .queued => switch (target) {
            .core => core.enqueue(io, encoded),
            .ring => |r| r.push(io, encoded),
        },
    }
}

/// A record encoded already.
const Written = struct {
    bytes: []const u8,
    cut: bool,

    pub fn len(w: *const Written) usize {
        return w.bytes.len;
    }

    pub fn write(w: *const Written, dest: []u8) struct { used: usize, cut: bool } {
        @memcpy(dest[0..w.bytes.len], w.bytes);
        return .{ .used = w.bytes.len, .cut = w.cut };
    }
};

/// A record whose fields were encoded before: a span's.
pub const Raw = struct {
    head: Record.Head,
    payload: []const u8,
    count: u16,
    cut: bool,
    ended: Record.Ended,

    pub fn len(r: *const Raw) usize {
        return Record.header_bytes + r.payload.len + Record.ended_bytes;
    }

    pub fn write(r: *const Raw, dest: []u8) struct { used: usize, cut: bool } {
        @memcpy(dest[Record.header_bytes..][0..r.payload.len], r.payload);
        Record.writeEnded(dest[Record.header_bytes + r.payload.len ..][0..Record.ended_bytes], r.ended);
        Record.writeHeader(dest[0..Record.header_bytes], r.head, r.len(), r.count);
        return .{ .used = r.len(), .cut = r.cut };
    }

    /// Of a span's record, which is never long enough to be cut again.
    fn cutInto(_: *const Raw, _: []u8) usize {
        aegis.assert.never("blackbox: a span's record is longer than the tail takes");
    }
};

fn payloadLimit(core: *const Core) usize {
    const limit = core.options.max_record.sub(.fromRaw(Record.header_bytes)) catch aegis.assert.never("max_record is at least 1 KiB, past a header");
    return limit.raw();
}

/// A record ready to be written wherever it goes.
pub fn Encoded(comptime Fields: type) type {
    return struct {
        head: Record.Head,
        fields: Fields,
        measure: *const encode.Measure(Fields),
        limit: usize,

        /// Its bytes in all.
        pub fn len(e: *const @This()) usize {
            return Record.header_bytes + e.measure.size(e.limit);
        }

        /// Writes it into `dest` (`len` bytes at least); returns the bytes used and whether a text
        /// was cut or a field left out.
        pub fn write(e: *const @This(), dest: []u8) struct { used: usize, cut: bool } {
            const p = encode.put(dest[Record.header_bytes..], e.fields, e.measure, e.limit);
            const used = Record.header_bytes + p.used;
            Record.writeHeader(dest[0..Record.header_bytes], e.head, used, p.count);
            return .{ .used = used, .cut = p.cut };
        }

        /// Writes what of it fits into `dest`, measured anew for that; returns the bytes used.
        fn cutInto(e: *const @This(), dest: []u8) usize {
            const limit = dest.len - Record.header_bytes;
            const m = encode.measure(e.fields, limit);
            return (Encoded(Fields){ .head = e.head, .fields = e.fields, .measure = &m, .limit = limit }).write(dest).used;
        }
    };
}

/// Renders a record at the call, through the scratch buffer.
pub fn renderNow(core: *Core, io: Io, encoded: anytype) void {
    {
        var scratch = core.scratch.acquireUncancelable(io);
        defer scratch.deinit(io);
        const w = encoded.write(scratch.value().*);
        if (w.cut) core.countCut();
        const record = Record.read(scratch.value().*[0..w.used]);
        core.renderAll(io, &record);
    }
    core.flushSinks(io);
}

pub fn countCut(core: *Core) void {
    _ = core.cut.fetchAddWrapping(.fromRaw(1), .monotonic);
}

pub fn countDropped(core: *Core) void {
    _ = core.dropped.fetchAddWrapping(.fromRaw(1), .monotonic);
}

/// Into the shared queue, or rendered at the call when no drain runs.
fn enqueue(core: *Core, io: Io, encoded: anytype) void {
    if (core.state.load(.seq_cst) != .running) return core.renderAfterQueued(io, encoded);
    aegis.points.yield(Point.queued_after_state_check);
    const len = encoded.len();
    var shared = core.shared.acquireUncancelable(io);
    while (true) {
        const s = shared.value();
        if (core.state.load(.seq_cst) != .running) {
            shared.deinit(io);
            return core.renderAfterQueued(io, encoded);
        }
        if (queue.place(s.bytes.len, s.head, s.tail, len)) |p| {
            if (p.skipped) queue.markSkip(s.bytes, s.tail);
            const w = encoded.write(s.bytes[p.offset..][0..len]);
            if (w.cut) core.countCut();
            s.tail = p.start + queue.aligned(w.used);
            break;
        }
        switch (core.options.delivery.queued.when_full) {
            .drop => {
                core.countDropped();
                shared.deinit(io);
                return;
            },
            .block => {
                core.work.signal(io);
                if (!core.waitRoom(&shared, io)) {
                    core.countDropped();
                    shared.deinit(io);
                    return;
                }
            },
        }
    }
    core.work.signal(io);
    shared.deinit(io);
}

/// Rendered at the call once no drain runs, after what was queued before it: a drain that stopped
/// may still be rendering its last turn, which holds the caller's own earlier records. This turn
/// waits for that one to end, and renders what any ring still holds.
fn renderAfterQueued(core: *Core, io: Io, encoded: anytype) void {
    core.turn(io, .ordinary);
    core.renderNow(io, encoded);
}

/// Wakes the drain if it sleeps: called by a producer after it writes, with no lock held.
pub fn wake(core: *Core, io: Io) void {
    if (core.sleep.load(.seq_cst) != .asleep) return;
    var shared = core.shared.acquireUncancelable(io);
    defer shared.deinit(io);
    core.work.signal(io);
}

/// Whether the drain runs: what a producer reads after it writes, to learn whether the drain will
/// see what it wrote.
pub fn draining(core: *const Core) bool {
    return core.state.load(.seq_cst) == .running;
}

/// What a wait for room in a full ring came to.
pub const Room = enum {
    /// The record fits now.
    fits,
    /// The drain stopped: the caller renders at the call.
    stopped,
    /// No wait was possible (the condition's waiter limit): the caller drops the record.
    refused,
};

/// Waits for room in a full producer's ring while the drain runs.
pub fn waitForRoom(core: *Core, io: Io, p: *Ring, len: usize) Room {
    var shared = core.shared.acquireUncancelable(io);
    defer shared.deinit(io);
    while (core.state.load(.seq_cst) == .running) {
        if (p.fits(len)) return .fits;
        core.work.signal(io);
        if (!core.waitRoom(&shared, io)) return .refused;
    }
    return .stopped;
}

/// Waits on `room` with the shared queue's lock held; false when the waiter limit refuses the wait.
fn waitRoom(core: *Core, shared: *aegis.BlockingGuarded(Shared).Guard, io: Io) bool {
    shared.waitUncancelable(&core.room, io, .none) catch |err| switch (err) {
        error.Timeout => aegis.assert.never("blackbox: a wait with no deadline timed out"),
        error.WaiterLimit => return false,
    };
    return true;
}

/// Renders a producer's ring with no drain to read it: after the drain stopped, its owner's.
pub fn renderOwn(core: *Core, io: Io, p: *Ring) void {
    var consumer = core.consumer.acquireUncancelable(io);
    defer consumer.deinit(io);
    var rendered = false;
    while (p.next()) |bytes| {
        const record = Record.read(bytes.record);
        core.renderAll(io, &record);
        p.consumed(bytes.after);
        rendered = true;
    }
    if (rendered) core.flushSinks(io);
}

/// Releases a producer: renders what is queued, its ring's records among them, and frees the ring before
/// this returns, so what the ring was allocated from may go next.
pub fn release(core: *Core, io: Io, p: *Ring) void {
    {
        var shared = core.shared.acquireUncancelable(io);
        defer shared.deinit(io);
        p.released = true;
    }
    // A turn of the drain's may take the ring first: it has freed it by the time this one begins.
    core.turn(io, .ordinary);
}

/// Renders queued records until canceled; then takes one last turn, which marks the drain stopped
/// (later calls render at the call), and returns. A cancel is seen between turns, whether or not
/// records wait, so at most two turns begin or go on after it: one already past that look, and the
/// last. Each renders the records the rings held as it took them, and no later one.
pub fn drain(core: *Core, io: Io) void {
    const before = core.state.swap(.running, .seq_cst);
    aegis.assert.invariant(before == .idle, "blackbox: a core is drained once");
    while (true) {
        core.waitWork(io) catch |err| switch (err) {
            error.Canceled => return core.turn(io, .last),
        };
        core.turn(io, .ordinary);
    }
}

/// Waits until a ring holds a record. A cancel ends it even when one does: other tasks may log
/// without a gap, and the drain would then never wait.
fn waitWork(core: *Core, io: Io) Io.Cancelable!void {
    try io.checkCancel();
    var shared = core.shared.acquireUncancelable(io);
    defer shared.deinit(io);
    core.sleep.store(.asleep, .seq_cst);
    defer core.sleep.store(.awake, .seq_cst);
    if (core.pending(shared.value())) return;
    shared.wait(&core.work, io, .none) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Timeout => aegis.assert.never("blackbox: a wait with no deadline timed out"),
        error.WaiterLimit => aegis.assert.never("blackbox: the drain is the one task waiting for work"),
    };
}

/// Whether any ring holds a record; with the shared queue's lock held.
fn pending(core: *const Core, shared: *const Shared) bool {
    _ = core;
    if (shared.head != shared.tail) return true;
    for (shared.rings.items) |p| if (p.holds()) return true;
    return false;
}

/// Renders what is queued now, then flushes every sink.
pub fn flush(core: *Core, io: Io) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    core.turn(io, .ordinary);
    core.flushSinks(io);
}

/// Has every sink hand on what it buffered: after a turn, a record rendered at the call, or a
/// producer's own records, so a sink may batch what one of those renders (the chronicle sink's one
/// append per turn) and each record has been handed on when what rendered it returns. A flush that
/// fails is reported to the other sinks, so those are flushed again; a sink's run of failures is
/// reported once and no record ends it here, so this ends.
fn flushSinks(core: *Core, io: Io) void {
    for (core.slots) |*slot| core.flushSink(io, slot);
    var again = true;
    while (again) {
        again = false;
        for (core.slots) |*slot| if (slot.own.load(.monotonic) == .unflushed) {
            core.flushSink(io, slot);
            again = true;
        };
    }
}

fn flushSink(core: *Core, io: Io, slot: *Slot) void {
    const result = blk: {
        var sink = slot.sink.acquireUncancelable(io);
        defer sink.deinit(io);
        slot.own.store(.none, .monotonic);
        break :blk sink.value().*.flush(io);
    };
    if (result) |_| {
        if (slot.health.load(.monotonic) == .recovering) slot.health.store(.healthy, .monotonic);
    } else |err| core.failed(io, slot, err);
}

/// One turn of the drain: every record queued now, in time order, each ring's own order kept. A
/// record queued after the turn took them is left to the next.
fn turn(core: *Core, io: Io, which: Turn) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    var consumer_guard = core.consumer.acquireUncancelable(io);
    defer consumer_guard.deinit(io);
    const consumer = consumer_guard.value();
    consumer.sources.clearRetainingCapacity();
    consumer.released.clearRetainingCapacity();
    {
        var shared_guard = core.shared.acquireUncancelable(io);
        defer shared_guard.deinit(io);
        const shared = shared_guard.value();
        // Before the rings' tails are read: a producer that publishes past the tail read here finds
        // the drain stopped, and renders its record itself.
        if (which == .last) core.state.store(.stopped, .seq_cst);
        // The shared queue's records, copied out so its lock is not held while sinks write.
        var copied: usize = 0;
        var head = shared.head;
        while (head != shared.tail) {
            const r = queue.at(shared.bytes, head);
            @memcpy(consumer.local[copied..][0..r.record.len], r.record);
            copied += queue.aligned(r.record.len);
            head = r.after;
        }
        shared.head = head;
        if (copied > 0 or which == .last) core.room.broadcast(io);
        consumer.sources.appendAssumeCapacity(.{ .ring = null, .bytes = consumer.local, .head = 0, .tail = copied });
        for (shared.rings.items) |p| {
            // A released producer writes no more: what it holds now is all it will hold.
            if (p.released) consumer.released.appendAssumeCapacity(p);
            consumer.sources.appendAssumeCapacity(.{ .ring = p, .bytes = p.bytes, .head = p.headPosition(), .tail = p.tailPosition() });
        }
    }
    var rendered = core.reportDropped(io);
    const sources = consumer.sources.items;
    while (true) {
        var pick: ?usize = null;
        var earliest: almanac.Timestamp = undefined;
        for (sources, 0..) |*s, i| {
            if (s.head == s.tail) continue;
            const at = Record.timeOf(recordAt(s).record);
            if (pick == null or at.compare(earliest) == .lt) {
                pick = i;
                earliest = at;
            }
        }
        const i = pick orelse break;
        const s = &sources[i];
        const r = recordAt(s);
        const record = Record.read(r.record);
        core.renderAll(io, &record);
        s.head = r.after;
        if (s.ring) |p| p.consumed(r.after);
        rendered = true;
    }
    if (rendered) core.flushSinks(io);
    if (sources.len > 1) {
        var shared_guard = core.shared.acquireUncancelable(io);
        defer shared_guard.deinit(io);
        core.room.broadcast(io);
        const list = &shared_guard.value().rings;
        for (consumer.released.items) |p| {
            for (list.items, 0..) |item, j| if (item == p) {
                _ = list.swapRemove(j);
                break;
            };
        }
    }
    for (consumer.released.items) |p| p.destroy();
}

/// The record at a source's head, and the position after it. A turn reads a source until its head
/// is its tail, so a record must be whole and end at the tail at most: one that ran past it (a
/// length word the writer never wrote, read as zero, skips a lap each time) would keep the turn
/// rendering with no end. It stops here, named, instead.
fn recordAt(s: *const Source) struct { record: []const u8, after: u64 } {
    const r: struct { record: []const u8, after: u64 } = if (s.ring == null) blk: {
        const len = Record.lengthOf(s.bytes[@intCast(s.head)..]);
        break :blk .{ .record = s.bytes[@intCast(s.head)..][0..len], .after = s.head + queue.aligned(len) };
    } else blk: {
        const at = queue.at(s.bytes, s.head);
        break :blk .{ .record = at.record, .after = at.after };
    };
    aegis.assert.invariant(r.record.len >= Record.header_bytes and r.after <= s.tail, "blackbox: a queued record runs past what its writer published");
    return .{ .record = r.record, .after = r.after };
}

const dropped_site = Site.of(.warn, .blackbox, "records dropped");
const failed_site = Site.of(.err, .blackbox, "sink failed");

/// A record of the drops since the last one, when there were any; whether it wrote one.
fn reportDropped(core: *Core, io: Io) bool {
    const now = core.dropped.load(.monotonic);
    const before = core.dropped_reported.swap(now, .monotonic);
    if (now.eql(before)) return false;
    const since = now.sub(before) catch aegis.assert.never("blackbox: the dropped count only grows");
    core.renderInternal(io, dropped_site, .{ .dropped = since.raw() }, null);
    return true;
}

/// A record of blackbox's own, rendered at once to every sink but `skip`; `flushSinks` hands it on.
fn renderInternal(core: *Core, io: Io, site: *const Site, fields: anytype, skip: ?usize) void {
    var bytes: [Record.header_bytes + 256]u8 = undefined;
    const m = encode.measure(fields, 256);
    const p = encode.put(bytes[Record.header_bytes..], fields, &m, 256);
    Record.writeHeader(bytes[0..Record.header_bytes], .{ .site = site, .at = almanac.now(io) }, Record.header_bytes + p.used, p.count);
    if (core.tail) |*tail| if (site.level.passes(tail.options.level)) core.hold(tail, bytes[0 .. Record.header_bytes + p.used]);
    const record = Record.read(&bytes);
    for (core.slots, 0..) |*slot, i| {
        if (skip == i or !takes(slot, site.level, site.scope)) continue;
        var sink = slot.sink.acquireUncancelable(io);
        defer sink.deinit(io);
        slot.own.store(.unflushed, .monotonic);
        sink.value().*.write(io, &record) catch |err| core.countFailure(slot, err);
    }
}

/// Renders a record to every sink whose levels take it, each under its own lock; the kept records before one that
/// asks for them, to the same sinks.
pub fn renderAll(core: *Core, io: Io, record: *const Record) void {
    if (core.kept) |*kept| if (record.level.passes(kept.keep.on)) core.renderKept(io, kept, record.level, record.scope);
    core.renderAs(io, record, record.level, record.scope);
}

/// Renders the kept records, which are kept no more, to every sink that takes `level` in `scope`.
fn renderKept(core: *Core, io: Io, kept: *Kept, level: Level, scope: []const u8) void {
    var half = kept.taken.acquireUncancelable(io);
    defer half.deinit(io);
    var records = kept.take(io, half.value());
    while (records.next()) |bytes| {
        const record = Record.read(bytes);
        core.renderAs(io, &record, level, scope);
    }
}

/// Renders the kept records now, after what is queued, to every sink that takes the level they are kept for.
pub fn writeKept(core: *Core, io: Io) void {
    const kept = if (core.kept) |*kept| kept else return;
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    core.turn(io, .ordinary);
    core.renderKept(io, kept, kept.keep.on, "");
    core.flushSinks(io);
}

/// Renders a record to every sink that takes `level` in `scope`.
fn renderAs(core: *Core, io: Io, record: *const Record, level: Level, scope: []const u8) void {
    for (core.slots) |*slot| {
        if (!takes(slot, level, scope)) continue;
        const result = blk: {
            var sink = slot.sink.acquireUncancelable(io);
            defer sink.deinit(io);
            break :blk sink.value().*.write(io, record);
        };
        if (result) |_| {
            if (slot.health.load(.monotonic) == .failing) slot.health.store(.recovering, .monotonic);
        } else |err| core.failed(io, slot, err);
    }
}

/// Counts a sink's failure.
fn countFailure(core: *Core, slot: *Slot, err: Sink.WriteError) void {
    _ = core;
    _ = slot.failures.fetchAddWrapping(.fromRaw(1), .monotonic);
    _ = slot.first.cmpxchgStrong(.none, @fromBackingInt(@intCast(@intFromError(err))), .monotonic, .monotonic);
}

/// Counts a sink's failure; the first of a run of them is reported to the other sinks. A run ends once
/// the sink has handed a record on.
fn failed(core: *Core, io: Io, slot: *Slot, err: Sink.WriteError) void {
    core.countFailure(slot, err);
    if (slot.health.swap(.failing, .monotonic) != .healthy) return;
    const index = (@intFromPtr(slot) - @intFromPtr(core.slots.ptr)) / @sizeOf(Slot);
    core.renderInternal(io, failed_site, .{ .sink = index, .@"error" = err }, index);
}

/// A task's own ring: its owner writes it and the drain reads it, with no lock. The tail is the
/// owner's, the head the drain's; each publishes its own with a release store and reads the
/// other's with an acquire load.
pub const Ring = struct {
    core: *Core,
    gpa: Allocator,
    bytes: []u8,
    /// The drain's: what it has rendered.
    head: aegis.Atomic(Position) = .init(.fromRaw(0)),
    /// The owner's: what it has written.
    tail: aegis.Atomic(Position) = .init(.fromRaw(0)),
    /// Set by `release`, under the shared queue's lock: the owner writes no more, and the next turn
    /// frees the ring.
    released: bool = false,

    /// A position in a ring: bytes ever written to it.
    pub const Position = aegis.units.Bytes(u64);

    pub fn create(core: *Core, gpa: Allocator, capacity: usize) error{OutOfMemory}!*Ring {
        const r = try gpa.create(Ring);
        errdefer gpa.destroy(r);
        r.* = .{ .core = core, .gpa = gpa, .bytes = try gpa.alloc(u8, capacity) };
        return r;
    }

    pub fn destroy(r: *Ring) void {
        const gpa = r.gpa;
        gpa.free(r.bytes);
        gpa.destroy(r);
    }

    /// Writes a record into the ring, or with no drain running renders it at the call.
    pub fn push(r: *Ring, io: Io, encoded: anytype) void {
        const core = r.core;
        if (!core.draining()) {
            if (r.holds()) core.renderOwn(io, r);
            return core.renderNow(io, encoded);
        }
        const len = encoded.len();
        while (true) {
            const head = r.head.load(.acquire).raw();
            const tail = r.tail.load(.monotonic).raw();
            if (queue.place(r.bytes.len, head, tail, len)) |place| {
                if (place.skipped) queue.markSkip(r.bytes, tail);
                const w = encoded.write(r.bytes[place.offset..][0..len]);
                if (w.cut) core.countCut();
                aegis.points.yield(Point.ring_after_state_check);
                r.tail.store(.fromRaw(place.start + queue.aligned(w.used)), .seq_cst);
                break;
            }
            switch (core.options.delivery.queued.when_full) {
                .drop => return core.countDropped(),
                .block => switch (core.waitForRoom(io, r, len)) {
                    .fits => {},
                    .refused => return core.countDropped(),
                    .stopped => {
                        core.renderOwn(io, r);
                        return core.renderNow(io, encoded);
                    },
                },
            }
        }
        core.wake(io);
        // A drain that stopped after this record was written may not have seen it.
        if (!core.draining()) core.renderOwn(io, r);
    }

    /// Whether a record of `len` bytes fits now.
    pub fn fits(r: *const Ring, len: usize) bool {
        return queue.place(r.bytes.len, r.head.load(.acquire).raw(), r.tail.load(.monotonic).raw(), len) != null;
    }

    /// Whether the ring holds a record the drain has not rendered.
    pub fn holds(r: *const Ring) bool {
        return !r.head.load(.seq_cst).eql(r.tail.load(.seq_cst));
    }

    pub fn headPosition(r: *const Ring) u64 {
        return r.head.load(.monotonic).raw();
    }

    pub fn tailPosition(r: *const Ring) u64 {
        return r.tail.load(.seq_cst).raw();
    }

    /// The next record to render, for the one task reading the ring.
    pub fn next(r: *const Ring) ?@TypeOf(queue.at(r.bytes, 0)) {
        if (!r.holds()) return null;
        return queue.at(r.bytes, r.head.load(.monotonic).raw());
    }

    /// Records up to `after` are rendered: their room is the owner's again.
    pub fn consumed(r: *Ring, after: u64) void {
        r.head.store(.fromRaw(after), .release);
    }
};
