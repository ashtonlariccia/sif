//! The TOML that sif's config, Helix themes and languages.toml use: comments,
//! bare, quoted and dotted keys, `[table]` and `[[array of tables]]`
//! headers, basic and literal strings, integers, booleans, arrays and
//! inline tables. Not floats, dates or multi-line strings.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = union(enum) {
    string: []const u8,
    integer: i64,
    boolean: bool,
    array: std.ArrayList(Value),
    table: *Table,
};

pub const Table = std.StringArrayHashMapUnmanaged(Value);

/// A parsed file. Everything in it lives in `arena`.
pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    root: *Table,

    pub fn deinit(d: *Document) void {
        d.arena.deinit();
    }
};

/// Where a syntax error is: its 1-based line.
pub const Diagnostic = struct { line: usize = 0 };

pub fn parse(gpa: Allocator, text: []const u8, diag: *Diagnostic) !Document {
    var doc: Document = .{ .arena = .init(gpa), .root = undefined };
    errdefer doc.arena.deinit();
    const arena = doc.arena.allocator();
    doc.root = try arena.create(Table);
    doc.root.* = .empty;
    var p: Parser = .{ .arena = arena, .text = text };
    p.parseDocument(doc.root) catch |err| {
        diag.line = 1 + std.mem.count(u8, text[0..@min(p.i, text.len)], "\n");
        return err;
    };
    return doc;
}

