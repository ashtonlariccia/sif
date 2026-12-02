//! Draws the file picker over the editor: the query and matches on the
//! left, the selected file's preview on the right when there is room.

const std = @import("std");
const Editor = @import("../editor.zig").Editor;
const Picker = @import("../picker/picker.zig").Picker;
const fuzzy = @import("../picker/fuzzy.zig");
const grid_mod = @import("grid.zig");
const Grid = grid_mod.Grid;
const Style = grid_mod.Style;
const grapheme = @import("../buffer/grapheme.zig");
const tab_width = @import("../defaults.zig").tab_width;
const theme = @import("../config/theme.zig");
const patch = theme.patch;
const view = @import("view.zig");

/// Narrower than this, the preview is left out.
const preview_min_width = 72;

pub fn draw(ed: *Editor, p: *Picker, g: *Grid, arena: std.mem.Allocator) !view.Cursor {
    const ui = &ed.config.theme.ui;
    const mx: u16 = if (g.width >= 40) g.width / 20 + 1 else 0;
    const my: u16 = if (g.height >= 12) g.height / 20 + 1 else 0;
    const w = g.width - 2 * mx;
    const h = g.height - 2 * my;
    if (w < 8 or h < 6) return .{ .x = 0, .y = 0, .shape = .hidden };
    const base = patch(ui.background, ui.text);
    const border = patch(base, ui.window);
    const status = patch(base, ui.statusline);
    const dir_style = patch(base, ui.directory);
    const list_w = if (w >= preview_min_width) w / 2 else w;
    const status_y = my + h - 2;
    try box(g, mx, my, list_w, h, border, base);

    // The prompt, with the counts on the right.
    const x = mx + 1;
    const right = mx + list_w - 1;
    var counts_buf: [64]u8 = undefined;
    const counts = if (p.results) |r|
        std.fmt.bufPrint(&counts_buf, "{d}/{d}{s}", .{ r.matched, r.total, if (r.done) "" else "…" }) catch unreachable
    else
        "…";
    const counts_x = right -| @as(u16, @intCast(grapheme.columnOf(counts, counts.len, tab_width)));
    _ = try g.print(counts_x, my + 1, right, counts, patch(base, ui.text_inactive));
    var cx = x;
    if (p.dir.items.len > 0) {
        cx = try g.print(cx, my + 1, counts_x -| 1, p.dir.items, patch(base, ui.text_inactive));
        cx = try g.print(cx, my + 1, counts_x -| 1, "/", patch(base, ui.text_inactive));
    }
    cx = try g.print(cx, my + 1, counts_x -| 1, "> ", base);
    cx = try g.print(cx, my + 1, counts_x -| 1, p.query.items, base);
    for (x..right) |col| try g.set(@intCast(col), my + 2, "─", false, border);

    // The matches.
    const rows = h - 5;
    if (p.selected < p.scroll) p.scroll = p.selected;
    if (p.selected >= p.scroll + rows) p.scroll = p.selected + 1 - rows;
    if (p.results) |r| {
        for (r.paths[@min(p.scroll, r.paths.len)..][0..@min(rows, r.paths.len -| p.scroll)], p.scroll..) |path, i| {
            const y = my + 3 + @as(u16, @intCast(i - p.scroll));
            const row_style = if (i == p.selected) patch(base, ui.text_focus) else base;
            g.fill(x, right, y, row_style);
            const style = if (std.mem.endsWith(u8, path, "/")) patch(row_style, ui.directory) else row_style;
            try drawPath(g, x + 1, right, y, path[r.dir_len..], p.query.items, style, patch(style, ui.special), arena);
        }
    }
    g.fill(x, right, status_y, status);
    try drawPath(g, x + 1, right, status_y, p.root_path, "", status, status, arena);

    if (list_w < w) {
        const px = mx + list_w;
        const pw = w - list_w;
        try box(g, px, my, pw, h, border, base);
        const lines = h - 3;
        if (try p.previewSelected(&ed.langs)) |v| {
            if (v.note) |note| {
                _ = try g.print(px + 2, my + 1, px + pw - 1, note, patch(base, ui.text_inactive));
            } else {
                const b = &v.buf;
                const last = @min(b.lineCount(), lines) - 1;
                const styles: []const u16 = if (v.syntax) |*s| try s.highlight(&ed.langs, ed.io, b, arena, 0, b.lineEnd(last)) else &.{};
                const ctx: view.LineStyles = .{ .theme = &ed.config.theme, .pattern = null, .sel = null, .bracket = null };
                for (0..last + 1) |n| {
                    const start = b.lineStart(n);
                    const line_styles = if (styles.len > 0) styles[start..][0 .. b.lineEnd(n) - start] else styles;
                    try view.drawLine(g, try b.line(n), px + 1, my + 1 + @as(u16, @intCast(n)), 0, pw - 2, base, start, &ctx, line_styles);
                }
            }
        } else if (try p.peekSelected()) |r| {
            for (r.paths[0..@min(r.paths.len, lines)], 0..) |path, n| {
                const style = if (std.mem.endsWith(u8, path, "/")) dir_style else base;
                try drawPath(g, px + 2, px + pw - 1, my + 1 + @as(u16, @intCast(n)), path[r.dir_len..], "", style, style, arena);
            }
        }
        g.fill(px + 1, px + pw - 1, status_y, status);
        if (p.selection()) |sel| {
            const full = try std.fmt.allocPrint(arena, "{s}/{s}", .{ p.root_path, sel });
            try drawPath(g, px + 2, px + pw - 1, status_y, full, "", status, status, arena);
        }
    }
    return .{ .x = @min(cx, right - 1), .y = my + 1, .shape = .bar, .color = ui.cursor_insert.bg };
}

