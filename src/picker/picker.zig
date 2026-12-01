//! The file picker: the query and matches on the main thread, and a worker
//! that walks the directory sif was started from and scores the paths.
//! The worker owns the path list. It posts the best matches whenever the
//! query changes, and every so often while the walk is still going.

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
    paths: [][]const u8,
    /// Holds the bytes of `paths`.
    names: []u8,
    /// How many paths matched, and how many there are.
    matched: usize,
    total: usize,
    /// The walk is over.
    done: bool,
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

    /// Guards `query`; the worker waits on `cond` for a new one.
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    query: std.ArrayList(u8) = .empty,
    /// Bumped with each query; the worker checks it to drop stale scoring.
    gen: std.atomic.Value(u64) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),

    fn run(w: *Worker) void {
        var arena = std.heap.ArenaAllocator.init(w.gpa);
        defer arena.deinit();
        var files: std.ArrayList([]const u8) = .empty;
        defer files.deinit(w.gpa);
        var query: std.ArrayList(u8) = .empty;
        defer query.deinit(w.gpa);
        defer w.root.close(w.io);
        const err = w.walk(arena.allocator(), &files, &query);
        // Sent once the walk is over, then once per new query.
        var gen = w.gen.load(.acquire);
        var done_sent = false;
        while (!w.stop.load(.acquire)) {
            if (done_sent) {
                w.mutex.lockUncancelable(w.io);
                while (w.gen.load(.acquire) == gen and !w.stop.load(.acquire)) w.cond.waitUncancelable(w.io, &w.mutex);
                w.mutex.unlock(w.io);
                if (w.stop.load(.acquire)) return;
            }
            gen = w.takeQuery(&query) catch return;
            const r = (w.score(files.items, query.items, gen, true) catch return) orelse continue;
            if (err) |_| {} else |e| r.err = e;
            w.queue.push(w.gpa, .{ .picked = r }) catch {
                r.destroy(w.gpa);
                return;
            };
            done_sent = true;
        }
    }

    /// Walks the tree into `files`, posting matches as it goes.
    fn walk(w: *Worker, arena: Allocator, files: *std.ArrayList([]const u8), query: *std.ArrayList(u8)) !void {
        var walker = try Walker.init(w.gpa, w.io, w.root);
        defer walker.deinit(w.io);
        var last = Io.Timestamp.now(w.io, .awake);
        var sent_gen: ?u64 = null;
        while (try walker.next(w.io)) |path| {
            try files.append(w.gpa, try arena.dupe(u8, path));
            if (files.items.len % 256 != 0) continue;
            if (w.stop.load(.acquire)) return;
            const now = Io.Timestamp.now(w.io, .awake);
            if (sent_gen == w.gen.load(.acquire) and last.durationTo(now).toMilliseconds() < walk_post_ms) continue;
            last = now;
            const gen = try w.takeQuery(query);
            const r = try w.score(files.items, query.items, gen, false) orelse continue;
            w.queue.push(w.gpa, .{ .picked = r }) catch |err| {
                r.destroy(w.gpa);
                return err;
            };
            sent_gen = gen;
        }
    }

    /// Copies the current query; returns its generation.
    fn takeQuery(w: *Worker, out: *std.ArrayList(u8)) !u64 {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        out.clearRetainingCapacity();
        try out.appendSlice(w.gpa, w.query.items);
        return w.gen.load(.acquire);
    }

    const Hit = struct { score: i32, index: u32 };

    fn better(files: []const []const u8, a: Hit, b: Hit) bool {
        if (a.score != b.score) return a.score > b.score;
        const la = files[a.index].len;
        const lb = files[b.index].len;
        if (la != lb) return la < lb;
        return a.index < b.index;
    }

    /// The best matches of `files`; null if a newer query came in.
    fn score(w: *Worker, files: []const []const u8, query: []const u8, gen: u64, done: bool) !?*Results {
        var top: std.ArrayList(Hit) = .empty;
        defer top.deinit(w.gpa);
        try top.ensureTotalCapacity(w.gpa, max_results + 1);
        var matched: usize = 0;
        for (files, 0..) |f, i| {
            if (i % 1024 == 1023 and w.gen.load(.acquire) != gen) return null;
            const s = fuzzy.score(query, f, null) orelse continue;
            matched += 1;
            const hit: Hit = .{ .score = s, .index = @intCast(i) };
            if (top.items.len == max_results and !better(files, hit, top.items[max_results - 1])) continue;
            var at = top.items.len;
            while (at > 0 and better(files, hit, top.items[at - 1])) at -= 1;
            top.insertAssumeCapacity(at, hit);
            if (top.items.len > max_results) _ = top.pop();
        }
        var len: usize = 0;
        for (top.items) |h| len += files[h.index].len;
        const names = try w.gpa.alloc(u8, len);
        errdefer w.gpa.free(names);
        const paths = try w.gpa.alloc([]const u8, top.items.len);
        errdefer w.gpa.free(paths);
        var at: usize = 0;
        for (top.items, paths) |h, *p| {
            const f = files[h.index];
            @memcpy(names[at..][0..f.len], f);
            p.* = names[at..][0..f.len];
            at += f.len;
        }
        const r = try w.gpa.create(Results);
        r.* = .{ .session = w.session, .gen = gen, .paths = paths, .names = names, .matched = matched, .total = files.len, .done = done };
        return r;
    }
};

