//! Draws the editor into a grid: text with a line-number gutter, the
//! statusline, and the command/message line.

const std = @import("std");
const Editor = @import("../editor.zig").Editor;
const grid_mod = @import("grid.zig");
const Grid = grid_mod.Grid;
const Style = grid_mod.Style;
const Color = grid_mod.Color;
const grapheme = @import("../buffer/grapheme.zig");
const search = @import("../vim/search.zig");
const motions = @import("../vim/motions.zig");
const defaults = @import("../defaults.zig");
const theme = defaults.theme;
const tab_width = defaults.tab_width;

pub const Shape = enum { block, bar, underline };

pub const Cursor = struct { x: u16, y: u16, shape: Shape };

/// Draws the editor into `g`. `frame` holds this frame's temporary data.
pub fn draw(ed: *Editor, g: *Grid, frame: std.mem.Allocator) !Cursor {
    const b = &ed.buf;
    const count = b.lineCount();
    const gutter: u16 = @intCast(@max(3, std.math.log10_int(count) + 1) + 1);
    if (g.height < 3 or g.width <= gutter + 1) return .{ .x = 0, .y = 0, .shape = .block };
    const text_h = g.height - 2;
    const text_w = g.width - gutter;
    ed.view_height = text_h;
    const visual = ed.mode == .visual or (ed.prompt != null and ed.prompt.?.visual);
    const sel: ?Span = if (visual) blk: {
        const r = try ed.selection();
        break :blk .{ .start = r.start, .end = r.end };
    } else null;

    const cur_line = b.lineOf(ed.cursor.pos);
    const cur_text = try b.line(cur_line);
    const cur_byte = ed.cursor.pos - b.lineStart(cur_line);
    var cur_col = grapheme.columnOf(cur_text, cur_byte, tab_width);
    var cur_w: usize = 1;
    if (cur_byte < cur_text.len) {
        const n = grapheme.next(cur_text, cur_byte);
        cur_w = grapheme.width(cur_text[cur_byte..][0..n], cur_col, tab_width);
        // Like vim, the normal-mode cursor sits on the last column of a tab.
        if (ed.mode != .insert and ed.mode != .replace and cur_text[cur_byte] == '\t') {
            cur_col += cur_w - 1;
            cur_w = 1;
        }
    }

    if (ed.top > cur_line) ed.top = cur_line;
    if (cur_line >= ed.top + text_h) ed.top = cur_line + 1 - text_h;
    if (cur_col < ed.left) ed.left = cur_col;
    if (cur_col + cur_w > ed.left + text_w) ed.left = cur_col + cur_w - text_w;

    // The bracket matching the one under the cursor, if it is on screen.
    const on_char = ed.cursor.pos < b.lineEnd(cur_line);
    const bracket = if (on_char and ed.mode != .insert and ed.mode != .replace)
        motions.matchBracket(b, ed.cursor.pos, b.lineStart(@min(ed.top, count - 1)), b.lineEnd(@min(ed.top + text_h - 1, count - 1)))
    else
        null;

    // Indent of each visible line, in columns; null for blank lines.
    const rows = if (ed.top < count) @min(text_h, count - ed.top) else 0;
    const indents = try frame.alloc(?usize, rows);
    defer frame.free(indents);
    for (indents, 0..) |*indent, row| indent.* = indentOf(try b.line(ed.top + row));

    for (0..text_h) |row| {
        const n = ed.top + row;
        if (n >= count) break;
        const y: u16 = @intCast(row);
        // Relative numbers, with the absolute number on the cursor line.
        const num = if (n == cur_line) n + 1 else @max(n, cur_line) - @min(n, cur_line);
        var num_buf: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&num_buf, "{d}", .{num}) catch unreachable;
        const style: Style = .{ .fg = if (n == cur_line) theme.gutter_current else theme.gutter };
        _ = try g.print(gutter - 1 - @as(u16, @intCast(s.len)), y, gutter - 1, s, style);
        const bg = if (n == cur_line) theme.cursor_line else theme.background;
        try drawLine(g, try b.line(n), gutter, y, ed.left, text_w, bg, ed.highlightPattern(), b.lineStart(n), sel, bracket);
        try drawGuides(g, guideLevel(indents, row), gutter, y, ed.left, text_w);
    }

    try drawStatus(ed, g, text_h, cur_line, cur_col);

    const bottom = g.height - 1;
    if (ed.mode == .command or ed.mode == .search) {
        const prefix = if (ed.mode == .command) ":" else if (ed.prompt.?.backward) "?" else "/";
        _ = try g.print(0, bottom, g.width, prefix, .{});
        const end = try g.print(1, bottom, g.width, ed.cmdline.items, .{});
        return .{ .x = @min(end, g.width - 1), .y = bottom, .shape = .bar };
    }
    const msg_style: Style = .{ .fg = if (ed.message_is_error) theme.err else theme.text };
    _ = try g.print(0, bottom, g.width, ed.message.items, msg_style);

    return .{
        .x = gutter + @as(u16, @intCast(cur_col - ed.left)),
        .y = @intCast(cur_line - ed.top),
        .shape = switch (ed.mode) {
            .insert => .bar,
            .replace => .underline,
            else => .block,
        },
    };
}

