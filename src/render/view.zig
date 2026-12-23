//! Draws the editor into a grid: text with a line-number gutter, the
//! statusline, and the command/message line, styled by the theme.

const std = @import("std");
const editor = @import("../editor.zig");
const Editor = editor.Editor;
const grid_mod = @import("grid.zig");
const Grid = grid_mod.Grid;
const Style = grid_mod.Style;
const Color = grid_mod.Color;
const grapheme = @import("../buffer/grapheme.zig");
const search = @import("../vim/search.zig");
const motions = @import("../vim/motions.zig");
const tab_width = @import("../defaults.zig").tab_width;
const theme = @import("../config/theme.zig");
const patch = theme.patch;
const Shape = @import("../config/config.zig").Shape;
const picker = @import("picker.zig");
const hover = @import("hover.zig");
const completion = @import("completion.zig");
const signature = @import("signature.zig");
const Diagnostic = @import("../lsp/diagnostics.zig").Diagnostic;

/// Columns between the end of a line's text and its diagnostic message.
const lens_gap = 2;

/// The display column `<Space>|` marks, 0-based: the 80th.
const ruler_col = 79;

/// Where the terminal cursor goes. A block cursor is drawn into its cell
/// instead, and the terminal cursor hidden.
pub const Cursor = struct {
    x: u16,
    y: u16,
    shape: Shape,
    /// The terminal cursor's color, from the theme; default leaves the
    /// terminal's own.
    color: Color = .default,
};

/// UI text is bold; the file's text is not.
const bold: Style = .{ .attrs = .{ .bold = true } };

pub fn draw(ed: *Editor, g: *Grid, arena: std.mem.Allocator) !Cursor {
    const ui = &ed.config.theme.ui;
    const b = &ed.buf;
    const count = b.lineCount();
    const gutter: u16 = @intCast(@max(3, std.math.log10_int(count) + 1) + 1);
    if (g.height < 3 or g.width <= gutter + 1) return .{ .x = 0, .y = 0, .shape = .hidden };
    const text_h = g.height - 2;
    const text_w = g.width - gutter;
    ed.view_height = text_h;
    const base = patch(ui.background, ui.text);
    for (0..g.height) |y| g.fill(0, g.width, @intCast(y), .{ .bg = base.bg });

    const visual = ed.mode == .visual or (ed.prompt != null and ed.prompt.?.visual);
    const block: ?editor.Block = if (visual and ed.visual_kind == .block) try ed.block() else null;
    const sel: ?Span = if (visual and block == null) blk: {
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

    try ed.updateSyntax();
    const first = @min(ed.top, count - 1);
    const last = @min(ed.top + text_h, count) - 1;
    const view_start = b.lineStart(first);
    const styles: []const u16 = if (ed.syntax) |*s|
        try s.highlight(&ed.langs, ed.io, b, arena, view_start, b.lineEnd(last))
    else
        &.{};

    // The diagnostics that reach the screen.
    var diags: std.ArrayList(Diagnostic) = .empty;
    for (ed.diagnostics.items.items) |d| {
        if (d.start > b.lineEnd(last)) break;
        if (d.end >= view_start) try diags.append(arena, d);
    }

    var ctx: LineStyles = .{ .theme = &ed.config.theme, .pattern = ed.highlightPattern(), .sel = sel, .bracket = bracket, .diags = diags.items };
    for (0..text_h) |row| {
        const n = ed.top + row;
        if (n >= count) break;
        ctx.cols = if (block) |k| (if (n >= k.first and n <= k.last) .{ k.left, k.right } else null) else null;
        const y: u16 = @intCast(row);
        const start = b.lineStart(n);
        const end = b.lineEnd(n);
        // The most severe diagnostic that starts on the line colors its
        // number, and its message follows the text.
        var lens: ?Diagnostic = null;
        for (diags.items) |d| {
            if (d.start < start or d.start > end) continue;
            if (lens == null or @backingInt(d.severity) < @backingInt(lens.?.severity)) lens = d;
        }
        const num = if (ed.config.line_number == .absolute or n == cur_line)
            n + 1
        else
            @max(n, cur_line) - @min(n, cur_line);
        var num_buf: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&num_buf, "{d}", .{num}) catch unreachable;
        var style = patch(patch(base, if (n == cur_line) ui.linenr_selected else ui.linenr), bold);
        if (lens) |d| style = patch(style, .{ .fg = ui.severity[@backingInt(d.severity)].fg });
        _ = try g.print(gutter - 1 - @as(u16, @intCast(s.len)), y, gutter - 1, s, style);
        const line_base = if (n == cur_line and ed.config.cursorline) patch(base, ui.cursorline) else base;
        const line_styles = if (styles.len > 0) styles[start - view_start ..][0 .. end - start] else styles;
        const text = try b.line(n);
        try drawLine(g, text, gutter, y, ed.left, text_w, line_base, start, &ctx, line_styles);
        if (lens) |d| {
            const x = gutter + (grapheme.columnOf(text, text.len, tab_width) -| ed.left) + lens_gap;
            const message = d.message[0 .. std.mem.indexOfScalar(u8, d.message, '\n') orelse d.message.len];
            if (x < g.width) _ = try g.print(@intCast(x), y, g.width, message, patch(line_base, ui.severity[@backingInt(d.severity)]));
        }
    }

    if (ed.ruler and ruler_col >= ed.left and ruler_col < ed.left + text_w) {
        const x: u16 = @intCast(gutter + ruler_col - ed.left);
        for (0..text_h) |y| {
            const cell = g.at(x, @intCast(y));
            cell.style = patch(cell.style, ui.ruler);
        }
    }

    try drawStatus(ed, g, text_h, cur_line, cur_col);

    const bottom = g.height - 1;
    const line_style = patch(base, bold);
    if (ed.mode == .command or ed.mode == .search) {
        const prefix = if (ed.mode == .command) ":" else if (ed.prompt.?.backward) "?" else "/";
        _ = try g.print(0, bottom, g.width, prefix, line_style);
        const end = try g.print(1, bottom, g.width, ed.cmdline.items, line_style);
        return .{ .x = @min(end, g.width - 1), .y = bottom, .shape = .bar, .color = ui.cursor_insert.bg };
    }
    const msg_style = if (ed.message_is_error) patch(patch(base, ui.err), bold) else line_style;
    _ = try g.print(0, bottom, g.width, ed.message.items, msg_style);
    if (ed.picker) |*p| return picker.draw(ed, p, g, arena);

    const cfg = ed.config.cursor_shape;
    const shape: Shape, const cursor_style = switch (ed.mode) {
        .insert => .{ cfg.insert, ui.cursor_insert },
        .replace => .{ .underline, ui.cursor_insert },
        .visual => .{ cfg.select, ui.cursor_select },
        else => .{ cfg.normal, ui.cursor_normal },
    };
    const x = gutter + @as(u16, @intCast(cur_col - ed.left));
    const y: u16 = @intCast(cur_line - ed.top);
    try hover.draw(ed, g, x, y, text_h, arena);
    if (ed.menu) |m| {
        const start_col = grapheme.columnOf(try b.line(cur_line), m.start - b.lineStart(cur_line), tab_width);
        try completion.draw(ed, g, gutter + @as(u16, @intCast(start_col -| ed.left)), y, text_h);
    }
    try signature.draw(ed, g, x, y);
    if (shape == .block) {
        const cell = g.at(x, y);
        cell.style = patch(cell.style, cursor_style);
        return .{ .x = x, .y = y, .shape = .hidden };
    }
    return .{ .x = x, .y = y, .shape = shape, .color = cursor_style.bg };
}

