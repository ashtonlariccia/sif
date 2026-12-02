//! Draws `K`'s hover text in a box under the cursor, or over it when there
//! is more room there.

const std = @import("std");
const Editor = @import("../editor.zig").Editor;
const Grid = @import("grid.zig").Grid;
const grapheme = @import("../buffer/grapheme.zig");
const patch = @import("../config/theme.zig").patch;
const box = @import("picker.zig").box;

/// The widest the text gets before it wraps.
const max_width = 80;

/// `cur_x, cur_y` is the cursor's cell; the text area is `text_h` rows.
pub fn draw(ed: *Editor, g: *Grid, cur_x: u16, cur_y: u16, text_h: u16, arena: std.mem.Allocator) !void {
    const text = ed.hover orelse return;
    const ui = &ed.config.theme.ui;
    const inner_w: u16 = @min(max_width, g.width -| 2);
    if (inner_w < 10) return;
    var rows: std.ArrayList([]const u8) = .empty;
    var widest: u16 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var start: usize = 0;
        var col: u16 = 0;
        var i: usize = 0;
        while (i < line.len) {
            const n = grapheme.next(line, i);
            const w: u16 = switch (grapheme.display(line[i..][0..n])) {
                .text => |w| @intCast(w),
                // Drawn as one replacement character.
                else => 1,
            };
            if (col + w > inner_w) {
                try rows.append(arena, line[start..i]);
                start = i;
                col = 0;
            }
            col += w;
            widest = @max(widest, col);
            i += n;
        }
        try rows.append(arena, line[start..]);
    }

    const below = text_h - cur_y - 1;
    const above = cur_y;
    const want: u16 = @intCast(@min(rows.items.len + 2, text_h));
    const y0, const h = if (want <= below or below >= above)
        .{ cur_y + 1, @min(want, below) }
    else
        .{ cur_y - @min(want, above), @min(want, above) };
    if (h < 3) return;
    const w = widest + 2;
    const x0 = @min(cur_x, g.width - w);
    const style = patch(patch(ui.background, ui.text), ui.popup);
    try box(g, x0, y0, w, h, patch(style, ui.window), style);
    for (rows.items[0 .. h - 2], 0..) |row, i| {
        _ = try g.print(x0 + 1, y0 + 1 + @as(u16, @intCast(i)), x0 + w - 1, row, style);
    }
}
