const std = @import("std");
const Allocator = std.mem.Allocator;
const grapheme = @import("../buffer/grapheme.zig");

pub const Color = union(enum) {
    default,
    rgb: u24,
};

pub const Attrs = packed struct(u8) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    reverse: bool = false,
    /// A curly underline in place of a straight one.
    curl: bool = false,
    _: u2 = 0,
};

pub const Style = struct {
    fg: Color = .default,
    bg: Color = .default,
    /// The underline's color; default is the text's.
    ul: Color = .default,
    attrs: Attrs = .{},
};

pub const Cell = struct {
    /// The cell's grapheme cluster, as `len` bytes at `off` in `Grid.text`.
    /// `len == 0` is a space.
    off: u32 = 0,
    len: u32 = 0,
    /// Right half of the wide cluster in the cell to the left.
    wide_tail: bool = false,
    style: Style = .{},
};

pub const Grid = struct {
    gpa: Allocator,
    width: u16,
    height: u16,
    cells: []Cell,
    /// Bytes of every cluster drawn this frame.
    text: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator, width: u16, height: u16) !Grid {
        const cells = try gpa.alloc(Cell, @as(usize, width) * height);
        @memset(cells, .{});
        return .{ .gpa = gpa, .width = width, .height = height, .cells = cells };
    }

    pub fn deinit(grid: *Grid) void {
        grid.gpa.free(grid.cells);
        grid.text.deinit(grid.gpa);
    }

    /// Resizes and clears the grid.
    pub fn resize(grid: *Grid, width: u16, height: u16) !void {
        grid.cells = try grid.gpa.realloc(grid.cells, @as(usize, width) * height);
        grid.width = width;
        grid.height = height;
        grid.clear();
    }

    pub fn clear(grid: *Grid) void {
        @memset(grid.cells, .{});
        grid.text.clearRetainingCapacity();
    }

    pub fn at(grid: *const Grid, x: u16, y: u16) *Cell {
        return &grid.cells[@as(usize, y) * grid.width + x];
    }

    pub fn bytes(grid: *const Grid, cell: Cell) []const u8 {
        return if (cell.len == 0) " " else grid.text.items[cell.off..][0..cell.len];
    }

    /// Draws one cluster. A wide cluster also takes the cell to its right,
    /// which must exist.
    pub fn set(grid: *Grid, x: u16, y: u16, cluster: []const u8, wide: bool, style: Style) !void {
        const off: u32 = @intCast(grid.text.items.len);
        try grid.text.appendSlice(grid.gpa, cluster);
        grid.at(x, y).* = .{ .off = off, .len = @intCast(cluster.len), .style = style };
        if (wide) grid.at(x + 1, y).* = .{ .wide_tail = true, .style = style };
    }

    pub fn fill(grid: *Grid, x0: u16, x1: u16, y: u16, style: Style) void {
        for (x0..x1) |x| grid.at(@intCast(x), y).* = .{ .style = style };
    }

    /// Draws UTF-8 `text` from column `x`, stopping at `limit`. Clusters that
    /// are not plain text are drawn as U+FFFD. Returns the column after the text.
    pub fn print(grid: *Grid, x: u16, y: u16, limit: u16, text: []const u8, style: Style) !u16 {
        var col = x;
        var i: usize = 0;
        while (i < text.len) {
            const n = grapheme.next(text, i);
            const cluster = text[i..][0..n];
            i += n;
            switch (grapheme.display(cluster)) {
                .text => |w| {
                    if (col + w > limit) break;
                    try grid.set(col, y, cluster, w == 2, style);
                    col += w;
                },
                else => {
                    if (col + 1 > limit) break;
                    try grid.set(col, y, "\u{fffd}", false, style);
                    col += 1;
                },
            }
        }
        return col;
    }
};

const testing = std.testing;

test "print clips and handles wide clusters" {
    var g = try Grid.init(testing.allocator, 5, 2);
    defer g.deinit();
    try testing.expectEqual(@as(u16, 5), try g.print(1, 1, 5, "a界\tbc", .{}));
    try testing.expectEqualStrings("a", g.bytes(g.at(1, 1).*));
    try testing.expectEqualStrings("界", g.bytes(g.at(2, 1).*));
    try testing.expect(g.at(3, 1).wide_tail);
    try testing.expectEqualStrings("\u{fffd}", g.bytes(g.at(4, 1).*));
    try testing.expectEqual(@as(u16, 1), try g.print(0, 0, 2, "x界", .{}));
    try testing.expectEqualStrings(" ", g.bytes(g.at(1, 0).*));
}

test "resize clears" {
    var g = try Grid.init(testing.allocator, 2, 2);
    defer g.deinit();
    _ = try g.print(0, 0, 2, "ab", .{});
    try g.resize(3, 1);
    try testing.expectEqual(@as(usize, 3), g.cells.len);
    for (g.cells) |c| try testing.expectEqual(@as(u32, 0), c.len);
    try testing.expectEqual(@as(usize, 0), g.text.items.len);
}
