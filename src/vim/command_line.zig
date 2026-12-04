//! `:` commands.

const std = @import("std");
const Editor = @import("../editor.zig").Editor;
const search = @import("search.zig");
const motions = @import("motions.zig");

/// Lines `first..last` (0-based, inclusive).
const Range = struct { first: usize, last: usize };

pub fn run(ed: *Editor, line: []const u8) !void {
    var rest = std.mem.trim(u8, line, " ");
    const range = parseRange(ed, &rest) catch
        return ed.setMessage(true, "E16: Invalid range", .{});
    rest = std.mem.trimStart(u8, rest, " ");
    if (rest.len == 0) {
        // `:{n}` goes to line n.
        if (range) |r| try ed.gotoLine(r.last);
        return;
    }
    if (rest[0] == 's' and (rest.len == 1 or !std.ascii.isAlphabetic(rest[1]))) {
        const cur = ed.buf.lineOf(ed.cursor.pos);
        return substitute(ed, range orelse .{ .first = cur, .last = cur }, rest[1..]);
    }

    const split = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    const name = rest[0..split];
    const arg = std.mem.trim(u8, rest[split..], " ");
    if (eql(name, "w")) {
        _ = try write(ed);
    } else if (eql(name, "q")) {
        if (ed.buf.isModified()) return notSaved(ed);
        ed.quit = true;
    } else if (eql(name, "q!")) {
        ed.quit = true;
    } else if (eql(name, "wq")) {
        if (try write(ed)) ed.quit = true;
    } else if (eql(name, "x")) {
        if (!ed.buf.isModified() or try write(ed)) ed.quit = true;
    } else if (eql(name, "noh") or eql(name, "nohlsearch")) {
        ed.search_hidden = true;
    } else if (eql(name, "e")) {
        if (ed.buf.isModified()) return notSaved(ed);
        const path = if (arg.len > 0) arg else ed.buf.path orelse
            return ed.setMessage(true, "E32: No file name", .{});
        if (arg.len == 0 and !try ed.reloadLanguages()) return;
        // `path` may point into the buffer being replaced.
        const owned = try ed.gpa.dupe(u8, path);
        defer ed.gpa.free(owned);
        ed.open(owned) catch |err| return ed.setMessage(true, "\"{s}\" {s}", .{ owned, @errorName(err) });
        try ed.setMessage(false, "\"{s}\" {d}L", .{ owned, ed.buf.lineCount() });
    } else {
        try ed.setMessage(true, "E492: Not an editor command: {s}", .{std.mem.trim(u8, line, " ")});
    }
}

/// Parses a leading `%`, or one or two addresses (`n`, `.`, `$`) separated
/// by a comma, and removes them from `rest`. Line numbers past the end go
/// to the last line, as in vim.
fn parseRange(ed: *Editor, rest: *[]const u8) !?Range {
    if (rest.len > 0 and rest.*[0] == '%') {
        rest.* = rest.*[1..];
        return .{ .first = 0, .last = ed.buf.lineCount() - 1 };
    }
    const first = try parseAddress(ed, rest) orelse return null;
    if (rest.len == 0 or rest.*[0] != ',') return .{ .first = first, .last = first };
    rest.* = rest.*[1..];
    const last = try parseAddress(ed, rest) orelse return error.InvalidRange;
    if (last < first) return error.InvalidRange;
    return .{ .first = first, .last = last };
}

fn parseAddress(ed: *Editor, rest: *[]const u8) !?usize {
    const s = rest.*;
    if (s.len == 0) return null;
    const last = ed.buf.lineCount() - 1;
    if (s[0] == '.') {
        rest.* = s[1..];
        return ed.buf.lineOf(ed.cursor.pos);
    }
    if (s[0] == '$') {
        rest.* = s[1..];
        return last;
    }
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == 0) return null;
    rest.* = s[i..];
    const n = std.fmt.parseInt(usize, s[0..i], 10) catch return last;
    return @min(n -| 1, last);
}

