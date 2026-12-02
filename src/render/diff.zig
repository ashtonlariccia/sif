const std = @import("std");
const grid_mod = @import("grid.zig");
const Grid = grid_mod.Grid;
const Cell = grid_mod.Cell;
const Style = grid_mod.Style;
const Color = grid_mod.Color;

/// Writes the escape sequences that turn `prev` into `next` on screen.
/// With `full`, `prev` is ignored and the whole screen is redrawn.
/// Writes nothing when no cell changed. Leaves the pen reset.
pub fn diff(out: *std.Io.Writer, prev: *const Grid, next: *const Grid, full: bool) !void {
    std.debug.assert(full or (prev.width == next.width and prev.height == next.height));
    if (full) try out.writeAll("\x1b[0m\x1b[2J");
    var wrote = false;
    var pen: ?Style = null;
    // Where the terminal cursor is, or null when unknown (start of frame,
    // or after writing the last column, where terminals differ).
    var cursor: ?struct { x: u16, y: u16 } = null;

    for (0..next.height) |yi| {
        const y: u16 = @intCast(yi);
        for (0..next.width) |xi| {
            const x: u16 = @intCast(xi);
            const cell = next.at(x, y).*;
            if (cell.wide_tail) continue;
            if (!full and same(prev, prev.at(x, y).*, next, cell)) continue;

            if (cursor == null or cursor.?.x != x or cursor.?.y != y) {
                try out.print("\x1b[{d};{d}H", .{ y + 1, x + 1 });
            }
            if (pen == null or !std.meta.eql(pen.?, cell.style)) {
                try writeStyle(out, cell.style);
                pen = cell.style;
            }
            try out.writeAll(next.bytes(cell));
            wrote = true;
            const w: u16 = if (x + 1 < next.width and next.at(x + 1, y).wide_tail) 2 else 1;
            cursor = if (x + w < next.width) .{ .x = x + w, .y = y } else null;
        }
    }
    if (wrote) try out.writeAll("\x1b[0m");
}

fn same(pg: *const Grid, p: Cell, ng: *const Grid, n: Cell) bool {
    return p.wide_tail == n.wide_tail and
        std.meta.eql(p.style, n.style) and
        std.mem.eql(u8, pg.bytes(p), ng.bytes(n));
}

fn writeStyle(out: *std.Io.Writer, style: Style) !void {
    try out.writeAll("\x1b[0");
    const a = style.attrs;
    if (a.bold) try out.writeAll(";1");
    if (a.dim) try out.writeAll(";2");
    if (a.italic) try out.writeAll(";3");
    if (a.curl) {
        try out.writeAll(";4:3");
    } else if (a.underline) try out.writeAll(";4");
    if (a.reverse) try out.writeAll(";7");
    try writeColor(out, 38, style.fg);
    try writeColor(out, 48, style.bg);
    try writeColor(out, 58, style.ul);
    try out.writeAll("m");
}

fn writeColor(out: *std.Io.Writer, kind: u8, color: Color) !void {
    switch (color) {
        .default => {},
        .rgb => |c| try out.print(";{d};2;{d};{d};{d}", .{ kind, c >> 16, (c >> 8) & 0xff, c & 0xff }),
    }
}

const testing = std.testing;

fn render(prev: *const Grid, next: *const Grid, full: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try diff(&out.writer, prev, next, full);
    return out.toOwnedSlice();
}

test "no change writes nothing" {
    var a = try Grid.init(testing.allocator, 3, 2);
    defer a.deinit();
    var b = try Grid.init(testing.allocator, 3, 2);
    defer b.deinit();
    _ = try a.print(0, 0, 3, "ab", .{});
    _ = try b.print(0, 0, 3, "ab", .{});
    const s = try render(&a, &b, false);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("", s);
}

test "only changed cells, adjacent cells share one move" {
    var a = try Grid.init(testing.allocator, 5, 2);
    defer a.deinit();
    var b = try Grid.init(testing.allocator, 5, 2);
    defer b.deinit();
    _ = try b.print(1, 0, 5, "a界b", .{});
    _ = try b.print(3, 1, 5, "€", .{ .fg = .{ .rgb = 0xff8000 }, .attrs = .{ .bold = true } });
    const s = try render(&a, &b, false);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings(
        "\x1b[1;2H\x1b[0ma界b" ++
            "\x1b[2;4H\x1b[0;1;38;2;255;128;0m€" ++
            "\x1b[0m",
        s,
    );
}

test "full redraw writes every cell" {
    var a = try Grid.init(testing.allocator, 1, 1);
    defer a.deinit();
    var b = try Grid.init(testing.allocator, 2, 1);
    defer b.deinit();
    _ = try b.print(0, 0, 2, "x", .{ .bg = .{ .rgb = 0x000001 } });
    const s = try render(&a, &b, true);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings(
        "\x1b[0m\x1b[2J" ++
            "\x1b[1;1H\x1b[0;48;2;0;0;1mx\x1b[0m " ++
            "\x1b[0m",
        s,
    );
}

test "curly underlines with their own color" {
    var a = try Grid.init(testing.allocator, 1, 1);
    defer a.deinit();
    var b = try Grid.init(testing.allocator, 1, 1);
    defer b.deinit();
    _ = try b.print(0, 0, 1, "x", .{ .ul = .{ .rgb = 0xff0000 }, .attrs = .{ .underline = true, .curl = true } });
    const s = try render(&a, &b, false);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("\x1b[1;1H\x1b[0;4:3;58;2;255;0;0mx\x1b[0m", s);
}
