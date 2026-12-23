//! Normal- and visual-mode key parser: collects counts, an operator, prefix
//! keys and character arguments until a command is complete.

const std = @import("std");
const input = @import("../term/input.zig");
const motions = @import("motions.zig");
const textobjects = @import("textobjects.zig");
const surround = @import("surround.zig");
const Op = motions.Op;

pub const Insert = enum { i, a, I, A, o, O, gi };

/// `n N * #`.
pub const SearchKey = enum { next, prev, star, hash };

pub const Screen = enum { top, middle, bottom };

/// What a motion or an operator acts on.
pub const Target = union(enum) {
    motion: *const motions.Entry,
    /// `dd`, `cc`, `>>`, ...: whole lines from the cursor.
    lines,
    search: SearchKey,
    /// `/` or `?`: the pattern is typed next. True for `?`.
    prompt: bool,
    find: struct { kind: motions.FindKind, ch: u21 },
    /// `;`, or `,` when true.
    find_repeat: bool,
    object: struct { kind: textobjects.Kind, inner: bool },
    /// `` `a `` (exact) or `'a` (first non-blank of the line).
    mark: struct { name: u8, exact: bool },
    /// `H M L`.
    screen: Screen,
};

pub const Scroll = enum { half_down, half_up, page_down, page_up, center, top, bottom };

/// What an operator key does to the visual selection.
pub const VisualAction = union(enum) {
    op: struct { op: Op, linewise: bool },
    join: bool,
    replace: u21,
    /// `S{ch}` (vim-surround).
    surround: u8,
    /// Visual-block `I` (false) and `A` (true).
    block_insert: bool,
};

pub const VisualKind = enum { char, line, block };

pub const Command = union(enum) {
    /// Moves the cursor, or applies `op` when it is set.
    target: struct { op: ?Op, target: Target, args: motions.Args },
    visual: struct { action: VisualAction, count: u32 },
    insert: Insert,
    put: struct { before: bool, count: u32 },
    undo: u32,
    redo: u32,
    /// `.`, with the count that replaces the original one.
    repeat: ?u32,
    command_line,
    replace_char: struct { ch: u21, count: u32 },
    replace_mode,
    /// `J` (true: adjust white space) and `gJ`.
    join: struct { spaces: bool, count: u32 },
    toggle_char: u32,
    /// The count is a line number for `zz zt zb`, a line count otherwise.
    scroll: struct { kind: Scroll, count: ?u32 },
    set_mark: u8,
    jump: struct { newer: bool, count: u32 },
    /// `v V <C-v>`.
    visual_mode: VisualKind,
    /// Visual `o`.
    swap_ends,
    /// `gv`.
    reselect,
    /// vim-surround's `ds{target}` (`with` null) and `cs{target}{with}`.
    surround: struct { target: u8, with: ?u8, count: u32 },
    /// vim-surround's `ys{motion}{ch}` and `yss{ch}`.
    surround_add: struct { target: Target, args: motions.Args, ch: u8 },
    /// `<Space>f`.
    picker,
    /// `<Space>|`: the ruler at column 80.
    ruler,
    /// `gd`: the language server's definition of the symbol at the cursor.
    definition,
    /// `K`: the language server's hover text for it.
    hover,
    /// `]d` `[d`: the next or previous diagnostic's start.
    diagnostic: struct { next: bool, count: u32 },
};

const CharArg = enum { f, F, t, T, r, m, backtick, quote, surround_target, surround_with, surround_add, surround_visual };

const max_count = 99_999_999;

