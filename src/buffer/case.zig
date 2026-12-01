//! Simple (one-to-one) Unicode case mapping, for `gu gU g~ ~`.

const std = @import("std");
const tables = @import("case_tables.zig");
const grapheme = @import("grapheme.zig");

pub const Mode = enum { lower, upper, toggle };

fn lookup(table: []const [2]u21, c: u21) ?u21 {
    var lo: usize = 0;
    var hi: usize = table.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (table[mid][0] == c) return table[mid][1];
        if (table[mid][0] < c) lo = mid + 1 else hi = mid;
    }
    return null;
}

pub fn toUpper(c: u21) u21 {
    if (c < 0x80) return std.ascii.toUpper(@intCast(c));
    return lookup(&tables.upper, c) orelse c;
}

pub fn toLower(c: u21) u21 {
    if (c < 0x80) return std.ascii.toLower(@intCast(c));
    return lookup(&tables.lower, c) orelse c;
}

pub fn map(c: u21, mode: Mode) u21 {
    return switch (mode) {
        .lower => toLower(c),
        .upper => toUpper(c),
        .toggle => if (toUpper(c) != c) toUpper(c) else toLower(c),
    };
}

/// Appends `text` with every codepoint mapped. Invalid UTF-8 is copied as is.
pub fn convert(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, mode: Mode) !void {
    var i: usize = 0;
    while (i < text.len) {
        const d = grapheme.decode(text[i..]);
        if (d.cp) |c| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(map(c, mode), &buf) catch unreachable;
            try out.appendSlice(gpa, buf[0..n]);
        } else {
            try out.append(gpa, text[i]);
        }
        i += d.len;
    }
}

const testing = std.testing;

test "case mapping" {
    try testing.expectEqual(@as(u21, 'A'), toUpper('a'));
    try testing.expectEqual(@as(u21, 'É'), toUpper('é'));
    try testing.expectEqual(@as(u21, 'ß'), toUpper('ß'));
    try testing.expectEqual(@as(u21, 'ж'), toLower('Ж'));
    try testing.expectEqual(@as(u21, '1'), map('1', .toggle));

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try convert(testing.allocator, &out, "Héllo Wörld \xff", .toggle);
    try testing.expectEqualStrings("hÉLLO wÖRLD \xff", out.items);
}
