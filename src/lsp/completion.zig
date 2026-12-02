//! The completion menu: what a language server offered for the word at the
//! cursor, filtered by the text typed there, with at most one item selected.

const std = @import("std");
const Allocator = std.mem.Allocator;
const buffer = @import("../buffer/buffer.zig");
const fuzzy = @import("../picker/fuzzy.zig");
const client = @import("client.zig");
const field = client.field;

/// An edit in the server's positions: `additionalTextEdits`.
pub const Edit = struct { start: buffer.Point, end: buffer.Point, text: []const u8 };

pub const Item = struct {
    label: []const u8,
    /// Shown after the label, dimmed; may be empty.
    detail: []const u8,
    /// Matched against the typed text.
    filter: []const u8,
    sort: []const u8,
    /// Replaces the word from `Menu.start` to the cursor.
    text: []const u8,
    /// Made elsewhere in the document on accepting, such as an import.
    edits: []const Edit,
};

pub const Menu = struct {
    /// Holds the items and their strings.
    arena: std.heap.ArenaAllocator,
    items: []const Item,
    /// The items that match the typed text, best first.
    shown: std.ArrayList(u32) = .empty,
    /// An index into `shown`, or null while the typed text stands.
    selected: ?usize = null,
    /// Where the word being completed starts.
    start: usize,
    /// The typed text, put back when the selection goes back to none.
    typed: std.ArrayList(u8) = .empty,

    /// The items of a `completion` result: a list of items, or a
    /// `CompletionList` with one. Null if there are none.
    pub fn init(gpa: Allocator, result: std.json.Value, start: usize) !?Menu {
        const list = switch (result) {
            .null => return null,
            .array => result,
            else => field(result, "items") orelse return error.BadMessage,
        };
        if (list != .array) return error.BadMessage;
        if (list.array.items.len == 0) return null;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const items = try a.alloc(Item, list.array.items.len);
        for (items, list.array.items) |*it, v| {
            const label = try string(field(v, "label") orelse return error.BadMessage);
            const text = if (field(v, "textEdit")) |te|
                try string(field(te, "newText") orelse return error.BadMessage)
            else if (field(v, "insertText")) |t| try string(t) else label;
            var edits: std.ArrayList(Edit) = .empty;
            if (field(v, "additionalTextEdits")) |ae| {
                if (ae != .array) return error.BadMessage;
                for (ae.array.items) |e| {
                    const range = field(e, "range") orelse return error.BadMessage;
                    try edits.append(a, .{
                        .start = try client.position(field(range, "start")),
                        .end = try client.position(field(range, "end")),
                        .text = try a.dupe(u8, try string(field(e, "newText") orelse return error.BadMessage)),
                    });
                }
            }
            it.* = .{
                .label = try a.dupe(u8, label),
                .detail = try a.dupe(u8, if (field(v, "detail")) |d| try string(d) else ""),
                .filter = try a.dupe(u8, if (field(v, "filterText")) |f| try string(f) else label),
                .sort = try a.dupe(u8, if (field(v, "sortText")) |s| try string(s) else label),
                .text = try a.dupe(u8, text),
                .edits = edits.items,
            };
        }
        return .{ .arena = arena, .items = items, .start = start };
    }

    pub fn deinit(m: *Menu, gpa: Allocator) void {
        m.shown.deinit(gpa);
        m.typed.deinit(gpa);
        m.arena.deinit();
    }

    /// Shows the items that match `query`, best first, with none selected.
    pub fn filter(m: *Menu, gpa: Allocator, query: []const u8) !void {
        const Scored = struct { index: u32, score: i32 };
        var scored: std.ArrayList(Scored) = .empty;
        defer scored.deinit(gpa);
        for (m.items, 0..) |it, i| {
            const s = fuzzy.score(query, it.filter, null) orelse continue;
            try scored.append(gpa, .{ .index = @intCast(i), .score = s });
        }
        const items = m.items;
        std.mem.sort(Scored, scored.items, items, struct {
            fn lessThan(its: []const Item, a: Scored, b: Scored) bool {
                if (a.score != b.score) return a.score > b.score;
                return std.mem.order(u8, its[a.index].sort, its[b.index].sort) == .lt;
            }
        }.lessThan);
        m.shown.clearRetainingCapacity();
        for (scored.items) |s| try m.shown.append(gpa, s.index);
        m.selected = null;
    }

    /// Moves the selection by one: after the last item comes none, and
    /// then the first again, as in vim.
    pub fn move(m: *Menu, down: bool) void {
        const n = m.shown.items.len;
        if (n == 0) return;
        m.selected = if (m.selected) |s|
            (if (down) (if (s + 1 < n) s + 1 else null) else (if (s > 0) s - 1 else null))
        else if (down) 0 else n - 1;
    }

    pub fn selectedItem(m: *const Menu) ?*const Item {
        return &m.items[m.shown.items[m.selected orelse return null]];
    }
};

fn string(v: std.json.Value) ![]const u8 {
    return if (v == .string) v.string else error.BadMessage;
}

const testing = std.testing;

test "completion items: filtered by the typed text, best first; selection wraps through none" {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{"isIncomplete":false,"items":[
        \\ {"label":"format","detail":"fn","sortText":"2"},
        \\ {"label":"for","insertText":"for "},
        \\ {"label":"fmt","textEdit":{"range":{},"newText":"fmt()"},
        \\  "additionalTextEdits":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},"newText":"use fmt;\n"}]},
        \\ {"label":"other"}]}
    , .{});
    defer parsed.deinit();
    var m = (try Menu.init(testing.allocator, parsed.value, 4)).?;
    defer m.deinit(testing.allocator);
    try m.filter(testing.allocator, "fo");
    try testing.expectEqual(@as(usize, 2), m.shown.items.len);
    try testing.expectEqual(null, m.selectedItem());
    // Both start with "fo"; the server's sort text breaks the tie.
    m.move(true);
    try testing.expectEqualStrings("format", m.selectedItem().?.label);
    try testing.expectEqualStrings("fn", m.selectedItem().?.detail);
    m.move(true);
    try testing.expectEqualStrings("for ", m.selectedItem().?.text);
    m.move(true);
    try testing.expectEqual(null, m.selectedItem());
    m.move(false);
    try testing.expectEqualStrings("for ", m.selectedItem().?.text);

    try m.filter(testing.allocator, "fm");
    const fmt = m.items[m.shown.items[0]];
    try testing.expectEqualStrings("fmt()", fmt.text);
    try testing.expectEqualStrings("use fmt;\n", fmt.edits[0].text);

    const none = try std.json.parseFromSlice(std.json.Value, testing.allocator, "[]", .{});
    defer none.deinit();
    try testing.expectEqual(null, try Menu.init(testing.allocator, none.value, 0));
}