pub const Pending = struct {
    count: ?u32 = null,
    op_count: ?u32 = null,
    op: ?Op = null,
    /// A prefix key (`g`, `z`, `i`, `a`) waiting for the next one.
    prefix: ?u8 = null,
    char_arg: ?CharArg = null,
    /// `ys` was typed: the target is followed by the replacement.
    surround: bool = false,
    /// The target of `cs`, waiting for the replacement.
    surround_target: u8 = 0,
    /// The motion of `ys`, waiting for the replacement.
    saved: ?struct { target: Target, args: motions.Args } = null,

    /// Feeds one key. Returns a command once one is complete.
    pub fn feed(p: *Pending, key: input.Key, visual: bool) ?Command {
        if (p.char_arg) |arg| {
            const plain = !key.mods.ctrl and !key.mods.alt and !key.mods.super;
            const ch: u21 = switch (key.code) {
                .char => |c| if (plain) c else return p.cancel(),
                .tab => '\t',
                .enter => if (arg == .r) '\n' else return p.cancel(),
                else => return p.cancel(),
            };
            return p.charArg(arg, ch, visual);
        }
        if (key.mods.ctrl and !key.mods.alt and !key.mods.super and key.code == .char) {
            return p.ctrlKey(key.code.char, visual);
        }
        // Without the kitty protocol, <C-i> arrives as Tab.
        if (key.code == .tab and @as(u4, @bitCast(key.mods)) == 0) return p.ctrlKey('i', visual);
        // Arrow keys are h l k j.
        const arrow: ?u8 = if (@as(u4, @bitCast(key.mods)) != 0) null else switch (key.code) {
            .left => 'h',
            .right => 'l',
            .up => 'k',
            .down => 'j',
            else => null,
        };
        const c = arrow orelse char(key) orelse return p.cancel();

        if (p.prefix == null and ((c >= '1' and c <= '9') or (c == '0' and p.count != null))) {
            p.count = @min(max_count, (p.count orelse 0) * 10 + (c - '0'));
            return null;
        }
        if (p.prefix) |first| return p.second(first, c, visual);

        if (c == 'g' or ((c == 'z' or c == ' ' or c == '[' or c == ']') and p.op == null and !visual) or ((c == 'i' or c == 'a') and (p.op != null or visual))) {
            p.prefix = c;
            return null;
        }
        const arg: ?CharArg = switch (c) {
            'f' => .f,
            'F' => .F,
            't' => .t,
            'T' => .T,
            'r' => if (p.op == null) .r else null,
            'm' => if (p.op == null and !visual) .m else null,
            '`' => .backtick,
            '\'' => .quote,
            else => null,
        };
        if (arg) |a| {
            p.char_arg = a;
            return null;
        }
        if (c == 's' and !visual and p.op != null) {
            if (p.op == .yank) {
                if (p.surround) return p.finish(.lines);
                p.surround = true;
                return null;
            }
            if ((p.op == .delete or p.op == .change) and p.count == null) {
                p.char_arg = .surround_target;
                return null;
            }
        }
        if (visual and c == 'S' and p.op == null) {
            p.char_arg = .surround_visual;
            return null;
        }
        if (p.op) |op| if (c == opChar(op)) return p.finish(.lines);
        if (visual) {
            if (p.visualKey(c)) |cmd| return cmd;
        } else if (p.op == null) {
            if (p.simple(c)) |cmd| {
                p.* = .{};
                return cmd;
            }
            const op: ?Op = switch (c) {
                'd' => .delete,
                'c' => .change,
                'y' => .yank,
                '>' => .indent,
                '<' => .outdent,
                '=' => .reindent,
                else => null,
            };
            if (op) |o| return p.startOp(o);
        }
        const target: ?Target = switch (c) {
            '/' => .{ .prompt = false },
            '?' => .{ .prompt = true },
            'n' => .{ .search = .next },
            'N' => .{ .search = .prev },
            '*' => .{ .search = .star },
            '#' => .{ .search = .hash },
            ';' => .{ .find_repeat = false },
            ',' => .{ .find_repeat = true },
            'H' => .{ .screen = .top },
            'M' => .{ .screen = .middle },
            'L' => .{ .screen = .bottom },
            else => if (motions.find(&.{c})) |e| .{ .motion = e } else null,
        };
        if (target) |t| return p.finish(t);
        return p.cancel();
    }

    fn cancel(p: *Pending) ?Command {
        p.* = .{};
        return null;
    }

    fn startOp(p: *Pending, op: Op) ?Command {
        p.op = op;
        p.op_count = p.count;
        p.count = null;
        p.prefix = null;
        return null;
    }

    fn ctrlKey(p: *Pending, c: u21, visual: bool) ?Command {
        const idle = p.op == null and p.prefix == null;
        const count = p.count;
        p.* = .{};
        if (!idle) return null;
        return switch (c) {
            'r' => if (visual) null else .{ .redo = count orelse 1 },
            'd' => .{ .scroll = .{ .kind = .half_down, .count = count } },
            'u' => .{ .scroll = .{ .kind = .half_up, .count = count } },
            'f' => .{ .scroll = .{ .kind = .page_down, .count = count } },
            'b' => .{ .scroll = .{ .kind = .page_up, .count = count } },
            'o' => if (visual) null else .{ .jump = .{ .newer = false, .count = count orelse 1 } },
            'i' => if (visual) null else .{ .jump = .{ .newer = true, .count = count orelse 1 } },
            'v' => .{ .visual_mode = .block },
            else => null,
        };
    }

    fn charArg(p: *Pending, arg: CharArg, ch: u21, visual: bool) ?Command {
        const count = p.count orelse 1;
        switch (arg) {
            .f, .F, .t, .T => {
                const kind: motions.FindKind = switch (arg) {
                    .f => .f,
                    .F => .F,
                    .t => .t,
                    else => .T,
                };
                return p.finish(.{ .find = .{ .kind = kind, .ch = ch } });
            },
            .r => {
                p.* = .{};
                if (visual) return .{ .visual = .{ .action = .{ .replace = ch }, .count = count } };
                return .{ .replace_char = .{ .ch = ch, .count = count } };
            },
            .m => {
                p.* = .{};
                if (ch < 'a' or ch > 'z') return null;
                return .{ .set_mark = @intCast(ch) };
            },
            .backtick, .quote => {
                if (ch < 'a' or ch > 'z') return p.cancel();
                return p.finish(.{ .mark = .{ .name = @intCast(ch), .exact = arg == .backtick } });
            },
            .surround_target => {
                if (ch > 0x7f) return p.cancel();
                const n = p.op_count orelse 1;
                if (p.op == .change) {
                    p.surround_target = @intCast(ch);
                    p.char_arg = .surround_with;
                    return null;
                }
                p.* = .{};
                return .{ .surround = .{ .target = @intCast(ch), .with = null, .count = n } };
            },
            .surround_with, .surround_add, .surround_visual => {
                if (surround.marks(ch) == null) return p.cancel();
                const with: u8 = @intCast(ch);
                const saved = p.*;
                p.* = .{};
                return switch (arg) {
                    .surround_with => .{ .surround = .{ .target = saved.surround_target, .with = with, .count = saved.op_count orelse 1 } },
                    .surround_add => .{ .surround_add = .{ .target = saved.saved.?.target, .args = saved.saved.?.args, .ch = with } },
                    else => .{ .visual = .{ .action = .{ .surround = with }, .count = saved.count orelse 1 } },
                };
            },
        }
    }

    /// The key after a prefix (`g`, `z`, `i`, `a`).
    fn second(p: *Pending, first: u8, c: u8, visual: bool) ?Command {
        p.prefix = null;
        switch (first) {
            'g' => {
                const case_op: ?Op = switch (c) {
                    'u' => .lower,
                    'U' => .upper,
                    '~' => .toggle_case,
                    else => null,
                };
                if (case_op) |op| {
                    if (p.op) |cur| return if (cur == op) p.finish(.lines) else p.cancel();
                    if (visual) return p.visualOp(op, false);
                    return p.startOp(op);
                }
                if (c == 'J') {
                    if (p.op != null) return p.cancel();
                    const count = p.count orelse 1;
                    p.* = .{};
                    if (visual) return .{ .visual = .{ .action = .{ .join = false }, .count = count } };
                    return .{ .join = .{ .spaces = false, .count = count } };
                }
                if (c == 'i' and p.op == null and !visual) {
                    p.* = .{};
                    return .{ .insert = .gi };
                }
                if (c == 'v' and p.op == null and !visual) {
                    p.* = .{};
                    return .reselect;
                }
                if (c == 'd' and p.op == null and !visual) {
                    p.* = .{};
                    return .definition;
                }
                const e = motions.find(&.{ 'g', c }) orelse return p.cancel();
                return p.finish(.{ .motion = e });
            },
            'z' => {
                const kind: Scroll = switch (c) {
                    'z' => .center,
                    't' => .top,
                    'b' => .bottom,
                    else => return p.cancel(),
                };
                const count = p.count;
                p.* = .{};
                return .{ .scroll = .{ .kind = kind, .count = count } };
            },
            ' ' => {
                p.* = .{};
                return switch (c) {
                    'f' => .picker,
                    '|' => .ruler,
                    else => null,
                };
            },
            '[', ']' => {
                const count = p.count orelse 1;
                p.* = .{};
                return if (c == 'd') .{ .diagnostic = .{ .next = first == ']', .count = count } } else null;
            },
            else => {
                const kind = textobjects.fromKey(c) orelse return p.cancel();
                return p.finish(.{ .object = .{ .kind = kind, .inner = first == 'i' } });
            },
        }
    }

    /// Operator keys in visual mode act on the selection at once.
    fn visualKey(p: *Pending, c: u8) ?Command {
        const count = p.count orelse 1;
        const cmd: Command = switch (c) {
            'd', 'x' => return p.visualOp(.delete, false),
            'D', 'X' => return p.visualOp(.delete, true),
            'c', 's' => return p.visualOp(.change, false),
            'C', 'R' => return p.visualOp(.change, true),
            'y' => return p.visualOp(.yank, false),
            'Y' => return p.visualOp(.yank, true),
            '>' => return p.visualOp(.indent, false),
            '<' => return p.visualOp(.outdent, false),
            '=' => return p.visualOp(.reindent, false),
            '~' => return p.visualOp(.toggle_case, false),
            'u' => return p.visualOp(.lower, false),
            'U' => return p.visualOp(.upper, false),
            'I' => .{ .visual = .{ .action = .{ .block_insert = false }, .count = count } },
            'A' => .{ .visual = .{ .action = .{ .block_insert = true }, .count = count } },
            'o' => .swap_ends,
            'J' => .{ .visual = .{ .action = .{ .join = true }, .count = count } },
            'v' => .{ .visual_mode = .char },
            'V' => .{ .visual_mode = .line },
            ':' => .command_line,
            else => return null,
        };
        p.* = .{};
        return cmd;
    }

    fn visualOp(p: *Pending, op: Op, linewise: bool) ?Command {
        const count = p.count orelse 1;
        p.* = .{};
        return .{ .visual = .{ .action = .{ .op = .{ .op = op, .linewise = linewise } }, .count = count } };
    }

    /// Commands that take no operator or motion.
    fn simple(p: *const Pending, c: u8) ?Command {
        const count = p.count orelse 1;
        return switch (c) {
            'i' => .{ .insert = .i },
            'a' => .{ .insert = .a },
            'I' => .{ .insert = .I },
            'A' => .{ .insert = .A },
            'o' => .{ .insert = .o },
            'O' => .{ .insert = .O },
            'p' => .{ .put = .{ .before = false, .count = count } },
            'P' => .{ .put = .{ .before = true, .count = count } },
            'u' => .{ .undo = count },
            '.' => .{ .repeat = p.count },
            ':' => .command_line,
            'R' => .replace_mode,
            '~' => .{ .toggle_char = count },
            'J' => .{ .join = .{ .spaces = true, .count = count } },
            'v' => .{ .visual_mode = .char },
            'V' => .{ .visual_mode = .line },
            'K' => .hover,
            // Shorthands for an operator and a motion.
            'x' => p.opCmd(.delete, .{ .motion = motions.find("l").? }),
            'X' => p.opCmd(.delete, .{ .motion = motions.find("h").? }),
            's' => p.opCmd(.change, .{ .motion = motions.find("l").? }),
            'S' => p.opCmd(.change, .lines),
            'D' => p.opCmd(.delete, .{ .motion = motions.find("$").? }),
            'C' => p.opCmd(.change, .{ .motion = motions.find("$").? }),
            'Y' => p.opCmd(.yank, .lines),
            else => null,
        };
    }

    fn opCmd(p: *const Pending, op: Op, target: Target) Command {
        return .{ .target = .{ .op = op, .target = target, .args = .{
            .count = p.count orelse 1,
            .has_count = p.count != null,
            .op = op,
        } } };
    }

    fn finish(p: *Pending, target: Target) ?Command {
        const args: motions.Args = .{
            .count = @min(max_count, (p.op_count orelse 1) * (p.count orelse 1)),
            .has_count = p.count != null or p.op_count != null,
            .op = p.op,
        };
        if (p.surround) {
            // `ys` takes a motion or text object, not a search prompt.
            if (target == .prompt) return p.cancel();
            p.* = .{ .char_arg = .surround_add, .saved = .{ .target = target, .args = args } };
            return null;
        }
        const op = p.op;
        p.* = .{};
        return .{ .target = .{ .op = op, .target = target, .args = args } };
    }

    pub fn isEmpty(p: *const Pending) bool {
        return p.count == null and p.op == null and p.prefix == null and p.char_arg == null;
    }
};

