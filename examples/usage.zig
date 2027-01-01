//! blackbox's usage: a logger with a text sink, records with fields, a span, `std.log` routed
//! through it, and queued delivery with its drain.

const std = @import("std");
const blackbox = @import("blackbox");

pub const std_options: std.Options = .{
    .logFn = blackbox.std_log.logFn,
    // The compile-time floor, std's: a release build's would be info, and the span's debug record would not exist.
    .log_level = .debug,
};

/// The logger whose newest records a panic writes, while there is one.
var in_a_crash: ?*const blackbox.Logger = null;

// --- README:tail ---
pub const panic = std.debug.FullPanic(panicked);

/// Writes the newest records, then what std writes of a panic.
fn panicked(message: []const u8, address: ?usize) noreturn {
    var buffer: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(std.Options.debug_io, &buffer);
    if (in_a_crash) |logger| logger.tail(&stderr.interface) catch |err| switch (err) {
        error.WriteFailed => std.debug.defaultPanic(message, address),
    };
    stderr.interface.flush() catch |err| switch (err) {
        error.WriteFailed => std.debug.defaultPanic(message, address),
    };
    std.debug.defaultPanic(message, address);
}
// --- README:tail ---

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    // --- README:records ---
    var text: blackbox.TextSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(gpa, &.{&text.sink}, .{ .level = .debug });
    defer logger.deinit(io);

    const log = logger.scoped(.http);
    log.info(io, "listening", .{ .port = 8080, .tls = false });

    var span = log.span(io, .info, "request", .{ .method = "GET", .path = "/index.html" });
    span.debug(io, "cache", .{ .hit = true });
    span.record(.{ .status = 200 });
    span.end(io);
    // --- README:records ---

    // --- README:std-log ---
    blackbox.std_log.install(&logger);
    defer blackbox.std_log.uninstall();
    std.log.scoped(.lib).info("opened {s}", .{"settings.json"});
    // --- README:std-log ---

    if (std.mem.count(u8, out.written(), "\n") != 4) return error.Lines;
    try levels(gpa, io);
    try joined(gpa, io);
    try shapes(gpa, io);
    try limited(gpa, io);
    try crashing(gpa, io);
    try columns(gpa, io);
    try queued(gpa, io);
    try system(gpa, io);
}

fn system(gpa: std.mem.Allocator, io: std.Io) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var console: blackbox.TextSink = .init(&out.writer, .{});
    // --- README:system ---
    var journal: ?blackbox.JournaldSink = blackbox.JournaldSink.open(io, gpa, .{ .identifier = "shop" }) catch |err| switch (err) {
        // No systemd here: the console has the records.
        error.NoReceiver, error.Unsupported => null,
        else => |e| return e,
    };
    defer if (journal) |*j| j.deinit();
    var logger: blackbox.Logger = try .init(gpa, &.{if (journal) |*j| &j.sink else &console.sink}, .{});
    defer logger.deinit(io);
    logger.scoped(.http).info(io, "answered", .{ .status = 200, .path = "/index.html" });
    // --- README:system ---
}

fn levels(gpa: std.mem.Allocator, io: std.Io) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var all: std.Io.Writer.Allocating = .init(gpa);
    defer all.deinit();
    var console: blackbox.TextSink = .init(&out.writer, .{});
    var file: blackbox.TextSink = .init(&all.writer, .{});
    // --- README:levels ---
    var logger: blackbox.Logger = try .init(gpa, &.{ &console.sink, &file.sink }, .{});
    defer logger.deinit(io);

    // From a setting, at the start or while the program logs.
    var scopes: [8]blackbox.Levels.Scope = undefined;
    try logger.setLevels(try .parse("info,http=debug,db=off", &scopes, null));
    // The first sink takes warnings and errors alone.
    try logger.setSinkLevels(0, .{ .default = .warn });

    const log = logger.scoped(.http);
    if (log.enabled(.debug)) log.debug(io, "headers", .{ .bytes = 512 });
    // --- README:levels ---
    // --- README:place ---
    // … WARN  http: slow took_ms=900 source=src/server.zig:42
    log.at(@src()).warn(io, "slow", .{ .took_ms = 900 });
    // --- README:place ---
    logger.scoped(.db).err(io, "hidden", .{});
    const request = log.with(.{ .request = 7, .tenant = "acme" });
    request.warn(io, "slow", .{ .took_ms = 900 });
    if (std.mem.find(u8, out.written(), "http: slow request=7 tenant=acme took_ms=900") == null) return error.Lines;
    if (std.mem.count(u8, out.written(), "\n") != 2) return error.Lines;
    if (std.mem.count(u8, all.written(), "\n") != 3) return error.Lines;
}

/// A span under the trace of the service that called.
fn joined(gpa: std.mem.Allocator, io: std.Io) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var text: blackbox.TextSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(gpa, &.{&text.sink}, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.http);
    const traceparent: ?[]const u8 = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01";
    const tracestate: ?[]const u8 = null;

    // --- README:joined ---
    var span = log.spanUnder(io, .info, "request", .parse(traceparent, tracestate), .{});
    defer span.end(io);

    // For a request made within it: `traceparent`, and `tracestate` where it is not empty.
    var header: [blackbox.TraceContext.header_len]u8 = undefined;
    const outgoing = span.context();
    const traceparent_out = try std.mem.print(&header, "{f}", .{outgoing});
    // --- README:joined ---
    if (!std.mem.startsWith(u8, traceparent_out, "00-0af7651916cd43dd8448eb211c80319c-")) return error.Trace;
}