const Error = Allocator.Error || error{TomlSyntax};

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    i: usize = 0,

    fn parseDocument(p: *Parser, root: *Table) Error!void {
        var current = root;
        while (true) {
            p.skipSpaceAndNewlines();
            if (p.i >= p.text.len) return;
            if (p.text[p.i] == '[') {
                const array = p.i + 1 < p.text.len and p.text[p.i + 1] == '[';
                p.i += if (array) 2 else 1;
                var keys: std.ArrayList([]const u8) = .empty;
                try p.parseKey(&keys);
                try p.expect(']');
                if (array) try p.expect(']');
                current = if (array) try appendTable(p.arena, root, keys.items) else try tableAt(p.arena, root, keys.items);
            } else {
                try p.parseKeyValue(current);
            }
            p.skipSpace();
            p.skipComment();
            if (p.i < p.text.len) try p.expect('\n');
        }
    }

    fn parseKeyValue(p: *Parser, table: *Table) Error!void {
        var keys: std.ArrayList([]const u8) = .empty;
        try p.parseKey(&keys);
        try p.expect('=');
        p.skipSpace();
        const value = try p.parseValue();
        const parent = try tableAt(p.arena, table, keys.items[0 .. keys.items.len - 1]);
        const entry = try parent.getOrPut(p.arena, keys.items[keys.items.len - 1]);
        if (entry.found_existing) return error.TomlSyntax;
        entry.value_ptr.* = value;
    }

    /// A dotted key: `a.b."c d"`.
    fn parseKey(p: *Parser, keys: *std.ArrayList([]const u8)) Error!void {
        while (true) {
            p.skipSpace();
            if (p.i >= p.text.len) return error.TomlSyntax;
            const c = p.text[p.i];
            if (c == '"' or c == '\'') {
                try keys.append(p.arena, try p.parseString());
            } else {
                const start = p.i;
                while (p.i < p.text.len and isBare(p.text[p.i])) p.i += 1;
                if (p.i == start) return error.TomlSyntax;
                try keys.append(p.arena, p.text[start..p.i]);
            }
            p.skipSpace();
            if (p.i < p.text.len and p.text[p.i] == '.') {
                p.i += 1;
                continue;
            }
            return;
        }
    }

    fn parseValue(p: *Parser) Error!Value {
        if (p.i >= p.text.len) return error.TomlSyntax;
        const c = p.text[p.i];
        if (c == '"' or c == '\'') return .{ .string = try p.parseString() };
        if (c == '[') {
            p.i += 1;
            var items: std.ArrayList(Value) = .empty;
            while (true) {
                p.skipSpaceAndNewlines();
                if (p.i < p.text.len and p.text[p.i] == ']') break;
                try items.append(p.arena, try p.parseValue());
                p.skipSpaceAndNewlines();
                if (p.i < p.text.len and p.text[p.i] == ',') {
                    p.i += 1;
                    continue;
                }
                p.skipSpaceAndNewlines();
                break;
            }
            try p.expect(']');
            return .{ .array = items };
        }
        if (c == '{') {
            p.i += 1;
            const t = try p.arena.create(Table);
            t.* = .empty;
            p.skipSpace();
            if (p.i < p.text.len and p.text[p.i] == '}') {
                p.i += 1;
                return .{ .table = t };
            }
            while (true) {
                try p.parseKeyValue(t);
                p.skipSpace();
                if (p.i < p.text.len and p.text[p.i] == ',') {
                    p.i += 1;
                    continue;
                }
                break;
            }
            try p.expect('}');
            return .{ .table = t };
        }
        const start = p.i;
        while (p.i < p.text.len and (isBare(p.text[p.i]) or p.text[p.i] == '+')) p.i += 1;
        const word = p.text[start..p.i];
        if (std.mem.eql(u8, word, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, word, "false")) return .{ .boolean = false };
        var digits: std.ArrayList(u8) = .empty;
        for (word) |d| if (d != '_') try digits.append(p.arena, d);
        return .{ .integer = std.fmt.parseInt(i64, digits.items, 0) catch return error.TomlSyntax };
    }

    fn parseString(p: *Parser) Error![]const u8 {
        const quote = p.text[p.i];
        p.i += 1;
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (p.i >= p.text.len or p.text[p.i] == '\n') return error.TomlSyntax;
            const c = p.text[p.i];
            p.i += 1;
            if (c == quote) return out.items;
            if (c != '\\' or quote == '\'') {
                try out.append(p.arena, c);
                continue;
            }
            if (p.i >= p.text.len) return error.TomlSyntax;
            const e = p.text[p.i];
            p.i += 1;
            switch (e) {
                'n' => try out.append(p.arena, '\n'),
                't' => try out.append(p.arena, '\t'),
                'r' => try out.append(p.arena, '\r'),
                'b' => try out.append(p.arena, 8),
                'f' => try out.append(p.arena, 12),
                '"', '\\' => try out.append(p.arena, e),
                'u', 'U' => {
                    const n: usize = if (e == 'u') 4 else 8;
                    if (p.i + n > p.text.len) return error.TomlSyntax;
                    const cp = std.fmt.parseInt(u21, p.text[p.i..][0..n], 16) catch return error.TomlSyntax;
                    p.i += n;
                    var buf: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(cp, &buf) catch return error.TomlSyntax;
                    try out.appendSlice(p.arena, buf[0..len]);
                },
                else => return error.TomlSyntax,
            }
        }
    }

    fn expect(p: *Parser, c: u8) Error!void {
        p.skipSpace();
        if (p.i >= p.text.len or p.text[p.i] != c) return error.TomlSyntax;
        p.i += 1;
    }

    fn skipSpace(p: *Parser) void {
        while (p.i < p.text.len and (p.text[p.i] == ' ' or p.text[p.i] == '\t' or p.text[p.i] == '\r')) p.i += 1;
    }

    fn skipComment(p: *Parser) void {
        if (p.i < p.text.len and p.text[p.i] == '#') {
            while (p.i < p.text.len and p.text[p.i] != '\n') p.i += 1;
        }
    }

    fn skipSpaceAndNewlines(p: *Parser) void {
        while (true) {
            p.skipSpace();
            p.skipComment();
            if (p.i < p.text.len and p.text[p.i] == '\n') {
                p.i += 1;
                continue;
            }
            return;
        }
    }
};

