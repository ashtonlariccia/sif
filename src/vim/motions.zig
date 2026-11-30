const std = @import("std");
const Buffer = @import("../buffer/buffer.zig").Buffer;
const grapheme = @import("../buffer/grapheme.zig");
const tab_width = @import("../defaults.zig").tab_width;

pub const Kind = enum { charwise, linewise };

pub const Range = struct {
    start: usize,
    end: usize,
    kind: Kind,
    inclusive: bool,
};

pub const Cursor = struct {
    pos: usize,
    /// Display column that `j` and `k` aim for. maxInt means end of line.
    want: usize,
};

pub const Op = enum { delete, change, yank };

pub const Args = struct {
    count: u32 = 1,
    /// A count was typed (`G` and `gg` treat a missing count differently from 1).
    has_count: bool = false,
    /// The pending operator, if any.
    op: ?Op = null,
};

pub const Error = std.mem.Allocator.Error;
pub const Motion = *const fn (b: *Buffer, cur: Cursor, args: Args) Error!?Range;

pub const Entry = struct {
    keys: []const u8,
    func: Motion,
    /// What the motion does to `Cursor.want`.
    want: enum { reset, keep, eol } = .reset,
};

pub const table = [_]Entry{
    .{ .keys = "h", .func = left },
    .{ .keys = "l", .func = right },
    .{ .keys = "j", .func = down, .want = .keep },
    .{ .keys = "k", .func = up, .want = .keep },
    .{ .keys = "w", .func = wordForward(false) },
    .{ .keys = "W", .func = wordForward(true) },
    .{ .keys = "b", .func = wordBackward(false) },
    .{ .keys = "B", .func = wordBackward(true) },
    .{ .keys = "e", .func = wordEnd(false) },
    .{ .keys = "E", .func = wordEnd(true) },
    .{ .keys = "ge", .func = wordEndBackward(false) },
    .{ .keys = "gE", .func = wordEndBackward(true) },
    .{ .keys = "0", .func = lineStart },
    .{ .keys = "^", .func = firstNonBlank },
    .{ .keys = "$", .func = lineEnd, .want = .eol },
    .{ .keys = "g_", .func = lastNonBlank },
    .{ .keys = "gg", .func = gotoFirst },
    .{ .keys = "G", .func = gotoLast },
};

fn charwise(start: usize, end: usize, inclusive: bool) Range {
    return .{ .start = start, .end = end, .kind = .charwise, .inclusive = inclusive };
}

fn linewise(start: usize, end: usize) Range {
    return .{ .start = start, .end = end, .kind = .linewise, .inclusive = true };
}

fn left(b: *Buffer, cur: Cursor, args: Args) Error!?Range {
    const n = b.lineOf(cur.pos);
    const start = b.lineStart(n);
    const text = try b.line(n);
    var col = cur.pos - start;
    if (col == 0) return null;
    for (0..args.count) |_| {
        if (col == 0) break;
        col = grapheme.prev(text, col);
    }
    return charwise(cur.pos, start + col, false);
}

fn right(b: *Buffer, cur: Cursor, args: Args) Error!?Range {
    const n = b.lineOf(cur.pos);
    const start = b.lineStart(n);
    const text = try b.line(n);
    var col = cur.pos - start;
    if (col == text.len) return null;
    for (0..args.count) |_| {
        if (col == text.len) break;
        col += grapheme.next(text, col);
    }
    return charwise(cur.pos, start + col, false);
}

fn vertical(b: *Buffer, cur: Cursor, target: usize) Error!Range {
    const text = try b.line(target);
    return linewise(cur.pos, b.lineStart(target) + grapheme.byteAtColumn(text, cur.want, tab_width));
}

fn down(b: *Buffer, cur: Cursor, args: Args) Error!?Range {
    const n = b.lineOf(cur.pos);
    const last = b.lineCount() - 1;
    if (n == last) return null;
    return try vertical(b, cur, @min(last, n + args.count));
}

fn up(b: *Buffer, cur: Cursor, args: Args) Error!?Range {
    const n = b.lineOf(cur.pos);
    if (n == 0) return null;
    return try vertical(b, cur, n -| args.count);
}

