//! What the sinks that send a datagram for a record share: how long one waits for a receiver that is behind.
const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const unix_datagram = @import("../sys/unix_datagram.zig");

pub const Patience = aegis.units.Duration(.millisecond, u32);
pub const default_patience: Patience = .literal("100ms");

/// Whether anything is at `path`: a sink says at its opening that the log it is for is not on this machine.
pub fn present(io: Io, path: []const u8) (error{NoReceiver} || Io.Cancelable)!void {
    Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.FileNotFound => return error.NoReceiver,
        // It may still be sent to.
        else => {},
    };
}

/// How long one waits before it sends again.
const pause: Patience = .literal("1ms");

/// Sends `content`, again after each `pause` while the receiver's queue is full, for `patience`.
pub fn unix(io: Io, sender: *const unix_datagram.Sender, content: unix_datagram.Content, patience: Patience) (unix_datagram.SendError || Io.Cancelable)!void {
    var left = patience;
    while (true) {
        sender.send(content) catch |err| {
            if (err != error.WouldBlock) return err;
            left = left.sub(pause) catch return err;
            try io.sleep(pause.toIoDuration(), .awake);
            continue;
        };
        return;
    }
}
