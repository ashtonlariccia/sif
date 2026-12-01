//! The file picker: the query and matches on the main thread, and a worker
//! that walks the directory sif was started from and scores the paths.
//! The worker owns the path list. It posts the best matches whenever the
//! query or the browsed directory changes, and every so often while the
//! walk is still going. With an empty query it lists the browsed
//! directory's own entries; otherwise it matches every file below it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Queue = @import("../loop.zig").Queue;
const Walker = @import("walk.zig").Walker;
const fuzzy = @import("fuzzy.zig");
const Preview = @import("preview.zig").Preview;
const Languages = @import("../syntax/language.zig").Languages;

/// The most matches sent; more than fit on any screen.
pub const max_results = 200;
/// How often matches are posted while the walk goes on.
const walk_post_ms = 30;

/// The best matches for one query, best first. Allocated by the worker and
/// freed by the main thread.
pub const Results = struct {
    /// The picker that asked; a closed one's results are dropped.
    session: u64,
    /// The query they answer.
    gen: u64,
    /// From the walked directory. A directory's ends in `/`.
    paths: [][]const u8,
    /// Holds the bytes of `paths`.
    names: []u8,
    /// Bytes of each path taken by the browsed directory and its `/`.
    dir_len: usize,
    /// How many entries matched, and how many files are below the
    /// browsed directory.
    matched: usize,
    total: usize,
    /// The walk is over.
    done: bool,
    /// A directory's entries for the preview, not matches; `gen` counts
    /// preview requests.
    peek: bool = false,
    /// Why the walk stopped early.
    err: ?anyerror = null,

    pub fn destroy(r: *Results, gpa: Allocator) void {
        gpa.free(r.paths);
        gpa.free(r.names);
        gpa.destroy(r);
    }
};