fn lineStart(b: *Buffer, cur: Cursor, _: Args) Error!?Range {
    return charwise(cur.pos, b.lineStart(b.lineOf(cur.pos)), false);
}

/// Offset of the first non-blank in line `n`, or its end if it is all blank.
pub fn firstNonBlankOf(b: *Buffer, n: usize) Error!usize {
    const text = try b.line(n);
    var i: usize = 0;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    return b.lineStart(n) + i;
}

fn firstNonBlank(b: *Buffer, cur: Cursor, _: Args) Error!?Range {
    return charwise(cur.pos, try firstNonBlankOf(b, b.lineOf(cur.pos)), false);
}

fn lineEnd(b: *Buffer, cur: Cursor, args: Args) Error!?Range {
    const n = b.lineOf(cur.pos) + args.count - 1;
    if (n >= b.lineCount()) return null;
    const text = try b.line(n);
    const end = if (text.len == 0) 0 else grapheme.prev(text, text.len);
    return charwise(cur.pos, b.lineStart(n) + end, true);
}

fn lastNonBlank(b: *Buffer, cur: Cursor, args: Args) Error!?Range {
    const n = b.lineOf(cur.pos) + args.count - 1;
    if (n >= b.lineCount()) return null;
    const text = try b.line(n);
    var end = text.len;
    while (end > 0 and (text[end - 1] == ' ' or text[end - 1] == '\t')) end -= 1;
    const last = if (end == 0) 0 else grapheme.prev(text, end);
    return charwise(cur.pos, b.lineStart(n) + last, true);
}

fn gotoFirst(b: *Buffer, cur: Cursor, args: Args) Error!?Range {
    const n = if (args.has_count) @min(args.count - 1, b.lineCount() - 1) else 0;
    return linewise(cur.pos, try firstNonBlankOf(b, n));
}

fn gotoLast(b: *Buffer, cur: Cursor, args: Args) Error!?Range {
    const last = b.lineCount() - 1;
    const n = if (args.has_count) @min(args.count - 1, last) else last;
    return linewise(cur.pos, try firstNonBlankOf(b, n));
}

/// A cursor that steps like vim's inc() and dec(): through each character
/// of a line, then onto the end of the line (vim's NUL), then to the next line.
const Walker = struct {
    b: *Buffer,
    lnum: usize,
    col: usize,
    text: []const u8,
    big: bool,

    fn init(b: *Buffer, start: usize, big: bool) Error!Walker {
        const n = b.lineOf(start);
        return .{ .b = b, .lnum = n, .col = start - b.lineStart(n), .text = try b.line(n), .big = big };
    }

    fn pos(w: *const Walker) usize {
        return w.b.lineStart(w.lnum) + w.col;
    }

    fn lastLine(w: *const Walker) bool {
        return w.lnum + 1 == w.b.lineCount();
    }

    fn lineEmpty(w: *const Walker) bool {
        return w.text.len == 0;
    }

    const Inc = enum { moved, onto_eol, next_line, at_end };

    fn inc(w: *Walker) Error!Inc {
        if (w.col < w.text.len) {
            w.col += grapheme.next(w.text, w.col);
            return if (w.col < w.text.len) .moved else .onto_eol;
        }
        if (w.lastLine()) return .at_end;
        w.lnum += 1;
        w.col = 0;
        w.text = try w.b.line(w.lnum);
        return .next_line;
    }

    /// Returns false at the start of the buffer.
    fn dec(w: *Walker) Error!bool {
        if (w.col > 0) {
            w.col = grapheme.prev(w.text, w.col);
            return true;
        }
        if (w.lnum == 0) return false;
        w.lnum -= 1;
        w.text = try w.b.line(w.lnum);
        w.col = w.text.len;
        return true;
    }

    /// Character class: 0 blank, 1 punctuation, 2 word.
    fn cls(w: *const Walker) u2 {
        if (w.col >= w.text.len) return 0;
        const c = grapheme.decode(w.text[w.col..]).cp orelse return if (w.big) 1 else 2;
        if (c == ' ' or c == '\t' or c == 0xa0) return 0;
        if (w.big) return 1;
        return if (isWordChar(c)) 2 else 1;
    }

    fn skipChars(w: *Walker, class: u2, forward: bool) Error!bool {
        while (w.cls() == class) {
            const more = if (forward) try w.inc() != .at_end else try w.dec();
            if (!more) return true;
        }
        return false;
    }
};

