const std = @import("std");
const Buffer = @import("../buffer/buffer.zig").Buffer;
const grapheme = @import("../buffer/grapheme.zig");
const motions = @import("motions.zig");
const case = @import("../buffer/case.zig");
const Range = motions.Range;

/// The bytes an operator acts on. A linewise region runs from the start of
/// its first line to the end of its last, without the final newline.
pub const Region = struct {
    start: usize,
    end: usize,
    linewise: bool,
};

/// Turns a motion's range into the bytes it covers, applying vim's rules
/// for inclusive and exclusive motions.
pub fn region(b: *Buffer, range: Range) !Region {
    var r = range;
    if (r.end < r.start) std.mem.swap(usize, &r.start, &r.end);
    if (r.kind == .charwise) try adjustExclusive(b, &r);
    switch (r.kind) {
        .charwise => {
            var end = r.end;
            const n = b.lineOf(end);
            if (r.inclusive and end < b.lineEnd(n)) {
                const text = try b.line(n);
                end += grapheme.next(text, end - b.lineStart(n));
            }
            return .{ .start = r.start, .end = end, .linewise = false };
        },
        .linewise => return .{
            .start = b.lineStart(b.lineOf(r.start)),
            .end = b.lineEnd(b.lineOf(r.end)),
            .linewise = true,
        },
    }
}

/// vim's `:h exclusive` rules: an exclusive motion that ends in column 0 of
/// a later line stops at the end of the line before. If it started at or
/// before the first non-blank, it becomes linewise.
fn adjustExclusive(b: *Buffer, r: *Range) !void {
    if (r.inclusive) return;
    const start_line = b.lineOf(r.start);
    const end_line = b.lineOf(r.end);
    if (end_line == start_line or r.end != b.lineStart(end_line)) return;
    if (r.start <= try motions.firstNonBlankOf(b, start_line)) {
        r.kind = .linewise;
        r.end = b.lineStart(end_line - 1);
    } else {
        r.end = b.lineEnd(end_line - 1);
    }
}

/// Deletes `reg` and returns where the cursor goes.
pub fn delete(b: *Buffer, reg: Region) !usize {
    if (!reg.linewise) {
        try b.delete(reg.start, reg.end);
        return motions.clampNormal(b, reg.start);
    }
    const first = b.lineOf(reg.start);
    const last = b.lineOf(reg.end);
    if (first == 0 and last == b.lineCount() - 1) {
        try b.clear();
        return 0;
    }
    if (last == b.lineCount() - 1) {
        // No newline follows the last line, so take the one before it.
        try b.delete(b.lineEnd(first - 1), reg.end);
        return motions.firstNonBlankOf(b, first - 1);
    }
    try b.delete(reg.start, b.lineStart(last + 1));
    return motions.firstNonBlankOf(b, first);
}

/// Deletes `reg` for `c` and returns where insert mode starts. A linewise
/// change keeps one empty line.
pub fn change(b: *Buffer, reg: Region) !usize {
    try b.delete(reg.start, reg.end);
    return reg.start;
}

/// One level of indent: a tab, which shows `tab_width` columns wide, or
/// spaces (`unit`, as in Helix's languages.toml).
pub const Indent = struct {
    tab_width: usize = 4,
    unit: []const u8 = "\t",
};

/// Columns the indent `ws` (spaces and tabs) takes.
pub fn indentCols(ws: []const u8, tab_width: usize) usize {
    var cols: usize = 0;
    for (ws) |ch| cols = if (ch == '\t') cols + tab_width - cols % tab_width else cols + 1;
    return cols;
}

/// Columns one level of `ind` takes.
pub fn unitCols(ind: Indent) usize {
    return if (std.mem.eql(u8, ind.unit, "\t")) ind.tab_width else ind.unit.len;
}

/// Indent `cols` wide in `ind`'s style, in `buf`: tabs, then spaces for the
/// remainder, with a tab unit; spaces with a spaces unit.
fn indentText(buf: *[256]u8, cols: usize, ind: Indent) []const u8 {
    const tabs = if (std.mem.eql(u8, ind.unit, "\t")) @min(cols / ind.tab_width, buf.len) else 0;
    const spaces = @min(cols - tabs * ind.tab_width, buf.len - tabs);
    @memset(buf[0..tabs], '\t');
    @memset(buf[tabs..][0..spaces], ' ');
    return buf[0 .. tabs + spaces];
}