fn opChar(op: Op) u8 {
    return switch (op) {
        .delete => 'd',
        .change => 'c',
        .yank => 'y',
        .indent => '>',
        .outdent => '<',
        .reindent => '=',
        .lower => 'u',
        .upper => 'U',
        .toggle_case => '~',
    };
}

/// The character a key types in normal mode, if it is ASCII.
fn char(key: input.Key) ?u8 {
    if (key.mods.ctrl or key.mods.alt or key.mods.super) return null;
    return switch (key.code) {
        .char => |c| if (c < 0x80) @intCast(c) else null,
        else => null,
    };
}

const testing = std.testing;

fn feedAll(p: *Pending, keys: []const u8) ?Command {
    var result: ?Command = null;
    for (keys) |k| result = p.feed(.{ .code = .{ .char = k } }, false);
    return result;
}

fn feedVisual(p: *Pending, keys: []const u8) ?Command {
    var result: ?Command = null;
    for (keys) |k| result = p.feed(.{ .code = .{ .char = k } }, true);
    return result;
}

test "motions with counts" {
    var p: Pending = .{};
    const c = feedAll(&p, "12w").?.target;
    try testing.expectEqual(@as(?Op, null), c.op);
    try testing.expectEqualStrings("w", c.target.motion.keys);
    try testing.expectEqual(@as(u32, 12), c.args.count);
    try testing.expect(c.args.has_count);
    try testing.expect(p.isEmpty());

    try testing.expectEqualStrings("0", feedAll(&p, "0").?.target.target.motion.keys);
    try testing.expectEqual(@as(u32, 10), feedAll(&p, "10G").?.target.args.count);
    try testing.expectEqualStrings("gg", feedAll(&p, "gg").?.target.target.motion.keys);
    try testing.expectEqualStrings("gE", feedAll(&p, "gE").?.target.target.motion.keys);
    try testing.expect(!feedAll(&p, "G").?.target.args.has_count);
    try testing.expectEqualStrings("}", feedAll(&p, "}").?.target.target.motion.keys);
    try testing.expectEqual(Target{ .screen = .bottom }, feedAll(&p, "L").?.target.target);
}

