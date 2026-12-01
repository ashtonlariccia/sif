//! Lists the files under a directory, depth first, skipping hidden files and
//! what `.gitignore` and `.ignore` files exclude. Symlinks to files are
//! listed; symlinks to directories are not followed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const ignore = @import("ignore.zig");

const Frame = struct {
    iter: Dir.Iterator,
    /// Length of `Walker.path` for this directory.
    path_len: usize,
    /// Ignore rules this directory added to `Walker.rules`.
    rules: usize,
};

pub const Walker = struct {
    gpa: Allocator,
    stack: std.ArrayList(Frame) = .empty,
    /// The current directory's path from the root, then the entry's name.
    path: std.ArrayList(u8) = .empty,
    rules: std.ArrayList(ignore.Rules) = .empty,

    /// Walks `root`, which must stay open until `deinit`.
    pub fn init(gpa: Allocator, io: Io, root: Dir) !Walker {
        var w: Walker = .{ .gpa = gpa };
        errdefer w.deinit(io);
        try w.push(io, root, 0);
        return w;
    }

    pub fn deinit(w: *Walker, io: Io) void {
        // The root (the first frame) belongs to the caller.
        for (w.stack.items[@min(1, w.stack.items.len)..]) |f| f.iter.reader.dir.close(io);
        for (w.rules.items) |r| freeRules(w.gpa, r);
        w.stack.deinit(w.gpa);
        w.path.deinit(w.gpa);
        w.rules.deinit(w.gpa);
    }

    /// The next file's path from the root, valid until the next call.
    pub fn next(w: *Walker, io: Io) !?[]const u8 {
        while (w.stack.items.len > 0) {
            const top = &w.stack.items[w.stack.items.len - 1];
            const entry = try top.iter.next(io) orelse {
                w.pop(io);
                continue;
            };
            if (entry.name[0] == '.') continue;
            w.path.shrinkRetainingCapacity(top.path_len);
            if (top.path_len > 0) try w.path.append(w.gpa, '/');
            try w.path.appendSlice(w.gpa, entry.name);
            const dir = top.iter.reader.dir;
            const kind = switch (entry.kind) {
                .sym_link, .unknown => (dir.statFile(io, entry.name, .{}) catch continue).kind,
                else => |k| k,
            };
            if (kind != .file and kind != .directory) continue;
            if (ignore.ignored(w.rules.items, w.path.items, kind == .directory)) continue;
            if (kind == .file) return w.path.items;
            if (entry.kind != .directory) continue;
            const sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch |err| switch (err) {
                error.AccessDenied, error.PermissionDenied, error.FileNotFound, error.NotDir, error.SymLinkLoop => continue,
                else => return err,
            };
            w.push(io, sub, w.path.items.len) catch |err| {
                sub.close(io);
                return err;
            };
        }
        return null;
    }

    fn push(w: *Walker, io: Io, dir: Dir, path_len: usize) !void {
        const before = w.rules.items.len;
        errdefer {
            for (w.rules.items[before..]) |r| freeRules(w.gpa, r);
            w.rules.shrinkRetainingCapacity(before);
        }
        for ([_][]const u8{ ".gitignore", ".ignore" }) |name| {
            const text = dir.readFileAlloc(io, name, w.gpa, .limited(1 << 20)) catch |err| switch (err) {
                error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.IsDir => continue,
                else => return err,
            };
            errdefer w.gpa.free(text);
            const base = try w.gpa.dupe(u8, w.path.items[0..path_len]);
            errdefer w.gpa.free(base);
            const rules = try ignore.parse(w.gpa, text);
            errdefer w.gpa.free(rules);
            try w.rules.append(w.gpa, .{ .base = base, .text = text, .rules = rules });
        }
        try w.stack.append(w.gpa, .{ .iter = dir.iterate(), .path_len = path_len, .rules = w.rules.items.len - before });
    }

    fn pop(w: *Walker, io: Io) void {
        const f = w.stack.pop().?;
        if (w.stack.items.len > 0) f.iter.reader.dir.close(io);
        for (w.rules.items[w.rules.items.len - f.rules ..]) |r| freeRules(w.gpa, r);
        w.rules.shrinkRetainingCapacity(w.rules.items.len - f.rules);
    }
};

fn freeRules(gpa: Allocator, r: ignore.Rules) void {
    gpa.free(r.base);
    gpa.free(r.text);
    gpa.free(r.rules);
}

const testing = std.testing;

test "walk" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const files = [_][]const u8{ "a.txt", "src/main.zig", "src/x.log", "src/keep.log", "src/deep/b.zig", "out/bin", ".hidden/c", ".dot", "sub/gen.zig", "sub/ok.zig" };
    for (files) |f| {
        if (std.fs.path.dirname(f)) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "" });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "out/\n*.log\n!keep.log\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/.ignore", .data = "/gen.zig\n" });

    var w = try Walker.init(testing.allocator, io, tmp.dir);
    defer w.deinit(io);
    var found: std.ArrayList([]const u8) = .empty;
    defer {
        for (found.items) |f| testing.allocator.free(f);
        found.deinit(testing.allocator);
    }
    while (try w.next(io)) |p| try found.append(testing.allocator, try testing.allocator.dupe(u8, p));
    std.mem.sort([]const u8, found.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    const want = [_][]const u8{ "a.txt", "src/deep/b.zig", "src/keep.log", "src/main.zig", "sub/ok.zig" };
    try testing.expectEqual(want.len, found.items.len);
    for (want, found.items) |a, b| try testing.expectEqualStrings(a, b);
}
