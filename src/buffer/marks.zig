//! Positions that follow the text as it is edited: marks `a`-`z`, the
//! jumplist, and where insert mode was last left (for `gi`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Lines = @import("lines.zig").Lines;

const max_jumps = 100;

pub const Marks = struct {
    named: [26]?usize = @splat(null),
    jumps: std.ArrayList(usize) = .empty,
    /// Position in `jumps` while stepping with <C-o> and <C-i>; `jumps.len` otherwise.
    jump_index: usize = 0,
    last_insert: ?usize = null,

    pub fn deinit(m: *Marks, gpa: Allocator) void {
        m.jumps.deinit(gpa);
    }

    pub fn inserted(m: *Marks, pos: usize, len: usize) void {
        for (&m.named) |*p| if (p.*) |*v| shiftInsert(v, pos, len);
        for (m.jumps.items) |*v| shiftInsert(v, pos, len);
        if (m.last_insert) |*v| shiftInsert(v, pos, len);
    }

    pub fn deleted(m: *Marks, start: usize, end: usize) void {
        for (&m.named) |*p| if (p.*) |*v| shiftDelete(v, start, end);
        for (m.jumps.items) |*v| shiftDelete(v, start, end);
        if (m.last_insert) |*v| shiftDelete(v, start, end);
    }

    /// After undo or redo replaces the text, keeps every position inside it.
    pub fn clamp(m: *Marks, len: usize) void {
        for (&m.named) |*p| if (p.*) |*v| {
            v.* = @min(v.*, len);
        };
        for (m.jumps.items) |*v| v.* = @min(v.*, len);
        if (m.last_insert) |*v| v.* = @min(v.*, len);
    }

    /// Records a jump from `pos`. Older entries on the same line are dropped.
    pub fn pushJump(m: *Marks, gpa: Allocator, lines: *const Lines, pos: usize) !void {
        const line = lines.lineOf(pos);
        var i: usize = 0;
        while (i < m.jumps.items.len) {
            if (lines.lineOf(m.jumps.items[i]) == line) {
                _ = m.jumps.orderedRemove(i);
            } else i += 1;
        }
        if (m.jumps.items.len == max_jumps) _ = m.jumps.orderedRemove(0);
        try m.jumps.append(gpa, pos);
        m.jump_index = m.jumps.items.len;
    }

    /// <C-o>. The first step back also records `cur`, so <C-i> can return to it.
    pub fn older(m: *Marks, gpa: Allocator, lines: *const Lines, cur: usize, count: usize) !?usize {
        if (m.jump_index == m.jumps.items.len) {
            try m.pushJump(gpa, lines, cur);
            m.jump_index = m.jumps.items.len - 1;
        }
        if (count > m.jump_index) return null;
        m.jump_index -= count;
        return m.jumps.items[m.jump_index];
    }

    /// <C-i>.
    pub fn newer(m: *Marks, count: usize) ?usize {
        if (m.jump_index + count >= m.jumps.items.len) return null;
        m.jump_index += count;
        return m.jumps.items[m.jump_index];
    }
};

fn shiftInsert(v: *usize, pos: usize, len: usize) void {
    if (v.* >= pos) v.* += len;
}

fn shiftDelete(v: *usize, start: usize, end: usize) void {
    if (v.* >= end) {
        v.* -= end - start;
    } else if (v.* > start) {
        v.* = start;
    }
}

const testing = std.testing;

test "positions follow edits" {
    var m: Marks = .{};
    defer m.deinit(testing.allocator);
    m.named[0] = 10;
    m.named[1] = 3;
    m.inserted(5, 4);
    try testing.expectEqual(@as(?usize, 14), m.named[0]);
    try testing.expectEqual(@as(?usize, 3), m.named[1]);
    m.deleted(2, 12);
    try testing.expectEqual(@as(?usize, 4), m.named[0]);
    try testing.expectEqual(@as(?usize, 2), m.named[1]);
}

test "jumplist" {
    const gpa = testing.allocator;
    var lines = try Lines.init(gpa, "a\nb\nc\nd");
    defer lines.deinit(gpa);
    var m: Marks = .{};
    defer m.deinit(gpa);
    try m.pushJump(gpa, &lines, 0);
    try m.pushJump(gpa, &lines, 2);
    try m.pushJump(gpa, &lines, 0);
    try testing.expectEqualSlices(usize, &.{ 2, 0 }, m.jumps.items);
    // At line 4: back to line 1, back to line 2, forward again.
    try testing.expectEqual(@as(?usize, 0), try m.older(gpa, &lines, 6, 1));
    try testing.expectEqual(@as(?usize, 2), try m.older(gpa, &lines, 0, 1));
    try testing.expectEqual(@as(?usize, null), try m.older(gpa, &lines, 2, 1));
    try testing.expectEqual(@as(?usize, 6), m.newer(2));
    try testing.expectEqual(@as(?usize, null), m.newer(1));
}
