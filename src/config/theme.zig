//! Helix theme files: `inherits`, a `[palette]` of named colors, and a
//! style per scope (`"keyword" = "mauve"`, `"ui.linenr" = { fg = "#585b70",
//! modifiers = ["bold"] }`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const toml = @import("toml.zig");
const grid = @import("../render/grid.zig");
const Style = grid.Style;
const Color = grid.Color;

pub const Theme = struct {
    /// Every scope the theme styles, after `inherits` and the palette.
    scopes: std.StringArrayHashMapUnmanaged(Style) = .empty,
    ui: Ui = .{},

    /// The scope for highlight capture `name`, as an index into `scopes`
    /// plus one: the longest scope that is `name` or a dot-separated prefix
    /// of it. 0 if there is none.
    pub fn highlight(t: *const Theme, name: []const u8) u16 {
        var best: u16 = 0;
        var best_len: usize = 0;
        for (t.scopes.keys(), 1..) |scope, i| {
            if (scope.len <= best_len or !std.mem.startsWith(u8, name, scope)) continue;
            if (name.len != scope.len and name[scope.len] != '.') continue;
            best = @intCast(i);
            best_len = scope.len;
        }
        return best;
    }

    /// The style of a `highlight` index.
    pub fn highlightStyle(t: *const Theme, index: u16) Style {
        return t.scopes.values()[index - 1];
    }

    fn resolve(t: *const Theme, scope: []const u8, fallback: Style) Style {
        const i = t.highlight(scope);
        return if (i == 0) fallback else t.highlightStyle(i);
    }
};

/// The styles the editor draws with, from the theme's `ui.*` scopes.
pub const Ui = struct {
    text: Style = .{},
    background: Style = .{},
    linenr: Style = .{},
    linenr_selected: Style = .{},
    cursorline: Style = .{},
    selection: Style = .{ .attrs = .{ .reverse = true } },
    /// Search matches (`ui.highlight`).
    search: Style = .{ .attrs = .{ .underline = true } },
    cursor_match: Style = .{ .attrs = .{ .bold = true, .underline = true } },
    cursor_normal: Style = .{ .attrs = .{ .reverse = true } },
    cursor_insert: Style = .{ .attrs = .{ .reverse = true } },
    cursor_select: Style = .{ .attrs = .{ .reverse = true } },
    statusline: Style = .{ .attrs = .{ .reverse = true } },
    statusline_normal: Style = .{},
    statusline_insert: Style = .{},
    statusline_select: Style = .{},
    /// Control characters and other stand-ins (`ui.virtual`).
    virtual: Style = .{ .attrs = .{ .dim = true } },
    /// The column `<Space>|` marks (`ui.virtual.ruler`).
    ruler: Style = .{ .attrs = .{ .reverse = true } },
    /// The picker: its border (`ui.window`), selected row (`ui.text.focus`),
    /// counts (`ui.text.inactive`), matched characters (`special`) and
    /// directories (`ui.text.directory`).
    window: Style = .{},
    text_focus: Style = .{ .attrs = .{ .reverse = true } },
    text_inactive: Style = .{ .attrs = .{ .dim = true } },
    special: Style = .{ .attrs = .{ .bold = true } },
    directory: Style = .{},
    /// The hover box (`ui.popup`).
    popup: Style = .{},
    /// The completion menu and its selected row (`ui.menu`,
    /// `ui.menu.selected`).
    menu: Style = .{},
    menu_selected: Style = .{ .attrs = .{ .reverse = true } },
    err: Style = .{},
    /// Diagnostics: the color of their text (`error`, `warning`, `info`,
    /// `hint`) and of their range (`diagnostic.*`), by severity.
    severity: [4]Style = @splat(.{}),
    range: [4]Style = @splat(.{ .attrs = .{ .underline = true } }),

    fn from(t: *const Theme) Ui {
        const d: Ui = .{};
        return .{
            .text = t.resolve("ui.text", d.text),
            .background = t.resolve("ui.background", d.background),
            .linenr = t.resolve("ui.linenr", d.linenr),
            .linenr_selected = t.resolve("ui.linenr.selected", d.linenr_selected),
            .cursorline = t.resolve("ui.cursorline.primary", d.cursorline),
            .selection = t.resolve("ui.selection", d.selection),
            .search = t.resolve("ui.highlight", d.search),
            .cursor_match = t.resolve("ui.cursor.match", d.cursor_match),
            .cursor_normal = t.resolve("ui.cursor.primary.normal", d.cursor_normal),
            .cursor_insert = t.resolve("ui.cursor.primary.insert", d.cursor_insert),
            .cursor_select = t.resolve("ui.cursor.primary.select", d.cursor_select),
            .statusline = t.resolve("ui.statusline", d.statusline),
            .statusline_normal = t.resolve("ui.statusline.normal", d.statusline_normal),
            .statusline_insert = t.resolve("ui.statusline.insert", d.statusline_insert),
            .statusline_select = t.resolve("ui.statusline.select", d.statusline_select),
            .virtual = t.resolve("ui.virtual", d.virtual),
            .ruler = t.resolve("ui.virtual.ruler", d.ruler),
            .window = t.resolve("ui.window", d.window),
            .text_focus = t.resolve("ui.text.focus", d.text_focus),
            .text_inactive = t.resolve("ui.text.inactive", d.text_inactive),
            .special = t.resolve("special", d.special),
            .directory = t.resolve("ui.text.directory", d.directory),
            .popup = t.resolve("ui.popup", d.popup),
            .menu = t.resolve("ui.menu", d.menu),
            .menu_selected = t.resolve("ui.menu.selected", d.menu_selected),
            .err = t.resolve("error", d.err),
            .severity = .{
                t.resolve("error", d.severity[0]),
                t.resolve("warning", d.severity[1]),
                t.resolve("info", d.severity[2]),
                t.resolve("hint", d.severity[3]),
            },
            .range = .{
                t.resolve("diagnostic.error", d.range[0]),
                t.resolve("diagnostic.warning", d.range[1]),
                t.resolve("diagnostic.info", d.range[2]),
                t.resolve("diagnostic.hint", d.range[3]),
            },
        };
    }
};

