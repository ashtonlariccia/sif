const std = @import("std");

pub const Mods = packed struct(u4) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,
};

pub const Code = union(enum) {
    char: u21,
    esc,
    enter,
    tab,
    backspace,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    insert,
    delete,
    f: u8,
    /// Text pasted in insert mode, `len` bytes of it, as kept for `.` to
    /// replay. Never decoded from the terminal; see `Parsed.paste_start`.
    paste: u32,
};

pub const Key = struct {
    code: Code,
    mods: Mods = .{},
};

pub const Parsed = union(enum) {
    key: struct { key: Key, len: usize },
    /// The bytes are the start of a sequence; wait for more.
    partial,
    /// Bytes that are not a key (unknown sequence, invalid UTF-8, terminal reply).
    skip: usize,
    /// Bracketed paste begins (`ESC [ 200 ~`, `len` bytes); the text runs up
    /// to `paste_end`.
    paste_start: usize,
    /// A mouse wheel step (SGR mouse report, `len` bytes).
    wheel: struct { down: bool, len: usize },
};

/// Ends a bracketed paste.
pub const paste_end = "\x1b[201~";

pub fn parse(bytes: []const u8) Parsed {
    std.debug.assert(bytes.len > 0);
    const b = bytes[0];
    if (b == 0x1b) {
        if (bytes.len == 1) return .partial;
        return switch (bytes[1]) {
            '[' => parseCsi(bytes),
            'O' => parseSs3(bytes),
            else => switch (parse(bytes[1..])) {
                .key => |k| key(k.key.code, withAlt(k.key.mods), k.len + 1),
                .partial => .partial,
                .skip => |n| .{ .skip = n + 1 },
                .wheel => |w| .{ .skip = w.len + 1 },
                // An Esc just before a paste is the Esc key.
                .paste_start => key(.esc, .{}, 1),
            },
        };
    }
    return switch (b) {
        '\r' => key(.enter, .{}, 1),
        '\t' => key(.tab, .{}, 1),
        0x7f => key(.backspace, .{}, 1),
        0x00 => key(.{ .char = ' ' }, .{ .ctrl = true }, 1),
        0x01...0x08, 0x0a...0x0c, 0x0e...0x1a => key(.{ .char = 'a' + b - 1 }, .{ .ctrl = true }, 1),
        0x1c...0x1f => key(.{ .char = '\\' + b - 0x1c }, .{ .ctrl = true }, 1),
        else => parseUtf8(bytes),
    };
}

fn key(code: Code, mods: Mods, len: usize) Parsed {
    return .{ .key = .{ .key = .{ .code = code, .mods = mods }, .len = len } };
}

fn withAlt(mods: Mods) Mods {
    var m = mods;
    m.alt = true;
    return m;
}

fn parseUtf8(bytes: []const u8) Parsed {
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .{ .skip = 1 };
    if (bytes.len < n) return .partial;
    const c = std.unicode.utf8Decode(bytes[0..n]) catch return .{ .skip = 1 };
    return key(.{ .char = c }, .{}, n);
}

fn parseSs3(bytes: []const u8) Parsed {
    if (bytes.len < 3) return .partial;
    const code: Code = switch (bytes[2]) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        'P' => .{ .f = 1 },
        'Q' => .{ .f = 2 },
        'R' => .{ .f = 3 },
        'S' => .{ .f = 4 },
        else => return .{ .skip = 3 },
    };
    return key(code, .{}, 3);
}