const Worker = struct {
    gpa: Allocator,
    io: Io,
    queue: *Queue,
    session: u64,
    /// Closed by the worker.
    root: Io.Dir,
    thread: std.Thread = undefined,

    /// Guards `query`, `dir` and `peek`; the worker waits on `cond` for
    /// new ones.
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    query: std.ArrayList(u8) = .empty,
    /// The browsed directory, from the walked one; empty for itself.
    dir: std.ArrayList(u8) = .empty,
    /// The directory to list for the preview.
    peek: std.ArrayList(u8) = .empty,
    /// Bumped with each query; the worker checks it to drop stale scoring.
    gen: std.atomic.Value(u64) = .init(0),
    /// Bumped with each preview request; 0 before the first.
    peek_gen: std.atomic.Value(u64) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),

    /// What the worker last answered, and its copies of the requests.
    const State = struct {
        query: std.ArrayList(u8) = .empty,
        dir: std.ArrayList(u8) = .empty,
        peek: std.ArrayList(u8) = .empty,
        gen: ?u64 = null,
        peek_gen: u64 = 0,
    };

    fn run(w: *Worker) void {
        var arena = std.heap.ArenaAllocator.init(w.gpa);
        defer arena.deinit();
        var files: std.ArrayList([]const u8) = .empty;
        defer files.deinit(w.gpa);
        var s: State = .{};
        defer {
            s.query.deinit(w.gpa);
            s.dir.deinit(w.gpa);
            s.peek.deinit(w.gpa);
        }
        defer w.root.close(w.io);
        const err: ?anyerror = if (w.walk(arena.allocator(), &files, &s)) |_| null else |e| e;
        // Everything is sent again once the walk is over, then once per
        // new request.
        var again = true;
        while (true) {
            if (!again) {
                w.mutex.lockUncancelable(w.io);
                while (s.gen == w.gen.load(.acquire) and s.peek_gen == w.peek_gen.load(.acquire) and !w.stop.load(.acquire)) w.cond.waitUncancelable(w.io, &w.mutex);
                w.mutex.unlock(w.io);
            }
            if (w.stop.load(.acquire)) return;
            w.post(files.items, &s, true, again, err) catch return;
            again = false;
        }
    }

    /// Walks the tree into `files`, posting matches and the preview as it goes.
    fn walk(w: *Worker, arena: Allocator, files: *std.ArrayList([]const u8), s: *State) !void {
        var walker = try Walker.init(w.gpa, w.io, w.root);
        defer walker.deinit(w.io);
        var last = Io.Timestamp.now(w.io, .awake);
        while (try walker.next(w.io)) |path| {
            try files.append(w.gpa, try arena.dupe(u8, path));
            if (files.items.len % 256 != 0) continue;
            if (w.stop.load(.acquire)) return;
            const now = Io.Timestamp.now(w.io, .awake);
            const asked = s.gen != w.gen.load(.acquire) or s.peek_gen != w.peek_gen.load(.acquire);
            if (!asked and last.durationTo(now).toMilliseconds() < walk_post_ms) continue;
            last = now;
            try w.post(files.items, s, false, true, null);
        }
    }

    /// Posts the matches for the query and the preview's listing, each if
    /// it was asked for since it was last posted, or always with `again`.
    /// One that a newer request makes stale is left for the next call.
    fn post(w: *Worker, files: []const []const u8, s: *State, done: bool, again: bool, err: ?anyerror) !void {
        if (again or s.gen != w.gen.load(.acquire)) {
            const gen = blk: {
                w.mutex.lockUncancelable(w.io);
                defer w.mutex.unlock(w.io);
                s.query.clearRetainingCapacity();
                try s.query.appendSlice(w.gpa, w.query.items);
                s.dir.clearRetainingCapacity();
                try s.dir.appendSlice(w.gpa, w.dir.items);
                break :blk w.gen.load(.acquire);
            };
            if (try w.score(files, s.query.items, s.dir.items, gen, &w.gen, done)) |r| {
                r.err = err;
                try w.send(r);
                s.gen = gen;
            }
        }
        const peek_gen = w.peek_gen.load(.acquire);
        if (peek_gen != 0 and (again or s.peek_gen != peek_gen)) {
            const gen = blk: {
                w.mutex.lockUncancelable(w.io);
                defer w.mutex.unlock(w.io);
                s.peek.clearRetainingCapacity();
                try s.peek.appendSlice(w.gpa, w.peek.items);
                break :blk w.peek_gen.load(.acquire);
            };
            if (try w.score(files, "", s.peek.items, gen, &w.peek_gen, done)) |r| {
                r.peek = true;
                try w.send(r);
                s.peek_gen = gen;
            }
        }
    }

    fn send(w: *Worker, r: *Results) !void {
        w.queue.push(w.gpa, .{ .picked = r }) catch |err| {
            r.destroy(w.gpa);
            return err;
        };
    }

    /// `path` is from the browsed directory, without a trailing `/`.
    const Hit = struct { score: i32, index: u32, path: []const u8, dir: bool };

    fn better(a: Hit, b: Hit) bool {
        if (a.score != b.score) return a.score > b.score;
        if (!std.mem.eql(u8, a.path, b.path) or a.dir != b.dir) return before(a.path, a.dir, b.path, b.dir);
        return a.index < b.index;
    }

    /// The best matches of `files` below `dir`; null if `current` moved
    /// past `gen` meanwhile.
    fn score(w: *Worker, files: []const []const u8, query: []const u8, dir: []const u8, gen: u64, current: *const std.atomic.Value(u64), done: bool) !?*Results {
        const dir_len = if (dir.len == 0) 0 else dir.len + 1;
        var top: std.ArrayList(Hit) = .empty;
        defer top.deinit(w.gpa);
        try top.ensureTotalCapacity(w.gpa, max_results + 1);
        var matched: usize = 0;
        var total: usize = 0;
        // The walk is depth first, so the files below a directory are next
        // to each other: it is listed once, at the first of them.
        var last_dir: []const u8 = "";
        for (files, 0..) |f, i| {
            if (i % 1024 == 1023 and current.load(.acquire) != gen) return null;
            if (dir.len > 0 and !(f.len > dir.len and std.mem.startsWith(u8, f, dir) and f[dir.len] == '/')) continue;
            total += 1;
            var hit: Hit = .{ .score = 0, .index = @intCast(i), .path = f[dir_len..], .dir = false };
            if (query.len == 0) {
                if (std.mem.indexOfScalar(u8, hit.path, '/')) |slash| {
                    if (std.mem.eql(u8, hit.path[0..slash], last_dir)) continue;
                    last_dir = hit.path[0..slash];
                    hit.path = last_dir;
                    hit.dir = true;
                }
            } else hit.score = fuzzy.score(query, hit.path, null) orelse continue;
            matched += 1;
            if (top.items.len == max_results and !better(hit, top.items[max_results - 1])) continue;
            var at = top.items.len;
            while (at > 0 and better(hit, top.items[at - 1])) at -= 1;
            top.insertAssumeCapacity(at, hit);
            if (top.items.len > max_results) _ = top.pop();
        }
        var len: usize = 0;
        for (top.items) |h| len += dir_len + h.path.len + @intFromBool(h.dir);
        const names = try w.gpa.alloc(u8, len);
        errdefer w.gpa.free(names);
        const paths = try w.gpa.alloc([]const u8, top.items.len);
        errdefer w.gpa.free(paths);
        var at: usize = 0;
        for (top.items, paths) |h, *p| {
            const full = files[h.index][0 .. dir_len + h.path.len];
            @memcpy(names[at..][0..full.len], full);
            if (h.dir) names[at + full.len] = '/';
            const n = full.len + @intFromBool(h.dir);
            p.* = names[at..][0..n];
            at += n;
        }
        const r = try w.gpa.create(Results);
        r.* = .{ .session = w.session, .gen = gen, .paths = paths, .names = names, .dir_len = dir_len, .matched = matched, .total = total, .done = done };
        return r;
    }
};