/// Which file a theme error is in, and on which line (0 if not a syntax
/// error).
pub const Diagnostic = struct { name: []const u8 = "", line: usize = 0 };

/// Loads theme `name` from `<dir>/themes/<name>.toml`, the first of `dirs`
/// that has it, following `inherits`. Everything lives in `arena`.
pub fn load(arena: Allocator, io: Io, dirs: []const []const u8, name: []const u8, diag: *Diagnostic) !Theme {
    var raw: std.StringArrayHashMapUnmanaged(toml.Value) = .empty;
    var palette: std.StringHashMapUnmanaged([]const u8) = .empty;
    try collect(arena, io, dirs, name, &raw, &palette, diag, 0);
    var t: Theme = .{};
    for (raw.keys(), raw.values()) |scope, value| {
        diag.* = .{ .name = scope };
        try t.scopes.put(arena, scope, try parseStyle(value, &palette));
    }
    diag.* = .{};
    t.ui = .from(&t);
    return t;
}

/// Merges theme `name` and the themes it inherits into `raw` and `palette`;
/// a theme's own entries replace inherited ones.
fn collect(arena: Allocator, io: Io, dirs: []const []const u8, name: []const u8, raw: *std.StringArrayHashMapUnmanaged(toml.Value), palette: *std.StringHashMapUnmanaged([]const u8), diag: *Diagnostic, depth: usize) !void {
    if (depth > 8) return error.ThemeInheritsLoop;
    diag.* = .{ .name = name };
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const text = for (dirs) |dir| {
        const p = try std.fmt.bufPrint(&path_buf, "{s}/themes/{s}.toml", .{ dir, name });
        break Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    } else return error.ThemeNotFound;
    var tdiag: toml.Diagnostic = .{};
    const doc = toml.parse(arena, text, &tdiag) catch |err| {
        diag.line = tdiag.line;
        return err;
    };
    if (doc.root.get("inherits")) |parent| {
        if (parent != .string) return error.ThemeInvalid;
        try collect(arena, io, dirs, parent.string, raw, palette, diag, depth + 1);
        diag.* = .{ .name = name };
    }
    for (doc.root.keys(), doc.root.values()) |key, value| {
        if (std.mem.eql(u8, key, "inherits")) continue;
        if (std.mem.eql(u8, key, "palette")) {
            if (value != .table) return error.ThemeInvalid;
            for (value.table.keys(), value.table.values()) |color, hex| {
                if (hex != .string) return error.ThemeInvalid;
                try palette.put(arena, color, hex.string);
            }
            continue;
        }
        try raw.put(arena, key, value);
    }
}

