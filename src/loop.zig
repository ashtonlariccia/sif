const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const tty = @import("term/tty.zig");
const input = @import("term/input.zig");
const Grid = @import("render/grid.zig").Grid;
const diff = @import("render/diff.zig").diff;
const defaults = @import("defaults.zig");

pub fn run(gpa: Allocator, term: *const tty.Tty) !void {
    var mask = linux.sigemptyset();
    for ([_]linux.SIG{ .WINCH, .TERM, .HUP, .INT }) |sig| linux.sigaddset(&mask, sig);
    _ = try tty.check(linux.sigprocmask(linux.SIG.BLOCK, &mask, null));
    const sig_fd: linux.fd_t = @intCast(try tty.check(linux.signalfd(-1, &mask, linux.SFD.CLOEXEC)));
    defer _ = linux.close(sig_fd);

    const size = try tty.size();
    var prev = try Grid.init(gpa, size.width, size.height);
    defer prev.deinit(gpa);
    var next = try Grid.init(gpa, size.width, size.height);
    defer next.deinit(gpa);
    var frame = std.heap.ArenaAllocator.init(gpa);
    defer frame.deinit();

    var pending: [256]u8 = undefined;
    var pending_len: usize = 0;
    var last_key: ?input.Key = null;
    var dirty = true;
    var full = true;

    while (true) {
        if (dirty) {
            next.clear();
            drawTestScreen(&next, term.kitty, last_key);
            var out: std.Io.Writer.Allocating = .init(frame.allocator());
            try diff(&out.writer, &prev, &next, full);
            try tty.write(out.written());
            @memcpy(prev.cells, next.cells);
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
            last_key = .{ .code = .esc };
            dirty = true;
            start = 1;
        }

        if (fds[1].revents & linux.POLL.IN != 0) {
            var info: linux.signalfd_siginfo = undefined;
            _ = try tty.check(linux.read(sig_fd, @ptrCast(&info), @sizeOf(linux.signalfd_siginfo)));
            if (info.signo != @backingInt(linux.SIG.WINCH)) return;
            const s = try tty.size();
            try prev.resize(gpa, s.width, s.height);
            try next.resize(gpa, s.width, s.height);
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
                    if (k.key.code == .char and k.key.code.char == 'q' and k.key.mods == input.Mods{}) return;
                    last_key = k.key;
                    dirty = true;
                },
            }
        }
        std.mem.copyForwards(u8, &pending, pending[i..pending_len]);
        pending_len -= i;
    }
}

fn drawTestScreen(g: *Grid, kitty: bool, last_key: ?input.Key) void {
    if (g.width < 2 or g.height < 2) return;
    const frame_style: @import("render/grid.zig").Style = .{ .fg = .{ .rgb = 0x5f87af } };
    for (0..g.width) |x| {
        g.at(@intCast(x), 0).* = .{ .ch = '─', .style = frame_style };
        g.at(@intCast(x), g.height - 1).* = .{ .ch = '─', .style = frame_style };
    }
    for (0..g.height) |y| {
        g.at(0, @intCast(y)).* = .{ .ch = '│', .style = frame_style };
        g.at(g.width - 1, @intCast(y)).* = .{ .ch = '│', .style = frame_style };
    }
    g.at(0, 0).ch = '┌';
    g.at(g.width - 1, 0).ch = '┐';
    g.at(0, g.height - 1).ch = '└';
    g.at(g.width - 1, g.height - 1).ch = '┘';

    var buf: [64]u8 = undefined;
    g.print(2, 1, "sif test screen", .{ .fg = .{ .rgb = 0xd7af5f }, .attrs = .{ .bold = true } });
    g.print(2, 3, std.fmt.bufPrint(&buf, "size: {d}x{d}", .{ g.width, g.height }) catch unreachable, .{});
    g.print(2, 4, if (kitty) "keyboard: kitty" else "keyboard: legacy", .{});
    g.print(2, 5, "last key: ", .{});
    if (last_key) |k| g.print(12, 5, keyName(&buf, k), .{ .attrs = .{ .reverse = true } });
    g.print(2, 7, "q quits", .{ .attrs = .{ .dim = true } });
}

fn keyName(buf: []u8, key: input.Key) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (key.mods.ctrl) w.writeAll("ctrl+") catch unreachable;
    if (key.mods.alt) w.writeAll("alt+") catch unreachable;
    if (key.mods.shift) w.writeAll("shift+") catch unreachable;
    if (key.mods.super) w.writeAll("super+") catch unreachable;
    switch (key.code) {
        .char => |c| if (c == ' ') w.writeAll("space") catch unreachable else w.printUnicodeCodepoint(c) catch unreachable,
        .f => |n| w.print("f{d}", .{n}) catch unreachable,
        else => w.writeAll(@tagName(key.code)) catch unreachable,
    }
    return w.buffered();
}
