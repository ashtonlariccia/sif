//! Normal-mode key parser: collects counts, an operator and multi-key
//! motions until a command is complete.

const std = @import("std");
const input = @import("../term/input.zig");
const motions = @import("motions.zig");

pub const Insert = enum { i, a, I, A, o, O };

pub const Command = union(enum) {
    move: Move,
    /// `d{motion}`, or `dd` when `motion` is null.
    delete: struct { motion: ?Move, count: u32 },
    insert: Insert,
    command_line,
};

pub const Move = struct {
    entry: *const motions.Entry,
    args: motions.Args,
};

const max_count = 99_999_999;

pub const Pending = struct {
    count: ?u32 = null,
    op_count: ?u32 = null,
    op: bool = false,
    keys: [2]u8 = undefined,
    keys_len: usize = 0,

    /// Feeds one key. Returns a command once one is complete.
    pub fn feed(p: *Pending, key: input.Key) ?Command {
        const c = char(key) orelse {
            p.* = .{};
            return null;
        };
        if (p.keys_len == 0 and ((c >= '1' and c <= '9') or (c == '0' and p.count != null))) {
            p.count = @min(max_count, (p.count orelse 0) * 10 + (c - '0'));
            return null;
        }
        if (p.keys_len == 0 and !p.op) {
            const insert: ?Insert = switch (c) {
                'i' => .i,
                'a' => .a,
                'I' => .I,
                'A' => .A,
                'o' => .o,
                'O' => .O,
                else => null,
            };
            if (insert) |i| {
                p.* = .{};
                return .{ .insert = i };
            }
            if (c == ':') {
                p.* = .{};
                return .command_line;
            }
            if (c == 'd') {
                p.op = true;
                p.op_count = p.count;
                p.count = null;
                return null;
            }
        }
        if (p.keys_len == 0 and p.op and c == 'd') {
            const count = p.total();
            p.* = .{};
            return .{ .delete = .{ .motion = null, .count = count } };
        }

        p.keys[p.keys_len] = c;
        p.keys_len += 1;
        const keys = p.keys[0..p.keys_len];
        if (motions.find(keys)) |entry| {
            const move: Move = .{ .entry = entry, .args = .{
                .count = p.total(),
                .has_count = p.count != null or p.op_count != null,
                .op = p.op,
            } };
            const op = p.op;
            p.* = .{};
            return if (op) .{ .delete = .{ .motion = move, .count = move.args.count } } else .{ .move = move };
        }
        if (p.keys_len == p.keys.len or !motions.isPrefix(keys)) p.* = .{};
        return null;
    }

    /// Operator and motion counts multiply: `2d3w` deletes 6 words.
    fn total(p: *const Pending) u32 {
        return @min(max_count, (p.op_count orelse 1) * (p.count orelse 1));
    }

    /// No keys are waiting.
    pub fn isEmpty(p: *const Pending) bool {
        return p.count == null and !p.op and p.keys_len == 0;
    }
};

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
    const c = feedAll(&p, "12w").?;
    try testing.expectEqualStrings("w", c.move.entry.keys);
    try testing.expectEqual(@as(u32, 12), c.move.args.count);
    try testing.expect(c.move.args.has_count);
    try testing.expect(p.isEmpty());

    try testing.expectEqualStrings("0", feedAll(&p, "0").?.move.entry.keys);
    try testing.expectEqual(@as(u32, 10), feedAll(&p, "10G").?.move.args.count);
    try testing.expectEqualStrings("gg", feedAll(&p, "gg").?.move.entry.keys);
    try testing.expectEqualStrings("gE", feedAll(&p, "gE").?.move.entry.keys);
    try testing.expect(!feedAll(&p, "G").?.move.args.has_count);
}

test "unknown sequences cancel" {
    var p: Pending = .{};
    try testing.expectEqual(@as(?Command, null), feedAll(&p, "gx"));
    try testing.expect(p.isEmpty());
    try testing.expectEqual(@as(?Command, null), feedAll(&p, "3"));
    try testing.expectEqual(@as(?Command, null), p.feed(.{ .code = .esc }));
    try testing.expect(p.isEmpty());
}

test "delete" {
    var p: Pending = .{};
    const dd = feedAll(&p, "3dd").?;
    try testing.expectEqual(@as(?Move, null), dd.delete.motion);
    try testing.expectEqual(@as(u32, 3), dd.delete.count);

    const d = feedAll(&p, "2d3w").?;
    try testing.expectEqual(@as(u32, 6), d.delete.motion.?.args.count);
    try testing.expect(d.delete.motion.?.args.op);

    try testing.expectEqualStrings("G", feedAll(&p, "dG").?.delete.motion.?.entry.keys);
    try testing.expectEqual(@as(?Command, null), feedAll(&p, "di"));
    try testing.expect(p.isEmpty());
}

test "insert and command line" {
    var p: Pending = .{};
    try testing.expectEqual(Insert.A, feedAll(&p, "A").?.insert);
    try testing.expectEqual(Command.command_line, feedAll(&p, ":").?);
}