test "unknown sequences cancel" {
    var p: Pending = .{};
    try testing.expectEqual(@as(?Command, null), feedAll(&p, "gx"));
    try testing.expect(p.isEmpty());
    try testing.expectEqual(@as(?Command, null), feedAll(&p, "3"));
    try testing.expectEqual(@as(?Command, null), p.feed(.{ .code = .esc }, false));
    try testing.expect(p.isEmpty());
    try testing.expectEqual(@as(?Command, null), feedAll(&p, "dy"));
    try testing.expect(p.isEmpty());
    try testing.expectEqual(@as(?Command, null), feedAll(&p, "dz"));
    try testing.expect(p.isEmpty());
}

test "operators" {
    var p: Pending = .{};
    const dd = feedAll(&p, "3dd").?.target;
    try testing.expectEqual(Target.lines, dd.target);
    try testing.expectEqual(@as(u32, 3), dd.args.count);

    const d = feedAll(&p, "2c3w").?.target;
    try testing.expectEqual(@as(?Op, .change), d.op);
    try testing.expectEqual(@as(u32, 6), d.args.count);
    try testing.expectEqual(@as(?Op, .change), d.args.op);

    try testing.expectEqual(Target.lines, feedAll(&p, "yy").?.target.target);
    try testing.expectEqual(Target.lines, feedAll(&p, ">>").?.target.target);
    try testing.expectEqual(Target.lines, feedAll(&p, "guu").?.target.target);
    try testing.expectEqual(Target.lines, feedAll(&p, "gUgU").?.target.target);
    try testing.expectEqual(@as(?Op, .toggle_case), feedAll(&p, "g~~").?.target.op);
    try testing.expectEqual(Target{ .prompt = false }, feedAll(&p, "d/").?.target.target);
    try testing.expectEqual(Target{ .search = .prev }, feedAll(&p, "yN").?.target.target);
    try testing.expectEqual(@as(?Command, null), feedAll(&p, "dq"));
    try testing.expect(p.isEmpty());

    const x = feedAll(&p, "3x").?.target;
    try testing.expectEqual(@as(?Op, .delete), x.op);
    try testing.expectEqualStrings("l", x.target.motion.keys);
    try testing.expectEqual(@as(u32, 3), x.args.count);
    try testing.expectEqualStrings("$", feedAll(&p, "C").?.target.target.motion.keys);
    try testing.expectEqual(Target.lines, feedAll(&p, "Y").?.target.target);
}

