//! What a system's own log takes of the system: the one way to the raw calls in `sys/`.
pub const unix_datagram = @import("sys/unix_datagram.zig");
pub const event_log = @import("sys/event_log.zig");
pub const process = @import("sys/process.zig");
