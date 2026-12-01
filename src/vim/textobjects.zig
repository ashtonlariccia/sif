//! Text objects (`iw`, `ap`, `i(`, `a"`, ...). Each returns a Range like a
//! motion does, so operators and visual mode treat them the same way.

const std = @import("std");
const Buffer = @import("../buffer/buffer.zig").Buffer;
const grapheme = @import("../buffer/grapheme.zig");
const motions = @import("motions.zig");
const Walker = motions.Walker;
const Range = motions.Range;
const Error = motions.Error;

pub const Kind = enum { word, big_word, sentence, paragraph, paren, bracket, brace, angle, double_quote, single_quote, backtick, tag };

/// The object named by the key after `i` or `a`.
pub fn fromKey(c: u8) ?Kind {
    return switch (c) {
        'w' => .word,
        'W' => .big_word,
        's' => .sentence,
        'p' => .paragraph,
        '(', ')', 'b' => .paren,
        '[', ']' => .bracket,
        '{', '}', 'B' => .brace,
        '<', '>' => .angle,
        '"' => .double_quote,
        '\'' => .single_quote,
        '`' => .backtick,
        't' => .tag,
        else => null,
    };
}

pub fn select(b: *Buffer, pos: usize, kind: Kind, inner: bool, count: u32) Error!?Range {
    return switch (kind) {
        .word => word(b, pos, count, inner, false),
        .big_word => word(b, pos, count, inner, true),
        .sentence => sentence(b, pos, count, inner),
        .paragraph => paragraph(b, pos, count, inner),
        .paren => block(b, pos, count, inner, '(', ')'),
        .bracket => block(b, pos, count, inner, '[', ']'),
        .brace => block(b, pos, count, inner, '{', '}'),
        .angle => block(b, pos, count, inner, '<', '>'),
        .double_quote => quote(b, pos, count, inner, '"'),
        .single_quote => quote(b, pos, count, inner, '\''),
        .backtick => quote(b, pos, count, inner, '`'),
        // Tag blocks come from the syntax tree; see Editor.selectObject.
        .tag => unreachable,
    };
}

/// vim's back_in_line(): back to the start of the run of one class.
fn backInLine(w: *Walker) Error!void {
    const class = w.cls();
    while (w.col > 0) {
        _ = try w.dec();
        if (w.cls() != class) {
            _ = try w.inc();
            break;
        }
    }
}

fn oneLeft(w: *Walker) bool {
    if (w.col == 0) return false;
    w.col = grapheme.prev(w.text, w.col);
    return true;
}

/// vim's incl(): inc(), but skip the end of a non-empty line.
fn incl(w: *Walker) Error!Walker.Inc {
    const r = try w.inc();
    if (r == .onto_eol and w.col != 0) return w.inc();
    return r;
}

/// vim's decl(): dec(), but skip the end of a non-empty line.
fn decl(w: *Walker) Error!bool {
    const on_line = w.col > 0;
    if (!try w.dec()) return false;
    if (!on_line and w.col != 0) w.col = grapheme.prev(w.text, w.col);
    return true;
}

/// vim's current_word().
fn word(b: *Buffer, pos: usize, count: u32, inner: bool, big: bool) Error!?Range {
    var w = try Walker.init(b, pos, big);
    try backInLine(&w);
    var start = w.pos();
    var include_white = false;
    var inclusive = true;
    if ((w.cls() == 0) == !inner) {
        if (!try motions.endWord(&w, 1, true, true)) return null;
    } else {
        _ = try motions.fwdWord(&w, 1, true);
        if (w.col == 0) _ = try decl(&w) else _ = oneLeft(&w);
        if (!inner) include_white = true;
    }
    var left = count - 1;
    while (left > 0) : (left -= 1) {
        inclusive = true;
        if (try incl(&w) == .at_end) return null;
        if (!inner != (w.cls() == 0)) {
            if (!try motions.fwdWord(&w, 1, true) and left > 1) return null;
            if (!oneLeft(&w)) inclusive = false;
        } else {
            if (!try motions.endWord(&w, 1, true, true)) return null;
        }
    }
    // With no white space after the word, take the white space before it
    // instead (but not indent).
    if (include_white and (w.cls() != 0 or (w.col == 0 and !inclusive))) {
        var s = try Walker.init(b, start, big);
        if (oneLeft(&s)) {
            try backInLine(&s);
            if (s.cls() == 0 and s.col > 0) start = s.pos();
        }
    }
    return .{ .start = start, .end = w.pos(), .kind = .charwise, .inclusive = inclusive };
}

