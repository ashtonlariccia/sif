//! `.gitignore` and `.ignore` patterns. Supported: `*`, `?`, `**`, `[...]`,
//! `!`, a leading or middle `/` (anchored to the file's directory), a
//! trailing `/` (directories only), `#` comments and `\` escapes.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Rule = struct {
    pattern: []const u8,
    negate: bool,
    dir_only: bool,
    /// Matched against the path from the ignore file's directory; otherwise
    /// against the name alone, at any depth.
    anchored: bool,
};

/// The rules of one directory's ignore files. Patterns point into `text`.
pub const Rules = struct {
    /// The directory, relative to the walk's root; "" for the root.
    base: []const u8,
    text: []const u8,
    rules: []const Rule,
};

/// Parses the lines of an ignore file. The rules point into `text`.
pub fn parse(gpa: Allocator, text: []const u8) ![]Rule {
    var rules: std.ArrayList(Rule) = .empty;
    errdefer rules.deinit(gpa);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trimEnd(u8, raw, "\r");
        // Trailing spaces are dropped unless escaped.
        while (line.len > 0 and line[line.len - 1] == ' ' and !(line.len > 1 and line[line.len - 2] == '\\')) line.len -= 1;
        if (line.len == 0 or line[0] == '#') continue;
        var r: Rule = .{ .pattern = line, .negate = false, .dir_only = false, .anchored = false };
        if (line[0] == '!') {
            r.negate = true;
            r.pattern = line[1..];
        } else if (line[0] == '\\' and line.len > 1 and (line[1] == '!' or line[1] == '#')) {
            r.pattern = line[1..];
        }
        if (r.pattern.len > 0 and r.pattern[r.pattern.len - 1] == '/') {
            r.dir_only = true;
            r.pattern.len -= 1;
        }
        if (std.mem.indexOfScalar(u8, r.pattern, '/')) |i| {
            r.anchored = true;
            if (i == 0) r.pattern = r.pattern[1..];
        }
        if (r.pattern.len == 0) continue;
        try rules.append(gpa, r);
    }
    return rules.toOwnedSlice(gpa);
}

/// Whether `path` (relative to the walk's root) is ignored by the stack of
/// rules, outermost first. The last rule that matches decides.
pub fn ignored(stack: []const Rules, path: []const u8, is_dir: bool) bool {
    const name = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0..];
    var result = false;
    for (stack) |rs| {
        const rel = if (rs.base.len == 0) path else path[rs.base.len + 1 ..];
        for (rs.rules) |r| {
            if (r.dir_only and !is_dir) continue;
            if (r.negate == !result) continue;
            if (glob(r.pattern, if (r.anchored) rel else name)) result = !r.negate;
        }
    }
    return result;
}

/// Matches `text` against a glob: `*` and `?` stop at `/`, `**` does not.
pub fn glob(p: []const u8, t: []const u8) bool {
    if (p.len == 0) return t.len == 0;
    switch (p[0]) {
        '*' => {
            if (p.len >= 2 and p[1] == '*') {
                if (p.len >= 3 and p[2] == '/') {
                    // `**/`: zero or more directories.
                    const rest = p[3..];
                    if (glob(rest, t)) return true;
                    for (t, 0..) |ch, i| {
                        if (ch == '/' and glob(rest, t[i + 1 ..])) return true;
                    }
                    return false;
                }
                for (0..t.len + 1) |i| {
                    if (glob(p[2..], t[i..])) return true;
                }
                return false;
            }
            for (0..t.len + 1) |i| {
                if (glob(p[1..], t[i..])) return true;
                if (i < t.len and t[i] == '/') break;
            }
            return false;
        },
        '?' => return t.len > 0 and t[0] != '/' and glob(p[1..], t[1..]),
        '[' => if (class(p)) |c| {
            if (t.len == 0 or t[0] == '/' or c.has(t[0]) == c.negate) return false;
            return glob(p[c.len..], t[1..]);
        },
        '\\' => if (p.len > 1) return t.len > 0 and t[0] == p[1] and glob(p[2..], t[1..]),
        else => {},
    }
    return t.len > 0 and t[0] == p[0] and glob(p[1..], t[1..]);
}

