const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const PieceTable = @import("piece_table.zig").PieceTable;
const Lines = @import("lines.zig").Lines;

/// One open document. Owns the file mapping, the piece table and the line index.
pub const Buffer = struct {
    gpa: Allocator,
    path: ?[]u8,
    map: ?Io.File.MemoryMap,
    table: PieceTable,
    lines: Lines,
    /// The file ends with a newline. The newline is not part of `table`.
    eol: bool,
    /// The buffer has no lines at all (a new or empty file, or every line
    /// deleted). Saving writes zero bytes instead of one empty line.
    empty: bool,
    modified: bool = false,
    scratch: std.ArrayList(u8) = .empty,

    /// Opens `path`, or starts an empty buffer for it if it does not exist.
    pub fn open(gpa: Allocator, io: Io, path: []const u8) !Buffer {
        const owned_path = try gpa.dupe(u8, path);
        errdefer gpa.free(owned_path);
        const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                var b = try initBytes(gpa, "");
                b.path = owned_path;
                return b;
            },
            else => return err,
        };
        const stat = file.stat(io) catch |err| {
            file.close(io);
            return err;
        };
        if (stat.size == 0) {
            file.close(io);
            var b = try initBytes(gpa, "");
            b.path = owned_path;
            return b;
        }
        var map = Io.File.MemoryMap.create(io, file, .{
            .len = stat.size,
            .protection = .{ .read = true },
            .populate = false,
        }) catch |err| {
            file.close(io);
            return err;
        };
        errdefer {
            map.destroy(io);
            file.close(io);
        }
        var b = try initBytes(gpa, map.memory[0..stat.size]);
        b.path = owned_path;
        b.map = map;
        return b;
    }

    /// A buffer over `bytes`, which must outlive it.
    pub fn initBytes(gpa: Allocator, bytes: []const u8) !Buffer {
        const eol = bytes.len == 0 or bytes[bytes.len - 1] == '\n';
        const text = if (bytes.len > 0 and eol) bytes[0 .. bytes.len - 1] else bytes;
        var table = try PieceTable.init(gpa, text);
        errdefer table.deinit(gpa);
        return .{
            .gpa = gpa,
            .path = null,
            .map = null,
            .table = table,
            .lines = try Lines.init(gpa, text),
            .eol = eol,
            .empty = bytes.len == 0,
        };
    }

    pub fn deinit(b: *Buffer, io: Io) void {
        b.table.deinit(b.gpa);
        b.lines.deinit(b.gpa);
        b.scratch.deinit(b.gpa);
        if (b.map) |*m| {
            const file = m.file;
            m.destroy(io);
            file.close(io);
        }
        if (b.path) |p| b.gpa.free(p);
    }

    /// Writes the buffer to its path through a temporary file and a rename.
    /// Returns the number of bytes written.
    pub fn save(b: *Buffer, io: Io) !usize {
        const path = b.path orelse return error.NoFileName;
        // Write through symlinks instead of replacing them.
        var real_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const real = if (Io.Dir.cwd().realPathFile(io, path, &real_buf)) |n|
            real_buf[0..n]
        else |err| switch (err) {
            error.FileNotFound => path,
            else => return err,
        };
        const permissions: Io.File.Permissions = if (Io.Dir.cwd().statFile(io, real, .{})) |st|
            st.permissions
        else |err| switch (err) {
            error.FileNotFound => .default_file,
            else => return err,
        };

        var af = try Io.Dir.cwd().createFileAtomic(io, real, .{ .permissions = permissions, .replace = true });
        defer af.deinit(io);
        var buf: [64 * 1024]u8 = undefined;
        var w = af.file.writerStreaming(io, &buf);
        var size: usize = 0;
        if (!b.empty) {
            try b.table.write(&w.interface);
            size = b.table.len;
            if (b.eol) {
                try w.interface.writeByte('\n');
                size += 1;
            }
        }
        try w.interface.flush();
        try af.replace(io);
        b.modified = false;
        return size;
    }

    pub fn len(b: *const Buffer) usize {
        return b.table.len;
    }

    pub fn lineCount(b: *const Buffer) usize {
        return b.lines.count();
    }

    pub fn lineStart(b: *const Buffer, n: usize) usize {
        return b.lines.starts.items[n];
    }

    /// Offset of the end of line `n`, not counting its newline.
    pub fn lineEnd(b: *const Buffer, n: usize) usize {
        return if (n + 1 < b.lineCount()) b.lines.starts.items[n + 1] - 1 else b.table.len;
    }

    pub fn lineOf(b: *const Buffer, pos: usize) usize {
        return b.lines.lineOf(pos);
    }

    /// The text of line `n` without its newline. Valid until the next call
    /// to `line` or the next edit.
    pub fn line(b: *Buffer, n: usize) ![]const u8 {
        return b.table.slice(b.gpa, b.lineStart(n), b.lineEnd(n), &b.scratch);
    }

    pub fn insert(b: *Buffer, pos: usize, text: []const u8) !void {
        try b.table.insert(b.gpa, pos, text);
        try b.lines.inserted(b.gpa, pos, text);
        b.empty = false;
        b.modified = true;
    }

    pub fn delete(b: *Buffer, start: usize, end: usize) !void {
        try b.table.delete(b.gpa, start, end);
        b.lines.deleted(start, end);
        b.modified = true;
    }

    /// Deletes every line.
    pub fn clear(b: *Buffer) !void {
        try b.delete(0, b.len());
        b.empty = true;
    }
};

const testing = std.testing;

test "final newline is kept apart from the text" {
    var b = try Buffer.initBytes(testing.allocator, "ab\ncd\n");
    defer b.deinit(testing.io);
    try testing.expect(b.eol);
    try testing.expectEqual(@as(usize, 2), b.lineCount());
    try testing.expectEqualStrings("cd", try b.line(1));

    var c = try Buffer.initBytes(testing.allocator, "ab");
    defer c.deinit(testing.io);
    try testing.expect(!c.eol);
    try testing.expectEqual(@as(usize, 1), c.lineCount());
}

test "lines follow edits" {
    var b = try Buffer.initBytes(testing.allocator, "one\ntwo");
    defer b.deinit(testing.io);
    try b.insert(3, "\nnew");
    try testing.expectEqual(@as(usize, 3), b.lineCount());
    try testing.expectEqualStrings("new", try b.line(1));
    try testing.expectEqual(@as(usize, 8), b.lineStart(2));
    try b.delete(3, 7);
    try testing.expectEqualStrings("two", try b.line(1));
    try testing.expect(b.modified);
}

test "open and save round trip" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "hello\nworld\n" });
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPathFile(io, "f.txt", &path_buf)];

    var b = try Buffer.open(testing.allocator, io, path);
    defer b.deinit(io);
    try testing.expectEqual(@as(usize, 2), b.lineCount());
    try b.insert(5, ",");
    try testing.expectEqual(@as(usize, 13), try b.save(io));
    try testing.expect(!b.modified);

    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("hello,\nworld\n", try tmp.dir.readFile(io, "f.txt", &out));
    // The old mapping stays valid after the file is replaced.
    try testing.expectEqualStrings("world", try b.line(1));

    try b.clear();
    try testing.expectEqual(@as(usize, 0), try b.save(io));
    try testing.expectEqualStrings("", try tmp.dir.readFile(io, "f.txt", &out));
}

test "new file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "new.txt" });
    defer testing.allocator.free(path);

    var b = try Buffer.open(testing.allocator, io, path);
    defer b.deinit(io);
    try testing.expect(b.empty);
    try b.insert(0, "x");
    try testing.expectEqual(@as(usize, 2), try b.save(io));
}