/// Fields that hold others, and fields bound to a logger.
fn shapes(gpa: std.mem.Allocator, io: std.Io) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var text: blackbox.TextSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(gpa, &.{&text.sink}, .{});
    defer logger.deinit(io);
    const log = logger.scoped(.http);

    // --- README:shapes ---
    // … INFO  http: read request.method=GET request.port=443 tags=["a","b"]
    log.info(io, "read", .{ .request = .{ .method = "GET", .port = 443 }, .tags = .{ "a", "b" } });
    // --- README:shapes ---
    if (!std.mem.endsWith(u8, out.written(), "INFO  http: read request.method=GET request.port=443 tags=[\"a\",\"b\"]\n")) return error.Lines;

    const id: u64 = 7;
    const tenant: []const u8 = "acme";
    // --- README:bound ---
    const request = logger.scoped(.http).with(.{ .request = id, .tenant = tenant });
    request.info(io, "read", .{ .bytes = 512 });
    request.warn(io, "slow", .{ .took_ms = 900 });
    // --- README:bound ---
    if (std.mem.count(u8, out.written(), "\n") != 3) return error.Lines;
}

/// The newest records, held for a crash.
fn crashing(gpa: std.mem.Allocator, io: std.Io) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var text: blackbox.TextSink = .init(&out.writer, .{});
    // --- README:tail-option ---
    // The newest 16 KiB of lines, debug records among them whatever the sinks are given.
    var logger: blackbox.Logger = try .init(gpa, &.{&text.sink}, .{ .level = .info, .tail = .{ .level = .debug } });
    defer logger.deinit(io);
    // --- README:tail-option ---
    in_a_crash = &logger;
    defer in_a_crash = null;
    const log = logger.scoped(.http);
    log.debug(io, "read", .{ .bytes = 512 });
    log.info(io, "answered", .{ .status = 200 });
    var newest: std.Io.Writer.Allocating = .init(gpa);
    defer newest.deinit();
    try logger.tail(&newest.writer);
    if (std.mem.count(u8, newest.written(), "\n") != 2 or std.mem.count(u8, out.written(), "\n") != 1) return error.Lines;
}

/// A callsite held to a rate, debug records kept for an error, and the error's trace.
fn limited(gpa: std.mem.Allocator, io: std.Io) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var text: blackbox.TextSink = .init(&out.writer, .{});
    // --- README:limited ---
    var logger: blackbox.Logger = try .init(gpa, &.{&text.sink}, .{
        // Each callsite's first ten records in a second at info and below, then one in a hundred. The next second's
        // first record comes after one that says how many were left out.
        .limit = .{ .first = 10, .then = 100 },
        // The last 256 KiB of debug records, written before the first record at err.
        .keep = .{ .level = .debug, .on = .err },
    });
    defer logger.deinit(io);
    // --- README:limited ---
    const log = logger.scoped(.http);
    // --- README:failed ---
    work() catch |err| log.err(io, "failed", .{ .@"error" = err, .stack = blackbox.Stack.ofError(@errorReturnTrace()) });
    // --- README:failed ---
    if (std.mem.find(u8, out.written(), "http: failed error=") == null) return error.Lines;
}

fn work() error{Refused}!void {
    return error.Refused;
}

/// A line for a person and one for journald: what each sink writes goes to the program's own streams.
fn columns(gpa: std.mem.Allocator, io: std.Io) !void {
    var stderr = std.Io.File.stderr().writerStreaming(io, &.{});
    var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
    // --- README:columns ---
    var console: blackbox.TextSink = .init(&stderr.interface, .{ .columns = &.{ .clock, .level, .message, .fields } });
    var journal: blackbox.TextSink = .init(&stdout.interface, .{ .columns = &.{ .priority, .scope, .message, .fields } });
    // --- README:columns ---
    // Nothing is logged: the example says nothing on either stream.
    var logger: blackbox.Logger = try .init(gpa, &.{ &console.sink, &journal.sink }, .{});
    logger.deinit(io);
}

fn queued(gpa: std.mem.Allocator, io: std.Io) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    // --- README:queued ---
    var text: blackbox.TextSink = .init(&out.writer, .{});
    var logger: blackbox.Logger = try .init(gpa, &.{&text.sink}, .{ .delivery = .{ .queued = .{} } });
    // Ends the drain, once it has rendered what is queued.
    defer logger.deinit(io);
    try logger.start(io);

    // A task's own ring: no lock between it and the drain.
    const producer = try logger.producer(io, gpa, .literal("64KiB"));
    defer producer.release(io);
    for (0..100) |i| producer.scoped(.worker).info(io, "step", .{ .i = i });
    // --- README:queued ---
    // The drain ended, so the text can be read.
    logger.stop(io);
    if (std.mem.count(u8, out.written(), "\n") != 100) return error.Lines;
}