/// Byte offsets `start..end` in the buffer.
const Span = struct { start: usize, end: usize };

/// What styles text besides its syntax: search matches of `pattern`, the
/// visual selection `sel` or the columns `cols` of a visual block, the
/// bracket at `bracket` matching the one under the cursor, and the ranges
/// of `diags`.
pub const LineStyles = struct {
    theme: *const theme.Theme,
    pattern: ?search.Pattern,
    sel: ?Span,
    /// Display columns, end exclusive.
    cols: ?[2]usize = null,
    bracket: ?usize,
    diags: []const Diagnostic = &.{},
};

/// Draws one line of text, which starts at byte `line_start`, over
/// `line_base`. `styles` holds the syntax highlight of each byte (see
/// `Syntax.highlight`), or is empty.
pub fn drawLine(g: *Grid, text: []const u8, x0: u16, y: u16, left: usize, width: usize, line_base: Style, line_start: usize, ctx: *const LineStyles, styles: []const u16) !void {
    const ui = &ctx.theme.ui;
    const right = left + width;
    g.fill(x0, x0 + @as(u16, @intCast(width)), y, line_base);
    const pat = ctx.pattern;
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
        const in_sel = if (ctx.sel) |s|
            line_start + at >= s.start and line_start + at < s.end
        else if (ctx.cols) |c| col >= c[0] and col < c[1] else false;
        var style = line_base;
        if (styles.len > 0 and styles[at] != 0) style = patch(style, ctx.theme.highlightStyle(styles[at]));
        // An empty range still marks the character it starts at.
        var severity: ?usize = null;
        for (ctx.diags) |d| {
            if (line_start + at < d.start or line_start + at >= @max(d.end, d.start + 1)) continue;
            severity = @min(severity orelse 3, @backingInt(d.severity));
        }
        if (severity) |sv| style = patch(style, ui.range[sv]);
        if (in_match) style = patch(style, ui.search);
        if (in_sel) style = patch(style, ui.selection);
        if (ctx.bracket == line_start + at) style = patch(style, ui.cursor_match);
        const special = patch(style, ui.virtual);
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
    if (ctx.sel) |s| {
        const nl = line_start + text.len;
        if (nl >= s.start and nl < s.end and col >= left and col < right) {
            g.fill(@intCast(x0 + col - left), @intCast(x0 + col - left + 1), y, patch(line_base, ui.selection));
        }
    }
}

