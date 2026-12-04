const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const tty = @import("term/tty.zig");
const input = @import("term/input.zig");
const Grid = @import("render/grid.zig").Grid;
const Color = @import("render/grid.zig").Color;
const diff = @import("render/diff.zig").diff;
const view = @import("render/view.zig");
const Editor = @import("editor.zig").Editor;
const defaults = @import("defaults.zig");

const c = @import("c");
const language = @import("syntax/language.zig");
const Language = language.Language;
const Results = @import("picker/picker.zig").Results;

const sync_begin = "\x1b[?2026h\x1b[?25l";
const sync_end = "\x1b[?2026l";

/// What workers send the main thread.
pub const Message = union(enum) {
    /// A first parse finished; `tree` is null if it was cancelled.
    parsed: struct { id: u64, tree: ?*c.TSTree },
    /// A language finished loading: null if its grammar is not installed.
    /// `failure` says where a query that failed to compile went wrong.
    loaded: struct { index: usize, result: anyerror!?*Language, failure: language.QueryFailure },
    /// File picker matches; the receiver frees them.
    picked: *Results,
    /// A message from a language server; the receiver frees it.
    lsp: struct { server: u64, msg: std.json.Parsed(std.json.Value) },
    /// A language server's output ended, normally or with `err`.
    lsp_closed: struct { server: u64, err: ?anyerror },
};

/// Workers post messages here and wake the poll loop through `fd`.
pub const Queue = struct {
    io: std.Io,
    fd: linux.fd_t,
    mutex: std.Io.Mutex = .init,
    items: std.ArrayList(Message) = .empty,
    /// Messages workers may still post; room for them is kept in `items`
    /// so that posting never allocates.
    reserved: usize = 0,
    /// Identifies jobs; used only by the main thread.
    next_id: u64 = 0,

    pub fn init(io: std.Io) !Queue {
        const fd: linux.fd_t = @intCast(try tty.check(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK)));
        return .{ .io = io, .fd = fd };
    }

    pub fn deinit(q: *Queue, gpa: Allocator) void {
        q.items.deinit(gpa);
        _ = linux.close(q.fd);
    }

    /// Makes room for one message from a new job and returns the job's id.
    pub fn reserve(q: *Queue, gpa: Allocator) !u64 {
        q.mutex.lockUncancelable(q.io);
        defer q.mutex.unlock(q.io);
        try q.items.ensureUnusedCapacity(gpa, q.reserved + 1);
        q.reserved += 1;
        q.next_id += 1;
        return q.next_id;
    }

    /// Called by a worker, once per `reserve`.
    pub fn post(q: *Queue, msg: Message) void {
        {
            q.mutex.lockUncancelable(q.io);
            defer q.mutex.unlock(q.io);
            q.items.appendAssumeCapacity(msg);
            q.reserved -= 1;
        }
        const one: u64 = 1;
        _ = linux.write(q.fd, std.mem.asBytes(&one), 8);
    }

    /// Called by a worker that posts without reserving, any number of times.
    pub fn push(q: *Queue, gpa: Allocator, msg: Message) !void {
        {
            q.mutex.lockUncancelable(q.io);
            defer q.mutex.unlock(q.io);
            // Keeps the room that reserved jobs count on.
            try q.items.ensureUnusedCapacity(gpa, q.reserved + 1);
            q.items.appendAssumeCapacity(msg);
        }
        const one: u64 = 1;
        _ = linux.write(q.fd, std.mem.asBytes(&one), 8);
    }

    /// Moves the posted messages, if any, into `out`.
    pub fn take(q: *Queue, gpa: Allocator, out: *std.ArrayList(Message)) !void {
        var count: u64 = 0;
        const rc = linux.read(q.fd, std.mem.asBytes(&count), 8);
        if (linux.errno(rc) != .AGAIN) _ = try tty.check(rc);
        q.mutex.lockUncancelable(q.io);
        defer q.mutex.unlock(q.io);
        try out.appendSlice(gpa, q.items.items);
        q.items.clearRetainingCapacity();
    }
};

