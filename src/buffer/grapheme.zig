//! Grapheme clusters (UAX #29) and their width in terminal columns.

const std = @import("std");
const Props = @import("unicode_props.zig").Props;
const tables = @import("unicode_tables.zig");

pub fn props(c: u21) Props {
    var lo: usize = 0;
    var hi: usize = tables.starts.len;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (tables.starts[mid] <= c) lo = mid else hi = mid;
    }
    return @bitCast(tables.props[lo]);
}

/// Decides cluster boundaries one codepoint at a time.
pub const Segmenter = struct {
    prev: Props,
    /// `prev` is a regional indicator with an odd number of them in a row.
    ri_odd: bool,
    emoji: enum { none, pict, zwj },
    incb: enum { none, consonant, linked },

    pub fn init(first: Props) Segmenter {
        var s: Segmenter = .{ .prev = .{}, .ri_odd = false, .emoji = .none, .incb = .none };
        s.advance(first);
        return s;
    }

    /// Reports whether a cluster boundary falls before `next`, then moves past it.
    pub fn boundary(s: *Segmenter, np: Props) bool {
        const result = s.breaks(np);
        s.advance(np);
        return result;
    }

    fn breaks(s: *const Segmenter, np: Props) bool {
        const p = s.prev.gcb;
        const n = np.gcb;
        if (p == .cr and n == .lf) return false; // GB3
        if (p == .control or p == .cr or p == .lf) return true; // GB4
        if (n == .control or n == .cr or n == .lf) return true; // GB5
        if (p == .l and (n == .l or n == .v or n == .lv or n == .lvt)) return false; // GB6
        if ((p == .lv or p == .v) and (n == .v or n == .t)) return false; // GB7
        if ((p == .lvt or p == .t) and n == .t) return false; // GB8
        if (n == .extend or n == .zwj or n == .spacing_mark) return false; // GB9, GB9a
        if (p == .prepend) return false; // GB9b
        if (np.incb == .consonant and s.incb == .linked) return false; // GB9c
        if (s.emoji == .zwj and np.ext_pict) return false; // GB11
        if (p == .regional_indicator and n == .regional_indicator and s.ri_odd) return false; // GB12, GB13
        return true;
    }

    fn advance(s: *Segmenter, np: Props) void {
        s.ri_odd = np.gcb == .regional_indicator and !(s.prev.gcb == .regional_indicator and s.ri_odd);
        s.emoji = if (np.ext_pict)
            .pict
        else if (s.emoji == .pict and np.gcb == .extend)
            .pict
        else if (s.emoji == .pict and np.gcb == .zwj)
            .zwj
        else
            .none;
        s.incb = switch (np.incb) {
            .consonant => .consonant,
            .linker => if (s.incb != .none) .linked else .none,
            .extend => s.incb,
            .none => .none,
        };
        s.prev = np;
    }
};

/// Decodes one codepoint. Invalid UTF-8 decodes as a single byte with `cp == null`.
pub fn decode(bytes: []const u8) struct { cp: ?u21, len: u3 } {
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .{ .cp = null, .len = 1 };
    if (bytes.len < n) return .{ .cp = null, .len = 1 };
    const cp = std.unicode.utf8Decode(bytes[0..n]) catch return .{ .cp = null, .len = 1 };
    return .{ .cp = cp, .len = n };
}

/// Byte length of the cluster starting at `bytes[i]`.
pub fn next(bytes: []const u8, i: usize) usize {
    std.debug.assert(i < bytes.len);
    // ASCII other than CR followed by ASCII is always a boundary.
    if (bytes[i] < 0x80 and bytes[i] != '\r' and (i + 1 == bytes.len or bytes[i + 1] < 0x80)) return 1;
    const first = decode(bytes[i..]);
    var end = i + first.len;
    const first_cp = first.cp orelse return 1;
    var seg: Segmenter = .init(props(first_cp));
    while (end < bytes.len) {
        const d = decode(bytes[end..]);
        const cp = d.cp orelse break;
        if (seg.boundary(props(cp))) break;
        end += d.len;
    }
    return end - i;
}

/// Start of the cluster that ends at `i`. `bytes` must start on a cluster
/// boundary (a line start).
pub fn prev(bytes: []const u8, i: usize) usize {
    std.debug.assert(i > 0);
    var pos: usize = 0;
    while (true) {
        const end = pos + next(bytes, pos);
        if (end >= i) return pos;
        pos = end;
    }
}

pub const Display = union(enum) {
    /// Drawn as itself, taking this many columns.
    text: u2,
    tab,
    /// A C0 control or DEL, drawn as ^X.
    caret: u8,
    /// Invalid UTF-8, a C1 control, or a cluster with no visible width.
    replacement,
};