fn lineWhite(b: *Buffer, n: usize) Error!bool {
    for (try b.line(n)) |c| if (c != ' ' and c != '\t') return false;
    return true;
}

/// vim's current_par(), always linewise.
fn paragraph(b: *Buffer, pos: usize, count: u32, inner: bool) Error!?Range {
    const last = b.lineCount() - 1;
    const cur = b.lineOf(pos);
    var start = cur;
    const white_in_front = try lineWhite(b, cur);
    while (start > 0) {
        if (white_in_front) {
            if (!try lineWhite(b, start - 1)) break;
        } else if (try lineWhite(b, start - 1)) break;
        start -= 1;
    }
    // `end` is one past the last selected line.
    var end = start;
    while (end <= last and try lineWhite(b, end)) end += 1;
    var i = count;
    if (inner and white_in_front) i -= 1;
    while (i > 0) {
        i -= 1;
        if (end == last + 1) return null;
        const do_white = inner and try lineWhite(b, end);
        if (!inner or !do_white) {
            end += 1;
            while (end <= last and !try lineWhite(b, end)) end += 1;
        }
        if (i == 0 and white_in_front and !inner) break;
        if (!inner or do_white) {
            while (end <= last and try lineWhite(b, end)) end += 1;
        }
    }
    // No blank lines after the paragraph: take the ones before it instead.
    if (!white_in_front and !inner and !try lineWhite(b, end - 1)) {
        while (start > 0 and try lineWhite(b, start - 1)) start -= 1;
    }
    return .{ .start = b.lineStart(start), .end = b.lineStart(end - 1), .kind = .linewise, .inclusive = true };
}

/// The unmatched `open` before `pos` (forward == false), or the unmatched
/// `close` after it. The byte at `pos` itself is not looked at.
fn findUnmatched(b: *Buffer, pos: usize, open: u8, close: u8, forward: bool) ?usize {
    var depth: usize = 0;
    var p = pos;
    while (true) {
        if (forward) {
            p += 1;
            if (p >= b.len()) return null;
        } else {
            if (p == 0) return null;
            p -= 1;
        }
        const c = b.table.byteAt(p);
        if (c == (if (forward) open else close)) {
            depth += 1;
        } else if (c == (if (forward) close else open)) {
            if (depth == 0) return p;
            depth -= 1;
        }
    }
}

/// Whether the cursor is on white space before the first non-blank.
fn inIndent(w: *const Walker) bool {
    var i: usize = 0;
    while (i < w.text.len and (w.text[i] == ' ' or w.text[i] == '\t')) i += 1;
    return w.col < i;
}

/// vim's current_block(). Brackets inside strings are counted too.
fn block(b: *Buffer, pos: usize, count: u32, inner: bool, open: u8, close: u8) Error!?Range {
    var from = pos;
    // On an opening bracket: start just after it so it is found.
    if (pos < b.len() and b.table.byteAt(pos) == open) from += 1;
    var start: usize = undefined;
    for (0..count) |_| {
        start = findUnmatched(b, from, open, close, false) orelse return null;
        from = start;
    }
    const end = findUnmatched(b, start, open, close, true) orelse return null;
    if (!inner) return .{ .start = start, .end = end, .kind = .charwise, .inclusive = true };

    // Inside: drop the brackets. A closing bracket preceded only by indent
    // drops the indent too.
    var s = try Walker.init(b, start, false);
    _ = try incl(&s);
    var e = try Walker.init(b, end, false);
    var sol = e.col == 0;
    _ = try decl(&e);
    while (inIndent(&e)) {
        sol = true;
        if (!try decl(&e)) break;
    }
    if (sol) {
        _ = try incl(&e);
        return .{ .start = s.pos(), .end = e.pos(), .kind = .charwise, .inclusive = false };
    }
    // Nothing between the brackets: an empty range.
    if (e.pos() < s.pos()) return .{ .start = s.pos(), .end = s.pos(), .kind = .charwise, .inclusive = false };
    return .{ .start = s.pos(), .end = e.pos(), .kind = .charwise, .inclusive = true };
}

/// First `q` at or after `col`, skipping backslash-escaped characters.
fn nextQuote(line: []const u8, col: usize, q: u8) ?usize {
    var i = col;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\') {
            i += 1;
        } else if (line[i] == q) return i;
    }
    return null;
}

