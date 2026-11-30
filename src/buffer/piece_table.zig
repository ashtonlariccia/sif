const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Piece = struct {
    source: enum { original, add },
    start: usize,
    len: usize,
};

/// Text as a list of pieces over two stores: the original file contents
/// (not owned) and an append-only add buffer.
pub const PieceTable = struct {
    original: []const u8,
    add: std.ArrayList(u8) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    len: usize,

    pub fn init(gpa: Allocator, original: []const u8) !PieceTable {
        var pt: PieceTable = .{ .original = original, .len = original.len };
        if (original.len > 0) try pt.pieces.append(gpa, .{ .source = .original, .start = 0, .len = original.len });
        return pt;
    }

    pub fn deinit(pt: *PieceTable, gpa: Allocator) void {
        pt.add.deinit(gpa);
        pt.pieces.deinit(gpa);
    }

    pub fn bytes(pt: *const PieceTable, p: Piece) []const u8 {
        const store = switch (p.source) {
            .original => pt.original,
            .add => pt.add.items,
        };
        return store[p.start..][0..p.len];
    }

    /// Index of the piece containing `pos` and `pos`'s offset into it.
    /// `pos == len` gives the end of the last piece.
    fn find(pt: *const PieceTable, pos: usize) struct { index: usize, off: usize } {
        var start: usize = 0;
        for (pt.pieces.items, 0..) |p, i| {
            if (pos < start + p.len) return .{ .index = i, .off = pos - start };
            start += p.len;
        }
        return .{ .index = pt.pieces.items.len, .off = 0 };
    }

    pub fn insert(pt: *PieceTable, gpa: Allocator, pos: usize, text: []const u8) !void {
        std.debug.assert(pos <= pt.len);
        if (text.len == 0) return;
        const add_start = pt.add.items.len;
        try pt.add.appendSlice(gpa, text);
        pt.len += text.len;

        const at = pt.find(pos);
        // Typing extends the piece that ends right where the last typed text ended.
        if (at.off == 0 and at.index > 0) {
            const before = &pt.pieces.items[at.index - 1];
            if (before.source == .add and before.start + before.len == add_start) {
                before.len += text.len;
                return;
            }
        }
        const new: Piece = .{ .source = .add, .start = add_start, .len = text.len };
        if (at.off == 0) {
            try pt.pieces.insert(gpa, at.index, new);
        } else {
            const p = pt.pieces.items[at.index];
            const left: Piece = .{ .source = p.source, .start = p.start, .len = at.off };
            const right: Piece = .{ .source = p.source, .start = p.start + at.off, .len = p.len - at.off };
            try pt.pieces.replaceRange(gpa, at.index, 1, &.{ left, new, right });
        }
    }

    pub fn delete(pt: *PieceTable, gpa: Allocator, start: usize, end: usize) !void {
        std.debug.assert(start <= end and end <= pt.len);
        if (start == end) return;
        const a = pt.find(start);
        const b = pt.find(end);
        var keep: [2]Piece = undefined;
        var n: usize = 0;
        if (a.off > 0) {
            const p = pt.pieces.items[a.index];
            keep[n] = .{ .source = p.source, .start = p.start, .len = a.off };
            n += 1;
        }
        var last = b.index;
        if (b.off > 0) {
            const p = pt.pieces.items[b.index];
            keep[n] = .{ .source = p.source, .start = p.start + b.off, .len = p.len - b.off };
            n += 1;
            last += 1;
        }
        try pt.pieces.replaceRange(gpa, a.index, last - a.index, keep[0..n]);
        pt.len -= end - start;
    }

    /// Bytes `start..end`. Returns a slice of a store when the range lies in
    /// one piece, otherwise copies into `scratch`.
    pub fn slice(pt: *const PieceTable, gpa: Allocator, start: usize, end: usize, scratch: *std.ArrayList(u8)) ![]const u8 {
        std.debug.assert(start <= end and end <= pt.len);
        if (start == end) return "";
        const a = pt.find(start);
        const first = pt.bytes(pt.pieces.items[a.index])[a.off..];
        if (first.len >= end - start) return first[0 .. end - start];
        scratch.clearRetainingCapacity();
        try scratch.ensureTotalCapacity(gpa, end - start);
        scratch.appendSliceAssumeCapacity(first);
        for (pt.pieces.items[a.index + 1 ..]) |p| {
            const b = pt.bytes(p);
            const want = end - start - scratch.items.len;
            scratch.appendSliceAssumeCapacity(b[0..@min(b.len, want)]);
            if (b.len >= want) break;
        }
        return scratch.items;
    }

    pub fn byteAt(pt: *const PieceTable, pos: usize) u8 {
        const at = pt.find(pos);
        return pt.bytes(pt.pieces.items[at.index])[at.off];
    }

    /// Writes the whole text in order, one piece at a time.
    pub fn write(pt: *const PieceTable, out: *std.Io.Writer) !void {
        for (pt.pieces.items) |p| try out.writeAll(pt.bytes(p));
    }
};

const testing = std.testing;

fn expectText(pt: *const PieceTable, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pt.write(&out.writer);
    try testing.expectEqualStrings(expected, out.written());
    try testing.expectEqual(expected.len, pt.len);
}

test "insert and delete" {
    const gpa = testing.allocator;
    var pt = try PieceTable.init(gpa, "hello world");
    defer pt.deinit(gpa);
    try pt.insert(gpa, 5, ",");
    try expectText(&pt, "hello, world");
    try pt.insert(gpa, 0, ">");
    try pt.insert(gpa, 1, " ");
    try expectText(&pt, "> hello, world");
    try pt.insert(gpa, pt.len, "!");
    try expectText(&pt, "> hello, world!");
    try pt.delete(gpa, 3, 9);
    try expectText(&pt, "> hworld!");
    try pt.delete(gpa, 0, pt.len);
    try expectText(&pt, "");
    try pt.insert(gpa, 0, "x");
    try expectText(&pt, "x");
}

test "typing coalesces into one piece" {
    const gpa = testing.allocator;
    var pt = try PieceTable.init(gpa, "ab");
    defer pt.deinit(gpa);
    try pt.insert(gpa, 1, "x");
    try pt.insert(gpa, 2, "y");
    try pt.insert(gpa, 3, "z");
    try expectText(&pt, "axyzb");
    try testing.expectEqual(@as(usize, 3), pt.pieces.items.len);
}

test "slice across pieces" {
    const gpa = testing.allocator;
    var pt = try PieceTable.init(gpa, "abcdef");
    defer pt.deinit(gpa);
    try pt.insert(gpa, 3, "XY");
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);
    try testing.expectEqualStrings("bc", try pt.slice(gpa, 1, 3, &scratch));
    try testing.expectEqualStrings("cXYd", try pt.slice(gpa, 2, 6, &scratch));
    try testing.expectEqualStrings("", try pt.slice(gpa, 4, 4, &scratch));
    try testing.expectEqual(@as(u8, 'Y'), pt.byteAt(4));
}
