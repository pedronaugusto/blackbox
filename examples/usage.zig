//! blackbox's usage: a logger with a text sink, records with fields, a span, `std.log` routed
//! through it, and queued delivery with its drain.

const std = @import("std");
const blackbox = @import("blackbox");

pub const std_options: std.Options = .{
    .logFn = blackbox.std_log.logFn,
    // The compile-time floor, std's: a release build's would be info, and the span's debug record would not exist.
    .log_level = .debug,
};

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
    try queued(gpa, io);
}

fn levels(gpa: std.mem.Allocator, io: std.Io) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var all: std.Io.Writer.Allocating = .init(gpa);
    defer all.deinit();
    var console: blackbox.TextSink = .init(&out.writer, .{});
    var file: blackbox.TextSink = .init(&all.writer, .{});
    var logger: blackbox.Logger = try .init(gpa, &.{ &console.sink, &file.sink }, .{});
    defer logger.deinit(io);

    // From a setting, at the start or while the program logs.
    var scopes: [8]blackbox.Levels.Scope = undefined;
    try logger.setLevels(try .parse("info,http=debug,db=off", &scopes, null));
    // The first sink takes warnings and errors alone.
    try logger.setSinkLevels(0, .{ .default = .warn });

    const log = logger.scoped(.http);
    if (log.enabled(.debug)) log.debug(io, "headers", .{ .bytes = 512 });
    log.at(@src()).warn(io, "slow", .{ .took_ms = 900 });
    logger.scoped(.db).err(io, "hidden", .{});
    const request = log.with(.{ .request = 7, .tenant = "acme" });
    request.warn(io, "slow", .{ .took_ms = 900 });
    if (std.mem.find(u8, out.written(), "http: slow request=7 tenant=acme took_ms=900") == null) return error.Lines;
    if (std.mem.count(u8, out.written(), "\n") != 2) return error.Lines;
    if (std.mem.count(u8, all.written(), "\n") != 3) return error.Lines;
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
