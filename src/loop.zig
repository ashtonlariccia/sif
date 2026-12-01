const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const tty = @import("term/tty.zig");
const input = @import("term/input.zig");
const Grid = @import("render/grid.zig").Grid;
const diff = @import("render/diff.zig").diff;
const view = @import("render/view.zig");
const Editor = @import("editor.zig").Editor;
const defaults = @import("defaults.zig");

const sync_begin = "\x1b[?2026h\x1b[?25l";
const sync_end = "\x1b[?25h\x1b[?2026l";

pub fn run(gpa: Allocator, term: *const tty.Tty, ed: *Editor) !void {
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

    var pending: [256]u8 = undefined;
    var pending_len: usize = 0;
    var dirty = true;
    var full = true;

    while (true) {
        if (dirty) {
            next.clear();
            const cursor = try view.draw(ed, &next, frame.allocator());
            var out: std.Io.Writer.Allocating = .init(frame.allocator());
            const w = &out.writer;
            try w.writeAll(sync_begin);
            try diff(w, &prev, &next, full);
            const shape: u8 = switch (cursor.shape) {
                .block => '2',
                .bar => '6',
                .underline => '4',
            };
            try w.print("\x1b[{d};{d}H\x1b[{c} q", .{ cursor.y + 1, cursor.x + 1, shape });
            try w.writeAll(sync_end);
            try tty.write(out.written());
            std.mem.swap(Grid, &prev, &next);
            _ = frame.reset(.retain_capacity);
            dirty = false;
            full = false;
        }

        var fds = [_]linux.pollfd{
            .{ .fd = tty.in_fd, .events = linux.POLL.IN },
            .{ .fd = sig_fd, .events = linux.POLL.IN },
        };
        const timeout: i32 = if (pending_len > 0 and !term.kitty) defaults.esc_timeout_ms else -1;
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

        if (fds[0].revents & (linux.POLL.IN | linux.POLL.HUP) != 0) {
            // Only an unterminated sequence can fill the buffer; drop it.
            if (pending_len == pending.len) pending_len = 0;
            const n = try tty.read(pending[pending_len..]);
            if (n == 0) return;
            pending_len += n;
        }

        var i = start;
        while (i < pending_len) {
            switch (input.parse(pending[i..pending_len])) {
                .partial => break,
                .skip => |n| i += n,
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
