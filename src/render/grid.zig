const std = @import("std");
const Allocator = std.mem.Allocator;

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
    _: u3 = 0,
};

pub const Style = struct {
    fg: Color = .default,
    bg: Color = .default,
    attrs: Attrs = .{},
};

// One codepoint per cell until the grapheme and width helpers land in M2.
pub const Cell = struct {
    ch: u21 = ' ',
    style: Style = .{},
};

pub const Grid = struct {
    width: u16,
    height: u16,
    cells: []Cell,

    pub fn init(gpa: Allocator, width: u16, height: u16) !Grid {
        const cells = try gpa.alloc(Cell, @as(usize, width) * height);
        @memset(cells, .{});
        return .{ .width = width, .height = height, .cells = cells };
    }

    pub fn deinit(grid: *Grid, gpa: Allocator) void {
        gpa.free(grid.cells);
    }

    /// Resizes and clears the grid.
    pub fn resize(grid: *Grid, gpa: Allocator, width: u16, height: u16) !void {
        grid.cells = try gpa.realloc(grid.cells, @as(usize, width) * height);
        grid.width = width;
        grid.height = height;
        grid.clear();
    }

    pub fn clear(grid: *Grid) void {
        @memset(grid.cells, .{});
    }

    pub fn at(grid: *const Grid, x: u16, y: u16) *Cell {
        return &grid.cells[@as(usize, y) * grid.width + x];
    }

    /// Writes valid UTF-8 text starting at (x, y), clipped at the right edge.
    pub fn print(grid: *Grid, x: u16, y: u16, text: []const u8, style: Style) void {
        if (y >= grid.height) return;
        var col = x;
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        while (col < grid.width) : (col += 1) {
            const ch = it.nextCodepoint() orelse break;
            grid.at(col, y).* = .{ .ch = ch, .style = style };
        }
    }
};

const testing = std.testing;

test "print clips at the right edge" {
    var g = try Grid.init(testing.allocator, 4, 2);
    defer g.deinit(testing.allocator);
    g.print(2, 1, "héllo", .{});
    try testing.expectEqual(@as(u21, 'h'), g.at(2, 1).ch);
    try testing.expectEqual(@as(u21, 'é'), g.at(3, 1).ch);
    try testing.expectEqual(@as(u21, ' '), g.at(1, 1).ch);
    g.print(0, 2, "x", .{});
}

test "resize clears" {
    var g = try Grid.init(testing.allocator, 2, 2);
    defer g.deinit(testing.allocator);
    g.print(0, 0, "ab", .{});
    try g.resize(testing.allocator, 3, 1);
    try testing.expectEqual(@as(usize, 3), g.cells.len);
    for (g.cells) |c| try testing.expectEqual(@as(u21, ' '), c.ch);
}
