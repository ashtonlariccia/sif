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
const search = @import("vim/search.zig");
const command_line = @import("vim/command_line.zig");
const tab_width = @import("defaults.zig").tab_width;

pub const Mode = enum { normal, insert, command, search };

/// A `/` or `?` prompt, and the operator waiting for its pattern.
const Prompt = struct {
    op: ?motions.Op,
    args: motions.Args,
    backward: bool,
};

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

    /// The unnamed register.
    register: std.ArrayList(u8) = .empty,
    register_linewise: bool = false,

    /// The last search pattern; empty when there is none.
    search_pattern: std.ArrayList(u8) = .empty,
    search_whole_word: bool = false,
    search_backward: bool = false,
    /// `:noh` hides match highlighting until the next search.
    search_hidden: bool = false,
    prompt: ?Prompt = null,

    /// The last change and the keys typed in the insert session it started,
    /// replayed by `.`.
    last_change: ?pending.Command = null,
    change_keys: std.ArrayList(input.Key) = .empty,
    replaying: bool = false,

    pub fn init(gpa: Allocator, io: Io, path: ?[]const u8) !Editor {
        const buf = if (path) |p| try Buffer.open(gpa, io, p) else try Buffer.initBytes(gpa, "");
        return .{ .gpa = gpa, .io = io, .buf = buf };
    }

    pub fn deinit(ed: *Editor) void {
        ed.buf.deinit(ed.io);
        ed.cmdline.deinit(ed.gpa);
        ed.message.deinit(ed.gpa);
        ed.register.deinit(ed.gpa);
        ed.search_pattern.deinit(ed.gpa);
        ed.change_keys.deinit(ed.gpa);
    }

    pub fn handleKey(ed: *Editor, key: input.Key) !void {
        switch (ed.mode) {
            .normal => if (ed.pending.feed(key)) |cmd| try ed.run(cmd),
            .insert => try ed.insertKey(key),
            .command, .search => try ed.promptKey(key),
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

    /// The pattern to highlight and search for, if there is one.
    pub fn searchPattern(ed: *const Editor) ?search.Pattern {
        if (ed.search_pattern.items.len == 0) return null;
        return .{ .text = ed.search_pattern.items, .whole_word = ed.search_whole_word };
    }

    /// The pattern whose matches are highlighted, if any.
    pub fn highlightPattern(ed: *const Editor) ?search.Pattern {
        return if (ed.search_hidden) null else ed.searchPattern();
    }

    fn run(ed: *Editor, cmd: pending.Command) Allocator.Error!void {
        switch (cmd) {
            .target => |t| try ed.runTarget(t.op, t.target, t.args),
            .insert => |kind| {
                ed.buf.startStep(ed.cursor.pos);
                ed.record(cmd);
                try ed.startInsert(kind);
            },
            .put => |p| {
                ed.buf.startStep(ed.cursor.pos);
                ed.record(cmd);
                try ed.put(p.before, p.count);
            },
            .undo => |n| try ed.undo(n, false),
            .redo => |n| try ed.undo(n, true),
            .repeat => |count| try ed.repeat(count),
            .command_line => {
                ed.cmdline.clearRetainingCapacity();
                ed.message.clearRetainingCapacity();
                ed.mode = .command;
            },
        }
    }

    fn record(ed: *Editor, cmd: pending.Command) void {
        if (ed.replaying) return;
        ed.last_change = cmd;
        ed.change_keys.clearRetainingCapacity();
    }

    fn runTarget(ed: *Editor, op: ?motions.Op, target: pending.Target, args: motions.Args) !void {
        if (target == .prompt) {
            ed.prompt = .{ .op = op, .args = args, .backward = target.prompt };
            ed.cmdline.clearRetainingCapacity();
            ed.message.clearRetainingCapacity();
            ed.mode = .search;
            return;
        }
        const r = try ed.targetRange(target, args) orelse return;
        const o = op orelse {
            ed.cursor.pos = try motions.clampNormal(&ed.buf, r.end);
            const want = if (target == .motion) target.motion.want else .reset;
            switch (want) {
                .reset => try ed.resetWant(),
                .keep => {},
                .eol => ed.cursor.want = std.math.maxInt(usize),
            }
            return;
        };

        const reg = try operators.region(&ed.buf, r);
        try ed.yank(reg);
        switch (o) {
            .yank => ed.cursor.pos = try motions.clampNormal(&ed.buf, @min(r.start, r.end)),
            .delete => {
                ed.buf.startStep(ed.cursor.pos);
                ed.record(.{ .target = .{ .op = o, .target = target, .args = args } });
                ed.cursor.pos = try operators.delete(&ed.buf, reg);
            },
            .change => {
                ed.buf.startStep(ed.cursor.pos);
                ed.record(.{ .target = .{ .op = o, .target = target, .args = args } });
                ed.cursor.pos = try operators.change(&ed.buf, reg);
                ed.message.clearRetainingCapacity();
                ed.mode = .insert;
            },
        }
        try ed.resetWant();
    }

    fn targetRange(ed: *Editor, target: pending.Target, args: motions.Args) !?motions.Range {
        return switch (target) {
            .motion => |e| e.func(&ed.buf, ed.cursor, args),
            .lines => ed.currentLines(args.count),
            .search => |k| ed.searchRange(k, args),
            .prompt => unreachable,
        };
    }

    /// The range `dd` acts on. Like `j`, it fails if there is no line to
    /// move to, unless the count is 1.
    fn currentLines(ed: *Editor, count: u32) ?motions.Range {
        const first = ed.buf.lineOf(ed.cursor.pos);
        const last = ed.buf.lineCount() - 1;
        if (count > 1 and first == last) return null;
        const end_line = @min(last, first + count - 1);
        return .{ .start = ed.cursor.pos, .end = ed.buf.lineStart(end_line), .kind = .linewise, .inclusive = true };
    }

    fn searchRange(ed: *Editor, key: pending.SearchKey, args: motions.Args) !?motions.Range {
        var from = ed.cursor.pos;
        if (key == .star or key == .hash) {
            const word = try search.wordAt(&ed.buf, ed.cursor.pos) orelse {
                try ed.setMessage(true, "E348: No string under cursor", .{});
                return null;
            };
            // Start at the word itself so the search skips it, like vim.
            from = word.start;
            ed.search_pattern.clearRetainingCapacity();
            try ed.search_pattern.appendSlice(ed.gpa, word.text);
            ed.search_whole_word = true;
            ed.search_backward = key == .hash;
        }
        const pat = ed.searchPattern() orelse {
            try ed.setMessage(true, "E35: No previous regular expression", .{});
            return null;
        };
        ed.search_hidden = false;
        const backward = if (key == .prev) !ed.search_backward else ed.search_backward;
        var wrapped = false;
        for (0..args.count) |_| {
            const m = try search.find(&ed.buf, from, pat, backward) orelse {
                try ed.setMessage(true, "E486: Pattern not found: {s}", .{pat.text});
                return null;
            };
            from = m.pos;
            wrapped = wrapped or m.wrapped;
        }
        if (wrapped) {
            const text = if (backward) "search hit TOP, continuing at BOTTOM" else "search hit BOTTOM, continuing at TOP";
            try ed.setMessage(true, "{s}", .{text});
        } else {
            try ed.setMessage(false, "{c}{s}", .{ @as(u8, if (backward) '?' else '/'), pat.text });
        }
        return .{ .start = ed.cursor.pos, .end = from, .kind = .charwise, .inclusive = false };
    }

    fn yank(ed: *Editor, reg: operators.Region) !void {
        const text = try ed.buf.table.slice(ed.gpa, reg.start, reg.end, &ed.buf.scratch);
        ed.register.clearRetainingCapacity();
        try ed.register.appendSlice(ed.gpa, text);
        ed.register_linewise = reg.linewise;
    }

    fn put(ed: *Editor, before: bool, count: u32) !void {
        const b = &ed.buf;
        const text = ed.register.items;
        if (text.len == 0 and !ed.register_linewise) {
            return ed.setMessage(true, "E353: Nothing in register \"", .{});
        }
        const n = b.lineOf(ed.cursor.pos);
        if (ed.register_linewise) {
            var at = if (before) b.lineStart(n) else b.lineEnd(n);
            for (0..count) |_| {
                if (!before) {
                    try b.insert(at, "\n");
                    at += 1;
                }
                try b.insert(at, text);
                at += text.len;
                if (before) {
                    try b.insert(at, "\n");
                    at += 1;
                }
            }
            ed.cursor.pos = try motions.firstNonBlankOf(b, if (before) n else n + 1);
        } else {
            var at = ed.cursor.pos;
            if (!before and at < b.lineEnd(n)) at += grapheme.next(try b.line(n), at - b.lineStart(n));
            const start = at;
            for (0..count) |_| {
                try b.insert(at, text);
                at += text.len;
            }
            // On the last character pasted, or at the start of multi-line text.
            ed.cursor.pos = if (std.mem.indexOfScalar(u8, text, '\n') != null)
                start
            else
                at - (text.len - grapheme.prev(text, text.len));
        }
        try ed.resetWant();
    }

    fn undo(ed: *Editor, count: u32, redo: bool) !void {
        for (0..count) |_| {
            const pos = (if (redo) try ed.buf.redoStep(ed.cursor.pos) else try ed.buf.undoStep(ed.cursor.pos)) orelse {
                try ed.setMessage(true, "Already at {s} change", .{if (redo) "newest" else "oldest"});
                break;
            };
            ed.cursor.pos = pos;
        }
        ed.cursor.pos = try motions.clampNormal(&ed.buf, @min(ed.cursor.pos, ed.buf.len()));
        try ed.resetWant();
    }

    fn repeat(ed: *Editor, count: ?u32) Allocator.Error!void {
        var cmd = ed.last_change orelse return;
        if (count) |c| switch (cmd) {
            .target => |*t| {
                t.args.count = c;
                t.args.has_count = true;
            },
            .put => |*p| p.count = c,
            else => {},
        };
        ed.replaying = true;
        defer ed.replaying = false;
        try ed.run(cmd);
        if (ed.mode == .insert) {
            for (ed.change_keys.items) |k| try ed.insertKey(k);
        }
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
        if (!ed.replaying) try ed.change_keys.append(ed.gpa, key);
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

    /// Keys typed at the `:` or `/` prompt.
    fn promptKey(ed: *Editor, key: input.Key) !void {
        if (key.mods.ctrl or key.mods.alt or key.mods.super) return;
        switch (key.code) {
            .esc => ed.closePrompt(),
            .enter => {
                const mode = ed.mode;
                const prompt = ed.prompt;
                ed.closePrompt();
                if (mode == .command) {
                    try command_line.run(ed, ed.cmdline.items);
                    ed.cursor.pos = try motions.clampNormal(&ed.buf, @min(ed.cursor.pos, ed.buf.len()));
                    return;
                }
                const p = prompt.?;
                // An empty pattern searches for the last one again.
                if (ed.cmdline.items.len > 0) {
                    ed.search_pattern.clearRetainingCapacity();
                    try ed.search_pattern.appendSlice(ed.gpa, ed.cmdline.items);
                    ed.search_whole_word = false;
                }
                ed.search_backward = p.backward;
                try ed.runTarget(p.op, .{ .search = .next }, p.args);
            },
            .backspace => {
                const items = ed.cmdline.items;
                if (items.len == 0) {
                    ed.closePrompt();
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

    fn closePrompt(ed: *Editor) void {
        ed.mode = .normal;
        ed.prompt = null;
    }

    fn resetWant(ed: *Editor) !void {
        const n = ed.buf.lineOf(ed.cursor.pos);
        const text = try ed.buf.line(n);
        ed.cursor.want = grapheme.columnOf(text, ed.cursor.pos - ed.buf.lineStart(n), tab_width);
    }
};

const testing = std.testing;

/// Feeds `keys`, where `<esc>`, `<cr>`, `<bs>` and `<C-r>` name special keys.
fn feed(ed: *Editor, keys: []const u8) !void {
    var i: usize = 0;
    while (i < keys.len) {
        if (std.mem.startsWith(u8, keys[i..], "<C-r>")) {
            i += 5;
            try ed.handleKey(.{ .code = .{ .char = 'r' }, .mods = .{ .ctrl = true } });
            continue;
        }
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

test "undo and redo" {
    var ed = try initText("one two");
    defer ed.deinit();
    try feed(&ed, "dwihello <esc>");
    try expectText(&ed, "hello two");
    try feed(&ed, "u");
    try expectText(&ed, "two");
    try feed(&ed, "u");
    try expectText(&ed, "one two");
    try testing.expect(!ed.buf.isModified());
    try feed(&ed, "u");
    try testing.expectEqualStrings("Already at oldest change", ed.message.items);
    try feed(&ed, "2<C-r>");
    try expectText(&ed, "hello two");
    try feed(&ed, "2u");
    try expectText(&ed, "one two");
}

test "yank and put" {
    var ed = try initText("a\nb");
    defer ed.deinit();
    try feed(&ed, "yyp");
    try expectText(&ed, "a\na\nb");
    try testing.expectEqual(@as(usize, 2), ed.cursor.pos);
    try feed(&ed, "GP");
    try expectText(&ed, "a\na\na\nb");
    try feed(&ed, "ggyw$2p");
    try expectText(&ed, "aaa\na\na\nb");
    try testing.expectEqual(@as(usize, 2), ed.cursor.pos);

    var e2 = try initText("foo bar");
    defer e2.deinit();
    try feed(&e2, "yw$p");
    try expectText(&e2, "foo barfoo ");
    try testing.expectEqual(@as(usize, 10), e2.cursor.pos);
    try feed(&e2, "0x3p");
    try expectText(&e2, "offfo barfoo ");
    try testing.expectEqual(@as(usize, 3), e2.cursor.pos);
    try feed(&e2, "0yb");
    try testing.expectEqual(@as(usize, 0), e2.cursor.pos);
}

test "change and dot repeat" {
    var ed = try initText("one two three four");
    defer ed.deinit();
    try feed(&ed, "cwONE<esc>w.");
    try expectText(&ed, "ONE ONE three four");
    try feed(&ed, "w2.");
    try expectText(&ed, "ONE ONE ONE");
    try feed(&ed, "u");
    try expectText(&ed, "ONE ONE three four");

    var e2 = try initText("a\nb\nc");
    defer e2.deinit();
    try feed(&e2, "ccx<esc>j.");
    try expectText(&e2, "x\nx\nc");
    try feed(&e2, "ggx.");
    try expectText(&e2, "\nx\nc");
    try feed(&e2, "Gox<esc>.");
    try expectText(&e2, "\nx\nc\nx\nx");
}

test "search" {
    var ed = try initText("foo bar\nbar foo\nfoobar");
    defer ed.deinit();
    try feed(&ed, "/foo<cr>");
    try testing.expectEqual(@as(usize, 12), ed.cursor.pos);
    try testing.expectEqualStrings("/foo", ed.message.items);
    try feed(&ed, "n");
    try testing.expectEqual(@as(usize, 16), ed.cursor.pos);
    try feed(&ed, "n");
    try testing.expectEqual(@as(usize, 0), ed.cursor.pos);
    try testing.expectEqualStrings("search hit BOTTOM, continuing at TOP", ed.message.items);
    try feed(&ed, "N");
    try testing.expectEqual(@as(usize, 16), ed.cursor.pos);
    try feed(&ed, "gg*");
    try testing.expectEqual(@as(usize, 12), ed.cursor.pos);
    try feed(&ed, "n");
    try testing.expectEqual(@as(usize, 0), ed.cursor.pos);
    try feed(&ed, "#");
    try testing.expectEqual(@as(usize, 12), ed.cursor.pos);
    try feed(&ed, "?bar<cr>");
    try testing.expectEqual(@as(usize, 8), ed.cursor.pos);
    try feed(&ed, "/zzz<cr>");
    try testing.expectEqualStrings("E486: Pattern not found: zzz", ed.message.items);
    try testing.expectEqual(@as(usize, 8), ed.cursor.pos);

    var e2 = try initText("a b c d");
    defer e2.deinit();
    try feed(&e2, "d/c<cr>");
    try expectText(&e2, "c d");
    try feed(&e2, "/<esc>x");
    try expectText(&e2, " d");
}

test ":noh hides highlighting until the next search" {
    var ed = try initText("a b a");
    defer ed.deinit();
    try feed(&ed, "/a<cr>");
    try testing.expect(ed.highlightPattern() != null);
    try feed(&ed, ":noh<cr>");
    try testing.expectEqual(@as(?search.Pattern, null), ed.highlightPattern());
    try feed(&ed, "n");
    try testing.expect(ed.highlightPattern() != null);
}