/// Last unescaped `q` before `col`, or 0 when there is none.
fn prevQuote(line: []const u8, col: usize, q: u8) usize {
    var i = col;
    while (i > 0) {
        i -= 1;
        var n: usize = 0;
        while (i - n > 0 and line[i - n - 1] == '\\') n += 1;
        if (n % 2 == 1) {
            i -= n;
        } else if (line[i] == q) return i;
    }
    return 0;
}

fn isWhite(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// vim's current_quote(), on the cursor line only.
fn quote(b: *Buffer, pos: usize, count: u32, inner: bool, q: u8) Error!?Range {
    const n = b.lineOf(pos);
    const line_start = b.lineStart(n);
    const line = try b.line(n);
    const col = pos - line_start;
    var qs: usize = undefined;
    var qe: usize = undefined;
    if (col < line.len and line[col] == q) {
        // On a quote: find which pair it belongs to by scanning from the start.
        var i: usize = 0;
        while (true) {
            qs = nextQuote(line, i, q) orelse return null;
            if (qs > col) return null;
            qe = nextQuote(line, qs + 1, q) orelse return null;
            if (qs <= col and col <= qe) break;
            i = qe + 1;
        }
    } else {
        qs = prevQuote(line, col, q);
        if (line.len == 0 or line[qs] != q) qs = nextQuote(line, col, q) orelse return null;
        qe = nextQuote(line, qs + 1, q) orelse return null;
    }
    if (!inner) {
        if (qe + 1 < line.len and isWhite(line[qe + 1])) {
            while (qe + 1 < line.len and isWhite(line[qe + 1])) qe += 1;
        } else {
            while (qs > 0 and isWhite(line[qs - 1])) qs -= 1;
        }
    }
    const start = if (inner and count < 2) qs + 1 else qs;
    const end = if (!inner or count > 1) qe + 1 else qe;
    return .{ .start = line_start + start, .end = line_start + end, .kind = .charwise, .inclusive = false };
}

/// Sentences, simplified from vim: a sentence ends at '.', '!' or '?',
/// optionally followed by ')', ']', '"' or '\'', and then white space or the
/// end of a line. Empty lines end sentences too. The units are sentences and
/// the white space between them.
fn sentence(b: *Buffer, pos: usize, count: u32, inner: bool) Error!?Range {
    const cur_line = b.lineOf(pos);
    if (b.lineStart(cur_line) == b.lineEnd(cur_line)) return null;
    var first = cur_line;
    while (first > 0 and b.lineStart(first - 1) != b.lineEnd(first - 1)) first -= 1;
    var last = cur_line;
    while (last + 1 < b.lineCount() and b.lineStart(last + 1) != b.lineEnd(last + 1)) last += 1;
    const base = b.lineStart(first);
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(b.gpa);
    const text = try b.table.slice(b.gpa, base, b.lineEnd(last), &scratch);

    // Unit boundaries: alternating runs of sentence text and white space.
    var bounds: std.ArrayList(usize) = .empty;
    defer bounds.deinit(b.gpa);
    try bounds.append(b.gpa, 0);
    var i: usize = 0;
    var in_white = text.len > 0 and isSpace(text[0]);
    while (i < text.len) {
        if (in_white) {
            while (i < text.len and isSpace(text[i])) i += 1;
        } else {
            while (i < text.len) {
                const c = text[i];
                i += 1;
                if (c == '.' or c == '!' or c == '?') {
                    while (i < text.len and (text[i] == ')' or text[i] == ']' or text[i] == '"' or text[i] == '\'')) i += 1;
                    if (i == text.len or isSpace(text[i])) break;
                }
            }
        }
        try bounds.append(b.gpa, i);
        in_white = !in_white;
    }

    const rel = @min(pos - base, text.len - 1);
    var unit: usize = 0;
    while (bounds.items[unit + 1] <= rel) unit += 1;
    const units = bounds.items.len - 1;
    var lo = unit;
    var hi = unit + (if (inner) count else 2 * count);
    if (!inner and !isSpace(text[bounds.items[unit]]) and hi > units) {
        // No white space after the last sentence: take the white space before.
        hi -= 1;
        if (lo > 0) lo -= 1;
    }
    if (hi > units) {
        if (inner) return null;
        hi = units;
    }
    return .{ .start = base + bounds.items[lo], .end = base + bounds.items[hi], .kind = .charwise, .inclusive = false };
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

const testing = std.testing;

/// `before` marks the cursor with '|'; `selected` is the text the object covers.
fn expectObject(before: []const u8, kind: Kind, inner: bool, count: u32, selected: ?[]const u8) !void {
    const pos = std.mem.indexOfScalar(u8, before, '|').?;
    var buf: [256]u8 = undefined;
    const text = buf[0 .. before.len - 1];
    @memcpy(text[0..pos], before[0..pos]);
    @memcpy(text[pos..], before[pos + 1 ..]);
    var b = try Buffer.initBytes(testing.allocator, text);
    defer b.deinit(testing.io);
    const r = try select(&b, pos, kind, inner, count) orelse {
        try testing.expectEqual(@as(?[]const u8, null), selected);
        return;
    };
    const reg = try @import("operators.zig").region(&b, r);
    try testing.expectEqualStrings(selected.?, text[reg.start..reg.end]);
}

test "iw aw" {
    try expectObject("foo b|ar baz", .word, true, 1, "bar");
    try expectObject("foo b|ar baz", .word, false, 1, "bar ");
    try expectObject("foo b|ar", .word, false, 1, " bar");
    try expectObject("foo |  bar", .word, true, 1, "   ");
    try expectObject("foo |  bar", .word, false, 1, "   bar");
    try expectObject("|foo.bar", .word, true, 1, "foo");
    try expectObject("|foo.bar", .big_word, true, 1, "foo.bar");
    try expectObject("|a b c d", .word, true, 3, "a b");
    try expectObject("|a b c d", .word, false, 2, "a b ");
}

test "ip ap" {
    try expectObject("a\n|b\n\n\nc\nd", .paragraph, true, 1, "a\nb");
    try expectObject("a\n|b\n\n\nc\nd", .paragraph, false, 1, "a\nb\n\n");
    try expectObject("a\nb\n\n|\nc\nd", .paragraph, true, 1, "\n");
    try expectObject("a\nb\n\n|\nc\nd", .paragraph, false, 1, "\n\nc\nd");
    try expectObject("a\nb\n\n\nc\n|d", .paragraph, false, 1, "\n\nc\nd");
}

test "brackets" {
    try expectObject("f(a, |b)", .paren, true, 1, "a, b");
    try expectObject("f(a, |b)", .paren, false, 1, "(a, b)");
    try expectObject("f|(a)", .paren, true, 1, "a");
    try expectObject("f(a|)", .paren, false, 1, "(a)");
    try expectObject("((a|))", .paren, false, 2, "((a))");
    try expectObject("x|()", .paren, true, 1, "");
    try expectObject("x |y", .paren, true, 1, null);
    // Spanning whole lines, it becomes linewise (vim).
    try expectObject("if {\n    |a\n}", .brace, true, 1, "    a");
    try expectObject("[1, [|2]]", .bracket, true, 2, "1, [2]");
    try expectObject("<a|b>", .angle, false, 1, "<ab>");
}

test "quotes" {
    try expectObject("x = \"he|llo\" y", .double_quote, true, 1, "hello");
    try expectObject("x = \"he|llo\" y", .double_quote, false, 1, "\"hello\" ");
    try expectObject("x = \"he|llo\"", .double_quote, false, 1, " \"hello\"");
    try expectObject("|x = 'a\\'b'", .single_quote, true, 1, "a\\'b");
    try expectObject("\"a\" |\"b\"", .double_quote, true, 1, "b");
    try expectObject("\"a\" x |", .double_quote, true, 1, null);
    try expectObject("`|`", .backtick, true, 1, "");
}

test "sentences" {
    try expectObject("One two. Th|ree four. Five.", .sentence, true, 1, "Three four.");
    try expectObject("One two. Th|ree four. Five.", .sentence, false, 1, "Three four. ");
    try expectObject("One two. Th|ree four.", .sentence, false, 1, " Three four.");
    try expectObject("One.  |  Two.", .sentence, true, 1, "    ");
    try expectObject("One.  |  Two.", .sentence, false, 1, "    Two.");
    try expectObject("|A. B. C.", .sentence, true, 3, "A. B.");
    try expectObject("Say (hi.) T|wo", .sentence, true, 1, "Two");
    try expectObject("\n|\n", .sentence, true, 1, null);
}
