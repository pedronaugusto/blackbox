//! This process, as the system's logs name it.
const builtin = @import("builtin");
const std = @import("std");

/// Its number.
pub fn id() u32 {
    return switch (builtin.target.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => @intCast(std.os.linux.getpid()), // safe: a process's own number is positive
        else => @intCast(std.c.getpid()), // safe: as on Linux
    };
}