/// A border around `w` x `h` cells at `x0, y0`, filled with `inside`.
pub fn box(g: *Grid, x0: u16, y0: u16, w: u16, h: u16, border: Style, inside: Style) !void {
    const x1 = x0 + w - 1;
    const y1 = y0 + h - 1;
    for (y0..y1 + 1) |y| g.fill(x0, x1 + 1, @intCast(y), inside);
    for (x0 + 1..x1) |x| {
        try g.set(@intCast(x), y0, "─", false, border);
        try g.set(@intCast(x), y1, "─", false, border);
    }
    for (y0 + 1..y1) |y| {
        try g.set(x0, @intCast(y), "│", false, border);
        try g.set(x1, @intCast(y), "│", false, border);
    }
    try g.set(x0, y0, "┌", false, border);
    try g.set(x1, y0, "┐", false, border);
    try g.set(x0, y1, "└", false, border);
    try g.set(x1, y1, "┘", false, border);
}

/// Draws `path` between columns `x` and `limit`, with the characters that
/// matched `query` in `matched`. A path too long to fit loses its start.
fn drawPath(g: *Grid, x: u16, limit: u16, y: u16, path: []const u8, query: []const u8, style: Style, matched: Style, arena: std.mem.Allocator) !void {
    const marks = try arena.alloc(bool, path.len);
    @memset(marks, false);
    _ = fuzzy.score(query, path, marks);
    const room: usize = limit - x;
    const total = grapheme.columnOf(path, path.len, tab_width);
    var col = x;
    var i: usize = 0;
    if (total > room) {
        col = try g.print(col, y, limit, "…", style);
        const skip = total - (room - 1);
        i = grapheme.byteAtColumn(path, skip, tab_width);
        if (grapheme.columnOf(path, i, tab_width) < skip) i += grapheme.next(path, i);
    }
    while (i < path.len) {
        const n = grapheme.next(path, i);
        col = try g.print(col, y, limit, path[i..][0..n], if (marks[i]) matched else style);
        i += n;
    }
}

const testing = std.testing;
const Io = std.Io;
const Buffer = @import("../buffer/buffer.zig").Buffer;
const loop = @import("../loop.zig");

fn rowText(g: *const Grid, y: u16, out: []u8) []const u8 {
    var len: usize = 0;
    for (0..g.width) |x| {
        const cell = g.at(@intCast(x), y).*;
        if (cell.wide_tail) continue;
        const s = g.bytes(cell);
        @memcpy(out[len..][0..s.len], s);
        len += s.len;
    }
    return out[0..len];
}