test "character arguments, objects and prefixes" {
    var p: Pending = .{};
    const f = feedAll(&p, "2dt,").?.target;
    try testing.expectEqual(@as(u32, 2), f.args.count);
    try testing.expectEqual(motions.FindKind.t, f.target.find.kind);
    try testing.expectEqual(@as(u21, ','), f.target.find.ch);
    try testing.expectEqual(Target{ .find_repeat = true }, feedAll(&p, ",").?.target.target);

    const obj = feedAll(&p, "ci(").?.target;
    try testing.expectEqual(textobjects.Kind.paren, obj.target.object.kind);
    try testing.expect(obj.target.object.inner);
    // Without an operator, `i` is insert.
    try testing.expectEqual(Insert.i, feedAll(&p, "i").?.insert);

    try testing.expectEqual(@as(u8, 'q'), feedAll(&p, "mq").?.set_mark);
    try testing.expectEqual(Target{ .mark = .{ .name = 'q', .exact = false } }, feedAll(&p, "'q").?.target.target);
    try testing.expectEqual(@as(u21, 'x'), feedAll(&p, "3rx").?.replace_char.ch);
    try testing.expectEqual(@as(u21, '\n'), (blk: {
        _ = feedAll(&p, "r");
        break :blk p.feed(.{ .code = .enter }, false);
    }).?.replace_char.ch);
    try testing.expectEqual(Scroll.center, feedAll(&p, "zz").?.scroll.kind);
    try testing.expectEqual(Insert.gi, feedAll(&p, "gi").?.insert);
    try testing.expect(!feedAll(&p, "gJ").?.join.spaces);
    try testing.expectEqual(Command.picker, feedAll(&p, " f").?);
    try testing.expectEqual(Command.ruler, feedAll(&p, " |").?);
    try testing.expectEqual(@as(?Command, null), feedAll(&p, " x"));
    try testing.expect(p.isEmpty());
}

