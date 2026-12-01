//! Literal, case-sensitive search over the buffer, line by line.

const std = @import("std");
const Buffer = @import("../buffer/buffer.zig").Buffer;
const grapheme = @import("../buffer/grapheme.zig");
const motions = @import("motions.zig");

pub const Pattern = struct {
    text: []const u8,
    /// Only matches that are a whole keyword (`*` and `#`).
    whole_word: bool,
};

pub const Match = struct {
    pos: usize,
    /// The search went past the end (or start) of the buffer.
    wrapped: bool,
};

/// First match in `line` starting at or after byte `from`.
pub fn nextInLine(line: []const u8, from: usize, pat: Pattern) ?usize {
    var i = from;
    while (std.mem.indexOfPos(u8, line, i, pat.text)) |m| {
        if (!pat.whole_word or isWholeWord(line, m, pat.text.len)) return m;
        i = m + 1;
    }
    return null;
}

/// Last match in `line` starting before byte `limit`.
fn lastInLine(line: []const u8, limit: usize, pat: Pattern) ?usize {
    var best: ?usize = null;
    var i: usize = 0;
    while (nextInLine(line, i, pat)) |m| {
        if (m >= limit) break;
        best = m;
        i = m + 1;
    }
    return best;
}

fn isWholeWord(line: []const u8, start: usize, len: usize) bool {
    if (start > 0) {
        var i = start - 1;
        while (i > 0 and line[i] & 0xc0 == 0x80) i -= 1;
        if (grapheme.decode(line[i..]).cp) |c| if (motions.isWordChar(c)) return false;
    }
    if (start + len < line.len) {
        if (grapheme.decode(line[start + len ..]).cp) |c| if (motions.isWordChar(c)) return false;
    }
    return true;
}

/// The next match after `from` (before it when `backward`), wrapping around
/// the buffer. A match at `from` itself is found only after wrapping.
pub fn find(b: *Buffer, from: usize, pat: Pattern, backward: bool) !?Match {
    if (pat.text.len == 0) return null;
    const lines = b.lineCount();
    const n0 = b.lineOf(from);
    const col0 = from - b.lineStart(n0);

    if (!backward) {
        if (nextInLine(try b.line(n0), col0 + 1, pat)) |m| return .{ .pos = b.lineStart(n0) + m, .wrapped = false };
        for (1..lines + 1) |k| {
            const n = (n0 + k) % lines;
            const m = nextInLine(try b.line(n), 0, pat) orelse continue;
            return .{ .pos = b.lineStart(n) + m, .wrapped = n0 + k >= lines };
        }
    } else {
        if (lastInLine(try b.line(n0), col0, pat)) |m| return .{ .pos = b.lineStart(n0) + m, .wrapped = false };
        for (1..lines + 1) |k| {
            const n = (n0 + lines - k) % lines;
            const text = try b.line(n);
            const m = lastInLine(text, text.len, pat) orelse continue;
            return .{ .pos = b.lineStart(n) + m, .wrapped = k > n0 };
        }
    }
    return null;
}

pub const Word = struct { start: usize, text: []const u8 };

pub const Count = struct { index: usize, total: usize };

/// Appends the position of every match in the buffer, in order.
pub fn collect(b: *Buffer, pat: Pattern, out: *std.ArrayList(usize)) !void {
    for (0..b.lineCount()) |n| {
        const start = b.lineStart(n);
        const text = try b.line(n);
        var from: usize = 0;
        while (nextInLine(text, from, pat)) |m| {
            try out.append(b.gpa, start + m);
            from = m + pat.text.len;
        }
    }
}

/// Which of the sorted match `positions` starts at `pos`: the number of
/// matches starting at or before it.
pub fn countAt(positions: []const usize, pos: usize) Count {
    const index = std.sort.upperBound(usize, positions, pos, struct {
        fn order(a: usize, b: usize) std.math.Order {
            return std.math.order(a, b);
        }
    }.order);
    return .{ .index = index, .total = positions.len };
}

