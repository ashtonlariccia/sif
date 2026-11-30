const std = @import("std");
const Buffer = @import("../buffer/buffer.zig").Buffer;
const grapheme = @import("../buffer/grapheme.zig");
const motions = @import("motions.zig");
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