fn parseCsi(bytes: []const u8) Parsed {
    // ESC [ params intermediates final
    var i: usize = 2;
    while (i < bytes.len and bytes[i] >= 0x30 and bytes[i] <= 0x3f) i += 1;
    const params = bytes[2..i];
    while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] <= 0x2f) i += 1;
    if (i == bytes.len) return .partial;
    const final = bytes[i];
    const len = i + 1;
    if (final < 0x40 or final > 0x7e) return .{ .skip = len };
    // SGR mouse report: ESC [ < button ; x ; y M. Buttons 64 and 65 are the
    // wheel; modifiers add 4, 8 and 16. Clicks and the rest are ignored.
    if (params.len > 0 and params[0] == '<') {
        var it = std.mem.splitScalar(u8, params[1..], ';');
        const button = (number(it.next() orelse "") orelse return .{ .skip = len }) & ~@as(u32, 4 | 8 | 16);
        if (final == 'M' and (button == 64 or button == 65)) return .{ .wheel = .{ .down = button == 65, .len = len } };
        return .{ .skip = len };
    }
    // Private sequences (ESC [ ? ...) are terminal replies, not keys.
    if (params.len > 0 and params[0] >= 0x3c) return .{ .skip = len };

    // params: field;field;... where each field is number[:sub...]
    var fields = std.mem.splitScalar(u8, params, ';');
    const first = number(fields.next() orelse "");
    const mods = decodeMods(number(fields.next() orelse ""));

    const code: Code = switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        'P' => .{ .f = 1 },
        'Q' => .{ .f = 2 },
        'R' => .{ .f = 3 },
        'S' => .{ .f = 4 },
        'Z' => return key(.tab, .{ .shift = true }, len),
        '~' => switch (first orelse return .{ .skip = len }) {
            200 => return .{ .paste_start = len },
            1, 7 => .home,
            2 => .insert,
            3 => .delete,
            4, 8 => .end,
            5 => .page_up,
            6 => .page_down,
            11...15 => |n| .{ .f = @intCast(n - 10) },
            17...21 => |n| .{ .f = @intCast(n - 11) },
            23, 24 => |n| .{ .f = @intCast(n - 12) },
            else => return .{ .skip = len },
        },
        'u' => switch (first orelse return .{ .skip = len }) {
            27 => .esc,
            13 => .enter,
            9 => .tab,
            127 => .backspace,
            // Kitty sends keys without a legacy encoding (keypad, media) as
            // private-use codepoints. None are bound yet.
            57344...63743 => return .{ .skip = len },
            else => |n| if (n <= std.math.maxInt(u21) and std.unicode.utf8ValidCodepoint(@intCast(n)))
                .{ .char = @intCast(n) }
            else
                return .{ .skip = len },
        },
        else => return .{ .skip = len },
    };
    return key(code, mods, len);
}

/// Parses the leading number of a field, ignoring ":sub" parts.
fn number(field: []const u8) ?u32 {
    const end = std.mem.indexOfScalar(u8, field, ':') orelse field.len;
    return std.fmt.parseInt(u32, field[0..end], 10) catch null;
}

fn decodeMods(value: ?u32) Mods {
    const v = (value orelse return .{}) -| 1;
    return .{
        .shift = v & 1 != 0,
        .alt = v & 2 != 0,
        .ctrl = v & 4 != 0,
        .super = v & 8 != 0,
    };
}

const testing = std.testing;

fn expectKey(bytes: []const u8, code: Code, mods: Mods) !void {
    try testing.expectEqual(Parsed{ .key = .{ .key = .{ .code = code, .mods = mods }, .len = bytes.len } }, parse(bytes));
}

test "plain and control bytes" {
    try expectKey("a", .{ .char = 'a' }, .{});
    try expectKey("A", .{ .char = 'A' }, .{});
    try expectKey("\r", .enter, .{});
    try expectKey("\t", .tab, .{});
    try expectKey("\x7f", .backspace, .{});
    try expectKey("\x01", .{ .char = 'a' }, .{ .ctrl = true });
    try expectKey("\x08", .{ .char = 'h' }, .{ .ctrl = true });
    try expectKey("\x0a", .{ .char = 'j' }, .{ .ctrl = true });
    try expectKey("\x1a", .{ .char = 'z' }, .{ .ctrl = true });
    try expectKey("\x00", .{ .char = ' ' }, .{ .ctrl = true });
    try expectKey("\x1d", .{ .char = ']' }, .{ .ctrl = true });
}

