//! vim-surround's `ds`, `cs`, `ys` and visual `S`: finding the pair of
//! marks around the cursor, and the marks a replacement character adds.

const std = @import("std");
const Buffer = @import("../buffer/buffer.zig").Buffer;
const textobjects = @import("textobjects.zig");
const operators = @import("operators.zig");

/// Byte offsets `start..end`.
pub const Span = struct { start: usize, end: usize };

/// The opening and closing marks around some text.
pub const Pair = struct { open: Span, close: Span };

/// The pair `ds` and `cs` act on for `target`: a bracket (`( ) b { } B [ ]
/// r < > a`) or a quote (`" ' \``), found like the `a` and `i` text
/// objects. An opening bracket also takes the white space just inside it.
/// Null if there is none, or `target` is not one of these. Tags (`t`) come
/// from the syntax tree; see Editor.
pub fn find(b: *Buffer, pos: usize, target: u8, count: u32) !?Pair {
    const Kind = textobjects.Kind;
    const kind: Kind, const trim = switch (target) {
        '(' => .{ .paren, true },
        ')', 'b' => .{ .paren, false },
        '{' => .{ .brace, true },
        '}', 'B' => .{ .brace, false },
        '[' => .{ .bracket, true },
        ']', 'r' => .{ .bracket, false },
        '<' => .{ .angle, true },
        '>', 'a' => .{ .angle, false },
        '"' => .{ .double_quote, false },
        '\'' => .{ .single_quote, false },
        '`' => .{ .backtick, false },
        else => return null,
    };
    if (kind == .double_quote or kind == .single_quote or kind == .backtick) {
        // `a"` takes white space around the quotes; `i"` is exact.
        const r = try textobjects.select(b, pos, kind, true, count) orelse return null;
        const inner = try operators.region(b, r);
        return .{
            .open = .{ .start = inner.start - 1, .end = inner.start },
            .close = .{ .start = inner.end, .end = inner.end + 1 },
        };
    }
    const r = try textobjects.select(b, pos, kind, false, count) orelse return null;
    const outer = try operators.region(b, r);
    var pair: Pair = .{
        .open = .{ .start = outer.start, .end = outer.start + 1 },
        .close = .{ .start = outer.end - 1, .end = outer.end },
    };
    if (trim) {
        while (pair.open.end < pair.close.start and isSpace(b.table.byteAt(pair.open.end))) pair.open.end += 1;
        while (pair.close.start > pair.open.end and isSpace(b.table.byteAt(pair.close.start - 1))) pair.close.start -= 1;
    }
    return pair;
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

/// The marks replacement `ch` puts around text: a bracket pair for `) } ]
/// >` and their aliases `b B r a`, with a space inside for `( { [`, and `ch`
/// itself on both sides for other punctuation. Null for letters, `<` and
/// control characters, which vim-surround uses for prompts.
pub fn marks(ch: u21) ?[2][]const u8 {
    return switch (ch) {
        ')', 'b' => .{ "(", ")" },
        '}', 'B' => .{ "{", "}" },
        ']', 'r' => .{ "[", "]" },
        '>', 'a' => .{ "<", ">" },
        '(' => .{ "( ", " )" },
        '{' => .{ "{ ", " }" },
        '[' => .{ "[ ", " ]" },
        '!', '"', '#'...'\'', '*'...';', '=', '?', '@', '\\', '^'...'`', '|', '~' => .{ ascii[ch..][0..1], ascii[ch..][0..1] },
        else => null,
    };
}

const ascii: [128]u8 = blk: {
    var a: [128]u8 = undefined;
    for (&a, 0..) |*c, i| c.* = i;
    break :blk a;
};

/// `ds`: removes the marks. Returns where the cursor goes.
pub fn delete(b: *Buffer, pair: Pair) !usize {
    try b.delete(pair.close.start, pair.close.end);
    try b.delete(pair.open.start, pair.open.end);
    return pair.open.start;
}

/// `cs`: replaces the marks. Returns where the cursor goes.
pub fn change(b: *Buffer, pair: Pair, m: [2][]const u8) !usize {
    try b.delete(pair.close.start, pair.close.end);
    try b.insert(pair.close.start, m[1]);
    try b.delete(pair.open.start, pair.open.end);
    try b.insert(pair.open.start, m[0]);
    return pair.open.start;
}

/// `ys` and visual `S`: puts the marks around bytes `start..end`.
pub fn add(b: *Buffer, start: usize, end: usize, m: [2][]const u8) !usize {
    try b.insert(end, m[1]);
    try b.insert(start, m[0]);
    return start;
}

/// Linewise visual `S`: puts the marks on lines of their own around lines
/// `first..last`, at the first line's indent, and indents those lines one
/// level.
pub fn addLines(b: *Buffer, first: usize, last: usize, m: [2][]const u8, ind: operators.Indent) !usize {
    var indent: std.ArrayList(u8) = .empty;
    defer indent.deinit(b.gpa);
    const text = try b.line(first);
    try indent.appendSlice(b.gpa, text[0 .. std.mem.indexOfNone(u8, text, " \t") orelse text.len]);
    _ = try operators.shift(b, first, last, false, 1, ind);
    const open = std.mem.trimEnd(u8, m[0], " ");
    const close = std.mem.trimStart(u8, m[1], " ");
    const end = b.lineEnd(last);
    try b.insert(end, close);
    try b.insert(end, indent.items);
    try b.insert(end, "\n");
    const start = b.lineStart(first);
    try b.insert(start, "\n");
    try b.insert(start, open);
    try b.insert(start, indent.items);
    return start + indent.items.len;
}

const testing = std.testing;

fn expectText(b: *Buffer, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try b.table.write(&out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "find pairs, trimming inside an opening bracket" {
    var b = try Buffer.initBytes(testing.allocator, "f( a ) \"q\"");
    defer b.deinit(testing.io);
    const p = (try find(&b, 3, ')', 1)).?;
    try testing.expectEqual(Pair{ .open = .{ .start = 1, .end = 2 }, .close = .{ .start = 5, .end = 6 } }, p);
    const t = (try find(&b, 3, '(', 1)).?;
    try testing.expectEqual(Pair{ .open = .{ .start = 1, .end = 3 }, .close = .{ .start = 4, .end = 6 } }, t);
    const q = (try find(&b, 8, '"', 1)).?;
    try testing.expectEqual(Pair{ .open = .{ .start = 7, .end = 8 }, .close = .{ .start = 9, .end = 10 } }, q);
    try testing.expectEqual(@as(?Pair, null), try find(&b, 3, '{', 1));
    try testing.expectEqual(@as(?Pair, null), try find(&b, 3, 'w', 1));
}

test "marks for replacement characters" {
    try testing.expectEqualDeep([2][]const u8{ "(", ")" }, marks('b').?);
    try testing.expectEqualDeep([2][]const u8{ "( ", " )" }, marks('(').?);
    try testing.expectEqualDeep([2][]const u8{ "*", "*" }, marks('*').?);
    try testing.expectEqualDeep([2][]const u8{ "<", ">" }, marks('a').?);
    try testing.expectEqual(@as(?[2][]const u8, null), marks('t'));
    try testing.expectEqual(@as(?[2][]const u8, null), marks('<'));
}

test "linewise marks go on their own lines" {
    var b = try Buffer.initBytes(testing.allocator, "x\n\ta\n\tb\ny");
    defer b.deinit(testing.io);
    b.startStep(0);
    _ = try addLines(&b, 1, 2, marks('{').?, .{});
    try expectText(&b, "x\n\t{\n\t\ta\n\t\tb\n\t}\ny");
}
