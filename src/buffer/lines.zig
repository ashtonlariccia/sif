const std = @import("std");
const Allocator = std.mem.Allocator;
const PieceTable = @import("piece_table.zig").PieceTable;

/// Byte offset where each line starts. Lines are separated by '\n'; the
/// text holds no final newline (Buffer keeps that as a flag), so there is
/// always one more line than there are newlines.
pub const Lines = struct {
    starts: std.ArrayList(usize),

    pub fn init(gpa: Allocator, text: []const u8) !Lines {
        var starts: std.ArrayList(usize) = .empty;
        errdefer starts.deinit(gpa);
        try starts.append(gpa, 0);
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, text, i, '\n')) |nl| {
            try starts.append(gpa, nl + 1);
            i = nl + 1;
        }
        return .{ .starts = starts };
    }

    pub fn deinit(l: *Lines, gpa: Allocator) void {
        l.starts.deinit(gpa);
    }

    /// Rebuilds the index from scratch, one piece at a time.
    pub fn rebuild(l: *Lines, gpa: Allocator, table: *const PieceTable) !void {
        l.starts.clearRetainingCapacity();
        try l.starts.append(gpa, 0);
        var offset: usize = 0;
        for (table.pieces.items) |p| {
            const text = table.bytes(p);
            var i: usize = 0;
            while (std.mem.indexOfScalarPos(u8, text, i, '\n')) |nl| {
                try l.starts.append(gpa, offset + nl + 1);
                i = nl + 1;
            }
            offset += text.len;
        }
    }

    pub fn count(l: *const Lines) usize {
        return l.starts.items.len;
    }

    /// The line containing byte `pos`.
    pub fn lineOf(l: *const Lines, pos: usize) usize {
        // Last start that is <= pos.
        return std.sort.upperBound(usize, l.starts.items, pos, order) - 1;
    }

    fn order(a: usize, b: usize) std.math.Order {
        return std.math.order(a, b);
    }

    pub fn inserted(l: *Lines, gpa: Allocator, pos: usize, text: []const u8) !void {
        const line = l.lineOf(pos);
        for (l.starts.items[line + 1 ..]) |*s| s.* += text.len;
        var new: std.ArrayList(usize) = .empty;
        defer new.deinit(gpa);
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, text, i, '\n')) |nl| {
            try new.append(gpa, pos + nl + 1);
            i = nl + 1;
        }
        try l.starts.insertSlice(gpa, line + 1, new.items);
    }

    pub fn deleted(l: *Lines, start: usize, end: usize) void {
        const first = std.sort.upperBound(usize, l.starts.items, start, order);
        const last = std.sort.upperBound(usize, l.starts.items, end, order);
        l.starts.replaceRangeAssumeCapacity(first, last - first, &.{});
        for (l.starts.items[first..]) |*s| s.* -= end - start;
    }
};

const testing = std.testing;

fn expectStarts(l: *const Lines, expected: []const usize) !void {
    try testing.expectEqualSlices(usize, expected, l.starts.items);
}

test "index and lookup" {
    var l = try Lines.init(testing.allocator, "ab\n\ncd");
    defer l.deinit(testing.allocator);
    try expectStarts(&l, &.{ 0, 3, 4 });
    try testing.expectEqual(@as(usize, 0), l.lineOf(2));
    try testing.expectEqual(@as(usize, 1), l.lineOf(3));
    try testing.expectEqual(@as(usize, 2), l.lineOf(6));
}

test "insert and delete keep the index in sync" {
    const gpa = testing.allocator;
    var l = try Lines.init(gpa, "ab\ncd");
    defer l.deinit(gpa);
    try l.inserted(gpa, 1, "x\ny\n"); // "ax\ny\nb\ncd"
    try expectStarts(&l, &.{ 0, 3, 5, 7 });
    l.deleted(2, 5); // "axb\ncd"
    try expectStarts(&l, &.{ 0, 4 });
    l.deleted(0, 6);
    try expectStarts(&l, &.{0});
    try l.inserted(gpa, 0, "\n");
    try expectStarts(&l, &.{ 0, 1 });
}