/// Display columns of `text`'s leading white space, or null if the line is
/// blank.
fn indentOf(text: []const u8) ?usize {
    var cols: usize = 0;
    for (text) |c| switch (c) {
        ' ' => cols += 1,
        '\t' => cols += tab_width - cols % tab_width,
        else => return cols,
    };
    return null;
}

/// How deep the guides on visible row `row` go. A blank line carries the
/// guides of the shallower of the nearest non-blank lines above and below,
/// looking only at lines on screen.
fn guideLevel(indents: []const ?usize, row: usize) usize {
    if (indents[row]) |i| return i;
    var above: ?usize = null;
    var r = row;
    while (r > 0 and above == null) {
        r -= 1;
        above = indents[r];
    }
    var below: ?usize = null;
    for (indents[row + 1 ..]) |i| if (i) |v| {
        below = v;
        break;
    };
    if (above != null and below != null) return @min(above.?, below.?);
    return above orelse below orelse 0;
}

/// Indent guides: a line at every indent level inside `level` columns of
/// leading white space, skipping the first level (column 0). Cells keep
/// their background.
fn drawGuides(g: *Grid, level: usize, x0: u16, y: u16, left: usize, width: usize) !void {
    var col: usize = defaults.indent_width;
    while (col < level) : (col += defaults.indent_width) {
        if (col < left or col >= left + width) continue;
        const cell = g.at(@intCast(x0 + col - left), y);
        try g.set(@intCast(x0 + col - left), y, defaults.indent_guide, false, .{ .fg = theme.indent_guide, .bg = cell.style.bg });
    }
}

/// Byte offsets `start..end` in the buffer.
const Span = struct { start: usize, end: usize };

