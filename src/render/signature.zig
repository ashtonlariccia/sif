//! Draws the signature of the call being typed on one row over the
//! cursor's (under it on the first row), the active parameter highlighted.

const std = @import("std");
const Editor = @import("../editor.zig").Editor;
const Grid = @import("grid.zig").Grid;
const grapheme = @import("../buffer/grapheme.zig");
const patch = @import("../config/theme.zig").patch;

/// `cur_x, cur_y` is the cursor's cell.
pub fn draw(ed: *Editor, g: *Grid, cur_x: u16, cur_y: u16) !void {
    const s = ed.signature orelse return;
    const ui = &ed.config.theme.ui;
    const label = s.label[0 .. std.mem.indexOfScalar(u8, s.label, '\n') orelse s.label.len];
    // A space on each side.
    const w: u16 = @intCast(@min(grapheme.columnOf(label, label.len, 1) + 2, g.width));
    const x0 = @min(cur_x, g.width - w);
    const y = if (cur_y > 0) cur_y - 1 else cur_y + 1;
    const style = patch(patch(ui.background, ui.text), ui.popup);
    g.fill(x0, x0 + w, y, style);
    const limit = x0 + w - 1;
    const a = s.active orelse .{ label.len, label.len };
    const from = @min(a[0], label.len);
    const to = @min(a[1], label.len);
    var x = try g.print(x0 + 1, y, limit, label[0..from], style);
    x = try g.print(x, y, limit, label[from..to], patch(style, ui.selection));
    _ = try g.print(x, y, limit, label[to..], style);
}
