//! Editor state, owned by the main thread.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Buffer = @import("buffer/buffer.zig").Buffer;
const grapheme = @import("buffer/grapheme.zig");
const input = @import("term/input.zig");
const motions = @import("vim/motions.zig");
const operators = @import("vim/operators.zig");
const pending = @import("vim/pending.zig");
const command_line = @import("vim/command_line.zig");
const tab_width = @import("defaults.zig").tab_width;

pub const Mode = enum { normal, insert, command };

pub const Editor = struct {
    gpa: Allocator,
    io: Io,
    buf: Buffer,
    cursor: motions.Cursor = .{ .pos = 0, .want = 0 },
    mode: Mode = .normal,
    pending: pending.Pending = .{},
    cmdline: std.ArrayList(u8) = .empty,
    message: std.ArrayList(u8) = .empty,
    message_is_error: bool = false,
    /// First visible line and display column.
    top: usize = 0,
    left: usize = 0,
    quit: bool = false,

    pub fn init(gpa: Allocator, io: Io, path: ?[]const u8) !Editor {
        const buf = if (path) |p| try Buffer.open(gpa, io, p) else try Buffer.initBytes(gpa, "");
        return .{ .gpa = gpa, .io = io, .buf = buf };
    }

    pub fn deinit(ed: *Editor) void {
        ed.buf.deinit(ed.io);
        ed.cmdline.deinit(ed.gpa);
        ed.message.deinit(ed.gpa);
    }

    pub fn handleKey(ed: *Editor, key: input.Key) !void {
        switch (ed.mode) {
            .normal => try ed.normalKey(key),
            .insert => try ed.insertKey(key),
            .command => try ed.commandKey(key),
        }
    }

    pub fn setMessage(ed: *Editor, is_error: bool, comptime fmt: []const u8, args: anytype) !void {
        ed.message.clearRetainingCapacity();
        try ed.message.print(ed.gpa, fmt, args);
        ed.message_is_error = is_error;
    }

    /// Replaces the buffer with `path`.
    pub fn open(ed: *Editor, path: []const u8) !void {
        const buf = try Buffer.open(ed.gpa, ed.io, path);
        ed.buf.deinit(ed.io);
        ed.buf = buf;
        ed.cursor = .{ .pos = 0, .want = 0 };
        ed.top = 0;
        ed.left = 0;
    }

    fn normalKey(ed: *Editor, key: input.Key) !void {
        const cmd = ed.pending.feed(key) orelse return;
        switch (cmd) {
            .move => |m| {
                const r = try m.entry.func(&ed.buf, ed.cursor, m.args) orelse return;
                ed.cursor.pos = try motions.clampNormal(&ed.buf, r.end);
                switch (m.entry.want) {
                    .reset => try ed.resetWant(),
                    .keep => {},
                    .eol => ed.cursor.want = std.math.maxInt(usize),
                }
            },
            .delete => |d| {
                const r = if (d.motion) |m|
                    try m.entry.func(&ed.buf, ed.cursor, m.args) orelse return
                else
                    ed.currentLines(d.count) orelse return;
                ed.cursor.pos = try operators.delete(&ed.buf, r);
                try ed.resetWant();
            },
            .insert => |kind| try ed.startInsert(kind),
            .command_line => {
                ed.cmdline.clearRetainingCapacity();
                ed.message.clearRetainingCapacity();
                ed.mode = .command;
            },
        }
    }

    /// The range `dd` deletes. Like `j`, it fails if there is no line to
    /// move to, unless the count is 1.
    fn currentLines(ed: *Editor, count: u32) ?motions.Range {
        const first = ed.buf.lineOf(ed.cursor.pos);
        const last = ed.buf.lineCount() - 1;
        if (count > 1 and first == last) return null;
        const end_line = @min(last, first + count - 1);
        return .{ .start = ed.cursor.pos, .end = ed.buf.lineStart(end_line), .kind = .linewise, .inclusive = true };
    }

    fn startInsert(ed: *Editor, kind: pending.Insert) !void {
        const b = &ed.buf;
        const n = b.lineOf(ed.cursor.pos);
        switch (kind) {
            .i => {},
            .a => if (ed.cursor.pos < b.lineEnd(n)) {
                const text = try b.line(n);
                ed.cursor.pos += grapheme.next(text, ed.cursor.pos - b.lineStart(n));
            },
            .I => ed.cursor.pos = try motions.firstNonBlankOf(b, n),
            .A => ed.cursor.pos = b.lineEnd(n),
            .o => {
                const end = b.lineEnd(n);
                try b.insert(end, "\n");
                ed.cursor.pos = end + 1;
            },
            .O => {
                const start = b.lineStart(n);
                try b.insert(start, "\n");
                ed.cursor.pos = start;
            },
        }
        ed.message.clearRetainingCapacity();
        ed.mode = .insert;
    }

    fn insertKey(ed: *Editor, key: input.Key) !void {
        const b = &ed.buf;
        if (key.mods.ctrl or key.mods.alt or key.mods.super) return;
        switch (key.code) {
            .esc => {
                ed.mode = .normal;
                const n = b.lineOf(ed.cursor.pos);
                const start = b.lineStart(n);
                if (ed.cursor.pos > start) {
                    const text = try b.line(n);
                    ed.cursor.pos = start + grapheme.prev(text, ed.cursor.pos - start);
                }
            },
            .enter => try ed.insertText("\n"),
            .tab => try ed.insertText("\t"),
            .backspace => {
                if (ed.cursor.pos == 0) return;
                const n = b.lineOf(ed.cursor.pos);
                const start = b.lineStart(n);
                const from = if (ed.cursor.pos == start)
                    ed.cursor.pos - 1
                else
                    start + grapheme.prev(try b.line(n), ed.cursor.pos - start);
                try b.delete(from, ed.cursor.pos);
                ed.cursor.pos = from;
            },
            .char => |c| {
                var utf8: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(c, &utf8) catch unreachable;
                try ed.insertText(utf8[0..len]);
            },
            else => return,
        }
        try ed.resetWant();
    }

    fn insertText(ed: *Editor, text: []const u8) !void {
        try ed.buf.insert(ed.cursor.pos, text);
        ed.cursor.pos += text.len;
    }

    fn commandKey(ed: *Editor, key: input.Key) !void {
        if (key.mods.ctrl or key.mods.alt or key.mods.super) return;
        switch (key.code) {
            .esc => ed.mode = .normal,
            .enter => {
                ed.mode = .normal;
                try command_line.run(ed, ed.cmdline.items);
                ed.cursor.pos = try motions.clampNormal(&ed.buf, @min(ed.cursor.pos, ed.buf.len()));
            },
            .backspace => {
                const items = ed.cmdline.items;
                if (items.len == 0) {
                    ed.mode = .normal;
                } else {
                    ed.cmdline.shrinkRetainingCapacity(grapheme.prev(items, items.len));
                }
            },
            .char => |c| {
                var utf8: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(c, &utf8) catch unreachable;
                try ed.cmdline.appendSlice(ed.gpa, utf8[0..len]);
            },
            else => {},
        }
    }

    fn resetWant(ed: *Editor) !void {
        const n = ed.buf.lineOf(ed.cursor.pos);
        const text = try ed.buf.line(n);
        ed.cursor.want = grapheme.columnOf(text, ed.cursor.pos - ed.buf.lineStart(n), tab_width);
    }
};