/// Draws one line of text, which starts at byte `line_start`. `bg` is the
/// line's background; matches of `pat` get the search background, the
/// visual selection `sel` the selection background, and the byte at
/// `bracket` is drawn bold and underlined.
fn drawLine(g: *Grid, text: []const u8, x0: u16, y: u16, left: usize, width: usize, bg: Color, pat: ?search.Pattern, line_start: usize, sel: ?Span, bracket: ?usize) !void {
    const right = left + width;
    g.fill(x0, x0 + @as(u16, @intCast(width)), y, .{ .bg = bg });
    var match: ?usize = if (pat) |p| search.nextInLine(text, 0, p) else null;
    var col: usize = 0;
    var i: usize = 0;
    while (i < text.len and col < right) {
        const n = grapheme.next(text, i);
        const cluster = text[i..][0..n];
        i += n;
        const w = grapheme.width(cluster, col, tab_width);
        defer col += w;
        const at = i - n;
        while (match) |m| {
            if (at < m + pat.?.text.len) break;
            match = search.nextInLine(text, m + pat.?.text.len, pat.?);
        }
        const in_match = if (match) |m| at >= m else false;
        const in_sel = if (sel) |s| line_start + at >= s.start and line_start + at < s.end else false;
        const style: Style = .{
            .bg = if (in_sel) theme.selection else if (in_match) theme.search else bg,
            .attrs = if (bracket == line_start + at) .{ .bold = true, .underline = true } else .{},
        };
        const special: Style = .{ .fg = theme.special, .bg = style.bg };
        if (col + w <= left) continue;
        const x: u16 = @intCast(x0 + @max(col, left) - left);
        // Clusters cut by an edge, and tabs, are drawn as spaces.
        const visible = @min(col + w, right) - @max(col, left);
        if (col < left or col + w > right) {
            g.fill(x, x + @as(u16, @intCast(visible)), y, style);
            continue;
        }
        switch (grapheme.display(cluster)) {
            .text => try g.set(x, y, cluster, w == 2, style),
            .tab => g.fill(x, x + @as(u16, @intCast(w)), y, style),
            .caret => |c| {
                try g.set(x, y, "^", false, special);
                try g.set(x + 1, y, &.{c}, false, special);
            },
            .replacement => try g.set(x, y, "\u{fffd}", false, special),
        }
    }
    // A selected line break shows as one selected cell after the text.
    if (sel) |s| {
        const nl = line_start + text.len;
        if (nl >= s.start and nl < s.end and col >= left and col < right) {
            g.fill(@intCast(x0 + col - left), @intCast(x0 + col - left + 1), y, .{ .bg = theme.selection });
        }
    }
}

fn drawStatus(ed: *Editor, g: *Grid, y: u16, cur_line: usize, cur_col: usize) !void {
    const bar: Style = .{ .fg = theme.status_fg, .bg = theme.status_bg };
    g.fill(0, g.width, y, bar);
    const mode: Style = .{
        .fg = theme.mode_fg,
        .bg = switch (ed.mode) {
            .insert => theme.mode_insert,
            .replace => theme.mode_replace,
            .visual => theme.mode_visual,
            else => theme.mode_normal,
        },
        .attrs = .{ .bold = true },
    };
    var pos_buf: [96]u8 = undefined;
    const pos = if (ed.searchCount()) |c|
        std.fmt.bufPrint(&pos_buf, " [{d}/{d}]  {d}:{d} ", .{ c.index, c.total, cur_line + 1, cur_col + 1 }) catch unreachable
    else
        std.fmt.bufPrint(&pos_buf, " {d}:{d} ", .{ cur_line + 1, cur_col + 1 }) catch unreachable;
    const pos_x = g.width -| @as(u16, @intCast(pos.len));

    const name = switch (ed.mode) {
        .insert => " INS ",
        .replace => " REP ",
        .visual => if (ed.visual_linewise) " VLN " else " VIS ",
        else => " NOR ",
    };
    var x = try g.print(0, y, pos_x, name, mode);
    x = try g.print(@min(x + 1, pos_x), y, pos_x, ed.buf.path orelse "[scratch]", bar);
    if (ed.buf.isModified()) _ = try g.print(x, y, pos_x, " [+]", bar);
    _ = try g.print(pos_x, y, g.width, pos, bar);
}

const testing = std.testing;
const Buffer = @import("../buffer/buffer.zig").Buffer;

fn rowText(g: *const Grid, y: u16, out: []u8) []const u8 {
    var len: usize = 0;
    for (0..g.width) |x| {
        const cell = g.at(@intCast(x), y).*;
        if (cell.wide_tail) continue;
        const s = g.bytes(cell);
        @memcpy(out[len..][0..s.len], s);
        len += s.len;
    }
    return std.mem.trimEnd(u8, out[0..len], " ");
}

