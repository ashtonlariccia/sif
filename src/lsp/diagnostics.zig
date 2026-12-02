//! The open document's diagnostics from its language server, as byte
//! ranges that move with edits until the server sends new ones.

const std = @import("std");
const Allocator = std.mem.Allocator;
const buffer = @import("../buffer/buffer.zig");
const Buffer = buffer.Buffer;
const field = @import("client.zig").field;
const position = @import("client.zig").position;

/// In the LSP's order, most severe first.
pub const Severity = enum(u2) { err, warning, info, hint };

pub const Diagnostic = struct {
    start: usize,
    end: usize,
    severity: Severity,
    message: []u8,
};

pub const Diagnostics = struct {
    /// Sorted by `start`.
    items: std.ArrayList(Diagnostic) = .empty,

    pub fn deinit(d: *Diagnostics, gpa: Allocator) void {
        d.clear(gpa);
        d.items.deinit(gpa);
    }

    pub fn clear(d: *Diagnostics, gpa: Allocator) void {
        for (d.items.items) |x| gpa.free(x.message);
        d.items.clearRetainingCapacity();
    }

    /// Replaces them with those of `publishDiagnostics` params, whose
    /// positions are in `enc`.
    pub fn set(d: *Diagnostics, gpa: Allocator, buf: *Buffer, enc: buffer.Encoding, params: std.json.Value) !void {
        const list = field(params, "diagnostics") orelse return error.BadMessage;
        if (list != .array) return error.BadMessage;
        d.clear(gpa);
        for (list.array.items) |item| {
            const range = field(item, "range") orelse return error.BadMessage;
            const message = field(item, "message") orelse return error.BadMessage;
            if (message != .string) return error.BadMessage;
            // Without a severity the client decides; Helix shows an error.
            const severity: Severity = if (field(item, "severity")) |s|
                if (s == .integer and s.integer >= 1 and s.integer <= 4) @fromBackingInt(@intCast(s.integer - 1)) else return error.BadMessage
            else
                .err;
            const start = try buf.syncOffset(try position(field(range, "start")), enc);
            const end = try buf.syncOffset(try position(field(range, "end")), enc);
            try d.items.ensureUnusedCapacity(gpa, 1);
            d.items.appendAssumeCapacity(.{
                .start = start,
                .end = @max(start, end),
                .severity = severity,
                .message = try gpa.dupe(u8, message.string),
            });
        }
        std.mem.sort(Diagnostic, d.items.items, {}, struct {
            fn lessThan(_: void, a: Diagnostic, b: Diagnostic) bool {
                return a.start < b.start;
            }
        }.lessThan);
    }

    /// Moves them as an edit moved the text. Text inserted where a range
    /// starts or ends goes outside it; positions inside replaced text go to
    /// its start.
    pub fn edited(d: *Diagnostics, e: buffer.Edit) void {
        for (d.items.items) |*x| {
            x.start = if (x.start >= e.old_end) x.start - e.old_end + e.new_end else @min(x.start, e.start);
            x.end = @max(x.start, if (x.end <= e.start) x.end else if (x.end >= e.old_end) x.end - e.old_end + e.new_end else e.start);
        }
    }
};

const testing = std.testing;

test "diagnostics from a server, sorted, and moved by edits" {
    var b = try Buffer.initBytes(testing.allocator, "a😀b\nccc\n");
    defer b.deinit(testing.io);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{"uri":"file:///x","diagnostics":[
        \\ {"range":{"start":{"line":1,"character":0},"end":{"line":1,"character":2}},"severity":2,"message":"w"},
        \\ {"range":{"start":{"line":0,"character":3},"end":{"line":0,"character":4}},"message":"e"}]}
    , .{});
    defer parsed.deinit();
    var d: Diagnostics = .{};
    defer d.deinit(testing.allocator);
    try d.set(testing.allocator, &b, .utf16, parsed.value);
    const x = d.items.items;
    try testing.expectEqual(@as(usize, 2), x.len);
    // UTF-16 column 3 is the `b` after the emoji, byte 5.
    try testing.expectEqual(@as(usize, 5), x[0].start);
    try testing.expectEqual(@as(usize, 6), x[0].end);
    try testing.expectEqual(Severity.err, x[0].severity);
    try testing.expectEqualStrings("e", x[0].message);
    try testing.expectEqual(Severity.warning, x[1].severity);
    try testing.expectEqual(@as(usize, 7), x[1].start);

    // Two bytes inserted before both, then the first one's text deleted.
    d.edited(.{ .start = 0, .old_end = 0, .new_end = 2, .start_point = undefined, .old_end_point = undefined, .new_end_point = undefined });
    try testing.expectEqual(@as(usize, 7), x[0].start);
    try testing.expectEqual(@as(usize, 9), x[1].start);
    d.edited(.{ .start = 6, .old_end = 8, .new_end = 6, .start_point = undefined, .old_end_point = undefined, .new_end_point = undefined });
    try testing.expectEqual(@as(usize, 6), x[0].start);
    try testing.expectEqual(@as(usize, 6), x[0].end);
    try testing.expectEqual(@as(usize, 7), x[1].start);
}