test "control keys" {
    var p: Pending = .{};
    _ = feedAll(&p, "3");
    try testing.expectEqual(@as(u32, 3), p.feed(.{ .code = .{ .char = 'r' }, .mods = .{ .ctrl = true } }, false).?.redo);
    try testing.expectEqual(Scroll.half_down, p.feed(.{ .code = .{ .char = 'd' }, .mods = .{ .ctrl = true } }, false).?.scroll.kind);
    try testing.expect(!p.feed(.{ .code = .{ .char = 'o' }, .mods = .{ .ctrl = true } }, false).?.jump.newer);
    try testing.expect(p.feed(.{ .code = .tab }, false).?.jump.newer);
}

test "visual keys" {
    var p: Pending = .{};
    try testing.expectEqual(Op.delete, feedVisual(&p, "x").?.visual.action.op.op);
    try testing.expect(feedVisual(&p, "Y").?.visual.action.op.linewise);
    try testing.expectEqual(Op.upper, feedVisual(&p, "gU").?.visual.action.op.op);
    try testing.expectEqual(@as(u21, 'z'), feedVisual(&p, "rz").?.visual.action.replace);
    try testing.expectEqual(textobjects.Kind.word, feedVisual(&p, "aw").?.target.target.object.kind);
    try testing.expectEqual(@as(?Op, null), feedVisual(&p, "w").?.target.op);
    try testing.expectEqual(VisualKind.line, feedVisual(&p, "V").?.visual_mode);
    try testing.expectEqual(VisualKind.block, p.feed(.{ .code = .{ .char = 'v' }, .mods = .{ .ctrl = true } }, true).?.visual_mode);
    try testing.expectEqual(Op.lower, feedVisual(&p, "u").?.visual.action.op.op);
    try testing.expect(feedVisual(&p, "A").?.visual.action.block_insert);
    try testing.expect(feedVisual(&p, "o").? == .swap_ends);
    try testing.expect(feedAll(&p, "gv").? == .reselect);
    try testing.expect(feedAll(&p, "gd").? == .definition);
    try testing.expect(feedAll(&p, "K").? == .hover);
    try testing.expect(feedAll(&p, "]d").?.diagnostic.next);
    try testing.expectEqual(@as(u32, 2), feedAll(&p, "2[d").?.diagnostic.count);
}
