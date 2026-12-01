//! Fuzzy matching of file paths, after fzf's first algorithm: the shortest
//! match ending at the earliest point, scored for matches at the start of
//! words and path parts, runs of consecutive characters, and gaps.
//! Space separates terms that must all match. A query with an uppercase
//! letter is case sensitive.

const std = @import("std");

const match_score = 16;
const gap_start = 3;
const gap_extend = 1;
const consecutive = 4;
const after_slash = 10;
const after_separator = 8;
const camel = 7;

/// The score of `text` for `query`, or null if a term does not match.
/// With `marks` (as long as `text`), the matched bytes are set in it.
pub fn score(query: []const u8, text: []const u8, marks: ?[]bool) ?i32 {
    const sensitive = for (query) |c| {
        if (std.ascii.isUpper(c)) break true;
    } else false;
    var total: i32 = 0;
    var terms = std.mem.tokenizeScalar(u8, query, ' ');
    while (terms.next()) |term| total += termScore(term, text, sensitive, marks) orelse return null;
    return total;
}

fn eq(a: u8, b: u8, sensitive: bool) bool {
    return if (sensitive) a == b else std.ascii.toLower(a) == std.ascii.toLower(b);
}

fn termScore(term: []const u8, text: []const u8, sensitive: bool, marks: ?[]bool) ?i32 {
    // Forward: where the earliest match ends.
    var qi: usize = 0;
    var end: usize = 0;
    for (text, 0..) |c, i| {
        if (eq(c, term[qi], sensitive)) {
            qi += 1;
            if (qi == term.len) {
                end = i + 1;
                break;
            }
        }
    } else return null;
    // Backward from there: the latest start, for the shortest match.
    var start = end;
    qi = term.len;
    while (qi > 0) {
        start -= 1;
        if (eq(text[start], term[qi - 1], sensitive)) qi -= 1;
    }
    // Score the window, matching each character as early as possible in it.
    var s: i32 = 0;
    var prev: ?usize = null;
    var gap: usize = 0;
    qi = 0;
    for (text[start..end], start..) |c, i| {
        if (qi < term.len and eq(c, term[qi], sensitive)) {
            var b = bonus(text, i);
            if (qi == 0) b *= 2;
            s += match_score + b;
            if (prev != null and prev.? + 1 == i) s += consecutive;
            if (gap > 0) s -= gap_start + @as(i32, @intCast(gap - 1)) * gap_extend;
            gap = 0;
            prev = i;
            qi += 1;
            if (marks) |m| m[i] = true;
        } else if (prev != null) {
            gap += 1;
        }
    }
    return s;
}

fn bonus(text: []const u8, i: usize) i32 {
    if (i == 0) return after_slash;
    const p = text[i - 1];
    if (p == '/') return after_slash;
    if (p == '_' or p == '-' or p == '.' or p == ' ') return after_separator;
    if (std.ascii.isLower(p) and std.ascii.isUpper(text[i])) return camel;
    return 0;
}

const testing = std.testing;

test "matches" {
    try testing.expect(score("abc", "a/b/c", null) != null);
    try testing.expect(score("abc", "acb", null) == null);
    try testing.expect(score("ABC", "abc", null) == null);
    try testing.expect(score("abc", "ABC", null) != null);
    try testing.expect(score("ed main", "src/main.zig src/editor.zig", null) != null);
    try testing.expect(score("ed nope", "src/editor.zig", null) == null);
    try testing.expect(score("", "anything", null) != null);
}

test "ranking" {
    // Word starts beat matches inside words.
    try testing.expect(score("ed", "src/editor.zig", null).? > score("ed", "src/fixed.zig", null).?);
    // Consecutive beats scattered.
    try testing.expect(score("view", "src/render/view.zig", null).? > score("view", "src/vim/i_e_w.zig", null).?);
    try testing.expect(score("pt", "src/buffer/piece_table.zig", null).? > score("pt", "src/opt.zig", null).?);
}

test "marks" {
    var marks: [14]bool = @splat(false);
    _ = score("edz", "src/editor.zig", &marks);
    const want = [_]bool{ false, false, false, false, true, true, false, false, false, false, false, true, false, false };
    try testing.expectEqualSlices(bool, &want, &marks);
}