pub fn run(gpa: Allocator, term: *const tty.Tty, ed: *Editor, queue: *Queue) !void {
    var mask = linux.sigemptyset();
    for ([_]linux.SIG{ .WINCH, .TERM, .HUP, .INT }) |sig| linux.sigaddset(&mask, sig);
    _ = try tty.check(linux.sigprocmask(linux.SIG.BLOCK, &mask, null));
    const sig_fd: linux.fd_t = @intCast(try tty.check(linux.signalfd(-1, &mask, linux.SFD.CLOEXEC)));
    defer _ = linux.close(sig_fd);

    const size = try tty.size();
    var prev = try Grid.init(gpa, size.width, size.height);
    defer prev.deinit();
    var next = try Grid.init(gpa, size.width, size.height);
    defer next.deinit();
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();

    var messages: std.ArrayList(Message) = .empty;
    defer messages.deinit(gpa);

    // Bracketed paste being received; it can be longer than `pending`.
    var paste: std.ArrayList(u8) = .empty;
    defer paste.deinit(gpa);
    var pasting = false;

    var pending: [256]u8 = undefined;
    var pending_len: usize = 0;
    var dirty = true;
    var full = true;
    // The terminal cursor color last set (OSC 12); default is the terminal's.
    var cursor_color: Color = .default;

    while (true) {
        if (dirty) {
            next.clear();
            const cursor = try view.draw(ed, &next, frame.allocator());
            var out: std.Io.Writer.Allocating = .init(frame.allocator());
            const w = &out.writer;
            try w.writeAll(sync_begin);
            try diff(w, &prev, &next, full);
            const shape: ?u8 = switch (cursor.shape) {
                .block => '2',
                .bar => '6',
                .underline => '4',
                .hidden => null,
            };
            if (shape) |s| {
                if (!std.meta.eql(cursor.color, cursor_color)) {
                    switch (cursor.color) {
                        .default => try w.writeAll("\x1b]112\x07"),
                        .rgb => |rgb| try w.print("\x1b]12;#{x:0>6}\x07", .{rgb}),
                    }
                    cursor_color = cursor.color;
                }
                try w.print("\x1b[{d};{d}H\x1b[{c} q\x1b[?25h", .{ cursor.y + 1, cursor.x + 1, s });
            }
            try w.writeAll(sync_end);
            try tty.write(out.written());
            if (ed.clipboard.items.len > 0) {
                // OSC 52: the terminal puts the text on the system clipboard,
                // locally or over SSH.
                var osc: std.Io.Writer.Allocating = .init(frame.allocator());
                try osc.writer.writeAll("\x1b]52;c;");
                try std.base64.standard.Encoder.encodeWriter(&osc.writer, ed.clipboard.items);
                try osc.writer.writeAll("\x07");
                try tty.write(osc.written());
                ed.clipboard.clearRetainingCapacity();
            }
            std.mem.swap(Grid, &prev, &next);
            _ = frame.reset(.retain_capacity);
            dirty = false;
            full = false;
        }

        var fds = [_]linux.pollfd{
            .{ .fd = tty.in_fd, .events = linux.POLL.IN },
            .{ .fd = sig_fd, .events = linux.POLL.IN },
            .{ .fd = queue.fd, .events = linux.POLL.IN },
        };
        const timeout: i32 = if (pending_len > 0 and !term.kitty and !pasting) defaults.esc_timeout_ms else -1;
        const rc = linux.poll(&fds, fds.len, timeout);
        if (linux.errno(rc) == .INTR) continue;
        var start: usize = 0;
        if (try tty.check(rc) == 0) {
            // A partial sequence timed out, so its leading ESC was the Esc key.
            try ed.handleKey(.{ .code = .esc });
            dirty = true;
            start = 1;
        }

        if (fds[1].revents & linux.POLL.IN != 0) {
            var info: linux.signalfd_siginfo = undefined;
            _ = try tty.check(linux.read(sig_fd, @ptrCast(&info), @sizeOf(linux.signalfd_siginfo)));
            if (info.signo != @backingInt(linux.SIG.WINCH)) return;
            const s = try tty.size();
            try prev.resize(s.width, s.height);
            try next.resize(s.width, s.height);
            dirty = true;
            full = true;
        }

        if (fds[2].revents & linux.POLL.IN != 0) {
            try queue.take(gpa, &messages);
            for (messages.items) |m| try ed.handleMessage(m);
            messages.clearRetainingCapacity();
            dirty = true;
        }

        if (fds[0].revents & (linux.POLL.IN | linux.POLL.HUP) != 0) {
            // Only an unterminated sequence can fill the buffer; drop it.
            if (pending_len == pending.len) pending_len = 0;
            const n = try tty.read(pending[pending_len..]);
            if (n == 0) return;
            pending_len += n;
        }

        var i = start;
        while (i < pending_len) {
            if (pasting) {
                const bytes = pending[i..pending_len];
                if (std.mem.indexOf(u8, bytes, input.paste_end)) |end| {
                    try paste.appendSlice(gpa, bytes[0..end]);
                    i += end + input.paste_end.len;
                    pasting = false;
                    try ed.paste(paste.items);
                    paste.clearRetainingCapacity();
                    dirty = true;
                    continue;
                }
                // Hold back what may be the start of the end marker.
                const keep = @min(bytes.len, input.paste_end.len - 1);
                try paste.appendSlice(gpa, bytes[0 .. bytes.len - keep]);
                i += bytes.len - keep;
                break;
            }
            switch (input.parse(pending[i..pending_len])) {
                .partial => break,
                .skip => |n| i += n,
                .paste_start => |n| {
                    i += n;
                    pasting = true;
                },
                .wheel => |w| {
                    i += w.len;
                    try ed.wheel(w.down);
                    dirty = true;
                },
                .key => |k| {
                    i += k.len;
                    try ed.handleKey(k.key);
                    if (ed.quit) return;
                    dirty = true;
                },
            }
        }
        std.mem.copyForwards(u8, &pending, pending[i..pending_len]);
        pending_len -= i;
    }
}