fn drawStatus(ed: *Editor, g: *Grid, y: u16, cur_line: usize, cur_col: usize) !void {
    const ui = &ed.config.theme.ui;
    const bar = patch(ui.statusline, bold);
    g.fill(0, g.width, y, bar);
    const mode = patch(patch(bar, switch (ed.mode) {
        .insert, .replace => ui.statusline_insert,
        .visual => ui.statusline_select,
        else => ui.statusline_normal,
    }), bold);
    var pos_buf: [96]u8 = undefined;
    const pos = if (ed.searchCount()) |c|
        std.fmt.bufPrint(&pos_buf, " [{d}/{d}]  {d}:{d} ", .{ c.index, c.total, cur_line + 1, cur_col + 1 }) catch unreachable
    else
        std.fmt.bufPrint(&pos_buf, " {d}:{d} ", .{ cur_line + 1, cur_col + 1 }) catch unreachable;
    const pos_x = g.width -| @as(u16, @intCast(pos.len));

    const name = switch (ed.mode) {
        .insert => " ins ",
        .replace => " rep ",
        .visual => " vis ",
        else => " nor ",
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
    try testing.expectEqualStrings(" nor  [scratch] 1:1", rowText(&g, 3, &row));
    try testing.expectEqual(Cursor{ .x = 4, .y = 0, .shape = .hidden }, cur);

    ed.cursor.pos = ed.buf.lineStart(4) + 2;
    g.clear();
    cur = try draw(&ed, &g, testing.allocator);
    try testing.expectEqual(@as(usize, 2), ed.top);
    try testing.expectEqualStrings("  2 界x", rowText(&g, 0, &row));
    try testing.expectEqualStrings("  1 ^A", rowText(&g, 1, &row));
    try testing.expectEqualStrings("  5 five", rowText(&g, 2, &row));
    try testing.expectEqual(Cursor{ .x = 6, .y = 2, .shape = .hidden }, cur);

    // Normal-mode cursor on a tab sits on its last column.
    ed.cursor.pos = ed.buf.lineStart(1);
    g.clear();
    cur = try draw(&ed, &g, testing.allocator);
    try testing.expectEqual(Cursor{ .x = 7, .y = 0, .shape = .hidden }, cur);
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
    try testing.expectEqual(Cursor{ .x = 11, .y = 0, .shape = .hidden }, cur);
}

test "ruler: column 80 from top to bottom, scrolled with the text" {
    var ed: Editor = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .buf = try Buffer.initBytes(testing.allocator, &@as([100]u8, @splat('x'))),
    };
    defer ed.deinit();
    var g = try Grid.init(testing.allocator, 90, 5);
    defer g.deinit();
    _ = try draw(&ed, &g, testing.allocator);
    for (0..3) |y| try testing.expect(!g.at(4 + 79, @intCast(y)).style.attrs.reverse);

    ed.ruler = true;
    g.clear();
    _ = try draw(&ed, &g, testing.allocator);
    for (0..3) |y| {
        try testing.expect(g.at(4 + 79, @intCast(y)).style.attrs.reverse);
        try testing.expect(!g.at(4 + 78, @intCast(y)).style.attrs.reverse);
    }

    ed.cursor.pos = 99;
    g.clear();
    _ = try draw(&ed, &g, testing.allocator);
    try testing.expectEqual(@as(usize, 14), ed.left);
    try testing.expect(g.at(4 + 79 - 14, 0).style.attrs.reverse);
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

test "catppuccin: cursor colors, bold UI, and the matching bracket" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var errors: std.ArrayList([]const u8) = .empty;
    const cfg = try @import("../config/config.zig").load(arena.allocator(), testing.io, &.{}, &.{"runtime"}, &errors);
    var ed: Editor = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .buf = try Buffer.initBytes(testing.allocator, "f(a)\nb"),
        .config = &cfg,
    };
    defer ed.deinit();
    var g = try Grid.init(testing.allocator, 20, 5);
    defer g.deinit();
    ed.cursor.pos = 1;
    var cur = try draw(&ed, &g, testing.allocator);
    // A block cursor is drawn in its cell, rosewater on base.
    try testing.expectEqual(Shape.hidden, cur.shape);
    try testing.expectEqual(Color{ .rgb = 0xf5e0dc }, g.at(cur.x, cur.y).style.bg);
    try testing.expectEqual(Color{ .rgb = 0x1e1e2e }, g.at(cur.x, cur.y).style.fg);
    // The matching bracket: peach and bold.
    try testing.expectEqual(Color{ .rgb = 0xfab387 }, g.at(4 + 3, 0).style.fg);
    try testing.expect(g.at(4 + 3, 0).style.attrs.bold);
    // Line numbers and the statusline are bold; the text is not.
    try testing.expect(g.at(2, 0).style.attrs.bold);
    try testing.expect(g.at(0, 3).style.attrs.bold);
    try testing.expect(!g.at(4 + 2, 0).style.attrs.bold);

    // Insert mode: the terminal's bar cursor, colored green.
    ed.mode = .insert;
    g.clear();
    cur = try draw(&ed, &g, testing.allocator);
    try testing.expectEqual(Shape.bar, cur.shape);
    try testing.expectEqual(Color{ .rgb = 0xa6e3a1 }, cur.color);
}

