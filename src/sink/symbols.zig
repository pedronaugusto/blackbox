//! What stands at a return address: the file, the line and the function, from the program's own debug information,
//! which std reads from the disk the first time and keeps.
const std = @import("std");
const aegis = @import("aegis");

/// The most a place is written in; what is past it is cut.
pub const max_len = 512;

/// A return address as a sink writes it: its place where `named` asks for it and there is one, else the number,
/// `0x104a2c`.
pub fn text(buffer: *[max_len]u8, address: u64, named: bool) []const u8 {
    if (named) if (describe(buffer, address)) |at| return at;
    return std.mem.print(buffer, "0x{x}", .{address}) catch |err| switch (err) {
        error.NoSpaceLeft => aegis.assert.never("blackbox: an address is shorter than a place"),
    };
}

/// The place of the call that returns to `address`, `/src/main.zig:42 answer`; null where the program has no debug
/// information for it, or none can be read.
pub fn describe(buffer: *[max_len]u8, address: u64) ?[]const u8 {
    // Nothing is called from the first byte of memory, and std looks for a program there as for any.
    if (!std.options.allow_stack_tracing or address <= 1) return null;
    const info = std.debug.getSelfDebugInfo() catch |err| switch (err) {
        error.UnsupportedTarget => return null,
    };
    const io = std.Options.debug_io;
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    var arena: std.heap.ArenaAllocator = .init(std.debug.getDebugInfoAllocator());
    defer arena.deinit();
    var symbols: std.ArrayList(std.debug.Symbol) = .empty;
    // The address is after the call: one less is in it.
    info.getSymbols(io, arena.allocator(), arena.allocator(), std.math.lossyCast(usize, address) -| 1, false, &symbols) catch |err| switch (err) {
        error.MissingDebugInfo, error.UnsupportedDebugInfo, error.InvalidDebugInfo, error.ReadFailed, error.Unexpected, error.Canceled, error.OutOfMemory => return null,
    };
    if (symbols.items.len == 0) return null;
    const symbol = symbols.items[0];
    var w: std.Io.Writer = .fixed(buffer);
    // glint-ignore: Z026 -- a place longer than the buffer is cut, as it says
    place(&w, symbol) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    return if (w.end == 0) null else w.buffered();
}

fn place(w: *std.Io.Writer, symbol: std.debug.Symbol) std.Io.Writer.Error!void {
    if (symbol.source_location) |source| {
        try w.print("{s}:{d}", .{ source.file_name, source.line });
        if (symbol.name != null) try w.writeByte(' ');
    }
    if (symbol.name) |name| try w.writeAll(name);
}

test "an address with no place, or none asked for, is its number" {
    var buffer: [max_len]u8 = undefined;
    try std.testing.expectEqualStrings("0x1", text(&buffer, 1, true));
    try std.testing.expectEqualStrings("0xffffffffffffffff", text(&buffer, std.math.maxInt(u64), false));
}

test "an address of this program is its place, and any other none" {
    var addresses: [4]usize = undefined;
    const trace = std.debug.captureCurrentStackTrace(.{}, &addresses);
    var buffer: [max_len]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), describe(&buffer, 1));
    // Where the target can be unwound and has its debug information, the first frame is in this file.
    if (trace.return_addresses.len == 0) return error.SkipZigTest;
    const first = describe(&buffer, trace.return_addresses[0]) orelse return error.SkipZigTest;
    try std.testing.expect(std.mem.find(u8, first, "symbols.zig:") != null);
}