/// A keyword character: ASCII letters, digits and '_', and everything from
/// U+00C0 up (vim gives CJK and emoji classes of their own; sif does not).
pub fn isWordChar(c: u21) bool {
    if (c < 0x80) return std.ascii.isAlphanumeric(@intCast(c)) or c == '_';
    return c >= 0xc0;
}

/// vim checks `inc() >= 1`: the walker reached the end of a line.
fn movedOn(i: Walker.Inc) bool {
    return i == .onto_eol or i == .next_line;
}

/// vim's fwd_word(). With `eol`, the last word stops at the end of its line.
fn fwdWord(w: *Walker, count: u32, eol: bool) Error!bool {
    var left_count = count;
    while (left_count > 0) {
        left_count -= 1;
        const last_count = left_count == 0;
        const sclass = w.cls();
        const last_line = w.lastLine();
        var i = try w.inc();
        if (i == .at_end or (movedOn(i) and last_line)) return false;
        if (movedOn(i) and eol and last_count) return true;
        if (sclass != 0) {
            while (w.cls() == sclass) {
                i = try w.inc();
                if (i == .at_end or (movedOn(i) and eol and last_count)) return true;
            }
        }
        while (w.cls() == 0) {
            if (w.col == 0 and w.lineEmpty()) break;
            i = try w.inc();
            if (i == .at_end or (movedOn(i) and eol and last_count)) return true;
        }
    }
    return true;
}

/// vim's bck_word() with stop == false.
fn bckWord(w: *Walker, count: u32) Error!bool {
    for (0..count) |_| {
        if (!try w.dec()) return false;
        // The else branch is skipped when an empty line ends the loop.
        while (w.cls() == 0) {
            if (w.col == 0 and w.lineEmpty()) break;
            if (!try w.dec()) return true;
        } else {
            if (try w.skipChars(w.cls(), false)) return true;
            _ = try w.inc();
        }
    }
    return true;
}

/// vim's end_word() with empty == false. With `stop`, a cursor already at the
/// end of a word stays there (`cw` on the last character of a word).
fn endWord(w: *Walker, count: u32, stop_first: bool) Error!bool {
    var stop = stop_first;
    for (0..count) |_| {
        defer stop = false;
        const sclass = w.cls();
        if (try w.inc() == .at_end) return false;
        if (w.cls() == sclass and sclass != 0) {
            if (try w.skipChars(sclass, true)) return false;
        } else if (!stop or sclass == 0) {
            while (w.cls() == 0) {
                if (try w.inc() == .at_end) return false;
            }
            if (try w.skipChars(w.cls(), true)) return false;
        }
        _ = try w.dec();
    }
    return true;
}

/// vim's bckend_word() with eol == false.
fn bckendWord(w: *Walker, count: u32) Error!bool {
    for (0..count) |_| {
        const sclass = w.cls();
        if (!try w.dec()) return false;
        if (sclass != 0) {
            while (w.cls() == sclass) {
                if (!try w.dec()) return true;
            }
        }
        while (w.cls() == 0) {
            if (w.col == 0 and w.lineEmpty()) break;
            if (!try w.dec()) return true;
        }
    }
    return true;
}

/// When a word motion fails (vim's FAIL) the cursor keeps however far it got.
/// `b` and `ge` also cancel a pending operator; `w` and `e` do not.
fn finish(cur: Cursor, w: *const Walker, ok: bool, args: Args, inclusive: bool, fail_cancels_op: bool) ?Range {
    if (!ok and args.op != null and fail_cancels_op) return null;
    // An inclusive motion that did not move still covers one character.
    if (w.pos() == cur.pos and !inclusive) return null;
    return charwise(cur.pos, w.pos(), inclusive);
}

fn wordForward(comptime big: bool) Motion {
    return struct {
        fn f(b: *Buffer, cur: Cursor, args: Args) Error!?Range {
            var w = try Walker.init(b, cur.pos, big);
            // vim: `cw` on a non-blank changes to the end of the word, like `ce`.
            if (args.op == .change and w.col < w.text.len and w.cls() != 0) {
                return finish(cur, &w, try endWord(&w, args.count, true), args, true, false);
            }
            return finish(cur, &w, try fwdWord(&w, args.count, args.op != null), args, false, false);
        }
    }.f;
}

