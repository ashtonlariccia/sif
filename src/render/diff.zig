const std = @import("std");
const grid_mod = @import("grid.zig");
const Grid = grid_mod.Grid;
const Style = grid_mod.Style;
const Color = grid_mod.Color;

const sync_begin = "\x1b[?2026h";
const sync_end = "\x1b[?2026l";

/// Writes the escape sequences that turn `prev` into `next` on screen.
/// With `full`, `prev` is ignored and the whole screen is redrawn.
/// Writes nothing when no cell changed.
pub fn diff(out: *std.Io.Writer, prev: *const Grid, next: *const Grid, full: bool) !void {
    std.debug.assert(full or (prev.width == next.width and prev.height == next.height));
    var started = false;
    var pen: ?Style = null;
    // Where the terminal cursor is, or null when unknown (start of frame,
    // or after writing the last column, where terminals differ).
    var cursor: ?struct { x: u16, y: u16 } = null;

    for (0..next.height) |yi| {
        const y: u16 = @intCast(yi);
        for (0..next.width) |xi| {
            const x: u16 = @intCast(xi);
            const cell = next.at(x, y);
            if (!full and std.meta.eql(cell.*, prev.at(x, y).*)) continue;

            if (!started) {
                try out.writeAll(sync_begin);
                if (full) try out.writeAll("\x1b[0m\x1b[2J");
                started = true;
            }
            if (cursor == null or cursor.?.x != x or cursor.?.y != y) {
                try out.print("\x1b[{d};{d}H", .{ y + 1, x + 1 });
            }
            if (pen == null or !std.meta.eql(pen.?, cell.style)) {
                try writeStyle(out, cell.style);
                pen = cell.style;
            }
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cell.ch, &buf) catch unreachable;
            try out.writeAll(buf[0..n]);
            cursor = if (x + 1 < next.width) .{ .x = x + 1, .y = y } else null;
        }
    }
    if (started) try out.writeAll("\x1b[0m" ++ sync_end);
}

fn writeStyle(out: *std.Io.Writer, style: Style) !void {
    try out.writeAll("\x1b[0");
    const a = style.attrs;
    if (a.bold) try out.writeAll(";1");
    if (a.dim) try out.writeAll(";2");
    if (a.italic) try out.writeAll(";3");
    if (a.underline) try out.writeAll(";4");
    if (a.reverse) try out.writeAll(";7");
    try writeColor(out, 38, style.fg);
    try writeColor(out, 48, style.bg);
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
    defer a.deinit(testing.allocator);
    var b = try Grid.init(testing.allocator, 3, 2);
    defer b.deinit(testing.allocator);
    const s = try render(&a, &b, false);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("", s);
}

test "only changed cells, adjacent cells share one move" {
    var a = try Grid.init(testing.allocator, 4, 2);
    defer a.deinit(testing.allocator);
    var b = try Grid.init(testing.allocator, 4, 2);
    defer b.deinit(testing.allocator);
    b.print(1, 0, "ab", .{});
    b.print(3, 1, "€", .{ .fg = .{ .rgb = 0xff8000 }, .attrs = .{ .bold = true } });
    const s = try render(&a, &b, false);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings(
        "\x1b[?2026h" ++
            "\x1b[1;2H\x1b[0mab" ++
            "\x1b[2;4H\x1b[0;1;38;2;255;128;0m€" ++
            "\x1b[0m\x1b[?2026l",
        s,
    );
}

test "full redraw writes every cell" {
    var a = try Grid.init(testing.allocator, 1, 1);
    defer a.deinit(testing.allocator);
    var b = try Grid.init(testing.allocator, 2, 1);
    defer b.deinit(testing.allocator);
    b.print(0, 0, "x", .{ .bg = .{ .rgb = 0x000001 } });
    const s = try render(&a, &b, true);
    defer testing.allocator.free(s);
    try testing.expectEqualStrings(
        "\x1b[?2026h\x1b[0m\x1b[2J" ++
            "\x1b[1;1H\x1b[0;48;2;0;0;1mx\x1b[0m " ++
            "\x1b[0m\x1b[?2026l",
        s,
    );
}