/// Replaces line `n`'s indent with one `cols` wide.
fn setLineIndent(b: *Buffer, n: usize, cols: usize, ind: Indent) !void {
    const text = try b.line(n);
    const old = std.mem.indexOfNone(u8, text, " \t") orelse text.len;
    var buf: [256]u8 = undefined;
    const start = b.lineStart(n);
    try b.delete(start, start + old);
    try b.insert(start, indentText(&buf, cols, ind));
}

/// `>` and `<` on lines `first..last`: add or remove `times` indent levels.
/// Empty lines stay empty. Returns where the cursor goes.
pub fn shift(b: *Buffer, first: usize, last: usize, outdent: bool, times: u32, ind: Indent) !usize {
    const step = unitCols(ind) * times;
    for (first..last + 1) |n| {
        const text = try b.line(n);
        if (text.len == 0) continue;
        const cols = indentCols(text[0 .. std.mem.indexOfNone(u8, text, " \t") orelse text.len], ind.tab_width);
        try setLineIndent(b, n, if (outdent) cols -| step else cols + step, ind);
    }
    return motions.firstNonBlankOf(b, first);
}

/// `=` on lines `first..`: sets each line's indent to `cols[i]` columns,
/// leaving lines with none alone. Returns where the cursor goes.
pub fn setIndent(b: *Buffer, first: usize, cols: []const ?usize, ind: Indent) !usize {
    for (cols, first..) |c, n| try setLineIndent(b, n, c orelse continue, ind);
    return motions.firstNonBlankOf(b, first);
}

/// `gu gU g~` and `~`: maps the case of every character in `reg`. Returns
/// where the region now ends; a few characters change length.
pub fn changeCase(b: *Buffer, reg: Region, mode: case.Mode) !usize {
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(b.gpa);
    try old.appendSlice(b.gpa, try b.table.slice(b.gpa, reg.start, reg.end, &b.scratch));
    var new: std.ArrayList(u8) = .empty;
    defer new.deinit(b.gpa);
    try case.convert(b.gpa, &new, old.items, mode);
    if (std.mem.eql(u8, old.items, new.items)) return reg.end;
    try b.delete(reg.start, reg.end);
    try b.insert(reg.start, new.items);
    return reg.start + new.items.len;
}

/// `J` (with `spaces`) and `gJ`: joins `count` lines starting at `first`
/// (at least two). `J` drops the next line's indent and puts one space
/// between, unless the line is empty, already ends in white space, or the
/// next line starts with ')'. Returns where the cursor goes, or null when
/// there is no line to join.
pub fn join(b: *Buffer, first: usize, count: u32, spaces: bool) !?usize {
    if (first + 1 >= b.lineCount()) return null;
    const joins = @min(@max(count, 2) - 1, b.lineCount() - 1 - first);
    var cursor: usize = 0;
    for (0..joins) |_| {
        const end = b.lineEnd(first);
        const cur_text = try b.line(first);
        const cur_empty = cur_text.len == 0;
        const ends_white = !cur_empty and (cur_text[cur_text.len - 1] == ' ' or cur_text[cur_text.len - 1] == '\t');
        const next = try b.line(first + 1);
        var skip: usize = 0;
        if (spaces) {
            while (skip < next.len and (next[skip] == ' ' or next[skip] == '\t')) skip += 1;
        }
        const add_space = spaces and !cur_empty and !ends_white and skip < next.len and next[skip] != ')';
        try b.delete(end, end + 1 + skip);
        if (add_space) try b.insert(end, " ");
        cursor = end;
    }
    return cursor;
}

