const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const PieceTable = @import("piece_table.zig").PieceTable;
const Piece = @import("piece_table.zig").Piece;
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

/// How a language server counts columns.
pub const Encoding = enum { utf8, utf16 };

/// A change as a language server takes it: the range replaced, in the text
/// as it was, with columns in the server's encoding, and the new text.
pub const Change = struct { start: Point, end: Point, text: []u8 };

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
    /// Set while a language server follows the buffer: each edit is also
    /// recorded in `changes`, with columns in this encoding.
    sync: ?Encoding = null,
    changes: std.ArrayList(Change) = .empty,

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
        b.clearChanges();
        b.changes.deinit(b.gpa);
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
            .pieces = try b.gpa.dupe(Piece, b.table.pieces.items),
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
        try b.changes.ensureUnusedCapacity(b.gpa, 1);
        // The stores never change, so bytes the two states take from the
        // same place hold the same text. Those they share at the start and
        // end are kept, and the rest is one edit. Bytes are compared, not
        // pieces: an edit splits a piece in two, and neither half equals it.
        const old = b.table.pieces.items;
        const prefix = sharedBytes(old, s.pieces, false);
        const suffix = @min(sharedBytes(old, s.pieces, true), @min(b.table.len, s.len) - prefix);
        const range: ?[2]Point = if (b.sync) |enc| .{ b.syncPoint(prefix, enc), b.syncPoint(b.table.len - suffix, enc) } else null;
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
        if (range) |r| {
            const text = try b.gpa.dupe(u8, try b.table.slice(b.gpa, prefix, edit.new_end, &b.scratch));
            b.changes.appendAssumeCapacity(.{ .start = r[0], .end = r[1], .text = text });
        }
        b.step_saved = false;
        return s.cursor;
    }

    /// How many bytes at the start (or the end) of two piece lists come from
    /// the same place in the same store.
    fn sharedBytes(x: []const Piece, y: []const Piece, comptime from_end: bool) usize {
        var i: usize = 0;
        var j: usize = 0;
        // Bytes used of x's and y's current pieces.
        var xi: usize = 0;
        var yi: usize = 0;
        var n: usize = 0;
        while (i < x.len and j < y.len) {
            const p = x[if (from_end) x.len - 1 - i else i];
            const q = y[if (from_end) y.len - 1 - j else j];
            if (p.source != q.source) break;
            const at_p = if (from_end) p.start + p.len - xi else p.start + xi;
            const at_q = if (from_end) q.start + q.len - yi else q.start + yi;
            if (at_p != at_q) break;
            const step = @min(p.len - xi, q.len - yi);
            n += step;
            xi += step;
            yi += step;
            if (xi == p.len) {
                i += 1;
                xi = 0;
            }
            if (yi == q.len) {
                j += 1;
                yi = 0;
            }
        }
        return n;
    }

    pub fn undoStep(b: *Buffer, cursor: usize) !?usize {
        return b.swapState(&b.history.undo, &b.history.redo, cursor);
    }

    pub fn redoStep(b: *Buffer, cursor: usize) !?usize {
        return b.swapState(&b.history.redo, &b.history.undo, cursor);
    }

    pub fn insert(b: *Buffer, pos: usize, text: []const u8) !void {
        try b.beforeEdit();
        try b.record(pos, pos, text);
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
        try b.record(start, end, "");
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

    /// Records a change for the language server, if one follows the buffer.
    /// Called before the text changes.
    fn record(b: *Buffer, start: usize, end: usize, text: []const u8) !void {
        const enc = b.sync orelse return;
        try b.changes.ensureUnusedCapacity(b.gpa, 1);
        b.changes.appendAssumeCapacity(.{ .start = b.syncPoint(start, enc), .end = b.syncPoint(end, enc), .text = try b.gpa.dupe(u8, text) });
    }

    /// `pos` as a row and a column in `enc`. Reads the pieces directly, not
    /// through `scratch`, which may hold the text being inserted.
    pub fn syncPoint(b: *const Buffer, pos: usize, enc: Encoding) Point {
        const p = b.pointAt(pos);
        if (enc == .utf8) return p;
        const from = pos - p.col;
        var units: usize = 0;
        var at: usize = 0;
        for (b.table.pieces.items) |piece| {
            const end = at + piece.len;
            defer at = end;
            if (end <= from) continue;
            if (at >= pos) break;
            for (b.table.bytes(piece)[@max(from, at) - at .. @min(pos, end) - at]) |byte| {
                // Four-byte sequences are surrogate pairs; continuation
                // bytes add nothing.
                if (byte & 0xc0 != 0x80) units += if (byte >= 0xf0) 2 else 1;
            }
        }
        return .{ .row = p.row, .col = units };
    }

    /// The byte offset of `p`, a row and a column in `enc` from a language
    /// server, clamped to the text.
    pub fn syncOffset(b: *Buffer, p: Point, enc: Encoding) !usize {
        if (p.row >= b.lineCount()) return b.len();
        const start = b.lineStart(p.row);
        const text = try b.line(p.row);
        if (enc == .utf8) return start + @min(p.col, text.len);
        var units: usize = 0;
        for (text, 0..) |byte, i| {
            if (byte & 0xc0 == 0x80) continue;
            if (units >= p.col) return start + i;
            units += if (byte >= 0xf0) 2 else 1;
        }
        return start + text.len;
    }

    pub fn clearChanges(b: *Buffer) void {
        for (b.changes.items) |c| b.gpa.free(c.text);
        b.changes.clearRetainingCapacity();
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

test "undo records only the changed bytes as its edit" {
    var b = try Buffer.initBytes(testing.allocator, "abc\ndef\n");
    defer b.deinit(testing.io);
    b.startStep(0);
    try b.insert(5, "xy");
    b.edits.clearRetainingCapacity();
    _ = try b.undoStep(0);
    try testing.expectEqual(@as(usize, 1), b.edits.items.len);
    const e = b.edits.items[0];
    try testing.expectEqual(@as(usize, 5), e.start);
    try testing.expectEqual(@as(usize, 7), e.old_end);
    try testing.expectEqual(@as(usize, 5), e.new_end);
    try testing.expectEqual(Point{ .row = 1, .col = 1 }, e.start_point);

    b.edits.clearRetainingCapacity();
    _ = try b.redoStep(0);
    const r = b.edits.items[0];
    try testing.expectEqual(@as(usize, 5), r.start);
    try testing.expectEqual(@as(usize, 5), r.old_end);
    try testing.expectEqual(@as(usize, 7), r.new_end);
}

test "changes for a language server, in UTF-16 columns" {
    var b = try Buffer.initBytes(testing.allocator, "a😀b\nc\n");
    defer b.deinit(testing.io);
    b.sync = .utf16;
    b.startStep(0);
    // After the emoji: byte 5, UTF-16 column 3.
    try b.insert(5, "xy");
    try b.delete(8, 10);
    _ = try b.undoStep(0);
    const ch = b.changes.items;
    try testing.expectEqual(@as(usize, 3), ch.len);
    try testing.expectEqual(Point{ .row = 0, .col = 3 }, ch[0].start);
    try testing.expectEqual(Point{ .row = 0, .col = 3 }, ch[0].end);
    try testing.expectEqualStrings("xy", ch[0].text);
    try testing.expectEqual(Point{ .row = 0, .col = 6 }, ch[1].start);
    try testing.expectEqual(Point{ .row = 1, .col = 1 }, ch[1].end);
    try testing.expectEqualStrings("", ch[1].text);
    // Undo replaces "xyb" at 0:3..0:6 with "b\nc".
    try testing.expectEqual(Point{ .row = 0, .col = 3 }, ch[2].start);
    try testing.expectEqual(Point{ .row = 0, .col = 6 }, ch[2].end);
    try testing.expectEqualStrings("b\nc", ch[2].text);
    b.clearChanges();

    b.sync = .utf8;
    b.startStep(0);
    try b.insert(5, "z");
    try testing.expectEqual(Point{ .row = 0, .col = 5 }, b.changes.items[0].start);
}

test "server positions back to byte offsets" {
    var b = try Buffer.initBytes(testing.allocator, "a😀b\nc\n");
    defer b.deinit(testing.io);
    try testing.expectEqual(@as(usize, 5), try b.syncOffset(.{ .row = 0, .col = 3 }, .utf16));
    try testing.expectEqual(@as(usize, 5), try b.syncOffset(.{ .row = 0, .col = 5 }, .utf8));
    // Past the end of a line or of the text, clamped.
    try testing.expectEqual(@as(usize, 6), try b.syncOffset(.{ .row = 0, .col = 99 }, .utf16));
    try testing.expectEqual(@as(usize, 8), try b.syncOffset(.{ .row = 1, .col = 1 }, .utf16));
    try testing.expectEqual(@as(usize, 8), try b.syncOffset(.{ .row = 7, .col = 0 }, .utf8));
}

test "a step that changes nothing is not recorded" {
    var b = try Buffer.initBytes(testing.allocator, "a");
    defer b.deinit(testing.io);
    b.startStep(0);
    b.startStep(0);
    try testing.expectEqual(@as(?usize, null), try b.undoStep(0));
}
