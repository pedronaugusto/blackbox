//! Each case logs what must not compile, a secret or, the last, a union that does not say what it holds: build.zig
//! names the message each is refused with.
const std = @import("std");
const aegis = @import("aegis");
const blackbox = @import("blackbox");
const case = @import("rejection_options").case;

const Config = struct { name: []const u8, key: aegis.Secret(u64) };
const Nested = struct { server: struct { tls: struct { config: Config } } };

export fn rejected() void {
    const io = std.Options.debug_io;
    var logger: blackbox.Logger = undefined;
    const log = logger.scoped(.app);
    switch (case) {
        0 => log.info(io, "key", .{ .key = aegis.Secret(u64).init(7) }),
        1 => log.info(io, "bytes", .{ .bytes = aegis.SecretBytes.empty }),
        2 => log.info(io, "config", .{ .config = Config{ .name = "a", .key = .init(7) } }),
        3 => blackbox.std_log.logFn(.info, .app, "{any}", .{aegis.Secret(u64).init(7)}),
        4 => blackbox.std_log.logFn(.info, .app, "{any}", .{@as(anyerror!aegis.Secret(u64), aegis.Secret(u64).init(7))}),
        5 => {
            const nested: Nested = .{ .server = .{ .tls = .{ .config = .{ .name = "a", .key = .init(7) } } } };
            blackbox.std_log.logFn(.info, .app, "{*}", .{&nested});
        },
        6 => _ = log.with(.{ .key = aegis.Secret(u64).init(7) }),
        7 => log.info(io, "keys", .{ .keys = [_]aegis.Secret(u64){.init(7)} }),
        8 => log.info(io, "union", .{ .x = @as(union { a: u8 }, .{ .a = 1 }) }),
        else => @compileError("no such case"),
    }
}