/// `:s/pattern/replacement/[g]` with a literal pattern. Any punctuation can
/// stand in for '/'. In both parts a backslash escapes the delimiter or a
/// backslash; in the replacement `\r` is a line break. An empty pattern
/// uses the last search.
fn substitute(ed: *Editor, range: Range, spec: []const u8) !void {
    if (spec.len == 0 or std.ascii.isAlphanumeric(spec[0]) or spec[0] == ' ' or spec[0] == '\\') {
        return ed.setMessage(true, "E488: Trailing characters: {s}", .{spec});
    }
    const delim = spec[0];
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(ed.gpa);
    var replacement: std.ArrayList(u8) = .empty;
    defer replacement.deinit(ed.gpa);
    var i: usize = 1;
    i = try readPart(ed, spec, i, delim, &pattern, false);
    i = try readPart(ed, spec, i, delim, &replacement, true);
    const flags = spec[@min(i, spec.len)..];
    const global = eql(flags, "g");
    if (flags.len > 0 and !global) return ed.setMessage(true, "E488: Trailing characters: {s}", .{flags});

    if (pattern.items.len > 0) try ed.setSearchPattern(pattern.items, false);
    const pat = ed.searchPattern() orelse return ed.setMessage(true, "E35: No previous regular expression", .{});
    ed.search_hidden = false;

    const b = &ed.buf;
    const base = b.lineStart(range.first);
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(ed.gpa);
    try old.appendSlice(ed.gpa, try b.table.slice(ed.gpa, base, b.lineEnd(range.last), &b.scratch));
    var new: std.ArrayList(u8) = .empty;
    defer new.deinit(ed.gpa);

    // Build the new text for the whole range in one pass, then replace only
    // the part from the first changed line to the end of the last one with a
    // single edit. Editing line by line would shift the line index once per
    // line, which is slow on big files.
    var subs: usize = 0;
    var lines: usize = 0;
    var first_old: ?usize = null;
    var end_old: usize = 0;
    var end_new: usize = 0;
    var line_start: usize = 0;
    while (true) {
        const line_end = std.mem.indexOfScalarPos(u8, old.items, line_start, '\n') orelse old.items.len;
        const text = old.items[line_start..line_end];
        var from: usize = 0;
        var count: usize = 0;
        while (search.nextInLine(text, from, pat)) |m| {
            try new.appendSlice(ed.gpa, text[from..m]);
            try new.appendSlice(ed.gpa, replacement.items);
            from = m + pat.text.len;
            count += 1;
            if (!global) break;
        }
        try new.appendSlice(ed.gpa, text[from..]);
        if (count > 0) {
            if (first_old == null) first_old = line_start;
            end_old = line_end;
            end_new = new.items.len;
            subs += count;
            lines += 1;
        }
        if (line_end == old.items.len) break;
        try new.append(ed.gpa, '\n');
        line_start = line_end + 1;
    }
    const first = first_old orelse return ed.setMessage(true, "E486: Pattern not found: {s}", .{pat.text});

    b.startStep(ed.cursor.pos);
    try b.delete(base + first, base + end_old);
    // Unchanged lines before the first change have the same offsets in both.
    try b.insert(base + first, new.items[first..end_new]);
    // On the last changed line, after any line breaks the replacement added.
    ed.cursor.pos = try motions.firstNonBlankOf(b, b.lineOf(base + end_new));
    if (subs > 1) {
        try ed.setMessage(false, "{d} substitutions on {d} line{s}", .{ subs, lines, if (lines == 1) "" else "s" });
    }
}

/// Reads up to the next unescaped `delim` into `out`. Returns the index
/// after the delimiter, or `spec.len` when the part runs to the end.
fn readPart(ed: *Editor, spec: []const u8, start: usize, delim: u8, out: *std.ArrayList(u8), replacement: bool) !usize {
    var i = start;
    while (i < spec.len) : (i += 1) {
        const c = spec[i];
        if (c == delim) return i + 1;
        if (c == '\\' and i + 1 < spec.len) {
            const e = spec[i + 1];
            if (e == delim or e == '\\') {
                try out.append(ed.gpa, e);
                i += 1;
                continue;
            }
            if (replacement and e == 'r') {
                try out.append(ed.gpa, '\n');
                i += 1;
                continue;
            }
        }
        try out.append(ed.gpa, c);
    }
    return spec.len;
}
fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn notSaved(ed: *Editor) !void {
    try ed.setMessage(true, "E37: No write since last change (add ! to override)", .{});
}

/// Saves the buffer and reports the result. Returns false if it failed.
fn write(ed: *Editor) !bool {
    const path = ed.buf.path orelse {
        try ed.setMessage(true, "E32: No file name", .{});
        return false;
    };
    const size = ed.buf.save(ed.io) catch |err| {
        try ed.setMessage(true, "E212: Can't open file for writing: {s}", .{@errorName(err)});
        return false;
    };
    const lines = if (ed.buf.empty) 0 else ed.buf.lineCount();
    try ed.setMessage(false, "\"{s}\" {d}L, {d}B written", .{ path, lines, size });
    try ed.documentSaved();
    return true;
}

const testing = std.testing;

test "unknown command and quit guards" {
    var ed: Editor = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .buf = try @import("../buffer/buffer.zig").Buffer.initBytes(testing.allocator, "a"),
    };
    defer ed.deinit();
    try run(&ed, "nope");
    try testing.expectEqualStrings("E492: Not an editor command: nope", ed.message.items);
    try ed.buf.insert(0, "x");
    try run(&ed, "q");
    try testing.expect(!ed.quit);
    try testing.expect(ed.message_is_error);
    try run(&ed, "w");
    try testing.expectEqualStrings("E32: No file name", ed.message.items);
    try run(&ed, "q!");
    try testing.expect(ed.quit);
}

