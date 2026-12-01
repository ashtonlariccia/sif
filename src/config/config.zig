//! The user's settings: config.toml in the config directory, with Helix's
//! key names, and the theme it names.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const toml = @import("toml.zig");
const theme = @import("theme.zig");

pub const Shape = enum { block, bar, underline, hidden };

pub const Config = struct {
    theme: theme.Theme = .{},
    line_number: enum { absolute, relative } = .relative,
    cursorline: bool = true,
    cursor_shape: struct { normal: Shape = .block, insert: Shape = .bar, select: Shape = .block } = .{},
    /// The config directory: the first of the candidates that exists. It
    /// holds config.toml, languages.toml and themes/.
    dir: ?[]const u8 = null,
};

/// Settings when there is no config: no theme, plain colors.
pub const default: Config = .{};

const default_theme = "catppuccin_mocha";

/// Reads config.toml from the first of `dirs` that exists, then its theme
/// (catppuccin_mocha unless it names one) from that directory's themes/ or
/// the runtime's. A problem is added to `errors` and leaves the defaults
/// for what it affects. Everything lives in `arena`.
pub fn load(arena: Allocator, io: Io, dirs: []const []const u8, runtime: []const []const u8, errors: *std.ArrayList([]const u8)) !Config {
    var cfg: Config = .{};
    cfg.dir = for (dirs) |d| {
        Io.Dir.cwd().access(io, d, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        break d;
    } else null;

    var theme_name: []const u8 = default_theme;
    if (cfg.dir) |d| {
        const path = try std.fmt.allocPrint(arena, "{s}/config.toml", .{d});
        if (Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20))) |text| {
            var diag: toml.Diagnostic = .{};
            if (toml.parse(arena, text, &diag)) |doc| {
                theme_name = try apply(arena, &cfg, doc.root, errors);
            } else |err| switch (err) {
                error.OutOfMemory => return err,
                else => try errors.append(arena, try std.fmt.allocPrint(arena, "{s}:{d}: {s}", .{ path, diag.line, @errorName(err) })),
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }

    var theme_dirs: std.ArrayList([]const u8) = .empty;
    if (cfg.dir) |d| try theme_dirs.append(arena, d);
    try theme_dirs.appendSlice(arena, runtime);
    var tdiag: theme.Diagnostic = .{};
    if (theme.load(arena, io, theme_dirs.items, theme_name, &tdiag)) |t| {
        cfg.theme = t;
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => try errors.append(arena, if (tdiag.line > 0)
            try std.fmt.allocPrint(arena, "theme {s}:{d}: {s}", .{ tdiag.name, tdiag.line, @errorName(err) })
        else
            try std.fmt.allocPrint(arena, "theme {s}: {s}", .{ tdiag.name, @errorName(err) })),
    }
    return cfg;
}

/// Sets what config.toml sets. Returns the theme it names.
fn apply(arena: Allocator, cfg: *Config, root: *const toml.Table, errors: *std.ArrayList([]const u8)) ![]const u8 {
    var name: []const u8 = default_theme;
    for (root.keys(), root.values()) |key, value| {
        if (std.mem.eql(u8, key, "theme")) {
            if (value == .string) name = value.string else try bad(arena, errors, "theme");
        } else if (std.mem.eql(u8, key, "editor") and value == .table) {
            try applyEditor(arena, cfg, value.table, errors);
        } else try unknown(arena, errors, "", key);
    }
    return name;
}

fn applyEditor(arena: Allocator, cfg: *Config, editor: *const toml.Table, errors: *std.ArrayList([]const u8)) !void {
    for (editor.keys(), editor.values()) |key, value| {
        if (std.mem.eql(u8, key, "line-number")) {
            cfg.line_number = enumValue(@TypeOf(cfg.line_number), value) orelse {
                try bad(arena, errors, "editor.line-number");
                continue;
            };
        } else if (std.mem.eql(u8, key, "cursorline")) {
            if (value == .boolean) cfg.cursorline = value.boolean else try bad(arena, errors, "editor.cursorline");
        } else if (std.mem.eql(u8, key, "cursor-shape") and value == .table) {
            for (value.table.keys(), value.table.values()) |mode, shape| {
                const s = enumValue(Shape, shape) orelse {
                    try bad(arena, errors, "editor.cursor-shape");
                    continue;
                };
                if (std.mem.eql(u8, mode, "normal")) {
                    cfg.cursor_shape.normal = s;
                } else if (std.mem.eql(u8, mode, "insert")) {
                    cfg.cursor_shape.insert = s;
                } else if (std.mem.eql(u8, mode, "select")) {
                    cfg.cursor_shape.select = s;
                } else try unknown(arena, errors, "editor.cursor-shape.", mode);
            }
        } else try unknown(arena, errors, "editor.", key);
    }
}

fn enumValue(comptime E: type, value: toml.Value) ?E {
    if (value != .string) return null;
    return std.meta.stringToEnum(E, value.string);
}

fn bad(arena: Allocator, errors: *std.ArrayList([]const u8), key: []const u8) !void {
    try errors.append(arena, try std.fmt.allocPrint(arena, "config.toml: bad value for {s}", .{key}));
}

fn unknown(arena: Allocator, errors: *std.ArrayList([]const u8), prefix: []const u8, key: []const u8) !void {
    try errors.append(arena, try std.fmt.allocPrint(arena, "config.toml: unknown key {s}{s}", .{ prefix, key }));
}

const testing = std.testing;

test "config.toml with Helix's key names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.toml", .data =
        \\theme = "catppuccin_mocha"
        \\[editor]
        \\line-number = "absolute"
        \\cursorline = false
        \\bufferline = "multiple"
        \\[editor.cursor-shape]
        \\insert = "underline"
        \\select = "sideways"
        \\
    });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var errors: std.ArrayList([]const u8) = .empty;
    const cfg = try load(arena.allocator(), testing.io, &.{ "/nonexistent/sif", dir }, &.{"runtime"}, &errors);
    try testing.expectEqualStrings(dir, cfg.dir.?);
    try testing.expectEqual(.absolute, cfg.line_number);
    try testing.expect(!cfg.cursorline);
    try testing.expectEqual(Shape.underline, cfg.cursor_shape.insert);
    try testing.expectEqual(Shape.block, cfg.cursor_shape.select);
    try testing.expectEqual(@as(usize, 2), errors.items.len);
    try testing.expectEqualStrings("config.toml: unknown key editor.bufferline", errors.items[0]);
    try testing.expectEqualStrings("config.toml: bad value for editor.cursor-shape", errors.items[1]);
    try testing.expect(cfg.theme.scopes.count() > 0);
}

test "without a config directory: catppuccin from the runtime" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var errors: std.ArrayList([]const u8) = .empty;
    const cfg = try load(arena.allocator(), testing.io, &.{"/nonexistent/sif"}, &.{"runtime"}, &errors);
    try testing.expectEqual(@as(?[]const u8, null), cfg.dir);
    try testing.expectEqual(@as(usize, 0), errors.items.len);
    try testing.expect(cfg.theme.ui.cursor_match.attrs.bold);

    const none = try load(arena.allocator(), testing.io, &.{}, &.{}, &errors);
    try testing.expectEqual(@as(usize, 0), none.theme.scopes.count());
    try testing.expectEqualStrings("theme catppuccin_mocha: ThemeNotFound", errors.items[0]);
}
