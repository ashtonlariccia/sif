//! Editor state, owned by the main thread.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Buffer = @import("buffer/buffer.zig").Buffer;
const grapheme = @import("buffer/grapheme.zig");
const case = @import("buffer/case.zig");
const input = @import("term/input.zig");
const motions = @import("vim/motions.zig");
const operators = @import("vim/operators.zig");
const textobjects = @import("vim/textobjects.zig");
const pending = @import("vim/pending.zig");
const search = @import("vim/search.zig");
const command_line = @import("vim/command_line.zig");
const tab_width = @import("defaults.zig").tab_width;

pub const Mode = enum { normal, insert, replace, visual, command, search };

/// A `/` or `?` prompt, and the operator waiting for its pattern.
const Prompt = struct {
    op: ?motions.Op,
    args: motions.Args,
    backward: bool,
    /// The prompt was opened from visual mode, which it returns to.
    visual: bool,
};

/// The size of the last visual selection an operator used, so `.` can act
/// on the same amount of text from the cursor.
const VisualSize = struct {
    linewise: bool,
    lines: usize,
    /// Bytes on the last line; for a one-line selection, from its start.
    last_cols: usize,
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
    /// Rows of text on screen, set when drawing.
    view_height: usize = 1,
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
    /// Matches counted by the last search command, while the text is the
    /// same as it was then (`id` is the buffer state).
    search_count: ?struct { count: search.Count, id: u64 } = null,
    /// Every match of the search pattern, kept until the pattern or the text
    /// changes so that `n` does not rescan the buffer.
    matches: std.ArrayList(usize) = .empty,
    matches_id: ?u64 = null,

    /// The last `f F t T`, for `;` and `,`.
    last_find: ?struct { kind: motions.FindKind, ch: u21 } = null,
    /// Lines `<C-d>` and `<C-u>` scroll; set by their count.
    scroll_lines: ?usize = null,

    /// Where visual mode started; the cursor is the other end.
    visual_anchor: usize = 0,
    visual_linewise: bool = false,
    visual_size: VisualSize = .{ .linewise = false, .lines = 1, .last_cols = 1 },

    /// Where the current insert or replace session started, for <C-w> and <C-u>.
    insert_start: usize = 0,
    /// What replace mode overwrote, so Backspace can put it back: for each
    /// typed character, how many bytes it inserted and the bytes it replaced.
    replaced: std.ArrayList(struct { inserted: usize, original: usize }) = .empty,
    replaced_bytes: std.ArrayList(u8) = .empty,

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
        ed.matches.deinit(ed.gpa);
        ed.replaced.deinit(ed.gpa);
        ed.replaced_bytes.deinit(ed.gpa);
    }

    pub fn handleKey(ed: *Editor, key: input.Key) !void {
        switch (ed.mode) {
            .normal => if (ed.pending.feed(key, false)) |cmd| try ed.run(cmd),
            .visual => {
                if (key.code == .esc) {
                    ed.pending = .{};
                    ed.mode = .normal;
                } else if (ed.pending.feed(key, true)) |cmd| try ed.runVisual(cmd);
            },
            .insert => try ed.insertKey(key),
            .replace => try ed.replaceKey(key),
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
        // Match positions and counts belong to the old buffer.
        ed.matches_id = null;
        ed.search_count = null;
        ed.cursor = .{ .pos = 0, .want = 0 };
        ed.top = 0;
        ed.left = 0;
    }

    /// Moves to the first non-blank of line `n` (`:{n}`), recording a jump.
    pub fn gotoLine(ed: *Editor, n: usize) !void {
        try ed.buf.marks.pushJump(ed.gpa, &ed.buf.lines, ed.cursor.pos);
        ed.cursor.pos = try motions.firstNonBlankOf(&ed.buf, @min(n, ed.buf.lineCount() - 1));
        try ed.resetWant();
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

    /// The match count for the statusline, if it still describes the text.
    pub fn searchCount(ed: *const Editor) ?search.Count {
        const c = ed.search_count orelse return null;
        if (ed.search_hidden or c.id != ed.buf.id) return null;
        return c.count;
    }

    pub fn setSearchPattern(ed: *Editor, text: []const u8, whole_word: bool) !void {
        ed.search_pattern.clearRetainingCapacity();
        try ed.search_pattern.appendSlice(ed.gpa, text);
        ed.search_whole_word = whole_word;
        ed.search_hidden = false;
        ed.matches_id = null;
    }

    /// The bytes visual mode has selected.
    pub fn selection(ed: *Editor) !operators.Region {
        const b = &ed.buf;
        const lo = @min(ed.visual_anchor, ed.cursor.pos);
        const hi = @max(ed.visual_anchor, ed.cursor.pos);
        if (ed.visual_linewise) {
            return .{ .start = b.lineStart(b.lineOf(lo)), .end = b.lineEnd(b.lineOf(hi)), .linewise = true };
        }
        const n = b.lineOf(hi);
        var end = hi;
        if (hi < b.lineEnd(n) and !(hi == ed.cursor.pos and ed.cursor.want == std.math.maxInt(usize))) {
            end += grapheme.next(try b.line(n), hi - b.lineStart(n));
        } else if (b.lineEnd(n) < b.len()) {
            // On an empty line, or after `$`: the line break is selected too.
            end = b.lineEnd(n) + 1;
        } else {
            end = b.lineEnd(n);
        }
        return .{ .start = lo, .end = end, .linewise = false };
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
            .command_line => ed.openCommandLine(),
            .replace_char => |r| {
                ed.buf.startStep(ed.cursor.pos);
                const pos = try operators.replaceChars(&ed.buf, ed.cursor.pos, r.count, r.ch) orelse return;
                ed.record(cmd);
                ed.cursor.pos = pos;
                try ed.resetWant();
            },
            .replace_mode => {
                ed.buf.startStep(ed.cursor.pos);
                ed.record(cmd);
                ed.replaced.clearRetainingCapacity();
                ed.replaced_bytes.clearRetainingCapacity();
                ed.insert_start = ed.cursor.pos;
                ed.message.clearRetainingCapacity();
                ed.mode = .replace;
            },
            .join => |j| {
                ed.buf.startStep(ed.cursor.pos);
                const pos = try operators.join(&ed.buf, ed.buf.lineOf(ed.cursor.pos), j.count, j.spaces) orelse return;
                ed.record(cmd);
                ed.cursor.pos = try motions.clampNormal(&ed.buf, pos);
                try ed.resetWant();
            },
            .toggle_char => |count| {
                const b = &ed.buf;
                const n = b.lineOf(ed.cursor.pos);
                const start = b.lineStart(n);
                const text = try b.line(n);
                var end = ed.cursor.pos - start;
                if (end == text.len) return;
                for (0..count) |_| {
                    if (end == text.len) break;
                    end += grapheme.next(text, end);
                }
                b.startStep(ed.cursor.pos);
                ed.record(cmd);
                const new_end = try operators.changeCase(b, .{ .start = ed.cursor.pos, .end = start + end, .linewise = false }, .toggle);
                // After the last character changed, but not past the line end.
                ed.cursor.pos = try motions.clampNormal(b, new_end);
                try ed.resetWant();
            },
            .scroll => |s| try ed.scroll(s.kind, s.count),
            .set_mark => |name| ed.buf.marks.named[name - 'a'] = ed.cursor.pos,
            .jump => |j| {
                const pos = if (j.newer)
                    ed.buf.marks.newer(j.count)
                else
                    try ed.buf.marks.older(ed.gpa, &ed.buf.lines, ed.cursor.pos, j.count);
                ed.cursor.pos = try motions.clampNormal(&ed.buf, @min(pos orelse return, ed.buf.len()));
                try ed.resetWant();
            },
            .visual_mode => |linewise| {
                ed.visual_anchor = ed.cursor.pos;
                ed.visual_linewise = linewise;
                ed.message.clearRetainingCapacity();
                ed.mode = .visual;
            },
            .visual => unreachable,
        }
    }

    fn openCommandLine(ed: *Editor) void {
        ed.cmdline.clearRetainingCapacity();
        ed.message.clearRetainingCapacity();
        ed.mode = .command;
    }

    fn runVisual(ed: *Editor, cmd: pending.Command) !void {
        switch (cmd) {
            .target => |t| {
                if (t.target == .object) {
                    const r = try textobjects.select(&ed.buf, ed.cursor.pos, t.target.object.kind, t.target.object.inner, t.args.count) orelse return;
                    if (r.kind == .linewise) ed.visual_linewise = true;
                    const reg = try operators.region(&ed.buf, r);
                    ed.visual_anchor = reg.start;
                    ed.cursor.pos = try lastChar(&ed.buf, reg);
                    try ed.resetWant();
                    return;
                }
                try ed.runTarget(null, t.target, t.args);
            },
            .visual => |v| try ed.applyVisual(v.action, v.count, null),
            .visual_mode => |linewise| {
                if (linewise == ed.visual_linewise) ed.mode = .normal else ed.visual_linewise = linewise;
            },
            .scroll => |s| try ed.scroll(s.kind, s.count),
            .command_line => ed.openCommandLine(),
            else => {},
        }
    }

    /// Start of the last character of `reg` (the cursor after selecting it).
    fn lastChar(b: *Buffer, reg: operators.Region) !usize {
        if (reg.end <= reg.start) return reg.start;
        const n = b.lineOf(reg.end - 1);
        const start = b.lineStart(n);
        if (reg.end - 1 == b.lineEnd(n)) return reg.end - 1;
        return start + grapheme.prev(try b.line(n), reg.end - start);
    }

    /// Applies an operator key to the visual selection, or with `size` (for
    /// `.`) to that much text from the cursor.
    fn applyVisual(ed: *Editor, action: pending.VisualAction, count: u32, size: ?VisualSize) !void {
        const b = &ed.buf;
        if (size) |s| {
            ed.visual_anchor = ed.cursor.pos;
            ed.visual_linewise = s.linewise;
            const n = @min(b.lineOf(ed.cursor.pos) + s.lines - 1, b.lineCount() - 1);
            const base = if (s.lines == 1) ed.cursor.pos else b.lineStart(n);
            ed.cursor.pos = @min(base + s.last_cols -| 1, b.lineEnd(n));
        }
        var reg = try ed.selection();
        const lo = @min(ed.visual_anchor, ed.cursor.pos);
        ed.mode = .normal;

        const forced_lines = action == .op and action.op.linewise;
        if (forced_lines and !reg.linewise) {
            reg = .{ .start = b.lineStart(b.lineOf(reg.start)), .end = b.lineEnd(b.lineOf(reg.end -| 1)), .linewise = true };
        }
        const first = b.lineOf(reg.start);
        const last = b.lineOf(if (reg.end > reg.start) reg.end - 1 else reg.end);
        ed.visual_size = .{
            .linewise = reg.linewise,
            .lines = last - first + 1,
            .last_cols = if (last == first) reg.end - reg.start else reg.end - b.lineStart(last),
        };
        const is_change = !(action == .op and action.op.op == .yank);
        if (is_change) {
            b.startStep(ed.cursor.pos);
            ed.record(.{ .visual = .{ .action = action, .count = count } });
        }
        switch (action) {
            .op => |o| try ed.applyOp(o.op, reg, lo, count),
            .join => |spaces| {
                const pos = try operators.join(b, first, @max(2, @as(u32, @intCast(last - first + 1))), spaces) orelse return;
                ed.cursor.pos = try motions.clampNormal(b, pos);
                try ed.resetWant();
            },
            .replace => |ch| {
                try operators.replaceRegion(b, reg, ch);
                ed.cursor.pos = try motions.clampNormal(b, reg.start);
                try ed.resetWant();
            },
        }
    }

    fn record(ed: *Editor, cmd: pending.Command) void {
        if (ed.replaying) return;
        ed.last_change = cmd;
        ed.change_keys.clearRetainingCapacity();
    }

    fn isJump(target: pending.Target) bool {
        return switch (target) {
            .motion => |e| e.jump,
            .search, .mark, .screen => true,
            else => false,
        };
    }

    fn runTarget(ed: *Editor, op: ?motions.Op, target: pending.Target, args: motions.Args) !void {
        if (target == .prompt) {
            ed.prompt = .{ .op = op, .args = args, .backward = target.prompt, .visual = ed.mode == .visual };
            ed.openCommandLine();
            ed.mode = .search;
            return;
        }
        const r = try ed.targetRange(target, args) orelse return;
        const o = op orelse {
            if (isJump(target)) try ed.buf.marks.pushJump(ed.gpa, &ed.buf.lines, ed.cursor.pos);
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
        if (o != .yank) {
            ed.buf.startStep(ed.cursor.pos);
            ed.record(.{ .target = .{ .op = o, .target = target, .args = args } });
        }
        try ed.applyOp(o, reg, @min(r.start, r.end), 1);
    }

    /// Runs operator `op` on `reg`. `start` is where yank and case operators
    /// leave the cursor; `times` is how many levels `>` and `<` shift.
    fn applyOp(ed: *Editor, op: motions.Op, reg: operators.Region, start: usize, times: u32) !void {
        const b = &ed.buf;
        switch (op) {
            .yank => {
                try ed.yank(reg);
                ed.cursor.pos = try motions.clampNormal(b, start);
            },
            .delete => {
                try ed.yank(reg);
                ed.cursor.pos = try operators.delete(b, reg);
            },
            .change => {
                try ed.yank(reg);
                ed.cursor.pos = try operators.change(b, reg);
                ed.insert_start = ed.cursor.pos;
                ed.message.clearRetainingCapacity();
                ed.mode = .insert;
            },
            .indent, .outdent => {
                const last = b.lineOf(if (reg.end > reg.start) reg.end - 1 else reg.end);
                ed.cursor.pos = try operators.shift(b, b.lineOf(reg.start), @max(last, b.lineOf(reg.start)), op == .outdent, times);
            },
            .lower, .upper, .toggle_case => {
                const mode: case.Mode = switch (op) {
                    .lower => .lower,
                    .upper => .upper,
                    else => .toggle,
                };
                _ = try operators.changeCase(b, reg, mode);
                ed.cursor.pos = try motions.clampNormal(b, @min(start, b.len()));
            },
        }
        try ed.resetWant();
    }

    fn targetRange(ed: *Editor, target: pending.Target, args: motions.Args) !?motions.Range {
        const b = &ed.buf;
        return switch (target) {
            .motion => |e| e.func(b, ed.cursor, args),
            .lines => ed.currentLines(args.count),
            .search => |k| ed.searchRange(k, args),
            .prompt => unreachable,
            .find => |f| {
                ed.last_find = .{ .kind = f.kind, .ch = f.ch };
                return motions.findChar(b, ed.cursor, args.count, f.kind, f.ch, false);
            },
            .find_repeat => |reverse| {
                const f = ed.last_find orelse return null;
                const kind: motions.FindKind = if (!reverse) f.kind else switch (f.kind) {
                    .f => .F,
                    .F => .f,
                    .t => .T,
                    .T => .t,
                };
                return motions.findChar(b, ed.cursor, args.count, kind, f.ch, true);
            },
            .object => |o| textobjects.select(b, ed.cursor.pos, o.kind, o.inner, args.count),
            .mark => |m| {
                const pos = @min(b.marks.named[m.name - 'a'] orelse {
                    try ed.setMessage(true, "E20: Mark not set", .{});
                    return null;
                }, b.len());
                if (m.exact) return .{ .start = ed.cursor.pos, .end = pos, .kind = .charwise, .inclusive = false };
                return .{ .start = ed.cursor.pos, .end = try motions.firstNonBlankOf(b, b.lineOf(pos)), .kind = .linewise, .inclusive = true };
            },
            .screen => |s| {
                const last = b.lineCount() - 1;
                const top = @min(ed.top, last);
                const bottom = @min(top + ed.view_height - 1, last);
                const n = switch (s) {
                    .top => @min(top + args.count - 1, bottom),
                    .bottom => @max(bottom -| (args.count - 1), top),
                    .middle => top + (bottom - top) / 2,
                };
                return .{ .start = ed.cursor.pos, .end = try motions.firstNonBlankOf(b, n), .kind = .linewise, .inclusive = true };
            },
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
            try ed.setSearchPattern(word.text, true);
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
        if (ed.matches_id != ed.buf.id) {
            ed.matches.clearRetainingCapacity();
            try search.collect(&ed.buf, pat, &ed.matches);
            ed.matches_id = ed.buf.id;
        }
        ed.search_count = .{ .count = search.countAt(ed.matches.items, from), .id = ed.buf.id };
        if (wrapped) {
            const text = if (backward) "search hit TOP, continuing at BOTTOM" else "search hit BOTTOM, continuing at TOP";
            try ed.setMessage(true, "{s}", .{text});
        } else {
            try ed.setMessage(false, "{c}{s}", .{ @as(u8, if (backward) '?' else '/'), pat.text });
        }
        return .{ .start = ed.cursor.pos, .end = from, .kind = .charwise, .inclusive = false };
    }

    fn scroll(ed: *Editor, kind: pending.Scroll, count: ?u32) !void {
        const b = &ed.buf;
        const last = b.lineCount() - 1;
        const h = @max(ed.view_height, 1);
        const line = b.lineOf(ed.cursor.pos);
        var target = line;
        switch (kind) {
            .half_down, .half_up => {
                if (count) |c| ed.scroll_lines = c;
                const amount = ed.scroll_lines orelse @max(h / 2, 1);
                if (kind == .half_down) {
                    if (line == last) return;
                    ed.top = @min(ed.top + amount, last);
                    target = @min(line + amount, last);
                } else {
                    if (line == 0) return;
                    ed.top -|= amount;
                    target = line -| amount;
                }
            },
            .page_down => {
                ed.top = @min(ed.top + (count orelse 1) * @max(h -| 2, 1), last);
                target = @max(line, ed.top);
            },
            .page_up => {
                ed.top -|= (count orelse 1) * @max(h -| 2, 1);
                target = @min(line, ed.top + h - 1);
            },
            .center, .top, .bottom => {
                if (count) |c| target = @min(c -| 1, last);
                ed.top = switch (kind) {
                    .center => target -| h / 2,
                    .top => target,
                    else => target -| (h - 1),
                };
                if (count == null) return;
            },
        }
        ed.cursor.pos = try motions.firstNonBlankOf(b, target);
        try ed.resetWant();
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
            .replace_char => |*r| r.count = c,
            .join => |*j| j.count = c,
            .toggle_char => |*n| n.* = c,
            .visual => |*v| v.count = c,
            else => {},
        };
        ed.replaying = true;
        defer ed.replaying = false;
        if (cmd == .visual) {
            try ed.applyVisual(cmd.visual.action, cmd.visual.count, ed.visual_size);
        } else {
            try ed.run(cmd);
        }
        if (ed.mode == .insert or ed.mode == .replace) {
            for (ed.change_keys.items) |k| try ed.handleKey(k);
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
            .gi => if (b.marks.last_insert) |p| {
                ed.cursor.pos = @min(p, b.len());
            },
        }
        ed.insert_start = ed.cursor.pos;
        ed.message.clearRetainingCapacity();
        ed.mode = .insert;
    }

    /// Leaves insert or replace mode: the cursor steps back onto the last
    /// character typed, like vim.
    fn leaveInsert(ed: *Editor) !void {
        const b = &ed.buf;
        b.marks.last_insert = ed.cursor.pos;
        ed.mode = .normal;
        const n = b.lineOf(ed.cursor.pos);
        const start = b.lineStart(n);
        if (ed.cursor.pos > start) {
            ed.cursor.pos = start + grapheme.prev(try b.line(n), ed.cursor.pos - start);
        }
        try ed.resetWant();
    }

    fn insertKey(ed: *Editor, key: input.Key) !void {
        if (!ed.replaying) try ed.change_keys.append(ed.gpa, key);
        if (key.mods.alt or key.mods.super) return;
        if (key.mods.ctrl) {
            if (key.code != .char) return;
            switch (key.code.char) {
                'h' => try ed.backspace(),
                'w' => try ed.deleteBefore(.word),
                'u' => try ed.deleteBefore(.line),
                else => return,
            }
            return ed.resetWant();
        }
        switch (key.code) {
            .esc => return ed.leaveInsert(),
            .left, .right, .up, .down => return ed.arrow(key.code, .{ .insert = .i }),
            .enter => try ed.insertText("\n"),
            .tab => try ed.insertText("\t"),
            .backspace => try ed.backspace(),
            .char => |c| {
                var utf8: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(c, &utf8) catch unreachable;
                try ed.insertText(utf8[0..len]);
            },
            else => return,
        }
        try ed.resetWant();
    }

    /// An arrow key in insert or replace mode moves the cursor and, like vim,
    /// ends the undo step and the text `.` repeats: what follows is a new
    /// insert (`restart`).
    fn arrow(ed: *Editor, code: input.Code, restart: pending.Command) !void {
        const b = &ed.buf;
        const n = b.lineOf(ed.cursor.pos);
        const start = b.lineStart(n);
        const col = ed.cursor.pos - start;
        switch (code) {
            .left => if (col > 0) {
                ed.cursor.pos = start + grapheme.prev(try b.line(n), col);
            },
            .right => if (ed.cursor.pos < b.lineEnd(n)) {
                ed.cursor.pos += grapheme.next(try b.line(n), col);
            },
            .up, .down => {
                const target = if (code == .up) n -| 1 else @min(n + 1, b.lineCount() - 1);
                ed.cursor.pos = b.lineStart(target) + grapheme.byteAtColumn(try b.line(target), ed.cursor.want, tab_width);
            },
            else => unreachable,
        }
        if (code == .left or code == .right) try ed.resetWant();
        b.startStep(ed.cursor.pos);
        ed.insert_start = ed.cursor.pos;
        ed.replaced.clearRetainingCapacity();
        ed.replaced_bytes.clearRetainingCapacity();
        ed.record(restart);
    }

    fn insertText(ed: *Editor, text: []const u8) !void {
        try ed.buf.insert(ed.cursor.pos, text);
        ed.cursor.pos += text.len;
    }

    fn deleteBack(ed: *Editor, from: usize) !void {
        try ed.buf.delete(from, ed.cursor.pos);
        ed.cursor.pos = from;
        ed.insert_start = @min(ed.insert_start, from);
    }

    fn backspace(ed: *Editor) !void {
        const b = &ed.buf;
        if (ed.cursor.pos == 0) return;
        const n = b.lineOf(ed.cursor.pos);
        const start = b.lineStart(n);
        const from = if (ed.cursor.pos == start)
            ed.cursor.pos - 1
        else
            start + grapheme.prev(try b.line(n), ed.cursor.pos - start);
        try ed.deleteBack(from);
    }

    /// <C-w> (a word) and <C-u> (the line) in insert mode. Both stop once at
    /// the point where this insert started, like vim, and join lines at a
    /// line start.
    fn deleteBefore(ed: *Editor, what: enum { word, line }) !void {
        const b = &ed.buf;
        const n = b.lineOf(ed.cursor.pos);
        const start = b.lineStart(n);
        if (ed.cursor.pos == start) return ed.backspace();
        const text = try b.line(n);
        const col = ed.cursor.pos - start;
        var to: usize = switch (what) {
            .line => blk: {
                const indent = (try motions.firstNonBlankOf(b, n)) - start;
                break :blk if (col > indent) indent else 0;
            },
            .word => blk: {
                var c = col;
                while (c > 0 and (text[c - 1] == ' ' or text[c - 1] == '\t')) c -= 1;
                if (c == 0) break :blk 0;
                const p = grapheme.prev(text, c);
                const word = isWordAt(text, p);
                c = p;
                while (c > 0) {
                    const q = grapheme.prev(text, c);
                    if (text[q] == ' ' or text[q] == '\t' or isWordAt(text, q) != word) break;
                    c = q;
                }
                break :blk c;
            },
        };
        if (ed.insert_start > start and ed.insert_start < ed.cursor.pos and start + to < ed.insert_start) {
            to = ed.insert_start - start;
        }
        try ed.deleteBack(start + to);
    }

    fn isWordAt(text: []const u8, i: usize) bool {
        return motions.isWordChar(grapheme.decode(text[i..]).cp orelse return true);
    }

    fn replaceKey(ed: *Editor, key: input.Key) !void {
        if (!ed.replaying) try ed.change_keys.append(ed.gpa, key);
        const b = &ed.buf;
        if (key.mods.ctrl or key.mods.alt or key.mods.super) return;
        var utf8: [4]u8 = undefined;
        const typed: []const u8 = switch (key.code) {
            .esc => return ed.leaveInsert(),
            .left, .right, .up, .down => return ed.arrow(key.code, .replace_mode),
            .backspace => {
                const r = ed.replaced.pop() orelse {
                    // Before the replaced text Backspace only moves left.
                    if (ed.cursor.pos > ed.buf.lineStart(b.lineOf(ed.cursor.pos))) {
                        const n = b.lineOf(ed.cursor.pos);
                        ed.cursor.pos = b.lineStart(n) + grapheme.prev(try b.line(n), ed.cursor.pos - b.lineStart(n));
                    }
                    return ed.resetWant();
                };
                const original = ed.replaced_bytes.items[ed.replaced_bytes.items.len - r.original ..];
                ed.cursor.pos -= r.inserted;
                try b.delete(ed.cursor.pos, ed.cursor.pos + r.inserted);
                try b.insert(ed.cursor.pos, original);
                ed.replaced_bytes.shrinkRetainingCapacity(ed.replaced_bytes.items.len - r.original);
                return ed.resetWant();
            },
            .enter => "\n",
            .tab => "\t",
            .char => |c| utf8[0 .. std.unicode.utf8Encode(c, &utf8) catch unreachable],
            else => return,
        };
        const n = b.lineOf(ed.cursor.pos);
        const col = ed.cursor.pos - b.lineStart(n);
        const text = try b.line(n);
        // A line break is inserted, not typed over a character.
        const over = if (typed[0] != '\n' and col < text.len) grapheme.next(text, col) else 0;
        try ed.replaced_bytes.appendSlice(ed.gpa, text[col..][0..over]);
        try ed.replaced.append(ed.gpa, .{ .inserted = typed.len, .original = over });
        try b.delete(ed.cursor.pos, ed.cursor.pos + over);
        try ed.insertText(typed);
        try ed.resetWant();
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
                if (p.visual) ed.mode = .visual;
                // An empty pattern searches for the last one again.
                if (ed.cmdline.items.len > 0) try ed.setSearchPattern(ed.cmdline.items, false);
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
        ed.mode = if (ed.prompt) |p| (if (p.visual) .visual else .normal) else .normal;
        ed.prompt = null;
    }

    fn resetWant(ed: *Editor) !void {
        const n = ed.buf.lineOf(ed.cursor.pos);
        const text = try ed.buf.line(n);
        ed.cursor.want = grapheme.columnOf(text, ed.cursor.pos - ed.buf.lineStart(n), tab_width);
    }
};

const testing = std.testing;

/// Feeds `keys`, where `<esc>`, `<cr>`, `<bs>`, `<tab>` and `<C-x>` name
/// special keys.
fn feed(ed: *Editor, keys: []const u8) !void {
    var i: usize = 0;
    while (i < keys.len) {
        if (std.mem.startsWith(u8, keys[i..], "<C-") and i + 4 < keys.len and keys[i + 4] == '>') {
            try ed.handleKey(.{ .code = .{ .char = keys[i + 3] }, .mods = .{ .ctrl = true } });
            i += 5;
            continue;
        }
        const specials = .{
            .{ "<esc>", input.Code.esc },
            .{ "<cr>", input.Code.enter },
            .{ "<bs>", input.Code.backspace },
            .{ "<tab>", input.Code.tab },
        };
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

test "f t ; , with operators" {
    var ed = try initText("a,b,c,d");
    defer ed.deinit();
    try feed(&ed, "f,;");
    try testing.expectEqual(@as(usize, 3), ed.cursor.pos);
    try feed(&ed, ",");
    try testing.expectEqual(@as(usize, 1), ed.cursor.pos);
    try feed(&ed, "0dt,");
    try expectText(&ed, ",b,c,d");
    // The ',' under the cursor does not count.
    try feed(&ed, "2df,");
    try expectText(&ed, "d");
    try feed(&ed, "u0ct,x<esc>");
    try expectText(&ed, "x,c,d");
}

test "text objects with operators" {
    var ed = try initText("foo(a, b) \"str\" end");
    defer ed.deinit();
    try feed(&ed, "fadi(");
    try expectText(&ed, "foo() \"str\" end");
    try feed(&ed, "fsci\"x<esc>");
    try expectText(&ed, "foo() \"x\" end");
    // No white space on either side of "foo": only the word goes.
    try feed(&ed, "0daw");
    try expectText(&ed, "() \"x\" end");
    try feed(&ed, "$yiw0P");
    try expectText(&ed, "end() \"x\" end");

    var e2 = try initText("a\nb\n\nc");
    defer e2.deinit();
    try feed(&e2, "dap");
    try expectText(&e2, "c");
}

test "visual mode" {
    var ed = try initText("one two\nthree\nfour\nfive");
    defer ed.deinit();
    try feed(&ed, "vlld");
    try expectText(&ed, " two\nthree\nfour\nfive");
    try testing.expectEqual(Mode.normal, ed.mode);
    try feed(&ed, "jVjd");
    try expectText(&ed, " two\nfive");
    try feed(&ed, "uVy");
    try testing.expect(ed.register_linewise);
    try feed(&ed, "gg0v$d");
    try expectText(&ed, "three\nfour\nfive");
    try feed(&ed, "viwgU");
    try expectText(&ed, "THREE\nfour\nfive");
    try feed(&ed, "Vj>");
    try expectText(&ed, "\tTHREE\n\tfour\nfive");
    try feed(&ed, "Vjr-");
    try expectText(&ed, "------\n-----\nfive");
    try feed(&ed, "VjJ");
    try expectText(&ed, "------ -----\nfive");
    try feed(&ed, "vV<esc>");
    try testing.expectEqual(Mode.normal, ed.mode);
}

test "visual repeat acts on the same amount of text" {
    var ed = try initText("a\nb\nc\nd\ne");
    defer ed.deinit();
    try feed(&ed, "Vjd.");
    try expectText(&ed, "e");
    var e2 = try initText("abcdefgh");
    defer e2.deinit();
    try feed(&e2, "vlld.");
    try expectText(&e2, "gh");
}

test "replace mode" {
    var ed = try initText("abcd");
    defer ed.deinit();
    try feed(&ed, "lRxyz!<bs><bs><esc>");
    try expectText(&ed, "axyd");
    try testing.expectEqual(@as(usize, 2), ed.cursor.pos);
    try feed(&ed, "u");
    try expectText(&ed, "abcd");
    try feed(&ed, "A efgh<esc>0R12<esc>w.");
    try expectText(&ed, "12cd 12gh");
}

test "J gJ ~ X s S D C Y" {
    var ed = try initText("ab\n  cd\nef");
    defer ed.deinit();
    try feed(&ed, "J");
    try expectText(&ed, "ab cd\nef");
    try testing.expectEqual(@as(usize, 2), ed.cursor.pos);
    try feed(&ed, "gJ");
    try expectText(&ed, "ab cdef");
    try feed(&ed, "0~~");
    try expectText(&ed, "AB cdef");
    try testing.expectEqual(@as(usize, 2), ed.cursor.pos);
    try feed(&ed, "$X");
    try expectText(&ed, "AB cdf");
    try feed(&ed, "0sz<esc>");
    try expectText(&ed, "zB cdf");
    try feed(&ed, "wD");
    try expectText(&ed, "zB ");
    try feed(&ed, "0Cnew<esc>");
    try expectText(&ed, "new");
    try feed(&ed, "Yp");
    try expectText(&ed, "new\nnew");
    try feed(&ed, "Sx<esc>");
    try expectText(&ed, "new\nx");
}

test "shift and case operators" {
    var ed = try initText("a\nb\nc");
    defer ed.deinit();
    try feed(&ed, "2>>");
    try expectText(&ed, "\ta\n\tb\nc");
    try feed(&ed, ">j.");
    try expectText(&ed, "\t\t\ta\n\t\t\tb\nc");
    try feed(&ed, "<G");
    try expectText(&ed, "\t\ta\n\t\tb\nc");
    try feed(&ed, "GgUU");
    try expectText(&ed, "\t\ta\n\t\tb\nC");
    try feed(&ed, "ggg~j");
    try expectText(&ed, "\t\tA\n\t\tB\nC");
    try feed(&ed, "guG");
    try expectText(&ed, "\t\ta\n\t\tb\nc");
}

test "marks and jumps" {
    var ed = try initText("a\n  b\nc\nd");
    defer ed.deinit();
    try feed(&ed, "jlmaG");
    try testing.expectEqual(@as(usize, 8), ed.cursor.pos);
    try feed(&ed, "'a");
    try testing.expectEqual(@as(usize, 4), ed.cursor.pos);
    try feed(&ed, "G`a");
    try testing.expectEqual(@as(usize, 3), ed.cursor.pos);
    try feed(&ed, "gg<C-o>");
    try testing.expectEqual(@as(usize, 3), ed.cursor.pos);
    try feed(&ed, "<C-o>");
    try testing.expectEqual(@as(usize, 8), ed.cursor.pos);
    try feed(&ed, "<tab>");
    try testing.expectEqual(@as(usize, 3), ed.cursor.pos);
    try feed(&ed, "`z");
    try testing.expectEqualStrings("E20: Mark not set", ed.message.items);
    // Marks follow edits above them.
    try feed(&ed, "ggOnew<esc>'a");
    try testing.expectEqual(@as(usize, 8), ed.cursor.pos);
    try feed(&ed, "ggd'a");
    try expectText(&ed, "c\nd");
}

test "screen motions and scrolling" {
    var ed = try initText("0\n1\n2\n3\n4\n5\n6\n7\n8\n9");
    defer ed.deinit();
    ed.view_height = 4;
    try feed(&ed, "L");
    try testing.expectEqual(@as(usize, 3), ed.buf.lineOf(ed.cursor.pos));
    try feed(&ed, "M");
    try testing.expectEqual(@as(usize, 1), ed.buf.lineOf(ed.cursor.pos));
    try feed(&ed, "<C-d>");
    try testing.expectEqual(@as(usize, 2), ed.top);
    try testing.expectEqual(@as(usize, 3), ed.buf.lineOf(ed.cursor.pos));
    try feed(&ed, "<C-f>");
    try testing.expectEqual(@as(usize, 4), ed.top);
    try testing.expectEqual(@as(usize, 4), ed.buf.lineOf(ed.cursor.pos));
    try feed(&ed, "<C-u>");
    try testing.expectEqual(@as(usize, 2), ed.top);
    try feed(&ed, "<C-b>");
    try testing.expectEqual(@as(usize, 0), ed.top);
    try feed(&ed, "Gzz");
    try testing.expectEqual(@as(usize, 7), ed.top);
    try feed(&ed, "zt");
    try testing.expectEqual(@as(usize, 9), ed.top);
    try feed(&ed, "5zb");
    try testing.expectEqual(@as(usize, 1), ed.top);
    try testing.expectEqual(@as(usize, 4), ed.buf.lineOf(ed.cursor.pos));
    try feed(&ed, "2H");
    try testing.expectEqual(@as(usize, 2), ed.buf.lineOf(ed.cursor.pos));
}

test "gi and insert-mode deletes" {
    var ed = try initText("foo bar");
    defer ed.deinit();
    try feed(&ed, "A baz qux<C-w><esc>");
    try expectText(&ed, "foo bar baz ");
    try feed(&ed, "0gi!<esc>");
    try expectText(&ed, "foo bar baz !");
    // <C-u> stops once where the insert started, then deletes the rest.
    try feed(&ed, "A new<C-u><esc>");
    try expectText(&ed, "foo bar baz !");
    try feed(&ed, "A<C-u><esc>");
    try expectText(&ed, "");
    try feed(&ed, "ia<cr>b<C-h><C-h><esc>");
    try expectText(&ed, "a");
}

test "paragraph motions with operators" {
    var ed = try initText("a\nb\n\nc");
    defer ed.deinit();
    try feed(&ed, "d}");
    try expectText(&ed, "\nc");
    try feed(&ed, "u}d{");
    try expectText(&ed, "\nc");
}

test "arrow keys" {
    var ed = try initText("abc\nde");
    defer ed.deinit();
    try feed(&ed, "x");
    try ed.handleKey(.{ .code = .right });
    try ed.handleKey(.{ .code = .down });
    try testing.expectEqual(@as(usize, 4), ed.cursor.pos);
    try ed.handleKey(.{ .code = .up });
    try feed(&ed, "d");
    try ed.handleKey(.{ .code = .left });
    try expectText(&ed, "c\nde");

    // In insert mode an arrow starts a new undo step, and `.` repeats only
    // what was typed after it.
    try feed(&ed, "Ax");
    try ed.handleKey(.{ .code = .left });
    try feed(&ed, "y<esc>");
    try expectText(&ed, "cyx\nde");
    try feed(&ed, "u");
    try expectText(&ed, "cx\nde");
    try feed(&ed, "j.");
    try expectText(&ed, "cx\ndye");
}

test "search count" {
    var ed = try initText("a x a\nx a");
    defer ed.deinit();
    try feed(&ed, "/a<cr>");
    try testing.expectEqual(search.Count{ .index = 2, .total = 3 }, ed.searchCount().?);
    try feed(&ed, "n");
    try testing.expectEqual(search.Count{ .index = 3, .total = 3 }, ed.searchCount().?);
    try feed(&ed, "x");
    try testing.expectEqual(@as(?search.Count, null), ed.searchCount());
    try feed(&ed, "N:noh<cr>");
    try testing.expectEqual(@as(?search.Count, null), ed.searchCount());
}
