//! The picker's preview: the start of a file, highlighted when its grammar
//! is loaded. Only the first `max_bytes` are read, which is more than a
//! preview pane shows and quick to parse on the main thread.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Buffer = @import("../buffer/buffer.zig").Buffer;
const Syntax = @import("../syntax/syntax.zig").Syntax;
const Languages = @import("../syntax/language.zig").Languages;

pub const max_bytes = 16 * 1024;

pub const Preview = struct {
    gpa: Allocator,
    path: []u8,
    /// The bytes read; `buf` points into them.
    bytes: []u8,
    buf: Buffer,
    syntax: ?Syntax = null,
    /// Shown instead of the text: "<binary>" or why the file can't be read.
    note: ?[]const u8 = null,

    /// Reads `path` in `dir`.
    pub fn load(gpa: Allocator, io: Io, dir: Io.Dir, langs: *Languages, path: []const u8) !Preview {
        const owned = try gpa.dupe(u8, path);
        errdefer gpa.free(owned);
        var bytes = try gpa.alloc(u8, max_bytes);
        errdefer gpa.free(bytes);
        var note: ?[]const u8 = null;
        var len: usize = 0;
        if (dir.openFile(io, path, .{})) |file| {
            defer file.close(io);
            len = file.readPositionalAll(io, bytes, 0) catch |err| blk: {
                note = @errorName(err);
                break :blk 0;
            };
        } else |err| note = @errorName(err);
        if (std.mem.indexOfScalar(u8, bytes[0..len], 0) != null) {
            note = "<binary>";
            len = 0;
        }
        // A cut-off file ends at its last whole line.
        if (len == max_bytes) len = if (std.mem.lastIndexOfScalar(u8, bytes, '\n')) |i| i + 1 else len;
        bytes = try gpa.realloc(bytes, len);
        var v: Preview = .{ .gpa = gpa, .path = owned, .bytes = bytes, .buf = try Buffer.initBytes(gpa, bytes), .note = note };
        errdefer v.buf.deinit(io);
        if (note == null) try v.highlight(io, langs);
        return v;
    }

    /// Parses the text if its language is ready.
    pub fn highlight(v: *Preview, io: Io, langs: *Languages) !void {
        const index = langs.forPath(v.path) orelse return;
        switch (try langs.get(v.gpa, io, index)) {
            .ready => |l| v.syntax = try Syntax.init(v.gpa, l, &v.buf, null),
            .loading, .missing => {},
        }
    }

    pub fn deinit(v: *Preview, io: Io) void {
        if (v.syntax) |*s| s.deinit();
        v.buf.deinit(io);
        v.gpa.free(v.bytes);
        v.gpa.free(v.path);
    }
};

const testing = std.testing;

test "preview" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\ntwo\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.bin", .data = "ab\x00cd" });
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var langs: Languages = .{};
    defer langs.deinit(testing.allocator);

    const a = try std.fs.path.join(testing.allocator, &.{ dir, "a.txt" });
    defer testing.allocator.free(a);
    var v = try Preview.load(testing.allocator, io, Io.Dir.cwd(), &langs, a);
    defer v.deinit(io);
    try testing.expectEqual(@as(?[]const u8, null), v.note);
    try testing.expectEqual(@as(usize, 2), v.buf.lineCount());

    const b = try std.fs.path.join(testing.allocator, &.{ dir, "b.bin" });
    defer testing.allocator.free(b);
    var vb = try Preview.load(testing.allocator, io, Io.Dir.cwd(), &langs, b);
    defer vb.deinit(io);
    try testing.expectEqualStrings("<binary>", vb.note.?);

    var vm = try Preview.load(testing.allocator, io, Io.Dir.cwd(), &langs, "/nonexistent/x");
    defer vm.deinit(io);
    try testing.expectEqualStrings("FileNotFound", vm.note.?);
}