/// Whether path `a` sorts before path `b`: at each level files come before
/// directories, then names in order ignoring case. `a_dir` and `b_dir` say
/// whether the paths themselves are directories.
fn before(a: []const u8, a_dir: bool, b: []const u8, b_dir: bool) bool {
    var ia = std.mem.splitScalar(u8, a, '/');
    var ib = std.mem.splitScalar(u8, b, '/');
    while (true) {
        const ca = ia.next().?;
        const cb = ib.next().?;
        const da = ia.peek() != null or a_dir;
        const db = ib.peek() != null or b_dir;
        if (da != db) return db;
        if (!std.mem.eql(u8, ca, cb)) return switch (std.ascii.orderIgnoreCase(ca, cb)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.lessThan(u8, ca, cb),
        };
        if (ia.peek() == null or ib.peek() == null) return ia.peek() == null and ib.peek() != null;
    }
}

pub const Picker = struct {
    gpa: Allocator,
    io: Io,
    session: u64,
    worker: *Worker,
    /// The walked directory, for reading previews; the worker has its own.
    root: Io.Dir,
    query: std.ArrayList(u8) = .empty,
    /// The browsed directory, from the walked one; empty for itself.
    dir: std.ArrayList(u8) = .empty,
    gen: u64 = 0,
    results: ?*Results = null,
    selected: usize = 0,
    /// First result row on screen.
    scroll: usize = 0,
    /// The selected file's preview, kept while it stays selected.
    preview: ?Preview = null,
    /// The selected directory last asked for, as a result path, and its
    /// entries once they arrive.
    peeked: std.ArrayList(u8) = .empty,
    peek_gen: u64 = 0,
    peek: ?*Results = null,
    /// The walked directory's absolute path.
    root_path: []u8,

    /// Starts walking `root_path` and browsing `start`, a directory below
    /// it; paths are relative to `root_path`.
    pub fn open(gpa: Allocator, io: Io, queue: *Queue, session: u64, root_path: []const u8, start: []const u8) !Picker {
        var dir: std.ArrayList(u8) = .empty;
        errdefer dir.deinit(gpa);
        try dir.appendSlice(gpa, start);
        const root = try Io.Dir.cwd().openDir(io, root_path, .{});
        errdefer root.close(io);
        var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const abs = try gpa.dupe(u8, path_buf[0..try root.realPath(io, &path_buf)]);
        errdefer gpa.free(abs);
        const w = try gpa.create(Worker);
        errdefer gpa.destroy(w);
        w.* = .{ .gpa = gpa, .io = io, .queue = queue, .session = session, .root = undefined };
        try w.dir.appendSlice(gpa, start);
        errdefer w.dir.deinit(gpa);
        w.root = try Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true });
        errdefer w.root.close(io);
        w.thread = try std.Thread.spawn(.{}, Worker.run, .{w});
        return .{ .gpa = gpa, .io = io, .session = session, .worker = w, .root = root, .dir = dir, .root_path = abs };
    }

    pub fn close(p: *Picker) void {
        const w = p.worker;
        w.mutex.lockUncancelable(p.io);
        w.stop.store(true, .release);
        w.cond.signal(p.io);
        w.mutex.unlock(p.io);
        w.thread.join();
        w.query.deinit(p.gpa);
        w.dir.deinit(p.gpa);
        w.peek.deinit(p.gpa);
        p.gpa.destroy(w);
        if (p.results) |r| r.destroy(p.gpa);
        if (p.peek) |r| r.destroy(p.gpa);
        if (p.preview) |*v| v.deinit(p.io);
        p.query.deinit(p.gpa);
        p.dir.deinit(p.gpa);
        p.peeked.deinit(p.gpa);
        p.gpa.free(p.root_path);
        p.root.close(p.io);
    }

    /// The selected directory's entries, asking the worker for them if the
    /// selection changed; null for a file or until they arrive.
    pub fn peekSelected(p: *Picker) !?*Results {
        const path = p.selection() orelse return null;
        if (!std.mem.endsWith(u8, path, "/")) return null;
        if (!std.mem.eql(u8, p.peeked.items, path)) {
            p.peeked.clearRetainingCapacity();
            try p.peeked.appendSlice(p.gpa, path);
            const w = p.worker;
            w.mutex.lockUncancelable(p.io);
            defer w.mutex.unlock(p.io);
            w.peek.clearRetainingCapacity();
            try w.peek.appendSlice(p.gpa, path[0 .. path.len - 1]);
            p.peek_gen += 1;
            w.peek_gen.store(p.peek_gen, .release);
            w.cond.signal(p.io);
        }
        const r = p.peek orelse return null;
        return if (r.gen == p.peek_gen) r else null;
    }

    /// The selected file's preview, loading it if the selection changed;
    /// null for a directory.
    pub fn previewSelected(p: *Picker, langs: *Languages) !?*Preview {
        const path = p.selection() orelse return null;
        if (std.mem.endsWith(u8, path, "/")) return null;
        if (p.preview) |*v| {
            if (std.mem.eql(u8, v.path, path)) return v;
            v.deinit(p.io);
            p.preview = null;
        }
        p.preview = try Preview.load(p.gpa, p.io, p.root, langs, path);
        return &p.preview.?;
    }

    /// Sends the edited query or directory to the worker.
    pub fn queryChanged(p: *Picker) !void {
        const w = p.worker;
        w.mutex.lockUncancelable(p.io);
        defer w.mutex.unlock(p.io);
        w.query.clearRetainingCapacity();
        try w.query.appendSlice(p.gpa, p.query.items);
        w.dir.clearRetainingCapacity();
        try w.dir.appendSlice(p.gpa, p.dir.items);
        p.gen += 1;
        w.gen.store(p.gen, .release);
        w.cond.signal(p.io);
    }

    /// Browses `path`, a directory result (ending in `/`).
    pub fn enter(p: *Picker, path: []const u8) !void {
        p.dir.clearRetainingCapacity();
        try p.dir.appendSlice(p.gpa, path[0 .. path.len - 1]);
        p.query.clearRetainingCapacity();
        try p.queryChanged();
    }

    /// Browses the parent directory, up to the walked one.
    pub fn up(p: *Picker) !void {
        if (p.dir.items.len == 0) return;
        p.dir.shrinkRetainingCapacity(std.mem.lastIndexOfScalar(u8, p.dir.items, '/') orelse 0);
        try p.queryChanged();
    }

    /// Takes results from the worker; ones for an older query are kept
    /// until newer ones arrive.
    pub fn receive(p: *Picker, r: *Results) void {
        if (r.peek) {
            if (p.peek) |o| o.destroy(p.gpa);
            p.peek = r;
            return;
        }
        const old = p.results;
        p.results = r;
        if (old) |o| {
            if (o.gen != r.gen) {
                p.selected = 0;
                p.scroll = 0;
            }
            o.destroy(p.gpa);
        }
        p.selected = @min(p.selected, r.paths.len -| 1);
    }

    /// The selected path, if there are matches.
    pub fn selection(p: *const Picker) ?[]const u8 {
        const r = p.results orelse return null;
        if (r.paths.len == 0) return null;
        return r.paths[p.selected];
    }

    /// Moves the selection by `delta`, wrapping around.
    pub fn move(p: *Picker, delta: isize) void {
        const n = if (p.results) |r| r.paths.len else 0;
        if (n == 0) return;
        const len: isize = @intCast(n);
        p.selected = @intCast(@mod(@as(isize, @intCast(p.selected)) + delta, len));
    }
};