/// The keyword under or after the cursor on its line, for `*` and `#`.
/// `text` is valid until the next `Buffer.line` call.
pub fn wordAt(b: *Buffer, pos: usize) !?Word {
    const n = b.lineOf(pos);
    const text = try b.line(n);
    var i = pos - b.lineStart(n);
    while (i < text.len and !isWordAt(text, i)) i += grapheme.next(text, i);
    if (i == text.len) return null;
    var start = i;
    while (start > 0) {
        const p = grapheme.prev(text, start);
        if (!isWordAt(text, p)) break;
        start = p;
    }
    var end = i;
    while (end < text.len and isWordAt(text, end)) end += grapheme.next(text, end);
    return .{ .start = b.lineStart(n) + start, .text = text[start..end] };
}

fn isWordAt(text: []const u8, i: usize) bool {
    const c = grapheme.decode(text[i..]).cp orelse return false;
    return motions.isWordChar(c);
}

const testing = std.testing;

test "find wraps in both directions" {
    var b = try Buffer.initBytes(testing.allocator, "foo bar\nbaz foo\nfoo");
    defer b.deinit(testing.io);
    const pat: Pattern = .{ .text = "foo", .whole_word = false };
    try testing.expectEqual(Match{ .pos = 12, .wrapped = false }, (try find(&b, 0, pat, false)).?);
    try testing.expectEqual(Match{ .pos = 16, .wrapped = false }, (try find(&b, 12, pat, false)).?);
    try testing.expectEqual(Match{ .pos = 0, .wrapped = true }, (try find(&b, 16, pat, false)).?);
    try testing.expectEqual(Match{ .pos = 16, .wrapped = true }, (try find(&b, 0, pat, true)).?);
    try testing.expectEqual(Match{ .pos = 0, .wrapped = false }, (try find(&b, 12, pat, true)).?);
    try testing.expectEqual(@as(?Match, null), try find(&b, 0, .{ .text = "zzz", .whole_word = false }, false));
}

test "only match wraps back to itself" {
    var b = try Buffer.initBytes(testing.allocator, "a x b");
    defer b.deinit(testing.io);
    const pat: Pattern = .{ .text = "x", .whole_word = false };
    try testing.expectEqual(Match{ .pos = 2, .wrapped = true }, (try find(&b, 2, pat, false)).?);
    try testing.expectEqual(Match{ .pos = 2, .wrapped = true }, (try find(&b, 2, pat, true)).?);
}

test "whole words" {
    const pat: Pattern = .{ .text = "foo", .whole_word = true };
    try testing.expectEqual(@as(?usize, 9), nextInLine("foobar x foo", 0, pat));
    try testing.expectEqual(@as(?usize, 0), nextInLine("foo.bar", 0, pat));
    try testing.expectEqual(@as(?usize, null), nextInLine("éfoo", 0, pat));

    var b = try Buffer.initBytes(testing.allocator, "  x.foo_1 y");
    defer b.deinit(testing.io);
    try testing.expectEqualStrings("x", (try wordAt(&b, 0)).?.text);
    try testing.expectEqualStrings("foo_1", (try wordAt(&b, 6)).?.text);
    const w = (try wordAt(&b, 3)).?;
    try testing.expectEqualStrings("foo_1", w.text);
    try testing.expectEqual(@as(usize, 4), w.start);
    try testing.expectEqual(@as(?Word, null), try wordAt(&b, 11));
}

test "count" {
    var b = try Buffer.initBytes(testing.allocator, "aa x aa\nfoo aaaa");
    defer b.deinit(testing.io);
    var positions: std.ArrayList(usize) = .empty;
    defer positions.deinit(testing.allocator);
    try collect(&b, .{ .text = "aa", .whole_word = false }, &positions);
    try testing.expectEqualSlices(usize, &.{ 0, 5, 12, 14 }, positions.items);
    try testing.expectEqual(Count{ .index = 1, .total = 4 }, countAt(positions.items, 0));
    try testing.expectEqual(Count{ .index = 3, .total = 4 }, countAt(positions.items, 12));
    positions.clearRetainingCapacity();
    try collect(&b, .{ .text = "aa", .whole_word = true }, &positions);
    try testing.expectEqualSlices(usize, &.{ 0, 5 }, positions.items);
}
