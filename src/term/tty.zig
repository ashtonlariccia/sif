const std = @import("std");
const linux = std.os.linux;

pub const in_fd: linux.fd_t = 0;
pub const out_fd: linux.fd_t = 1;

// Mouse reporting (1000, in SGR form 1006) is on for the wheel.
const enter_seq = "\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[?1000h\x1b[?1006h";
const leave_seq = "\x1b]112\x07\x1b[?1006l\x1b[?1000l\x1b[?2004l\x1b[0 q\x1b[?25h\x1b[?1049l";
const kitty_on = "\x1b[>1u";
const kitty_off = "\x1b[<u";
// Kitty flags query, then primary device attributes. Every terminal answers
// DA1, so its reply marks the end of the kitty reply if there is one.
const kitty_query = "\x1b[?u\x1b[c";
const query_timeout_ms = 500;

pub const Size = struct { width: u16, height: u16 };

pub const Tty = struct {
    orig: linux.termios,
    kitty: bool,

    pub fn init() !Tty {
        var orig: linux.termios = undefined;
        _ = try check(linux.tcgetattr(in_fd, &orig));

        var raw = orig;
        raw.iflag.IGNBRK = false;
        raw.iflag.BRKINT = false;
        raw.iflag.PARMRK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.INLCR = false;
        raw.iflag.IGNCR = false;
        raw.iflag.ICRNL = false;
        raw.iflag.IXON = false;
        raw.oflag.OPOST = false;
        raw.lflag.ECHO = false;
        raw.lflag.ECHONL = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.cflag.CSIZE = .CS8;
        raw.cflag.PARENB = false;
        raw.cc[@backingInt(linux.V.MIN)] = 1;
        raw.cc[@backingInt(linux.V.TIME)] = 0;
        _ = try check(linux.tcsetattr(in_fd, .FLUSH, &raw));

        var tty: Tty = .{ .orig = orig, .kitty = false };
        errdefer tty.deinit();
        try write(enter_seq);
        tty.kitty = try queryKitty();
        if (tty.kitty) try write(kitty_on);
        return tty;
    }

    pub fn deinit(tty: *Tty) void {
        // Restoring is best effort: the terminal may already be gone (SIGHUP).
        if (tty.kitty) write(kitty_off) catch {};
        write(leave_seq) catch {};
        _ = linux.tcsetattr(in_fd, .FLUSH, &tty.orig);
    }
};

pub fn size() !Size {
    var ws: std.posix.winsize = undefined;
    _ = try check(linux.ioctl(out_fd, linux.T.IOCGWINSZ, @intFromPtr(&ws)));
    return .{ .width = ws.col, .height = ws.row };
}

pub fn write(bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = try check(linux.write(out_fd, rest.ptr, rest.len));
        rest = rest[n..];
    }
}

pub fn read(buf: []u8) !usize {
    return check(linux.read(in_fd, buf.ptr, buf.len));
}

fn queryKitty() !bool {
    try write(kitty_query);
    var buf: [256]u8 = undefined;
    var len: usize = 0;
    var kitty = false;
    while (true) {
        var fds = [_]linux.pollfd{.{ .fd = in_fd, .events = linux.POLL.IN }};
        if (try check(linux.poll(&fds, 1, query_timeout_ms)) == 0) return kitty;
        if (len == buf.len) len = 0;
        len += try read(buf[len..]);
        // Replies look like ESC [ ? <params> u (kitty) and ESC [ ? <params> c (DA1).
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, buf[0..len], i, "\x1b[?")) |start| {
            var end = start + 3;
            while (end < len and (std.ascii.isDigit(buf[end]) or buf[end] == ';')) end += 1;
            if (end == len) break;
            switch (buf[end]) {
                'u' => kitty = true,
                'c' => return kitty,
                else => {},
            }
            i = end + 1;
        }
    }
}

pub fn check(rc: usize) !usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .NOTTY => error.NotATerminal,
        else => |err| std.posix.unexpectedErrno(err),
    };
}