const testing = std.testing;
const Message = @import("../loop.zig").Message;

/// Waits for the final results of the picker's current query, and of the
/// preview if one was asked for.
fn settle(pk: *Picker, q: *Queue) !void {
    var m: std.ArrayList(Message) = .empty;
    defer m.deinit(testing.allocator);
    while (true) {
        var fds = [_]std.os.linux.pollfd{.{ .fd = q.fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
        _ = std.os.linux.poll(&fds, 1, 2000);
        m.clearRetainingCapacity();
        try q.take(testing.allocator, &m);
        try testing.expect(m.items.len > 0);
        for (m.items) |msg| pk.receive(msg.picked);
        const r = pk.results orelse continue;
        if (!r.done or r.gen != pk.gen) continue;
        if (pk.peek_gen == 0) return;
        if (pk.peek) |v| if (v.done and v.gen == pk.peek_gen) return;
    }
}

fn expectPaths(p: *const Picker, want: []const []const u8) !void {
    const r = p.results.?;
    try testing.expectEqual(want.len, r.paths.len);
    for (want, r.paths) |a, b| try testing.expectEqualStrings(a, b);
}

test "worker walks, scores and answers new queries" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "src/editor.zig", "src/main.zig", "README.md", "ignored.log" }) |f| {
        if (std.fs.path.dirname(f)) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "" });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.log\n" });

    var queue = try Queue.init(io);
    defer queue.deinit(testing.allocator);
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var p = try Picker.open(testing.allocator, io, &queue, 1, dir, "");
    defer p.close();

    try settle(&p, &queue);
    try testing.expectEqual(@as(usize, 3), p.results.?.total);
    try expectPaths(&p, &.{ "README.md", "src/" });

    try p.query.appendSlice(testing.allocator, "ed");
    try p.queryChanged();
    try settle(&p, &queue);
    // README.md matches too, further down.
    try testing.expectEqual(@as(usize, 2), p.results.?.matched);
    try testing.expectEqualStrings("src/editor.zig", p.selection().?);
}

