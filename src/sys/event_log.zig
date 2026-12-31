//! The Windows event log's calls. A source that is not registered writes to the Application log.
const builtin = @import("builtin");
const std = @import("std");
const windows = std.os.windows;

pub const available = builtin.target.os.tag == .windows;

pub const OpenError = error{ Unsupported, AccessDenied, SystemResources, Unexpected };

/// Why an event was not written. `Full`: the log is, and may not overwrite its oldest.
pub const ReportError = error{ Full, SystemResources, Unexpected };

/// An event's type, by the system's numbers.
pub const Kind = enum(u16) { err = 1, warning = 2, information = 4 };

pub const Source = struct {
    handle: if (available) windows.HANDLE else void,

    pub fn open(name: [:0]const u16) OpenError!Source {
        if (!available) return error.Unsupported;
        const handle = RegisterEventSourceW(null, name.ptr) orelse return switch (windows.GetLastError()) {
            .ACCESS_DENIED => error.AccessDenied,
            .NOT_ENOUGH_MEMORY, .OUTOFMEMORY => error.SystemResources,
            else => |err| windows.unexpectedError(err),
        };
        return .{ .handle = handle };
    }

    pub fn close(s: *Source) void {
        if (available) _ = DeregisterEventSource(s.handle);
        s.* = undefined;
    }

    pub fn report(s: *const Source, kind: Kind, id: u32, text: [:0]const u16) ReportError!void {
        if (!available) return error.Unexpected;
        const strings = [1][*:0]const u16{text.ptr};
        if (ReportEventW(s.handle, @backingInt(kind), 0, id, null, strings.len, 0, &strings, null) != .FALSE) return;
        return switch (windows.GetLastError()) {
            .LOG_FILE_FULL => error.Full,
            .NOT_ENOUGH_MEMORY, .OUTOFMEMORY => error.SystemResources,
            else => |err| windows.unexpectedError(err),
        };
    }
};

extern "advapi32" fn RegisterEventSourceW(server: ?[*:0]const u16, source: [*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "advapi32" fn DeregisterEventSource(log: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "advapi32" fn ReportEventW(log: windows.HANDLE, kind: u16, category: u16, id: u32, user: ?*anyopaque, strings_len: u16, data_len: u32, strings: ?[*]const [*:0]const u16, data: ?*const anyopaque) callconv(.winapi) windows.BOOL;