pub const Picker = struct {
    gpa: Allocator,
    io: Io,
    session: u64,
    worker: *Worker,
    /// The walked directory, for reading previews; the worker has its own.
    root: Io.Dir,
    query: std.ArrayList(u8) = .empty,
    gen: u64 = 0,
    results: ?*Results = null,
    selected: usize = 0,
    /// First result row on screen.
    scroll: usize = 0,
    /// The selected file's preview, kept while it stays selected.
    preview: ?Preview = null,

    /// Starts walking `dir`; paths are relative to it.
    pub fn open(gpa: Allocator, io: Io, queue: *Queue, session: u64, dir: []const u8) !Picker {
        const root = try Io.Dir.cwd().openDir(io, dir, .{});
        errdefer root.close(io);
        const walk_root = try Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
        const w = gpa.create(Worker) catch |err| {
            walk_root.close(io);
            return err;
        };
        w.* = .{ .gpa = gpa, .io = io, .queue = queue, .session = session, .root = walk_root };
        w.thread = std.Thread.spawn(.{}, Worker.run, .{w}) catch |err| {
            walk_root.close(io);
            gpa.destroy(w);
            return err;
        };
        return .{ .gpa = gpa, .io = io, .session = session, .worker = w, .root = root };
    }

    pub fn close(p: *Picker) void {
        const w = p.worker;
        w.mutex.lockUncancelable(p.io);
        w.stop.store(true, .release);
        w.cond.signal(p.io);
        w.mutex.unlock(p.io);
        w.thread.join();
        w.query.deinit(p.gpa);
        p.gpa.destroy(w);
        if (p.results) |r| r.destroy(p.gpa);
        if (p.preview) |*v| v.deinit(p.io);
        p.query.deinit(p.gpa);
        p.root.close(p.io);
    }

    /// The selected file's preview, loading it if the selection changed.
    pub fn previewSelected(p: *Picker, langs: *Languages) !?*Preview {
        const path = p.selection() orelse return null;
        if (p.preview) |*v| {
            if (std.mem.eql(u8, v.path, path)) return v;
            v.deinit(p.io);
            p.preview = null;
        }
        p.preview = try Preview.load(p.gpa, p.io, p.root, langs, path);
        return &p.preview.?;
    }

    /// Sends the edited query to the worker.
    pub fn queryChanged(p: *Picker) !void {
        const w = p.worker;
        w.mutex.lockUncancelable(p.io);
        defer w.mutex.unlock(p.io);
        w.query.clearRetainingCapacity();
        try w.query.appendSlice(p.gpa, p.query.items);
        p.gen += 1;
        w.gen.store(p.gen, .release);
        w.cond.signal(p.io);
    }

    /// Takes results from the worker; ones for an older query are kept
    /// until newer ones arrive.
    pub fn receive(p: *Picker, r: *Results) void {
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
    var p = try Picker.open(testing.allocator, io, &queue, 1, dir);
    defer p.close();

    var msgs: std.ArrayList(@import("../loop.zig").Message) = .empty;
    defer msgs.deinit(testing.allocator);
    // Waits for the final results of the current query.
    const wait = struct {
        fn f(pk: *Picker, q: *Queue, m: *std.ArrayList(@import("../loop.zig").Message)) !void {
            while (true) {
                var fds = [_]std.os.linux.pollfd{.{ .fd = q.fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
                _ = std.os.linux.poll(&fds, 1, 2000);
                m.clearRetainingCapacity();
                try q.take(testing.allocator, m);
                try testing.expect(m.items.len > 0);
                for (m.items) |msg| pk.receive(msg.picked);
                const r = pk.results.?;
                if (r.done and r.gen == pk.gen) return;
            }
        }
    }.f;
    try wait(&p, &queue, &msgs);
    try testing.expectEqual(@as(usize, 3), p.results.?.total);
    try testing.expectEqualStrings("README.md", p.selection().?);

    try p.query.appendSlice(testing.allocator, "ed");
    try p.queryChanged();
    try wait(&p, &queue, &msgs);
    // README.md matches too, further down.
    try testing.expectEqual(@as(usize, 2), p.results.?.matched);
    try testing.expectEqualStrings("src/editor.zig", p.selection().?);
}