/// `r`: replaces `count` characters at `pos` with `ch`. A line break
/// replaces them all with a single one. Returns where the cursor goes, or
/// null when the line has fewer than `count` characters left.
pub fn replaceChars(b: *Buffer, pos: usize, count: u32, ch: u21) !?usize {
    const n = b.lineOf(pos);
    const start = b.lineStart(n);
    const text = try b.line(n);
    var end = pos - start;
    for (0..count) |_| {
        if (end >= text.len) return null;
        end += grapheme.next(text, end);
    }
    try b.delete(pos, start + end);
    if (ch == '\n') {
        try b.insert(pos, "\n");
        return pos + 1;
    }
    var utf8: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(ch, &utf8) catch unreachable;
    for (0..count) |k| try b.insert(pos + k * len, utf8[0..len]);
    return pos + (count - 1) * len;
}

/// Visual `r`: replaces every character in `reg` except line breaks.
pub fn replaceRegion(b: *Buffer, reg: Region, ch: u21) !void {
    var utf8: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(ch, &utf8) catch unreachable;
    var new: std.ArrayList(u8) = .empty;
    defer new.deinit(b.gpa);
    const old = try b.table.slice(b.gpa, reg.start, reg.end, &b.scratch);
    var i: usize = 0;
    while (i < old.len) {
        if (old[i] == '\n') {
            try new.append(b.gpa, '\n');
            i += 1;
            continue;
        }
        // Lines are rejoined by the newline above, so each line's text can
        // be split into clusters on its own.
        const line_end = std.mem.indexOfScalarPos(u8, old, i, '\n') orelse old.len;
        i += grapheme.next(old[0..line_end], i);
        try new.appendSlice(b.gpa, utf8[0..len]);
    }
    try b.delete(reg.start, reg.end);
    try b.insert(reg.start, new.items);
}

const testing = std.testing;

/// Splits `marked` at its '|' into text and cursor position.
fn unmark(marked: []const u8, buf: []u8) struct { text: []u8, pos: usize } {
    const pos = std.mem.indexOfScalar(u8, marked, '|').?;
    const text = buf[0 .. marked.len - 1];
    @memcpy(text[0..pos], marked[0..pos]);
    @memcpy(text[pos..], marked[pos + 1 ..]);
    return .{ .text = text, .pos = pos };
}

fn expectOp(
    comptime op: fn (*Buffer, Region) anyerror!usize,
    op_kind: motions.Op,
    before: []const u8,
    keys: []const u8,
    args: motions.Args,
    after: []const u8,
) !void {
    var before_buf: [256]u8 = undefined;
    const in = unmark(before, &before_buf);
    var b = try Buffer.initBytes(testing.allocator, in.text);
    defer b.deinit(testing.io);
    var op_args = args;
    op_args.op = op_kind;
    const r = (try motions.find(keys).?.func(&b, .{ .pos = in.pos, .want = 0 }, op_args)).?;
    const cursor = try op(&b, try region(&b, r));

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try b.table.write(&out.writer);
    var after_buf: [256]u8 = undefined;
    const want = unmark(after, &after_buf);
    try testing.expectEqualStrings(want.text, out.written());
    try testing.expectEqual(want.pos, cursor);
}

fn expectDelete(before: []const u8, keys: []const u8, args: motions.Args, after: []const u8) !void {
    try expectOp(delete, .delete, before, keys, args, after);
}

fn expectChange(before: []const u8, keys: []const u8, args: motions.Args, after: []const u8) !void {
    try expectOp(change, .change, before, keys, args, after);
}

test "dw de d$ dh" {
    try expectDelete("|foo bar", "w", .{}, "|bar");
    try expectDelete("foo |bar", "w", .{}, "foo| ");
    try expectDelete("foo |bar\nbaz", "w", .{}, "foo| \nbaz");
    try expectDelete("|foo bar baz", "w", .{ .count = 2 }, "|baz");
    try expectDelete("f|oo bar", "e", .{}, "f| bar");
    try expectDelete("foo |bar baz", "$", .{}, "foo| ");
    try expectDelete("ab|c", "h", .{}, "a|c");
    try expectDelete("ab|c", "0", .{}, "|c");
}

test "exclusive motion ending in column 0" {
    // `db` from column 0 ends where the cursor was: in column 0 of a later line.
    try expectDelete("x a\n|b", "b", .{}, "x| \nb");
    // ...and when it starts at the first non-blank it becomes linewise.
    try expectDelete("a\n|b", "b", .{}, "|b");
    // `d2w` over the last word of the buffer deletes to its end.
    try expectDelete("a |b\nc", "w", .{ .count = 2 }, "a| ");
}

