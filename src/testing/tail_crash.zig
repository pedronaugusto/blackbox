//! A program that crashes inside log calls and writes its tail from its own panic and fault handlers. Run without
//! an argument it runs itself once for each crash, and checks what each run wrote before it ended.
const std = @import("std");
const Io = std.Io;
const blackbox = @import("blackbox");

pub const std_options: std.Options = .{ .log_level = .info, .enable_segfault_handler = true };
pub const panic = std.debug.FullPanic(panicked);
pub const debug = struct {
    pub fn handleSegfault(_: ?usize, _: []const u8, _: ?std.debug.CpuContextPtr) noreturn {
        ended(fault_status);
    }
};

const panic_status = 91;
const fault_status = 92;

fn panicked(_: []const u8, _: ?usize) noreturn {
    ended(panic_status);
}

var logger: blackbox.Logger = undefined;

fn ended(status: u8) noreturn {
    var buffer: [256]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(std.Options.debug_io, &buffer);
    logger.tail(&stderr.interface) catch std.process.exit(1);
    stderr.interface.flush() catch std.process.exit(1);
    std.process.exit(status);
}

/// A crash, and what the tail has of it.
const Case = struct {
    name: []const u8,
    status: u8 = panic_status,
    /// Whether the record of the call that crashed is there: once it was encoded, it is.
    has_last: bool,
};

const cases = [_]Case{
    .{ .name = "measured", .has_last = false },
    .{ .name = "encoded", .has_last = false },
    .{ .name = "faulted", .status = fault_status, .has_last = false },
    .{ .name = "locked", .has_last = true },
    .{ .name = "sink", .has_last = true },
    .{ .name = "sink-faulted", .status = fault_status, .has_last = true },
    .{ .name = "others", .has_last = true },
};

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next();
    if (args.next()) |name| return crash(init.gpa, init.io, name);
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const program = path[0..try std.process.executablePath(init.io, &path)];
    for (cases) |case| {
        const result = try std.process.run(init.gpa, init.io, .{ .argv = &.{ program, case.name } });
        defer init.gpa.free(result.stdout);
        defer init.gpa.free(result.stderr);
        check(case, result.term, result.stderr) catch |err| {
            std.debug.print("{s}: {t}, {any}, having written:\n{s}\n", .{ case.name, err, result.term, result.stderr });
            return err;
        };
    }
}

fn check(case: Case, term: std.process.Child.Term, written: []const u8) !void {
    if (term != .exited or term.exited != case.status) return error.Ended;
    var lines = std.mem.splitScalar(u8, written, '\n');
    for (0..before) |n| {
        var expected: [32]u8 = undefined;
        const line = lines.next() orelse return error.Missing;
        if (!std.mem.endsWith(u8, line, try std.mem.print(&expected, " crash: before n={d}", .{n}))) return error.Before;
    }
    if (case.has_last and std.mem.find(u8, lines.next() orelse "", " crash: last ") == null) return error.Last;
    if (std.mem.eql(u8, case.name, "others") and std.mem.find(u8, lines.next() orelse "", " crash: waiting") == null) return error.Waiting;
    if (lines.next()) |rest| if (rest.len != 0 or lines.next() != null) return error.More;
}

const before = 3;

/// A value that crashes as it is formatted for the `at`th time.
const Crashing = struct {
    at: u32,
    faults: bool = false,
    times: *u32,

    pub fn format(c: Crashing, w: *Io.Writer) Io.Writer.Error!void {
        c.times.* += 1;
        if (c.times.* == c.at) if (c.faults) fault() else @panic("in a format");
        try w.writeAll("formatted");
    }
};

/// Reads a page no program has.
fn fault() noreturn {
    var address: usize = 64;
    const nowhere: *const volatile u8 = @ptrFromInt((&address).*);
    std.process.exit(nowhere.*);
}

/// A sink that crashes, or never comes back, at a record named "last".
const Crash = struct {
    sink: blackbox.Sink = .{ .vtable = &.{ .write = write, .flush = flush } },
    does: enum { nothing, panics, faults, stays },
    stays: Io.Event = .unset,

    fn write(sink: *blackbox.Sink, io: Io, record: *const blackbox.Record) blackbox.Sink.WriteError!void {
        const c: *Crash = @alignCast(@fieldParentPtr("sink", sink));
        if (!std.mem.eql(u8, record.message().bytes, "last")) return;
        switch (c.does) {
            .nothing => {},
            .panics => @panic("in a sink"),
            .faults => fault(),
            .stays => c.stays.waitUncancelable(io),
        }
    }

    fn flush(_: *blackbox.Sink, _: Io) blackbox.Sink.WriteError!void {}
};

/// Logs `message`, on a thread of its own where that is asked for.
fn Saying(comptime message: []const u8) type {
    return struct {
        fn say(io: Io) void {
            logger.scoped(.crash).info(io, message, .{ .n = @as(u8, 0) });
        }
    };
}

fn crash(gpa: std.mem.Allocator, io: Io, name: []const u8) !void {
    const is = struct {
        name: []const u8,
        fn is(s: @This(), other: []const u8) bool {
            return std.mem.eql(u8, s.name, other);
        }
    }{ .name = name };
    var sink: Crash = .{ .does = if (is.is("sink")) .panics else if (is.is("sink-faulted")) .faults else if (is.is("others")) .stays else .nothing };
    logger = try .init(gpa, &.{&sink.sink}, .{ .tail = .{} });
    const log = logger.scoped(.crash);
    for (0..before) |n| log.info(io, "before", .{ .n = n });
    var times: u32 = 0;
    const long: [2000]u8 = @splat('x');
    if (is.is("measured")) log.info(io, "last", .{ .value = Crashing{ .at = 1, .times = &times } });
    if (is.is("encoded")) log.info(io, "last", .{ .value = Crashing{ .at = 2, .times = &times } });
    if (is.is("faulted")) log.info(io, "last", .{ .value = Crashing{ .at = 2, .faults = true, .times = &times } });
    // Longer than the tail takes, so it is encoded once more, under the lock the sinks are behind.
    if (is.is("locked")) log.info(io, "last", .{ .value = Crashing{ .at = 4, .times = &times }, .long = &long });
    if (!is.is("others")) {
        Saying("last").say(io);
        return error.DidNotCrash;
    }
    // One thread never comes back from a sink, and another waits for the first one's lock.
    inline for (.{ "last", "waiting" }) |message| {
        var thread = try io.concurrent(Saying(message).say, .{io});
        _ = &thread;
        var written: [4 << 10]u8 = undefined;
        while (true) {
            var w: Io.Writer = .fixed(&written);
            try logger.tail(&w);
            if (std.mem.find(u8, w.buffered(), message) != null) break;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
    }
    @panic("beside them");
}
