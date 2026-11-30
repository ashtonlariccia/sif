//! Normal-mode key parser: collects counts, an operator and multi-key
//! motions until a command is complete.

const std = @import("std");
const input = @import("../term/input.zig");
const motions = @import("motions.zig");
const Op = motions.Op;

pub const Insert = enum { i, a, I, A, o, O };

/// `n N * #`.
pub const SearchKey = enum { next, prev, star, hash };

/// What a motion or an operator acts on.
pub const Target = union(enum) {
    motion: *const motions.Entry,
    /// `dd`, `cc`, `yy`: whole lines from the cursor.
    lines,
    search: SearchKey,
    /// `/` or `?`: the pattern is typed next. True for `?`.
    prompt: bool,
};

pub const Command = union(enum) {
    /// Moves the cursor, or applies `op` when it is set.
    target: struct { op: ?Op, target: Target, args: motions.Args },
    insert: Insert,
    put: struct { before: bool, count: u32 },
    undo: u32,
    redo: u32,
    /// `.`, with the count that replaces the original one.
    repeat: ?u32,
    command_line,
};

const max_count = 99_999_999;

pub const Pending = struct {
    count: ?u32 = null,
    op_count: ?u32 = null,
    op: ?Op = null,
    keys: [2]u8 = undefined,
    keys_len: usize = 0,

    /// Feeds one key. Returns a command once one is complete.
    pub fn feed(p: *Pending, key: input.Key) ?Command {
        if (key.mods.ctrl and !key.mods.alt and key.code == .char and key.code.char == 'r' and p.op == null and p.keys_len == 0) {
            const n = p.count orelse 1;
            p.* = .{};
            return .{ .redo = n };
        }
        const c = char(key) orelse {
            p.* = .{};
            return null;
        };
        if (p.keys_len == 0 and ((c >= '1' and c <= '9') or (c == '0' and p.count != null))) {
            p.count = @min(max_count, (p.count orelse 0) * 10 + (c - '0'));
            return null;
        }
        if (p.keys_len == 0 and p.op == null) {
            if (p.simple(c)) |cmd| {
                p.* = .{};
                return cmd;
            }
            const op: ?Op = switch (c) {
                'd' => .delete,
                'c' => .change,
                'y' => .yank,
                else => null,
            };
            if (op) |o| {
                p.op = o;
                p.op_count = p.count;
                p.count = null;
                return null;
            }
        }
        if (p.keys_len == 0) {
            const target: ?Target = switch (c) {
                '/' => .{ .prompt = false },
                '?' => .{ .prompt = true },
                'n' => .{ .search = .next },
                'N' => .{ .search = .prev },
                '*' => .{ .search = .star },
                '#' => .{ .search = .hash },
                else => if (p.op != null and c == opChar(p.op.?)) .lines else null,
            };
            if (target) |t| return p.finish(t);
        }

        p.keys[p.keys_len] = c;
        p.keys_len += 1;
        if (motions.find(p.keys[0..p.keys_len])) |entry| return p.finish(.{ .motion = entry });
        if (p.keys_len == p.keys.len or !motions.isPrefix(p.keys[0..p.keys_len])) p.* = .{};
        return null;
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
            // `x` is `dl`.
            'x' => .{ .target = .{ .op = .delete, .target = .{ .motion = motions.find("l").? }, .args = .{
                .count = count,
                .has_count = p.count != null,
                .op = .delete,
            } } },
            else => null,
        };
    }

    fn finish(p: *Pending, target: Target) Command {
        const cmd: Command = .{ .target = .{ .op = p.op, .target = target, .args = .{
            .count = @min(max_count, (p.op_count orelse 1) * (p.count orelse 1)),
            .has_count = p.count != null or p.op_count != null,
            .op = p.op,
        } } };
        p.* = .{};
        return cmd;
    }

    pub fn isEmpty(p: *const Pending) bool {
        return p.count == null and p.op == null and p.keys_len == 0;
    }
};

fn opChar(op: Op) u8 {
    return switch (op) {
        .delete => 'd',
        .change => 'c',
        .yank => 'y',
    };
}

/// The character a key types in normal mode, if it is one.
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
    for (keys) |k| result = p.feed(.{ .code = .{ .char = k } });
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
}

test "unknown sequences cancel" {
    var p: Pending = .{};
    try testing.expectEqual(@as(?Command, null), feedAll(&p, "gx"));
    try testing.expect(p.isEmpty());
    try testing.expectEqual(@as(?Command, null), feedAll(&p, "3"));
    try testing.expectEqual(@as(?Command, null), p.feed(.{ .code = .esc }));
    try testing.expect(p.isEmpty());
    try testing.expectEqual(@as(?Command, null), feedAll(&p, "dy"));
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
    try testing.expectEqual(Target{ .prompt = false }, feedAll(&p, "d/").?.target.target);
    try testing.expectEqual(Target{ .search = .prev }, feedAll(&p, "yN").?.target.target);
    try testing.expectEqual(@as(?Command, null), feedAll(&p, "di"));
    try testing.expect(p.isEmpty());

    const x = feedAll(&p, "3x").?.target;
    try testing.expectEqual(@as(?Op, .delete), x.op);
    try testing.expectEqualStrings("l", x.target.motion.keys);
    try testing.expectEqual(@as(u32, 3), x.args.count);
}

test "simple commands" {
    var p: Pending = .{};
    try testing.expectEqual(Insert.A, feedAll(&p, "A").?.insert);
    try testing.expectEqual(Command.command_line, feedAll(&p, ":").?);
    try testing.expectEqual(@as(u32, 2), feedAll(&p, "2u").?.undo);
    try testing.expectEqual(@as(?u32, null), feedAll(&p, ".").?.repeat);
    try testing.expectEqual(@as(?u32, 4), feedAll(&p, "4.").?.repeat);
    try testing.expect(feedAll(&p, "P").?.put.before);
    try testing.expectEqual(Target{ .search = .star }, feedAll(&p, "*").?.target.target);
    _ = feedAll(&p, "3");
    try testing.expectEqual(@as(u32, 3), p.feed(.{ .code = .{ .char = 'r' }, .mods = .{ .ctrl = true } }).?.redo);
}
