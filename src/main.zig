const std = @import("std");
const build_options = @import("build_options");
const tty = @import("term/tty.zig");
const loop = @import("loop.zig");
const Editor = @import("editor.zig").Editor;
const config = @import("config/config.zig");
const language = @import("syntax/language.zig");

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.skip();
    const arg = args.next();
    if (arg) |a| {
        if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            var buf: [64]u8 = undefined;
            var w = std.Io.File.stdout().writerStreaming(init.io, &buf);
            try w.interface.print("sif {s}\n", .{build_options.version});
            try w.interface.flush();
            return;
        }
    }

    const arena = init.arena.allocator();
    const runtime = try runtimeDirs(arena, init.io, init.environ_map);
    var errors: std.ArrayList([]const u8) = .empty;
    const cfg = try config.load(arena, init.io, try configDirs(arena, init.environ_map), runtime, &errors);
    var ldiag: language.Diagnostic = .{};
    const langs = language.Languages.init(init.gpa, init.io, runtime, cfg.dir, &ldiag) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => blk: {
            // Fixing it and running `:e` loads the languages.
            try errors.append(arena, try std.fmt.allocPrint(arena, "{s}:{d}: {s}", .{ ldiag.path(), ldiag.line, @errorName(err) }));
            break :blk language.Languages{ .runtime = runtime };
        },
    };
    var queue = try loop.Queue.init(init.io);
    defer queue.deinit(init.gpa);
    var ed = try Editor.init(init.gpa, init.io, arg, &cfg, langs, &queue);
    defer ed.deinit();
    if (errors.items.len > 0) {
        try ed.setMessage(true, "{s}{s}", .{ errors.items[0], if (errors.items.len > 1) " (and more)" else "" });
    }
    // A language server that exits makes writes to it fail with EPIPE
    // instead of killing sif.
    _ = try tty.check(std.os.linux.sigaction(.PIPE, &.{ .handler = .{ .handler = std.os.linux.SIG.IGN }, .mask = std.os.linux.sigemptyset(), .flags = 0 }, null));
    ed.lsp = true;
    if (ed.lang) |l| try ed.startClient(l);
    var term = try tty.Tty.init();
    defer term.deinit();
    try loop.run(init.gpa, &term, &ed, &queue);
}

/// Config directory candidates in order: $XDG_CONFIG_HOME/sif (or
/// ~/.config/sif), then /etc/sif. The first that exists is used.
fn configDirs(arena: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    if (env.get("XDG_CONFIG_HOME")) |x| {
        try dirs.append(arena, try std.fs.path.join(arena, &.{ x, "sif" }));
    } else if (env.get("HOME")) |home| {
        try dirs.append(arena, try std.fs.path.join(arena, &.{ home, ".config/sif" }));
    }
    try dirs.append(arena, "/etc/sif");
    return dirs.items;
}

/// Runtime directories in lookup order (DESIGN.md §5). Each grammar and
/// query file is looked up in them in turn, so a user directory can add
/// languages to the installed runtime.
fn runtimeDirs(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    if (env.get("SIF_RUNTIME")) |d| try dirs.append(arena, d);
    if (env.get("XDG_DATA_HOME")) |x| {
        try dirs.append(arena, try std.fs.path.join(arena, &.{ x, "sif/runtime" }));
    } else if (env.get("HOME")) |home| {
        try dirs.append(arena, try std.fs.path.join(arena, &.{ home, ".local/share/sif/runtime" }));
    }
    const exe = try std.process.executablePathAlloc(io, arena);
    try dirs.append(arena, try std.fs.path.join(arena, &.{ std.fs.path.dirname(exe).?, "../share/sif/runtime" }));
    return dirs.items;
}

test {
    _ = @import("term/input.zig");
    _ = @import("render/grid.zig");
    _ = @import("render/diff.zig");
    _ = @import("render/view.zig");
    _ = @import("buffer/grapheme.zig");
    _ = @import("buffer/piece_table.zig");
    _ = @import("buffer/lines.zig");
    _ = @import("buffer/buffer.zig");
    _ = @import("vim/motions.zig");
    _ = @import("vim/pending.zig");
    _ = @import("vim/operators.zig");
    _ = @import("vim/command_line.zig");
    _ = @import("vim/search.zig");
    _ = @import("buffer/case.zig");
    _ = @import("buffer/marks.zig");
    _ = @import("vim/textobjects.zig");
    _ = @import("vim/surround.zig");
    _ = @import("config/toml.zig");
    _ = @import("config/theme.zig");
    _ = @import("config/config.zig");
    _ = @import("editor.zig");
    _ = @import("syntax/language.zig");
    _ = @import("syntax/syntax.zig");
    _ = @import("picker/ignore.zig");
    _ = @import("picker/fuzzy.zig");
    _ = @import("picker/walk.zig");
    _ = @import("picker/picker.zig");
    _ = @import("picker/preview.zig");
    _ = @import("render/picker.zig");
    _ = @import("lsp/rpc.zig");
    _ = @import("lsp/server.zig");
    _ = @import("lsp/client.zig");
    _ = @import("lsp/diagnostics.zig");
    _ = @import("lsp/completion.zig");
}
