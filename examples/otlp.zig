//! blackbox_otlp's usage: records and spans sent to an OpenTelemetry receiver by a function of the program's.

const std = @import("std");
const blackbox = @import("blackbox");
const blackbox_otlp = @import("blackbox_otlp");

/// Stands for the program's HTTP client: every request is taken.
const Receiver = struct {
    taken: usize = 0,

    fn post(r: *Receiver, _: std.Io, _: []const u8, _: []const u8, _: []const u8) error{ Canceled, ConnectionRefused }!u16 {
        r.taken += 1;
        return 200;
    }
};

// --- README:otlp-send ---
/// Posts one batch. It does not log to the sink's logger: each batch would make the next.
fn send(context: *anyopaque, io: std.Io, request: blackbox_otlp.Request) std.Io.Cancelable!blackbox_otlp.Answer {
    const receiver: *Receiver = @ptrCast(@alignCast(context));
    const status = receiver.post(io, request.path(), blackbox_otlp.Request.content_type, request.bytes) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        // No answer: the batch goes again.
        else => return .{ .status = null },
    };
    return .{ .status = status };
}
// --- README:otlp-send ---

pub fn main(init: std.process.Init) !void {
    var receiver: Receiver = .{};
    try serve(init.gpa, init.io, &receiver);
    // The records and the span, each in a request of its own: the sink sent what was left as it ended.
    if (receiver.taken == 0) return error.NothingSent;
}

fn serve(gpa: std.mem.Allocator, io: std.Io, receiver: *Receiver) !void {
    // --- README:otlp ---
    var sink: blackbox_otlp.OtlpSink = try .init(gpa, .{ .context = receiver, .send = send }, .{ .service = "shop" });
    defer sink.deinit(io);
    try sink.start(io);
    var logger: blackbox.Logger = try .init(gpa, &.{&sink.sink}, .{});
    defer logger.deinit(io);

    var span = logger.scoped(.http).span(io, .info, "request", .{});
    defer span.end(io);
    span.kind = .server;
    work() catch |err| span.fail(err);
    // --- README:otlp ---
}

fn work() error{Refused}!void {
    return error.Refused;
}