/// A `[...]` class at the start of `p`; null if it is not closed, and then
/// `[` is a plain character.
fn class(p: []const u8) ?struct {
    set: []const u8,
    negate: bool,
    len: usize,

    fn has(c: @This(), ch: u8) bool {
        var i: usize = 0;
        while (i < c.set.len) : (i += 1) {
            if (i + 2 < c.set.len and c.set[i + 1] == '-') {
                if (ch >= c.set[i] and ch <= c.set[i + 2]) return true;
                i += 2;
            } else if (c.set[i] == ch) return true;
        }
        return false;
    }
} {
    var i: usize = 1;
    const negate = i < p.len and (p[i] == '!' or p[i] == '^');
    if (negate) i += 1;
    const start = i;
    // A `]` right after the opening is part of the set.
    if (i < p.len and p[i] == ']') i += 1;
    const end = std.mem.indexOfScalarPos(u8, p, i, ']') orelse return null;
    return .{ .set = p[start..end], .negate = negate, .len = end + 1 };
}

const testing = std.testing;

test "glob" {
    try testing.expect(glob("*.o", "main.o"));
    try testing.expect(!glob("*.o", "src/main.o"));
    try testing.expect(glob("**/*.o", "src/a/main.o"));
    try testing.expect(glob("**/*.o", "main.o"));
    try testing.expect(glob("a/**/b", "a/b"));
    try testing.expect(glob("a/**/b", "a/x/y/b"));
    try testing.expect(glob("a/**", "a/x/y"));
    try testing.expect(glob("file?.txt", "file1.txt"));
    try testing.expect(glob("[a-c]x", "bx"));
    try testing.expect(!glob("[!a-c]x", "bx"));
    try testing.expect(glob("[]]", "]"));
    try testing.expect(glob("[x", "[x"));
    try testing.expect(glob("\\*", "*"));
    try testing.expect(!glob("\\*", "a"));
}

test "ignore rules" {
    const text =
        \\# build output
        \\zig-out/
        \\*.log
        \\!keep.log
        \\/top.txt
        \\docs/*.html
        \\\#hash
        \\trailing
    ;
    const rules = try parse(testing.allocator, text);
    defer testing.allocator.free(rules);
    const stack = [_]Rules{.{ .base = "", .text = text, .rules = rules }};
    try testing.expect(ignored(&stack, "zig-out", true));
    try testing.expect(!ignored(&stack, "zig-out", false));
    try testing.expect(ignored(&stack, "a/b/zig-out", true));
    try testing.expect(ignored(&stack, "a/x.log", false));
    try testing.expect(!ignored(&stack, "a/keep.log", false));
    try testing.expect(ignored(&stack, "top.txt", false));
    try testing.expect(!ignored(&stack, "a/top.txt", false));
    try testing.expect(ignored(&stack, "docs/i.html", false));
    try testing.expect(!ignored(&stack, "docs/a/i.html", false));
    try testing.expect(ignored(&stack, "#hash", false));
    try testing.expect(ignored(&stack, "trailing", false));

    // A deeper file's rules are relative to its directory and come last.
    const sub_text = "!b.log\n/only\n";
    const sub = try parse(testing.allocator, sub_text);
    defer testing.allocator.free(sub);
    const both = [_]Rules{ stack[0], .{ .base = "s", .text = sub_text, .rules = sub } };
    try testing.expect(!ignored(&both, "s/b.log", false));
    try testing.expect(ignored(&both, "s/c.log", false));
    try testing.expect(ignored(&both, "s/only", false));
    try testing.expect(!ignored(&both, "only", false));
}