test "browsing directories" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "b.txt", "A.txt", "ex/02/x.rs", "ex/01/y.rs", "ex/01/sub/z.rs", "ex/top.rs", "Zed/w" }) |f| {
        if (std.fs.path.dirname(f)) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "" });
    }
    var queue = try Queue.init(io);
    defer queue.deinit(testing.allocator);
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    var p = try Picker.open(testing.allocator, io, &queue, 1, dir, "ex/01");
    defer p.close();

    try settle(&p, &queue);
    try expectPaths(&p, &.{ "ex/01/y.rs", "ex/01/sub/" });
    try testing.expectEqual(@as(usize, 6), p.results.?.dir_len);

    try p.up();
    try settle(&p, &queue);
    try expectPaths(&p, &.{ "ex/top.rs", "ex/01/", "ex/02/" });
    try p.up();
    try settle(&p, &queue);
    try expectPaths(&p, &.{ "A.txt", "b.txt", "ex/", "Zed/" });
    // A selected directory's entries, for the preview.
    p.move(2);
    try testing.expectEqual(@as(?*Results, null), try p.peekSelected());
    try settle(&p, &queue);
    const v = (try p.peekSelected()).?;
    try testing.expectEqual(@as(usize, 3), v.dir_len);
    try testing.expectEqual(@as(usize, 3), v.paths.len);
    for ([_][]const u8{ "ex/top.rs", "ex/01/", "ex/02/" }, v.paths) |a, b| try testing.expectEqualStrings(a, b);
    // Already at the walked directory.
    try p.up();
    try testing.expectEqualStrings("", p.dir.items);

    try p.enter("ex/");
    try settle(&p, &queue);
    try testing.expectEqualStrings("ex", p.dir.items);
    // A query matches every file below the browsed directory.
    try p.query.appendSlice(testing.allocator, "rs");
    try p.queryChanged();
    try settle(&p, &queue);
    try testing.expectEqual(@as(usize, 4), p.results.?.matched);
    try testing.expectEqual(@as(usize, 4), p.results.?.total);
}

test "path order" {
    try testing.expect(before("b.txt", false, "a", true));
    try testing.expect(before("a", false, "b", false));
    try testing.expect(before("A", false, "b", false));
    try testing.expect(!before("b", false, "A", false));
    try testing.expect(before("00", false, "01", false));
    try testing.expect(before("0003", false, "001", false));
    try testing.expect(before("x/z.rs", false, "x/a/b.rs", false));
    try testing.expect(before("a/y.rs", false, "b/x.rs", false));
    try testing.expect(before("A/y.rs", false, "a/y.rs", false));
    try testing.expect(!before("a/y.rs", false, "a/y.rs", false));
}
