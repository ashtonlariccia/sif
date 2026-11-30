//! `:` commands.

const std = @import("std");
const Editor = @import("../editor.zig").Editor;

pub fn run(ed: *Editor, line: []const u8) !void {
    const trimmed = std.mem.trim(u8, line, " ");
    const split = std.mem.indexOfScalar(u8, trimmed, ' ') orelse trimmed.len;
    const name = trimmed[0..split];
    const arg = std.mem.trim(u8, trimmed[split..], " ");

    if (name.len == 0) return;
    if (eql(name, "w")) {
        _ = try write(ed);
    } else if (eql(name, "q")) {
        if (ed.buf.isModified()) return notSaved(ed);
        ed.quit = true;
    } else if (eql(name, "q!")) {
        ed.quit = true;
    } else if (eql(name, "wq")) {
        if (try write(ed)) ed.quit = true;
    } else if (eql(name, "x")) {
        if (!ed.buf.isModified() or try write(ed)) ed.quit = true;
    } else if (eql(name, "noh") or eql(name, "nohlsearch")) {
        ed.search_hidden = true;
    } else if (eql(name, "e")) {
        if (ed.buf.isModified()) return notSaved(ed);
        const path = if (arg.len > 0) arg else ed.buf.path orelse
            return ed.setMessage(true, "E32: No file name", .{});
        // `path` may point into the buffer being replaced.
        const owned = try ed.gpa.dupe(u8, path);
        defer ed.gpa.free(owned);
        ed.open(owned) catch |err| return ed.setMessage(true, "\"{s}\" {s}", .{ owned, @errorName(err) });
        try ed.setMessage(false, "\"{s}\" {d}L", .{ owned, ed.buf.lineCount() });
    } else {
        try ed.setMessage(true, "E492: Not an editor command: {s}", .{trimmed});
    }
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn notSaved(ed: *Editor) !void {
    try ed.setMessage(true, "E37: No write since last change (add ! to override)", .{});
}

/// Saves the buffer and reports the result. Returns false if it failed.
fn write(ed: *Editor) !bool {
    const path = ed.buf.path orelse {
        try ed.setMessage(true, "E32: No file name", .{});
        return false;
    };
    const size = ed.buf.save(ed.io) catch |err| {
        try ed.setMessage(true, "E212: Can't open file for writing: {s}", .{@errorName(err)});
        return false;
    };
    const lines = if (ed.buf.empty) 0 else ed.buf.lineCount();
    try ed.setMessage(false, "\"{s}\" {d}L, {d}B written", .{ path, lines, size });
    return true;
}

const testing = std.testing;

test "unknown command and quit guards" {
    var ed: Editor = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .buf = try @import("../buffer/buffer.zig").Buffer.initBytes(testing.allocator, "a"),
    };
    defer ed.deinit();
    try run(&ed, "nope");
    try testing.expectEqualStrings("E492: Not an editor command: nope", ed.message.items);
    try ed.buf.insert(0, "x");
    try run(&ed, "q");
    try testing.expect(!ed.quit);
    try testing.expect(ed.message_is_error);
    try run(&ed, "w");
    try testing.expectEqualStrings("E32: No file name", ed.message.items);
    try run(&ed, "q!");
    try testing.expect(ed.quit);
}

test "write and edit" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "two\nthree\n" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const a = try std.fs.path.join(testing.allocator, &.{ dir, "a.txt" });
    defer testing.allocator.free(a);
    const b = try std.fs.path.join(testing.allocator, &.{ dir, "b.txt" });
    defer testing.allocator.free(b);

    var ed = try Editor.init(testing.allocator, io, a);
    defer ed.deinit();
    try ed.buf.insert(3, "!");
    const cmd = try std.fmt.allocPrint(testing.allocator, "e {s}", .{b});
    defer testing.allocator.free(cmd);
    try run(&ed, cmd);
    try testing.expect(ed.message_is_error);
    try run(&ed, "w");
    try testing.expect(!ed.message_is_error);
    try testing.expect(std.mem.endsWith(u8, ed.message.items, "1L, 5B written"));
    try run(&ed, cmd);
    try testing.expectEqual(@as(usize, 2), ed.buf.lineCount());
    try run(&ed, "x");
    try testing.expect(ed.quit);

    var out: [16]u8 = undefined;
    try testing.expectEqualStrings("one!\n", try tmp.dir.readFile(io, "a.txt", &out));
}
