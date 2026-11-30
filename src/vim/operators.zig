const std = @import("std");
const Buffer = @import("../buffer/buffer.zig").Buffer;
const grapheme = @import("../buffer/grapheme.zig");
const motions = @import("motions.zig");
const Range = motions.Range;

/// Deletes `r` and returns where the cursor goes.
pub fn delete(b: *Buffer, range: Range) !usize {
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
            try b.delete(r.start, end);
            return motions.clampNormal(b, r.start);
        },
        .linewise => {
            const first = b.lineOf(r.start);
            const last = b.lineOf(r.end);
            if (first == 0 and last == b.lineCount() - 1) {
                try b.clear();
                return 0;
            }
            if (last == b.lineCount() - 1) {
                // No newline follows the last line, so take the one before it.
                try b.delete(b.lineEnd(first - 1), b.lineEnd(last));
                return motions.firstNonBlankOf(b, first - 1);
            }
            try b.delete(b.lineStart(first), b.lineStart(last + 1));
            return motions.firstNonBlankOf(b, first);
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

const testing = std.testing;

/// `before` and `after` mark the cursor with '|'. Runs `keys` (a motion) with
/// an operator pending, then deletes.
fn expectDelete(before: []const u8, keys: []const u8, args: motions.Args, after: []const u8) !void {
    const pos = std.mem.indexOfScalar(u8, before, '|').?;
    var text_buf: [256]u8 = undefined;
    const text = text_buf[0 .. before.len - 1];
    @memcpy(text[0..pos], before[0..pos]);
    @memcpy(text[pos..], before[pos + 1 ..]);
    var b = try Buffer.initBytes(testing.allocator, text);
    defer b.deinit(testing.io);
    var op_args = args;
    op_args.op = true;
    const r = (try motions.find(keys).?.func(&b, .{ .pos = pos, .want = 0 }, op_args)).?;
    const cursor = try delete(&b, r);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try b.table.write(&out.writer);
    const got = out.written();
    var expected_buf: [256]u8 = undefined;
    const want_pos = std.mem.indexOfScalar(u8, after, '|').?;
    const expected = expected_buf[0 .. after.len - 1];
    @memcpy(expected[0..want_pos], after[0..want_pos]);
    @memcpy(expected[want_pos..], after[want_pos + 1 ..]);
    try testing.expectEqualStrings(expected, got);
    try testing.expectEqual(want_pos, cursor);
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

test "linewise" {
    try expectDelete("a\n|b\nc", "j", .{}, "|a");
    try expectDelete("a\n|b\nc", "k", .{}, "|c");
    try expectDelete("a\nb\n|c", "k", .{}, "|a");
    try expectDelete("|a\nb\nc", "G", .{}, "|");
    try expectDelete("a\nb\n|c", "gg", .{}, "|");
    try expectDelete("a\n  |b\nc\nd", "G", .{ .count = 3, .has_count = true }, "a\n|d");
}