test "draws gutter, text, statusline and scrolls to the cursor" {
    var ed: Editor = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .buf = try Buffer.initBytes(testing.allocator, "one\n\ttab\n界x\n\x01\nfive"),
    };
    defer ed.deinit();
    var g = try Grid.init(testing.allocator, 20, 5);
    defer g.deinit();
    var row: [64]u8 = undefined;

    var cur = try draw(&ed, &g, testing.allocator);
    try testing.expectEqualStrings("  1 one", rowText(&g, 0, &row));
    try testing.expectEqualStrings("  1     tab", rowText(&g, 1, &row));
    try testing.expectEqualStrings("  2 界x", rowText(&g, 2, &row));
    try testing.expectEqualStrings(" NOR  [scratch] 1:1", rowText(&g, 3, &row));
    try testing.expectEqual(Cursor{ .x = 4, .y = 0, .shape = .block }, cur);

    ed.cursor.pos = ed.buf.lineStart(4) + 2;
    g.clear();
    cur = try draw(&ed, &g, testing.allocator);
    try testing.expectEqual(@as(usize, 2), ed.top);
    try testing.expectEqualStrings("  2 界x", rowText(&g, 0, &row));
    try testing.expectEqualStrings("  1 ^A", rowText(&g, 1, &row));
    try testing.expectEqualStrings("  5 five", rowText(&g, 2, &row));
    try testing.expectEqual(Cursor{ .x = 6, .y = 2, .shape = .block }, cur);

    // Normal-mode cursor on a tab sits on its last column.
    ed.cursor.pos = ed.buf.lineStart(1);
    g.clear();
    cur = try draw(&ed, &g, testing.allocator);
    try testing.expectEqual(Cursor{ .x = 7, .y = 0, .shape = .block }, cur);
}

test "scrolls horizontally" {
    var ed: Editor = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .buf = try Buffer.initBytes(testing.allocator, "abcdefghijklmnopqrstuvwxyz"),
    };
    defer ed.deinit();
    var g = try Grid.init(testing.allocator, 12, 3);
    defer g.deinit();
    var row: [64]u8 = undefined;
    ed.cursor.pos = 20;
    const cur = try draw(&ed, &g, testing.allocator);
    try testing.expectEqual(@as(usize, 13), ed.left);
    try testing.expectEqualStrings("  1 nopqrstu", rowText(&g, 0, &row));
    try testing.expectEqual(Cursor{ .x = 11, .y = 0, .shape = .block }, cur);
}

test "matching bracket is drawn bold and underlined" {
    var ed: Editor = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .buf = try Buffer.initBytes(testing.allocator, "f(a)\n}"),
    };
    defer ed.deinit();
    var g = try Grid.init(testing.allocator, 20, 5);
    defer g.deinit();
    ed.cursor.pos = 1;
    _ = try draw(&ed, &g, testing.allocator);
    try testing.expect(g.at(4 + 3, 0).style.attrs.underline);
    try testing.expect(!g.at(4 + 1, 0).style.attrs.underline);
    ed.cursor.pos = 5;
    g.clear();
    _ = try draw(&ed, &g, testing.allocator);
    for (g.cells) |c| try testing.expect(!c.style.attrs.underline);
}

test "indent guides skip the first level and carry through blank lines" {
    var ed: Editor = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .buf = try Buffer.initBytes(testing.allocator, "a\n    b\n        c\n\n\tx\n        d\ne"),
    };
    defer ed.deinit();
    var g = try Grid.init(testing.allocator, 24, 9);
    defer g.deinit();
    var row: [128]u8 = undefined;
    _ = try draw(&ed, &g, testing.allocator);
    try testing.expectEqualStrings("  1     b", rowText(&g, 1, &row));
    try testing.expectEqualStrings("  2     │   c", rowText(&g, 2, &row));
    // Blank: the shallower of "        c" and "\tx" (4 columns) gives no guide.
    try testing.expectEqualStrings("  3", rowText(&g, 3, &row));
    try testing.expectEqualStrings("  5     │   d", rowText(&g, 5, &row));
    try testing.expectEqual(theme.indent_guide, g.at(8, 2).style.fg);

    var e2: Editor = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .buf = try Buffer.initBytes(testing.allocator, "        a\n\n        b"),
    };
    defer e2.deinit();
    g.clear();
    _ = try draw(&e2, &g, testing.allocator);
    try testing.expectEqualStrings("  1     │", rowText(&g, 1, &row));
}
