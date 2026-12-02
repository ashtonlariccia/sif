//! Draws the completion menu under the word it completes, or over it when
//! there is more room there: each item's label, then its detail dimmed.

const std = @import("std");
const Editor = @import("../editor.zig").Editor;
const Grid = @import("grid.zig").Grid;
const grapheme = @import("../buffer/grapheme.zig");
const patch = @import("../config/theme.zig").patch;

const max_rows = 10;
const max_width = 60;

/// `x` is the column where the word starts, `cur_y` the cursor's row; the
/// text area is `text_h` rows.
pub fn draw(ed: *Editor, g: *Grid, x: u16, cur_y: u16, text_h: u16) !void {
    const m = &(ed.menu orelse return);
    const ui = &ed.config.theme.ui;
    const below = text_h - cur_y - 1;
    const above = cur_y;
    const want: u16 = @intCast(@min(m.shown.items.len, max_rows));
    const y0, const h = if (want <= below or below >= above)
        .{ cur_y + 1, @min(want, below) }
    else
        .{ cur_y - @min(want, above), @min(want, above) };
    if (h == 0) return;
    // Keep the selected item in view.
    const first = if (m.selected) |s| (if (s >= h) s + 1 - h else 0) else 0;
    const rows = m.shown.items[first..][0..h];

    var w: usize = 0;
    for (rows) |i| {
        const it = m.items[i];
        w = @max(w, width(it.label) + (if (it.detail.len > 0) width(it.detail) + 1 else 0));
    }
    // A space on each side.
    const box_w: u16 = @intCast(@min(w + 2, max_width, g.width));
    const x0 = @min(x -| 1, g.width - box_w);
    const base = patch(patch(ui.background, ui.text), ui.menu);
    for (rows, 0..) |i, row| {
        const it = m.items[i];
        const y = y0 + @as(u16, @intCast(row));
        const style = if (m.selected != null and first + row == m.selected.?) patch(base, ui.menu_selected) else base;
        g.fill(x0, x0 + box_w, y, style);
        const end = try g.print(x0 + 1, y, x0 + box_w - 1, it.label, style);
        if (it.detail.len > 0) _ = try g.print(end + 1, y, x0 + box_w - 1, firstLine(it.detail), patch(style, ui.text_inactive));
    }
}

fn width(text: []const u8) usize {
    return grapheme.columnOf(text, text.len, 1);
}

fn firstLine(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
}