fn parseStyle(value: toml.Value, palette: *const std.StringHashMapUnmanaged([]const u8)) !Style {
    switch (value) {
        .string => |c| return .{ .fg = try parseColor(c, palette) },
        .table => |t| {
            var s: Style = .{};
            if (t.get("fg")) |c| s.fg = try parseColor(try str(c), palette);
            if (t.get("bg")) |c| s.bg = try parseColor(try str(c), palette);
            if (t.get("underline")) |u| {
                s.attrs.underline = true;
                if (u == .table) {
                    if (u.table.get("color")) |c| s.ul = try parseColor(try str(c), palette);
                    // Dotted, dashed and double underlines are drawn straight.
                    if (u.table.get("style")) |st| s.attrs.curl = std.mem.eql(u8, try str(st), "curl");
                }
            }
            if (t.get("modifiers")) |m| {
                if (m != .array) return error.ThemeInvalid;
                for (m.array.items) |item| {
                    const name = try str(item);
                    if (std.mem.eql(u8, name, "bold")) s.attrs.bold = true;
                    if (std.mem.eql(u8, name, "dim")) s.attrs.dim = true;
                    if (std.mem.eql(u8, name, "italic")) s.attrs.italic = true;
                    if (std.mem.eql(u8, name, "underlined")) s.attrs.underline = true;
                    if (std.mem.eql(u8, name, "reversed")) s.attrs.reverse = true;
                    // Blinking, hidden and crossed-out text are not drawn.
                }
            }
            return s;
        },
        else => return error.ThemeInvalid,
    }
}

fn str(v: toml.Value) ![]const u8 {
    return if (v == .string) v.string else error.ThemeInvalid;
}

/// `#rrggbb` or a palette name.
fn parseColor(text: []const u8, palette: *const std.StringHashMapUnmanaged([]const u8)) !Color {
    const hex = palette.get(text) orelse text;
    if (hex.len != 7 or hex[0] != '#') return error.ThemeUnknownColor;
    return .{ .rgb = std.fmt.parseInt(u24, hex[1..], 16) catch return error.ThemeUnknownColor };
}

/// `a` with the colors `b` sets and the attributes of both, like Helix's
/// style patching.
pub fn patch(a: Style, b: Style) Style {
    return .{
        .fg = if (b.fg == .default) a.fg else b.fg,
        .bg = if (b.bg == .default) a.bg else b.bg,
        .ul = if (b.ul == .default) a.ul else b.ul,
        .attrs = @bitCast(@as(u8, @bitCast(a.attrs)) | @as(u8, @bitCast(b.attrs))),
    };
}

const testing = std.testing;

test "the shipped catppuccin theme, and one inheriting from it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "themes");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "themes/mine.toml", .data =
        \\inherits = "catppuccin_mocha"
        \\"ui.background" = {}
        \\"ui.linenr.selected" = { fg = "#f9e2af", modifiers = ["bold"] }
        \\[palette]
        \\mauve = "#000001"
        \\
    });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var diag: Diagnostic = .{};
    const t = try load(arena.allocator(), testing.io, &.{ dir, "runtime" }, "mine", &diag);
    try testing.expectEqual(Color.default, t.ui.background.bg);
    // Diagnostics: a curly red underline, and red text.
    try testing.expect(t.ui.range[0].attrs.curl);
    try testing.expectEqual(Color{ .rgb = 0xf38ba8 }, t.ui.range[0].ul);
    try testing.expectEqual(Color{ .rgb = 0xf38ba8 }, t.ui.severity[0].fg);
    try testing.expectEqual(Color{ .rgb = 0xf9e2af }, t.ui.linenr_selected.fg);
    try testing.expect(t.ui.linenr_selected.attrs.bold);
    try testing.expectEqual(Color{ .rgb = 0xf5e0dc }, t.ui.cursor_normal.bg);
    try testing.expectEqual(Color{ .rgb = 0xfab387 }, t.ui.cursor_match.fg);
    // The palette override reaches inherited entries.
    try testing.expectEqual(Color{ .rgb = 0x000001 }, t.highlightStyle(t.highlight("keyword.control")).fg);
    try testing.expectEqual(@as(u16, 0), t.highlight("nonexistent"));

    try testing.expectError(error.ThemeNotFound, load(arena.allocator(), testing.io, &.{"runtime"}, "nope", &diag));
    try testing.expectEqualStrings("nope", diag.name);
}

test "patch keeps colors the second style leaves unset" {
    const a: Style = .{ .fg = .{ .rgb = 1 }, .bg = .{ .rgb = 2 } };
    const b: Style = .{ .bg = .{ .rgb = 3 }, .attrs = .{ .bold = true } };
    try testing.expectEqual(Style{ .fg = .{ .rgb = 1 }, .bg = .{ .rgb = 3 }, .attrs = .{ .bold = true } }, patch(a, b));
}