test "linewise delete" {
    try expectDelete("a\n|b\nc", "j", .{}, "|a");
    try expectDelete("a\n|b\nc", "k", .{}, "|c");
    try expectDelete("a\nb\n|c", "k", .{}, "|a");
    try expectDelete("|a\nb\nc", "G", .{}, "|");
    try expectDelete("a\nb\n|c", "gg", .{}, "|");
    try expectDelete("a\n  |b\nc\nd", "G", .{ .count = 3, .has_count = true }, "a\n|d");
}

test "change" {
    try expectChange("f|oo bar", "w", .{}, "f| bar");
    try expectChange("foo| bar", "w", .{}, "foo|bar");
    try expectChange("a\n|b\nc\nd", "j", .{}, "a\n|\nd");
    try expectChange("|a\nb", "G", .{}, "|");
}

fn expectText(b: *const Buffer, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try b.table.write(&out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "shift" {
    var b = try Buffer.initBytes(testing.allocator, "a\n\n  b\n\t\tc");
    defer b.deinit(testing.io);
    try testing.expectEqual(@as(usize, 1), try shift(&b, 0, 2, false, 1, .{}));
    try expectText(&b, "\ta\n\n\t  b\n\t\tc");
    _ = try shift(&b, 2, 3, true, 1, .{});
    try expectText(&b, "\ta\n\n  b\n\tc");
    _ = try shift(&b, 0, 3, true, 2, .{});
    try expectText(&b, "a\n\nb\nc");

    // A spaces unit: a tab counts its width, and indent becomes spaces.
    _ = try shift(&b, 0, 3, false, 1, .{ .unit = "  " });
    try expectText(&b, "  a\n\n  b\n  c");
    try b.insert(b.lineStart(3), "\t");
    _ = try shift(&b, 3, 3, true, 1, .{ .unit = "  " });
    try expectText(&b, "  a\n\n  b\n    c");
}

test "change case" {
    var b = try Buffer.initBytes(testing.allocator, "héllo World");
    defer b.deinit(testing.io);
    try testing.expectEqual(@as(usize, 6), try changeCase(&b, .{ .start = 0, .end = 6, .linewise = false }, .upper));
    try expectText(&b, "HÉLLO World");
    _ = try changeCase(&b, .{ .start = 0, .end = b.len(), .linewise = true }, .toggle);
    try expectText(&b, "héllo wORLD");
}

test "join" {
    var b = try Buffer.initBytes(testing.allocator, "foo\n    bar\nbaz \n)x\n\nend");
    defer b.deinit(testing.io);
    try testing.expectEqual(@as(?usize, 3), try join(&b, 0, 2, true));
    try expectText(&b, "foo bar\nbaz \n)x\n\nend");
    // "baz " already ends in white space; the empty line gets no space.
    try testing.expectEqual(@as(?usize, 14), try join(&b, 1, 3, true));
    try expectText(&b, "foo bar\nbaz )x\nend");
    try testing.expectEqual(@as(?usize, 14), try join(&b, 1, 2, true));
    try expectText(&b, "foo bar\nbaz )x end");
    try testing.expectEqual(@as(?usize, null), try join(&b, 1, 2, true));

    var c = try Buffer.initBytes(testing.allocator, "a\n  b");
    defer c.deinit(testing.io);
    _ = try join(&c, 0, 2, false);
    try expectText(&c, "a  b");
}

test "replace characters" {
    var b = try Buffer.initBytes(testing.allocator, "abcd\nef");
    defer b.deinit(testing.io);
    try testing.expectEqual(@as(?usize, 3), try replaceChars(&b, 1, 2, 'é'));
    try expectText(&b, "aééd\nef");
    try testing.expectEqual(@as(?usize, null), try replaceChars(&b, 5, 2, 'x'));
    try testing.expectEqual(@as(?usize, 6), try replaceChars(&b, 5, 1, '\n'));
    try expectText(&b, "aéé\n\nef");
    try replaceRegion(&b, .{ .start = 0, .end = b.len(), .linewise = false }, '-');
    try expectText(&b, "---\n\n--");
}
