const std = @import("std");
const build_options = @import("build_options");
const tty = @import("term/tty.zig");
const loop = @import("loop.zig");

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.skip();
    if (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            var buf: [64]u8 = undefined;
            var w = std.Io.File.stdout().writerStreaming(init.io, &buf);
            try w.interface.print("sif {s}\n", .{build_options.version});
            try w.interface.flush();
            return;
        }
    }

    var term = try tty.Tty.init();
    defer term.deinit();
    try loop.run(init.gpa, &term);
}

test {
    _ = @import("term/input.zig");
    _ = @import("render/grid.zig");
    _ = @import("render/diff.zig");
}