fn wordBackward(comptime big: bool) Motion {
    return struct {
        fn f(b: *Buffer, cur: Cursor, args: Args) Error!?Range {
            var w = try Walker.init(b, cur.pos, big);
            return finish(cur, &w, try bckWord(&w, args.count), args, false, true);
        }
    }.f;
}

fn wordEnd(comptime big: bool) Motion {
    return struct {
        fn f(b: *Buffer, cur: Cursor, args: Args) Error!?Range {
            var w = try Walker.init(b, cur.pos, big);
            return finish(cur, &w, try endWord(&w, args.count, false), args, true, false);
        }
    }.f;
}

fn wordEndBackward(comptime big: bool) Motion {
    return struct {
        fn f(b: *Buffer, cur: Cursor, args: Args) Error!?Range {
            var w = try Walker.init(b, cur.pos, big);
            return finish(cur, &w, try bckendWord(&w, args.count), args, true, true);
        }
    }.f;
}

pub fn find(keys: []const u8) ?*const Entry {
    for (&table) |*e| if (std.mem.eql(u8, e.keys, keys)) return e;
    return null;
}

pub fn isPrefix(keys: []const u8) bool {
    for (table) |e| if (e.keys.len > keys.len and std.mem.startsWith(u8, e.keys, keys)) return true;
    return false;
}

/// In normal mode the cursor sits on a character, never past the last one.
pub fn clampNormal(b: *Buffer, pos: usize) Error!usize {
    const n = b.lineOf(pos);
    const start = b.lineStart(n);
    const text = try b.line(n);
    if (pos - start == text.len and text.len > 0) return start + grapheme.prev(text, text.len);
    return pos;
}

const testing = std.testing;

/// `before` and `after` mark the cursor with '|'.
fn expectMotion(before: []const u8, keys: []const u8, args: Args, after: ?[]const u8) !void {
    const pos = std.mem.indexOfScalar(u8, before, '|').?;
    var text_buf: [256]u8 = undefined;
    const text = text_buf[0 .. before.len - 1];
    @memcpy(text[0..pos], before[0..pos]);
    @memcpy(text[pos..], before[pos + 1 ..]);
    var b = try Buffer.initBytes(testing.allocator, text);
    defer b.deinit(testing.io);
    const line = try b.line(b.lineOf(pos));
    const want = grapheme.columnOf(line, pos - b.lineStart(b.lineOf(pos)), tab_width);
    const r = try find(keys).?.func(&b, .{ .pos = pos, .want = want }, args);
    if (after) |a| {
        const end = if (args.op != null) r.?.end else try clampNormal(&b, r.?.end);
        try testing.expectEqual(std.mem.indexOfScalar(u8, a, '|').?, end);
    } else {
        try testing.expectEqual(@as(?Range, null), r);
    }
}

test "h l" {
    try expectMotion("ab|cd", "h", .{}, "a|bcd");
    try expectMotion("ab|cd", "h", .{ .count = 5 }, "|abcd");
    try expectMotion("|abcd", "h", .{}, null);
    try expectMotion("a|bcd", "l", .{ .count = 2 }, "abc|d");
    try expectMotion("abc|d", "l", .{}, "abc|d");
    try expectMotion("abc|d", "l", .{ .op = .delete }, "abcd|");
    try expectMotion("|é\u{301}x", "l", .{}, "é\u{301}|x");
    try expectMotion("|", "l", .{}, null);
}

test "j k keep the column" {
    try expectMotion("ab|cd\nx\nabcd", "j", .{}, "abcd\n|x\nabcd");
    try expectMotion("abcd\nab|cd", "k", .{}, "ab|cd\nabcd");
    try expectMotion("a|b\ncd", "j", .{ .count = 9 }, "ab\nc|d");
    try expectMotion("ab\nc|d", "j", .{}, null);
    try expectMotion("a|b\ncd", "k", .{}, null);
    try expectMotion("\t|x\n12345", "j", .{}, "\tx\n1234|5");
}

