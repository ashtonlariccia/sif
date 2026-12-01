const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const PieceTable = @import("piece_table.zig").PieceTable;
const Lines = @import("lines.zig").Lines;
const undo = @import("undo.zig");
const Marks = @import("marks.zig").Marks;

/// A text change, kept for the syntax tree until it is applied. Points are
/// rows and byte columns before (`old_end`) and after (`new_end`) the change.
pub const Edit = struct {
    start: usize,
    old_end: usize,
    new_end: usize,
    start_point: Point,
    old_end_point: Point,
    new_end_point: Point,
};

pub const Point = struct { row: usize, col: usize };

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
    scratch: std.ArrayList(u8) = .empty,
    history: undo.History = .{},
    marks: Marks = .{},
    /// The current undo step already has its snapshot.
    step_saved: bool = false,
    step_cursor: usize = 0,
    /// Identifies the current text state; `saved_id` is the state on disk.
    id: u64 = 0,
    next_id: u64 = 1,
    saved_id: u64 = 0,
    /// Changes since the syntax tree last caught up.
    edits: std.ArrayList(Edit) = .empty,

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
        b.history.deinit(b.gpa);
        b.marks.deinit(b.gpa);
        b.edits.deinit(b.gpa);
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
        b.saved_id = b.id;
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

    fn pointAt(b: *const Buffer, pos: usize) Point {
        const row = b.lineOf(pos);
        return .{ .row = row, .col = pos - b.lineStart(row) };
    }

    pub fn isModified(b: *const Buffer) bool {
        return b.id != b.saved_id;
    }

    /// Starts a new undo step. Its snapshot is taken at the first edit, so a
    /// step that changes nothing leaves no trace. `cursor` is restored on undo.
    pub fn startStep(b: *Buffer, cursor: usize) void {
        b.step_saved = false;
        b.step_cursor = cursor;
    }

    fn beforeEdit(b: *Buffer) !void {
        if (b.step_saved) return;
        const s = try b.snapshot(b.step_cursor);
        errdefer s.deinit(b.gpa);
        try b.history.undo.append(b.gpa, s);
        b.history.clearRedo(b.gpa);
        b.step_saved = true;
        b.id = b.next_id;
        b.next_id += 1;
    }

    fn snapshot(b: *const Buffer, cursor: usize) !undo.Snapshot {
        return .{
            .pieces = try b.gpa.dupe(@import("piece_table.zig").Piece, b.table.pieces.items),
            .len = b.table.len,
            .eol = b.eol,
            .empty = b.empty,
            .cursor = cursor,
            .id = b.id,
        };
    }

    /// Moves the current state onto `to` and restores the top of `from`.
    /// Returns the cursor saved with the restored state, or null if `from` is empty.
    fn swapState(b: *Buffer, from: *std.ArrayList(undo.Snapshot), to: *std.ArrayList(undo.Snapshot), cursor: usize) !?usize {
        if (from.items.len == 0) return null;
        const current = try b.snapshot(cursor);
        errdefer current.deinit(b.gpa);
        try to.append(b.gpa, current);
        const s = from.pop().?;
        defer s.deinit(b.gpa);
        try b.edits.ensureUnusedCapacity(b.gpa, 1);
        // Pieces never change once made, so the pieces the two states share
        // at the start and end hold the same text, and the rest is one edit.
        const old = b.table.pieces.items;
        const Piece = @import("piece_table.zig").Piece;
        var front: usize = 0;
        var prefix: usize = 0;
        while (front < old.len and front < s.pieces.len and std.meta.eql(old[front], s.pieces[front])) : (front += 1) prefix += old[front].len;
        var back: usize = 0;
        var suffix: usize = 0;
        while (back < old.len - front and back < s.pieces.len - front) : (back += 1) {
            const p: Piece = old[old.len - 1 - back];
            if (!std.meta.eql(p, s.pieces[s.pieces.len - 1 - back])) break;
            suffix += p.len;
        }
        var edit: Edit = .{
            .start = prefix,
            .old_end = b.table.len - suffix,
            .new_end = s.len - suffix,
            .start_point = b.pointAt(prefix),
            .old_end_point = b.pointAt(b.table.len - suffix),
            .new_end_point = undefined,
        };
        b.table.pieces.clearRetainingCapacity();
        try b.table.pieces.appendSlice(b.gpa, s.pieces);
        b.table.len = s.len;
        b.eol = s.eol;
        b.empty = s.empty;
        b.id = s.id;
        try b.lines.rebuild(b.gpa, &b.table);
        b.marks.clamp(b.table.len);
        edit.new_end_point = b.pointAt(edit.new_end);
        b.edits.appendAssumeCapacity(edit);
        b.step_saved = false;
        return s.cursor;
    }

    pub fn undoStep(b: *Buffer, cursor: usize) !?usize {
        return b.swapState(&b.history.undo, &b.history.redo, cursor);
    }

    pub fn redoStep(b: *Buffer, cursor: usize) !?usize {
        return b.swapState(&b.history.redo, &b.history.undo, cursor);
    }

    pub fn insert(b: *Buffer, pos: usize, text: []const u8) !void {
        try b.beforeEdit();
        try b.edits.ensureUnusedCapacity(b.gpa, 1);
        const start = b.pointAt(pos);
        var end = start;
        if (std.mem.lastIndexOfScalar(u8, text, '\n')) |nl| {
            end.row += std.mem.count(u8, text, "\n");
            end.col = text.len - nl - 1;
        } else end.col += text.len;
        b.edits.appendAssumeCapacity(.{
            .start = pos,
            .old_end = pos,
            .new_end = pos + text.len,
            .start_point = start,
            .old_end_point = start,
            .new_end_point = end,
        });
        try b.table.insert(b.gpa, pos, text);
        try b.lines.inserted(b.gpa, pos, text);
        b.marks.inserted(pos, text.len);
        b.empty = false;
    }

    pub fn delete(b: *Buffer, start: usize, end: usize) !void {
        try b.beforeEdit();
        try b.edits.ensureUnusedCapacity(b.gpa, 1);
        const start_point = b.pointAt(start);
        b.edits.appendAssumeCapacity(.{
            .start = start,
            .old_end = end,
            .new_end = start,
            .start_point = start_point,
            .old_end_point = b.pointAt(end),
            .new_end_point = start_point,
        });
        try b.table.delete(b.gpa, start, end);
        b.lines.deleted(start, end);
        b.marks.deleted(start, end);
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
    try testing.expect(b.isModified());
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
    try testing.expect(!b.isModified());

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

fn expectText(b: *const Buffer, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try b.table.write(&out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "undo and redo steps" {
    var b = try Buffer.initBytes(testing.allocator, "ab\ncd");
    defer b.deinit(testing.io);
    b.startStep(1);
    try b.insert(1, "x");
    try b.insert(2, "\ny");
    b.startStep(7);
    try b.delete(0, 3);
    try expectText(&b, "yb\ncd");
    try testing.expectEqual(@as(usize, 2), b.lineCount());

    try testing.expectEqual(@as(?usize, 7), try b.undoStep(0));
    try expectText(&b, "ax\nyb\ncd");
    try testing.expectEqual(@as(?usize, 1), try b.undoStep(7));
    try expectText(&b, "ab\ncd");
    try testing.expectEqual(@as(usize, 2), b.lineCount());
    try testing.expect(!b.isModified());
    try testing.expectEqual(@as(?usize, null), try b.undoStep(1));

    try testing.expectEqual(@as(?usize, 7), try b.redoStep(1));
    try expectText(&b, "ax\nyb\ncd");
    try testing.expect(b.isModified());

    // A new change drops the redo history.
    b.startStep(0);
    try b.insert(0, "!");
    try testing.expectEqual(@as(?usize, null), try b.redoStep(0));
}

test "a step that changes nothing is not recorded" {
    var b = try Buffer.initBytes(testing.allocator, "a");
    defer b.deinit(testing.io);
    b.startStep(0);
    b.startStep(0);
    try testing.expectEqual(@as(?usize, null), try b.undoStep(0));
}
