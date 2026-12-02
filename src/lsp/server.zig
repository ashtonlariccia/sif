//! A language server process, spoken to in JSON-RPC over its stdin and
//! stdout. The main thread queues what it sends and never waits: a writer
//! thread writes it, since a busy server stops reading and its pipe fills.
//! A reader thread parses each message the server sends and posts it to the
//! queue.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const rpc = @import("rpc.zig");
const Queue = @import("../loop.zig").Queue;
const language = @import("../syntax/language.zig");

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    queue: *Queue,
    /// Marks this server's messages in the queue.
    id: u64,
    child: std.process.Child,
    reader: std.Thread,
    writer: std.Thread,
    next_request: i64 = 1,
    /// Guards `out` and `closing`; the writer waits on `cond` for more.
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    /// Framed messages not yet taken by the writer.
    out: std.ArrayList(u8) = .empty,
    closing: bool = false,

    /// Runs `s.command` with its arguments, found on PATH. Allocated so that
    /// it stays put while its threads use it.
    pub fn start(gpa: Allocator, io: Io, queue: *Queue, s: language.Server) !*Server {
        const argv = try gpa.alloc([]const u8, s.args.len + 1);
        defer gpa.free(argv);
        argv[0] = s.command;
        @memcpy(argv[1..], s.args);
        const srv = try gpa.create(Server);
        errdefer gpa.destroy(srv);
        srv.* = .{
            .gpa = gpa,
            .io = io,
            .queue = queue,
            .id = try queue.reserve(gpa),
            .child = try std.process.spawn(io, .{ .argv = argv, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore }),
            .reader = undefined,
            .writer = undefined,
        };
        errdefer srv.child.kill(io);
        srv.writer = try std.Thread.spawn(.{}, write, .{srv});
        errdefer srv.endWriter();
        srv.reader = try std.Thread.spawn(.{}, read, .{srv});
        return srv;
    }

    /// Asks the server to exit, ends it and waits for both threads.
    pub fn stop(s: *Server) void {
        // Best effort: only running out of memory fails here.
        s.send(.{ .jsonrpc = "2.0", .id = s.next_request, .method = "shutdown" }) catch {};
        s.send(.{ .jsonrpc = "2.0", .method = "exit" }) catch {};
        // Ending the server ends a write to it that waits; it is not reaped
        // yet, so the pipes stay open until both threads are done.
        _ = linux.kill(s.child.id.?, .TERM);
        s.endWriter();
        s.reader.join();
        s.child.kill(s.io);
        s.out.deinit(s.gpa);
        s.gpa.destroy(s);
    }

    fn endWriter(s: *Server) void {
        s.mutex.lockUncancelable(s.io);
        s.closing = true;
        s.mutex.unlock(s.io);
        s.cond.signal(s.io);
        s.writer.join();
    }

    /// Sends a request and returns its id.
    pub fn request(s: *Server, method: []const u8, params: anytype) !i64 {
        const id = s.next_request;
        s.next_request += 1;
        try s.send(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = params });
        return id;
    }

    pub fn notify(s: *Server, method: []const u8, params: anytype) !void {
        try s.send(.{ .jsonrpc = "2.0", .method = method, .params = params });
    }

    /// Answers a request the server sent.
    pub fn respond(s: *Server, id: std.json.Value, result: anytype) !void {
        try s.send(.{ .jsonrpc = "2.0", .id = id, .result = result });
    }

    fn send(s: *Server, msg: anytype) !void {
        const body = try std.json.Stringify.valueAlloc(s.gpa, msg, .{});
        defer s.gpa.free(body);
        {
            s.mutex.lockUncancelable(s.io);
            defer s.mutex.unlock(s.io);
            try rpc.append(s.gpa, &s.out, body);
        }
        s.cond.signal(s.io);
    }

    fn write(s: *Server) void {
        var taken: std.ArrayList(u8) = .empty;
        defer taken.deinit(s.gpa);
        while (true) {
            s.mutex.lockUncancelable(s.io);
            while (s.out.items.len == 0 and !s.closing) s.cond.waitUncancelable(s.io, &s.mutex);
            std.mem.swap(std.ArrayList(u8), &taken, &s.out);
            s.mutex.unlock(s.io);
            if (taken.items.len == 0) return;
            var w = s.child.stdin.?.writerStreaming(s.io, &.{});
            // A server that stopped reading is gone; its reader reports that.
            w.interface.writeAll(taken.items) catch return;
            taken.clearRetainingCapacity();
        }
    }

    fn read(s: *Server) void {
        const err: ?anyerror = if (s.readAll()) |_| null else |e| e;
        s.queue.post(.{ .lsp_closed = .{ .server = s.id, .err = err } });
    }

    fn readAll(s: *Server) !void {
        var buf: [1 << 16]u8 = undefined;
        var r = s.child.stdout.?.readerStreaming(s.io, &buf);
        while (try rpc.read(&r.interface, s.gpa)) |body| {
            defer s.gpa.free(body);
            const msg = try std.json.parseFromSlice(std.json.Value, s.gpa, body, .{ .allocate = .alloc_always });
            s.queue.push(s.gpa, .{ .lsp = .{ .server = s.id, .msg = msg } }) catch |err| {
                msg.deinit();
                return err;
            };
        }
    }
};

const testing = std.testing;

fn waitMessages(q: *Queue, out: *std.ArrayList(@import("../loop.zig").Message), n: usize) !void {
    while (out.items.len < n) {
        var fds = [_]linux.pollfd{.{ .fd = q.fd, .events = linux.POLL.IN, .revents = 0 }};
        if (linux.poll(&fds, 1, 5000) == 0) return error.Timeout;
        try q.take(testing.allocator, out);
    }
}

test "a server's messages arrive in the queue, and it closes when stopped" {
    var q = try Queue.init(testing.io);
    defer q.deinit(testing.allocator);
    var got: std.ArrayList(@import("../loop.zig").Message) = .empty;
    defer got.deinit(testing.allocator);

    // Replies to anything with one message, then reads until its input ends.
    const s = try Server.start(testing.allocator, testing.io, &q, .{
        .name = "fake",
        .command = "sh",
        .args = &.{ "-c", "printf 'Content-Length: 19\\r\\n\\r\\n{\"id\":1,\"result\":2}'; cat >/dev/null" },
    });
    try testing.expectEqual(@as(i64, 1), try s.request("initialize", .{}));
    try waitMessages(&q, &got, 1);
    const msg = got.items[0].lsp;
    defer msg.msg.deinit();
    try testing.expectEqual(s.id, msg.server);
    try testing.expectEqual(@as(i64, 2), msg.msg.value.object.get("result").?.integer);

    s.stop();
    try waitMessages(&q, &got, 2);
    try testing.expectEqual(@as(?anyerror, null), got.items[1].lsp_closed.err);
}