test "0 ^ $ g_" {
    try expectMotion("  ab |cd  ", "0", .{}, "|  ab cd  ");
    try expectMotion("  ab |cd  ", "^", .{}, "  |ab cd  ");
    try expectMotion("  ab |cd  ", "$", .{}, "  ab cd | ");
    try expectMotion("  ab |cd  ", "g_", .{}, "  ab c|d  ");
    try expectMotion("|ab\ncd", "$", .{ .count = 2 }, "ab\nc|d");
    try expectMotion("|ab\ncd", "$", .{ .count = 3 }, null);
    try expectMotion("|", "$", .{}, "|");
}

test "gg G" {
    try expectMotion("a\n  b\n|c", "gg", .{}, "|a\n  b\nc");
    try expectMotion("|a\n  b\nc", "gg", .{ .count = 2, .has_count = true }, "a\n  |b\nc");
    try expectMotion("|a\n  b\n  c", "G", .{}, "a\n  b\n  |c");
    try expectMotion("|a\n  b\nc", "G", .{ .count = 2, .has_count = true }, "a\n  |b\nc");
    try expectMotion("|a\nb", "G", .{ .count = 9, .has_count = true }, "a\n|b");
}

test "w W" {
    try expectMotion("|foo bar", "w", .{}, "foo |bar");
    try expectMotion("|foo.bar", "w", .{}, "foo|.bar");
    try expectMotion("|foo.bar baz", "W", .{}, "foo.bar |baz");
    try expectMotion("foo |bar\n  baz", "w", .{}, "foo bar\n  |baz");
    try expectMotion("foo |bar\n\nbaz", "w", .{}, "foo bar\n|\nbaz");
    try expectMotion("|a b c d", "w", .{ .count = 3 }, "a b c |d");
    try expectMotion("foo |bar", "w", .{}, "foo ba|r");
    try expectMotion("|foo bar", "w", .{ .op = .delete }, "foo |bar");
    try expectMotion("foo |bar\nbaz", "w", .{ .op = .delete }, "foo bar|\nbaz");
    try expectMotion("foo |bar", "w", .{ .op = .delete }, "foo bar|");
}

test "b B" {
    try expectMotion("foo ba|r", "b", .{}, "foo |bar");
    try expectMotion("foo |bar", "b", .{}, "|foo bar");
    try expectMotion("foo.b|ar", "b", .{}, "foo.|bar");
    try expectMotion("foo.b|ar", "B", .{}, "|foo.bar");
    try expectMotion("foo\n  |bar", "b", .{}, "|foo\n  bar");
    try expectMotion("foo\n\n|bar", "b", .{}, "foo\n|\nbar");
    try expectMotion("|foo", "b", .{}, null);
}

test "e E ge gE" {
    try expectMotion("|foo bar", "e", .{}, "fo|o bar");
    try expectMotion("fo|o bar", "e", .{}, "foo ba|r");
    try expectMotion("|foo.bar", "E", .{}, "foo.ba|r");
    try expectMotion("fo|o\n\nbar", "e", .{}, "foo\n\nba|r");
    try expectMotion("foo b|ar", "ge", .{}, "fo|o bar");
    try expectMotion("foo.b|ar", "ge", .{}, "foo|.bar");
    try expectMotion("foo.b|ar", "gE", .{}, "|foo.bar");
    try expectMotion("foo\n|bar", "ge", .{}, "fo|o\nbar");
    try expectMotion("foo\n\n|bar", "ge", .{}, "foo\n|\nbar");
}

test "failed word motions keep partial movement" {
    try expectMotion("|a b", "e", .{ .count = 5 }, "a |b");
    try expectMotion("a |b", "b", .{ .count = 5 }, "|a b");
    try expectMotion("a |b", "b", .{ .count = 5, .op = .delete }, "|a b");
    try expectMotion("|a b", "b", .{ .op = .delete }, null);
}

test "cw changes to the end of the word" {
    try expectMotion("f|oo bar", "w", .{ .op = .change }, "fo|o bar");
    try expectMotion("fo|o bar", "w", .{ .op = .change }, "fo|o bar");
    try expectMotion("|foo bar baz", "w", .{ .op = .change, .count = 2 }, "foo ba|r baz");
    try expectMotion("foo| bar", "w", .{ .op = .change }, "foo |bar");
}