test "utf8" {
    try expectKey("é", .{ .char = 'é' }, .{});
    try expectKey("€", .{ .char = '€' }, .{});
    try testing.expectEqual(Parsed.partial, parse("€"[0..2]));
    try testing.expectEqual(Parsed{ .skip = 1 }, parse("\xff"));
}

test "escape and alt" {
    try testing.expectEqual(Parsed.partial, parse("\x1b"));
    try testing.expectEqual(Parsed.partial, parse("\x1b["));
    try testing.expectEqual(Parsed.partial, parse("\x1b[1;5"));
    try testing.expectEqual(Parsed.partial, parse("\x1bO"));
    try expectKey("\x1bx", .{ .char = 'x' }, .{ .alt = true });
    try expectKey("\x1b\x01", .{ .char = 'a' }, .{ .alt = true, .ctrl = true });
    try expectKey("\x1b\x1b[A", .up, .{ .alt = true });
}

test "legacy csi and ss3" {
    try expectKey("\x1b[A", .up, .{});
    try expectKey("\x1b[D", .left, .{});
    try expectKey("\x1b[1;5C", .right, .{ .ctrl = true });
    try expectKey("\x1b[1;2H", .home, .{ .shift = true });
    try expectKey("\x1bOF", .end, .{});
    try expectKey("\x1bOP", .{ .f = 1 }, .{});
    try expectKey("\x1b[3~", .delete, .{});
    try testing.expectEqual(Parsed{ .paste_start = 6 }, parse("\x1b[200~hello"));
    try expectKey("\x1b[5;3~", .page_up, .{ .alt = true });
    try expectKey("\x1b[15~", .{ .f = 5 }, .{});
    try expectKey("\x1b[24~", .{ .f = 12 }, .{});
    try expectKey("\x1b[Z", .tab, .{ .shift = true });
    try testing.expectEqual(Parsed{ .skip = 4 }, parse("\x1b[9~"));
}

test "kitty csi u" {
    try expectKey("\x1b[27u", .esc, .{});
    try expectKey("\x1b[13u", .enter, .{});
    try expectKey("\x1b[9;2u", .tab, .{ .shift = true });
    try expectKey("\x1b[127;5u", .backspace, .{ .ctrl = true });
    try expectKey("\x1b[97;5u", .{ .char = 'a' }, .{ .ctrl = true });
    try expectKey("\x1b[105;6u", .{ .char = 'i' }, .{ .ctrl = true, .shift = true });
    try expectKey("\x1b[97;9u", .{ .char = 'a' }, .{ .super = true });
    try expectKey("\x1b[97:65;2:1u", .{ .char = 'a' }, .{ .shift = true });
    try testing.expectEqual(Parsed{ .skip = 8 }, parse("\x1b[57399u"));
    try testing.expectEqual(Parsed{ .skip = 8 }, parse("\x1b[55296u"));
}

test "mouse wheel" {
    try testing.expectEqual(Parsed{ .wheel = .{ .down = true, .len = 11 } }, parse("\x1b[<65;10;5M"));
    try testing.expectEqual(Parsed{ .wheel = .{ .down = false, .len = 11 } }, parse("\x1b[<80;10;5M"));
    try testing.expectEqual(Parsed{ .skip = 10 }, parse("\x1b[<0;10;5M"));
    try testing.expectEqual(Parsed{ .skip = 10 }, parse("\x1b[<0;10;5m"));
    try testing.expectEqual(Parsed.partial, parse("\x1b[<65;10"));
}

test "terminal replies are skipped" {
    try testing.expectEqual(Parsed{ .skip = 5 }, parse("\x1b[?1u"));
    try testing.expectEqual(Parsed{ .skip = 9 }, parse("\x1b[?62;22cx"));
}