const testing = std.testing;

/// Feeds `keys`, where `<esc>`, `<cr>` and `<bs>` name special keys.
fn feed(ed: *Editor, keys: []const u8) !void {
    var i: usize = 0;
    while (i < keys.len) {
        const specials = .{ .{ "<esc>", input.Code.esc }, .{ "<cr>", input.Code.enter }, .{ "<bs>", input.Code.backspace } };
        const code: input.Code = blk: {
            inline for (specials) |s| {
                if (std.mem.startsWith(u8, keys[i..], s[0])) {
                    i += s[0].len;
                    break :blk s[1];
                }
            }
            const n = try std.unicode.utf8ByteSequenceLength(keys[i]);
            const c = try std.unicode.utf8Decode(keys[i..][0..n]);
            i += n;
            break :blk .{ .char = c };
        };
        try ed.handleKey(.{ .code = code });
    }
}

fn expectText(ed: *Editor, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try ed.buf.table.write(&out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

fn initText(text: []const u8) !Editor {
    return .{ .gpa = testing.allocator, .io = testing.io, .buf = try Buffer.initBytes(testing.allocator, text) };
}

test "insert, escape and backspace" {
    var ed = try initText("ac");
    defer ed.deinit();
    try feed(&ed, "ab<esc>");
    try expectText(&ed, "abc");
    try testing.expectEqual(@as(usize, 1), ed.cursor.pos);
    try feed(&ed, "A!<cr>x<bs><bs>?<esc>");
    try expectText(&ed, "abc!?");
    try feed(&ed, "0ilé<esc>");
    try expectText(&ed, "léabc!?");
    try feed(&ed, "a<bs><esc>");
    try expectText(&ed, "labc!?");
}

test "o O I" {
    var ed = try initText("  a\nb");
    defer ed.deinit();
    try feed(&ed, "ox<esc>");
    try expectText(&ed, "  a\nx\nb");
    try feed(&ed, "ggOy<esc>");
    try expectText(&ed, "y\n  a\nx\nb");
    try feed(&ed, "jI-<esc>");
    try expectText(&ed, "y\n  -a\nx\nb");
    try feed(&ed, "Go<esc>");
    try expectText(&ed, "y\n  -a\nx\nb\n");
    try testing.expectEqual(@as(usize, 5), ed.buf.lineCount());
}

test "ggdG and dd" {
    var ed = try initText("a\nb\nc\nd");
    defer ed.deinit();
    try feed(&ed, "jdd");
    try expectText(&ed, "a\nc\nd");
    try feed(&ed, "2dd");
    try expectText(&ed, "a");
    try feed(&ed, "ix<esc>ggdG");
    try expectText(&ed, "");
    try testing.expect(ed.buf.empty);
}

test "dd on the last line with a count fails" {
    var ed = try initText("a\nb");
    defer ed.deinit();
    try feed(&ed, "G2dd");
    try expectText(&ed, "a\nb");
}

test "j k remember the column" {
    var ed = try initText("abcd\nx\nabcd");
    defer ed.deinit();
    try feed(&ed, "$jj");
    try testing.expectEqual(@as(usize, 10), ed.cursor.pos);
    try feed(&ed, "0llkk");
    try testing.expectEqual(@as(usize, 2), ed.cursor.pos);
}
