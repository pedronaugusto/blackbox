//! Text whoever wrote it, as part of a line a person reads in a terminal: nothing in it ends the line, moves
//! the cursor, sets a colour or reorders what is beside it. A control character of ASCII is written `\x1b`, and
//! so is a byte that is no part of a character; a control character of Latin-1, which a terminal takes as an
//! escape sequence's start (U+009B is `ESC [`), a line or paragraph separator, and a mark that turns the
//! direction of text (Unicode's Bidi_Control) `\u{9b}`; a backslash `\\`, so an escape is known from a text
//! that looks like one.
const std = @import("std");
const Writer = std.Io.Writer;
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const expect = shakedown.expect;

/// One character of a text, or one byte that is none.
const Unit = struct {
    len: u3,
    what: union(enum) { character: u21, stray },

    fn at(text: []const u8, i: usize) Unit {
        if (text[i] < 0x80) return .{ .len = 1, .what = .{ .character = text[i] } };
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return .{ .len = 1, .what = .stray };
        if (len > text.len - i) return .{ .len = 1, .what = .stray };
        const decoded = switch (len) {
            2 => std.unicode.utf8Decode2(text[i..][0..2].*),
            3 => std.unicode.utf8Decode3(text[i..][0..3].*),
            4 => std.unicode.utf8Decode4(text[i..][0..4].*),
            else => aegis.assert.never("a byte past ASCII starts a sequence of two to four"),
        };
        const character = decoded catch return .{ .len = 1, .what = .stray };
        return .{ .len = len, .what = .{ .character = character } };
    }

    /// Whether a line may hold it as it is.
    fn harmless(unit: Unit) bool {
        return switch (unit.what) {
            .stray => false,
            .character => |c| switch (c) {
                0...0x1f, 0x7f...0x9f => false,
                0x2028, 0x2029 => false,
                0x061c, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069 => false,
                else => true,
            },
        };
    }
};

/// Whether `text` can be read back bare, with no quotes: not empty, and no space, `=`, `"`, `\` or anything
/// that is escaped in it.
pub fn bare(text: []const u8) bool {
    if (text.len == 0) return false;
    var i: usize = 0;
    while (i < text.len) {
        const unit = Unit.at(text, i);
        if (!unit.harmless() or !bareCharacter(text[i])) return false;
        i += unit.len;
    }
    return true;
}

fn bareCharacter(first: u8) bool {
    return switch (first) {
        ' ', '=', '"', '\\' => false,
        else => true,
    };
}

/// Writes `text` escaped, and where it stands in quotes its `"` as `\"`.
pub fn write(w: *Writer, text: []const u8, in_quotes: bool) Writer.Error!void {
    var i: usize = 0;
    // What is written as it is goes out in one piece, up to here.
    var start: usize = 0;
    while (i < text.len) {
        const unit = Unit.at(text, i);
        const byte = text[i];
        if (unit.harmless() and byte != '\\' and !(in_quotes and byte == '"')) {
            i += unit.len;
            continue;
        }
        try w.writeAll(text[start..i]);
        switch (unit.what) {
            .stray => try w.print("\\x{x:0>2}", .{byte}),
            .character => |c| switch (c) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                0...0x1f, 0x7f => try w.print("\\x{x:0>2}", .{byte}),
                else => try w.print("\\u{{{x}}}", .{c}),
            },
        }
        i += unit.len;
        start = i;
    }
    try w.writeAll(text[start..]);
}

/// Writes a field's name: one that cannot be read back bare with `_` for each character that is why.
pub fn name(w: *Writer, text: []const u8) Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const unit = Unit.at(text, i);
        if (unit.harmless() and bareCharacter(text[i])) try w.writeAll(text[i..][0..unit.len]) else try w.writeByte('_');
        i += unit.len;
    }
}

fn expectWritten(expected: []const u8, text: []const u8, in_quotes: bool) !void {
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try write(&w, text, in_quotes);
    try std.testing.expectEqualStrings(expected, w.buffered());
}

test "what acts on a line or a terminal is escaped, and everything else is as it was" {
    try expectWritten("caf\u{e9} \u{1f600} a=b", "caf\u{e9} \u{1f600} a=b", true);
    try expectWritten("\\x1b[31mred\\x0a\\x7f", "\x1b[31mred\n\x7f", false);
    // CSI as one Latin-1 control in UTF-8, and as a lone byte.
    try expectWritten("\\u{9b}31m \\x9b31m", "\u{9b}31m \x9b31m", false);
    try expectWritten("a\\u{202e}b\\u{2066}\\u{2028}", "a\u{202e}b\u{2066}\u{2028}", false);
    try expectWritten("\\\\x1b \"", "\\x1b \"", false);
    try expectWritten("\\\"", "\"", true);
    // A character cut short, a surrogate, and one written too long.
    try expectWritten("\\xe2\\x82", "\xe2\x82", false);
    try expectWritten("\\xed\\xa0\\x80\\xc0\\xaf", "\xed\xa0\x80\xc0\xaf", false);
}

test "a text is bare only where it reads back so" {
    for ([_][]const u8{ "GET", "/a?b", "caf\u{e9}", "[1]" }) |text| try std.testing.expect(bare(text));
    for ([_][]const u8{ "", "a b", "a=b", "\"", "\\", "a\n", "\u{9b}", "\x9b", "\u{200f}" }) |text| try std.testing.expect(!bare(text));
    var buffer: [32]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try name(&w, "a b\u{9b}c\u{e9}=");
    try std.testing.expectEqualStrings("a_b_c\u{e9}_", w.buffered());
}

fn holdsNothing(_: void, case: *shakedown.Case) !void {
    const text = try case.gpa.alloc(u8, shakedown.gen.intRange(case.source, usize, 0, 64));
    _ = shakedown.gen.bytesInto(case.source, text);
    var buffer: [64 * 6]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try write(&w, text, true);
    const written = w.buffered();
    try std.testing.expect(std.unicode.utf8ValidateSlice(written));
    var i: usize = 0;
    while (i < written.len) {
        const unit = Unit.at(written, i);
        try std.testing.expect(unit.harmless());
        i += unit.len;
    }
}

test "whatever the bytes, what is written is UTF-8 with nothing in it to act" {
    try shakedown.check(std.testing.allocator, {}, holdsNothing, .{ .cases = 500, .seed = 0xe5c });
}