/// How a cluster is drawn.
pub fn display(cluster: []const u8) Display {
    const b = cluster[0];
    if (b == '\t') return .tab;
    if (b < 0x20) return .{ .caret = b + '@' };
    if (b == 0x7f) return .{ .caret = '?' };
    if (b < 0x80) return .{ .text = 1 };
    const first = decode(cluster);
    const cp = first.cp orelse return .replacement;
    if (cp < 0xa0) return .replacement;
    const p = props(cp);
    if (p.width == 0) return .replacement;
    // An emoji with a text default becomes wide with VS16.
    if (p.ext_pict and std.mem.indexOf(u8, cluster[first.len..], "\u{fe0f}") != null) return .{ .text = 2 };
    return .{ .text = p.width };
}

/// Columns taken by `cluster` when it starts at display column `col`.
pub fn width(cluster: []const u8, col: usize, tab_width: usize) usize {
    return switch (display(cluster)) {
        .text => |w| w,
        .tab => tab_width - col % tab_width,
        .caret => 2,
        .replacement => 1,
    };
}

const testing = std.testing;
const test_data = @import("grapheme_test_data.zig");

test "UAX #29 conformance" {
    var buf: [256]u8 = undefined;
    for (test_data.cases) |case| {
        var len: usize = 0;
        var expected: [32]usize = undefined;
        for (case, 0..) |cluster, k| {
            for (cluster) |cp| len += try std.unicode.utf8Encode(cp, buf[len..]);
            expected[k] = len;
        }
        const text = buf[0..len];
        var pos: usize = 0;
        var k: usize = 0;
        while (pos < text.len) : (k += 1) {
            const n = next(text, pos);
            pos += n;
            try testing.expectEqual(expected[k], pos);
        }
        try testing.expectEqual(case.len, k);
    }
}

test "prev walks back one cluster" {
    const s = "ae\u{301}🇫🇷x";
    try testing.expectEqual(@as(usize, 4), prev(s, 12));
    try testing.expectEqual(@as(usize, 1), prev(s, 4));
    try testing.expectEqual(@as(usize, 0), prev(s, 1));
    try testing.expectEqual(@as(usize, 12), prev(s, 13));
}

test "display width" {
    try testing.expectEqual(@as(usize, 1), width("a", 0, 4));
    try testing.expectEqual(@as(usize, 2), width("界", 0, 4));
    try testing.expectEqual(@as(usize, 1), width("e\u{301}", 0, 4));
    try testing.expectEqual(@as(usize, 2), width("😀", 0, 4));
    try testing.expectEqual(@as(usize, 2), width("❤\u{fe0f}", 0, 4));
    try testing.expectEqual(@as(usize, 1), width("❤", 0, 4));
    try testing.expectEqual(@as(usize, 2), width("👨\u{200d}👩\u{200d}👧", 0, 4));
    try testing.expectEqual(@as(usize, 3), width("\t", 1, 4));
    try testing.expectEqual(@as(usize, 4), width("\t", 4, 4));
    try testing.expectEqual(@as(usize, 2), width("\x01", 0, 4));
    try testing.expectEqual(Display{ .caret = 'A' }, display("\x01"));
    try testing.expectEqual(Display.replacement, display("\xff"));
    try testing.expectEqual(Display.replacement, display("\u{200b}"));
}

/// Display column where byte `i` of `line` starts.
pub fn columnOf(line: []const u8, i: usize, tab_width: usize) usize {
    var pos: usize = 0;
    var col: usize = 0;
    while (pos < i and pos < line.len) {
        const n = next(line, pos);
        col += width(line[pos..][0..n], col, tab_width);
        pos += n;
    }
    return col;
}

/// Start of the cluster covering display column `col`, or `line.len` when
/// `col` is past the end.
pub fn byteAtColumn(line: []const u8, col: usize, tab_width: usize) usize {
    var pos: usize = 0;
    var c: usize = 0;
    while (pos < line.len) {
        const n = next(line, pos);
        c += width(line[pos..][0..n], c, tab_width);
        if (c > col) return pos;
        pos += n;
    }
    return line.len;
}

test "columns" {
    const line = "a\t界b";
    try testing.expectEqual(@as(usize, 0), columnOf(line, 0, 4));
    try testing.expectEqual(@as(usize, 4), columnOf(line, 2, 4));
    try testing.expectEqual(@as(usize, 6), columnOf(line, 5, 4));
    try testing.expectEqual(@as(usize, 1), byteAtColumn(line, 2, 4));
    try testing.expectEqual(@as(usize, 2), byteAtColumn(line, 5, 4));
    try testing.expectEqual(@as(usize, 5), byteAtColumn(line, 6, 4));
    try testing.expectEqual(@as(usize, 6), byteAtColumn(line, 99, 4));
}