fn isBare(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

/// The table at `keys` under `root`, made if missing. A key naming an array
/// of tables means its last table.
fn tableAt(arena: Allocator, root: *Table, keys: []const []const u8) Error!*Table {
    var t = root;
    for (keys) |k| {
        const entry = try t.getOrPut(arena, k);
        if (!entry.found_existing) {
            const sub = try arena.create(Table);
            sub.* = .empty;
            entry.value_ptr.* = .{ .table = sub };
        }
        t = switch (entry.value_ptr.*) {
            .table => |sub| sub,
            .array => |a| if (a.items.len > 0 and a.items[a.items.len - 1] == .table) a.items[a.items.len - 1].table else return error.TomlSyntax,
            else => return error.TomlSyntax,
        };
    }
    return t;
}

/// `[[keys]]`: appends a new table to the array at `keys`.
fn appendTable(arena: Allocator, root: *Table, keys: []const []const u8) Error!*Table {
    const parent = try tableAt(arena, root, keys[0 .. keys.len - 1]);
    const entry = try parent.getOrPut(arena, keys[keys.len - 1]);
    if (!entry.found_existing) entry.value_ptr.* = .{ .array = .empty };
    if (entry.value_ptr.* != .array) return error.TomlSyntax;
    const t = try arena.create(Table);
    t.* = .empty;
    try entry.value_ptr.array.append(arena, .{ .table = t });
    return t;
}

const testing = std.testing;

test "keys, tables and values" {
    var diag: Diagnostic = .{};
    var doc = try parse(testing.allocator,
        \\theme = "mytheme" # comment
        \\
        \\[editor]
        \\line-number = "relative"
        \\cursorline = true
        \\statusline.mode.normal = 'NOR'
        \\
        \\[editor.cursor-shape]
        \\normal = "block"
        \\
        \\"ui.linenr.selected" = { fg = "#f9e2af", modifiers = ["bold"] }
        \\esc = "a\"b\\cé"
        \\
        \\[[language]]
        \\name = "zig"
        \\file-types = [
        \\  "zig", # trailing comment
        \\  { glob = "build.zon" },
        \\]
        \\indent = { tab-width = 4, unit = "    " }
        \\
        \\[[language]]
        \\name = "rust"
        \\n = 1_000
        \\
    , &diag);
    defer doc.deinit();
    const root = doc.root;
    try testing.expectEqualStrings("mytheme", root.get("theme").?.string);
    const editor = root.get("editor").?.table;
    try testing.expect(editor.get("cursorline").?.boolean);
    try testing.expectEqualStrings("NOR", editor.get("statusline").?.table.get("mode").?.table.get("normal").?.string);
    const shape = editor.get("cursor-shape").?.table;
    try testing.expectEqualStrings("block", shape.get("normal").?.string);
    const linenr = shape.get("ui.linenr.selected").?.table;
    try testing.expectEqualStrings("bold", linenr.get("modifiers").?.array.items[0].string);
    try testing.expectEqualStrings("a\"b\\c\u{e9}", shape.get("esc").?.string);
    const langs = root.get("language").?.array.items;
    try testing.expectEqual(@as(usize, 2), langs.len);
    const ft = langs[0].table.get("file-types").?.array.items;
    try testing.expectEqualStrings("build.zon", ft[1].table.get("glob").?.string);
    try testing.expectEqual(@as(i64, 4), langs[0].table.get("indent").?.table.get("tab-width").?.integer);
    try testing.expectEqual(@as(i64, 1000), langs[1].table.get("n").?.integer);
}

test "syntax errors give the line" {
    var diag: Diagnostic = .{};
    try testing.expectError(error.TomlSyntax, parse(testing.allocator, "a = 1\nb = \"open\n", &diag));
    try testing.expectEqual(@as(usize, 2), diag.line);
    try testing.expectError(error.TomlSyntax, parse(testing.allocator, "a = 1\na = 2\n", &diag));
    try testing.expectError(error.TomlSyntax, parse(testing.allocator, "[x\n", &diag));
}