test "write and edit" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "two\nthree\n" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const a = try std.fs.path.join(testing.allocator, &.{ dir, "a.txt" });
    defer testing.allocator.free(a);
    const b = try std.fs.path.join(testing.allocator, &.{ dir, "b.txt" });
    defer testing.allocator.free(b);

    var ed = try Editor.init(testing.allocator, io, a, &@import("../config/config.zig").default, .{}, null);
    defer ed.deinit();
    try ed.buf.insert(3, "!");
    const cmd = try std.fmt.allocPrint(testing.allocator, "e {s}", .{b});
    defer testing.allocator.free(cmd);
    try run(&ed, cmd);
    try testing.expect(ed.message_is_error);
    try run(&ed, "w");
    try testing.expect(!ed.message_is_error);
    try testing.expect(std.mem.endsWith(u8, ed.message.items, "1L, 5B written"));
    try run(&ed, cmd);
    try testing.expectEqual(@as(usize, 2), ed.buf.lineCount());
    try run(&ed, "x");
    try testing.expect(ed.quit);

    var out: [16]u8 = undefined;
    try testing.expectEqualStrings("one!\n", try tmp.dir.readFile(io, "a.txt", &out));
}

test ":e reloads languages.toml and grammars" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.mn", .data = "const x = 1;\n" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const a = try std.fs.path.join(testing.allocator, &.{ dir, "a.mn" });
    defer testing.allocator.free(a);
    var cfg = @import("../config/config.zig").default;
    cfg.dir = dir;
    const language = @import("../syntax/language.zig");
    var diag: language.Diagnostic = .{};
    const langs = try language.Languages.init(testing.allocator, io, &.{"runtime"}, dir, &diag);

    var ed = try Editor.init(testing.allocator, io, a, &cfg, langs, null);
    defer ed.deinit();
    try testing.expect(ed.syntax == null);

    try tmp.dir.writeFile(io, .{ .sub_path = "languages.toml", .data =
        \\[[language]]
        \\name = "mine"
        \\grammar = "zig"
        \\file-types = ["mn"]
        \\
    });
    try run(&ed, "e");
    try testing.expect(!ed.message_is_error);
    try testing.expectEqualStrings("mine", ed.langs.infos[ed.lang.?].name);
    try testing.expect(ed.syntax != null);

    // A broken languages.toml leaves the loaded languages alone.
    try tmp.dir.writeFile(io, .{ .sub_path = "languages.toml", .data = "[[language]\n" });
    try run(&ed, "e");
    try testing.expect(ed.message_is_error);
    try testing.expect(std.mem.endsWith(u8, ed.message.items, "languages.toml:1: TomlSyntax"));
    try testing.expect(ed.syntax != null);
}

fn textOf(ed: *Editor) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try ed.buf.table.write(&out.writer);
    return out.toOwnedSlice();
}

fn testEditor(text: []const u8) !Editor {
    return .{
        .gpa = testing.allocator,
        .io = testing.io,
        .buf = try @import("../buffer/buffer.zig").Buffer.initBytes(testing.allocator, text),
    };
}

test "goto line and ranges" {
    var ed = try testEditor("a\n  b\nc");
    defer ed.deinit();
    try run(&ed, "2");
    try testing.expectEqual(@as(usize, 4), ed.cursor.pos);
    try run(&ed, "99");
    try testing.expectEqual(@as(usize, 6), ed.cursor.pos);
    try run(&ed, "3,1s/a/b/");
    try testing.expectEqualStrings("E16: Invalid range", ed.message.items);
}

test "substitute" {
    var ed = try testEditor("foo foo\nbar foo\nfoo");
    defer ed.deinit();
    try run(&ed, "s/foo/x/");
    const t1 = try textOf(&ed);
    defer testing.allocator.free(t1);
    try testing.expectEqualStrings("x foo\nbar foo\nfoo", t1);

    try run(&ed, "%s/foo/yy/g");
    const t2 = try textOf(&ed);
    defer testing.allocator.free(t2);
    try testing.expectEqualStrings("x yy\nbar yy\nyy", t2);
    try testing.expectEqualStrings("3 substitutions on 3 lines", ed.message.items);
    try testing.expectEqual(@as(usize, 12), ed.cursor.pos);

    try run(&ed, "1,2s#y\\#\\\\#a\\r#g");
    try testing.expectEqualStrings("E486: Pattern not found: y#\\", ed.message.items);
    try run(&ed, ".,$s/yy/a\\/b\\r/");
    const t3 = try textOf(&ed);
    defer testing.allocator.free(t3);
    try testing.expectEqualStrings("x yy\nbar yy\na/b\n", t3);

    try run(&ed, "s/x/y/q");
    try testing.expectEqualStrings("E488: Trailing characters: q", ed.message.items);
    // An empty pattern reuses the last one.
    try run(&ed, "%s//z/");
    const t4 = try textOf(&ed);
    defer testing.allocator.free(t4);
    try testing.expectEqualStrings("x z\nbar z\na/b\n", t4);
}