test "diagnostics: underlined range, colored line number, and the message after the text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var errors: std.ArrayList([]const u8) = .empty;
    const cfg = try @import("../config/config.zig").load(arena.allocator(), testing.io, &.{}, &.{"runtime"}, &errors);
    var ed: Editor = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .buf = try Buffer.initBytes(testing.allocator, "let x\nok"),
        .config = &cfg,
    };
    defer ed.deinit();
    try ed.diagnostics.items.append(testing.allocator, .{
        .start = 4,
        .end = 5,
        .severity = .err,
        .message = try testing.allocator.dupe(u8, "bad x\nmore"),
    });
    var g = try Grid.init(testing.allocator, 30, 5);
    defer g.deinit();
    ed.cursor.pos = 6;
    _ = try draw(&ed, &g, arena.allocator());
    var buf: [128]u8 = undefined;
    // Only the first line of the message, two columns after the text.
    try testing.expectEqualStrings("  1 let x  bad x", rowText(&g, 0, &buf));
    const red: Color = .{ .rgb = 0xf38ba8 };
    try testing.expectEqual(red, g.at(2, 0).style.fg);
    try testing.expectEqual(red, g.at(11, 0).style.fg);
    // `x` has a curly red underline; `let` has none.
    try testing.expect(g.at(8, 0).style.attrs.curl);
    try testing.expectEqual(red, g.at(8, 0).style.ul);
    try testing.expect(!g.at(4, 0).style.attrs.underline);
    // The line without a diagnostic keeps its number color.
    try testing.expect(!std.meta.eql(red, g.at(2, 1).style.fg));
}

test "hover text: a box under the cursor, wrapped, closed by the next key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ed: Editor = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .buf = try Buffer.initBytes(testing.allocator, "a\nb\nc\nd\ne\nf"),
    };
    defer ed.deinit();
    ed.hover = try testing.allocator.dupe(u8, "fn f()\nxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx");
    var g = try Grid.init(testing.allocator, 16, 8);
    defer g.deinit();
    _ = try draw(&ed, &g, arena.allocator());
    var buf: [256]u8 = undefined;
    // 14 columns inside the box: the x's wrap after 14, and the box,
    // as wide as the screen, is cut to the 5 rows under the cursor.
    try testing.expectEqualStrings("┌──────────────┐", rowText(&g, 1, &buf));
    try testing.expectEqualStrings("│fn f()        │", rowText(&g, 2, &buf));
    try testing.expectEqualStrings("│xxxxxxxxxxxxxx│", rowText(&g, 3, &buf));
    try testing.expectEqualStrings("│xxxxxxxxxxxxxx│", rowText(&g, 4, &buf));
    try testing.expectEqualStrings("└──────────────┘", rowText(&g, 5, &buf));

    try ed.handleKey(.{ .code = .esc });
    try testing.expectEqual(null, ed.hover);
}

test "signature help: one row over the cursor, the active parameter highlighted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ed: Editor = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .buf = try Buffer.initBytes(testing.allocator, "a\nadd(1, "),
    };
    defer ed.deinit();
    const label = try testing.allocator.dupe(u8, "add(a, b)");
    ed.signature = .{ .label = label, .active = .{ 7, 8 } };
    ed.mode = .insert;
    ed.cursor.pos = ed.buf.len();
    var g = try Grid.init(testing.allocator, 30, 5);
    defer g.deinit();
    _ = try draw(&ed, &g, arena.allocator());
    var buf: [128]u8 = undefined;
    // The cursor is at column 4 + 7 on row 1; the box starts there.
    try testing.expectEqualStrings("  1 a       add(a, b)", rowText(&g, 0, &buf));
    try testing.expect(!std.meta.eql(g.at(19, 0).style, g.at(18, 0).style));
    try testing.expectEqualStrings("b", g.bytes(g.at(19, 0).*));
}
