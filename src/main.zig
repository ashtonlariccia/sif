const std = @import("std");
const build_options = @import("build_options");
const tty = @import("term/tty.zig");
const loop = @import("loop.zig");
const Editor = @import("editor.zig").Editor;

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

    var ed = try Editor.init(init.gpa, init.io, arg);
    defer ed.deinit();
    var term = try tty.Tty.init();
    defer term.deinit();
    try loop.run(init.gpa, &term, &ed);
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
    _ = @import("editor.zig");
}