/// Hands the worker's messages to the editor until the final results for
/// the current query, and for the preview if one was asked for, are in.
fn settle(ed: *Editor, q: *loop.Queue) !void {
    var msgs: std.ArrayList(loop.Message) = .empty;
    defer msgs.deinit(testing.allocator);
    while (true) {
        var fds = [_]std.os.linux.pollfd{.{ .fd = q.fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
        _ = std.os.linux.poll(&fds, 1, 2000);
        msgs.clearRetainingCapacity();
        try q.take(testing.allocator, &msgs);
        try testing.expect(msgs.items.len > 0);
        for (msgs.items) |m| try ed.handleMessage(m);
        const p = &ed.picker.?;
        const r = p.results orelse continue;
        if (!r.done or r.gen != p.gen) continue;
        if (p.peek_gen == 0) return;
        if (p.peek) |pk| if (pk.done and pk.gen == p.peek_gen) return;
    }
}

test "picker keys and drawing" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/editor.zig", .data = "const a = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "README.md", .data = "# sif\n" });
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    var queue = try loop.Queue.init(io);
    defer queue.deinit(testing.allocator);
    var ed: Editor = .{ .gpa = testing.allocator, .io = io, .buf = try Buffer.initBytes(testing.allocator, "x"), .queue = &queue };
    defer ed.deinit();
    ed.picker = try Picker.open(testing.allocator, io, &queue, 1, dir, "");
    ed.picker_session = 1;
    try settle(&ed, &queue);

    var g = try Grid.init(testing.allocator, 100, 12);
    defer g.deinit();
    var frame = std.heap.ArenaAllocator.init(testing.allocator);
    defer frame.deinit();
    var row: [512]u8 = undefined;

    // A selected directory's entries are asked for when drawing, and shown
    // in the preview once they arrive.
    try ed.handleKey(.{ .code = .down });
    _ = try view.draw(&ed, &g, frame.allocator());
    try settle(&ed, &queue);
    g.clear();
    _ = try view.draw(&ed, &g, frame.allocator());
    try testing.expect(std.mem.indexOf(u8, rowText(&g, 2, &row), "editor.zig") != null);
    // The status bars: the walked directory, and the selected path.
    const base = std.fs.path.basename(dir);
    const status = rowText(&g, 9, &row);
    const first = std.mem.indexOf(u8, status, base).?;
    const second = std.mem.indexOf(u8, status[first + base.len ..], base).?;
    try testing.expect(std.mem.startsWith(u8, status[first + base.len + second + base.len ..], "/src/"));

    // Space on a directory browses it, and Left goes back up.
    try ed.handleKey(.{ .code = .{ .char = ' ' } });
    try settle(&ed, &queue);
    try testing.expectEqualStrings("src/editor.zig", ed.picker.?.selection().?);
    _ = try view.draw(&ed, &g, frame.allocator());
    try testing.expect(std.mem.startsWith(u8, rowText(&g, 2, &row)[6..], "│src/> "));
    try testing.expect(std.mem.startsWith(u8, rowText(&g, 4, &row)[6..], "│ editor.zig"));
    try ed.handleKey(.{ .code = .left });
    try settle(&ed, &queue);
    try testing.expectEqualStrings("README.md", ed.picker.?.selection().?);

    for ("edz") |c| try ed.handleKey(.{ .code = .{ .char = c } });
    try ed.handleKey(.{ .code = .backspace });
    try settle(&ed, &queue);
    try testing.expectEqualStrings("src/editor.zig", ed.picker.?.selection().?);

    g.clear();
    const cur = try view.draw(&ed, &g, frame.allocator());
    // Margins of 6 columns and 1 row; the list takes half the width.
    try testing.expect(std.mem.startsWith(u8, rowText(&g, 2, &row)[6..], "│> ed"));
    try testing.expect(std.mem.indexOf(u8, rowText(&g, 2, &row), "2/2") != null);
    try testing.expect(std.mem.indexOf(u8, rowText(&g, 4, &row), "src/editor.zig") != null);
    // The preview shows the file.
    try testing.expect(std.mem.indexOf(u8, rowText(&g, 2, &row), "const a = 1;") != null);
    try testing.expectEqual(view.Cursor{ .x = 11, .y = 2, .shape = .bar, .color = ed.config.theme.ui.cursor_insert.bg }, cur);

    // Unsaved changes: the file is not opened.
    try ed.buf.insert(0, "y");
    try ed.handleKey(.{ .code = .enter });
    try testing.expectEqual(@as(?Picker, null), ed.picker);
    try testing.expect(std.mem.startsWith(u8, ed.message.items, "E37"));
}
