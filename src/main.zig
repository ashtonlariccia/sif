const std = @import("std");
const build_options = @import("build_options");

pub fn main(init: std.process.Init) !void {
    var buf: [64]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(init.io, &buf);
    try w.interface.print("sif {s}\n", .{build_options.version});
    try w.interface.flush();
}
