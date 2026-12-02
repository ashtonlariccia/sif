//! A buffer's syntax tree, kept in step with its edits, and highlighting of
//! the visible text, including injected languages.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");
const Buffer = @import("../buffer/buffer.zig").Buffer;
const Queue = @import("../loop.zig").Queue;
const defaults = @import("../defaults.zig");
const language = @import("language.zig");
const theme_mod = @import("../config/theme.zig");
const Language = language.Language;
const Languages = language.Languages;
const Query = language.Query;

pub const Syntax = struct {
    gpa: Allocator,
    lang: *Language,
    parser: *c.TSParser,
    /// Null while the first parse runs on a worker; edits made meanwhile
    /// wait in the buffer.
    tree: ?*c.TSTree,
    job: ?*Job = null,
    /// Parses injected text; reconfigured for each injection.
    inject_parser: *c.TSParser,
    /// Trees of the injections drawn last frame, kept until the text changes.
    layers: std.ArrayList(Layer) = .empty,
    /// The styles drawn last frame and their byte range, kept until the
    /// text or the range changes.
    styles: std.ArrayList(u16) = .empty,
    styles_range: ?[2]usize = null,

    /// Parses `buf`. With a `queue`, a buffer larger than
    /// `defaults.background_parse_bytes` is parsed on a worker instead, and
    /// the tree arrives through `receive`.
    pub fn init(gpa: Allocator, lang: *Language, buf: *const Buffer, queue: ?*Queue) !Syntax {
        const parser = c.ts_parser_new().?;
        errdefer c.ts_parser_delete(parser);
        if (!c.ts_parser_set_language(parser, lang.ts)) return error.IncompatibleGrammar;
        var s: Syntax = .{ .gpa = gpa, .lang = lang, .parser = parser, .tree = null, .inject_parser = undefined };
        if (queue != null and buf.len() > defaults.background_parse_bytes) {
            s.job = try Job.start(gpa, queue.?, lang.ts, buf);
        } else {
            s.tree = try parse(parser, null, buf);
        }
        s.inject_parser = c.ts_parser_new().?;
        return s;
    }

    pub fn deinit(s: *Syntax) void {
        if (s.job) |j| {
            j.cancel.store(true, .monotonic);
            j.finish(s.gpa);
        }
        if (s.tree) |t| c.ts_tree_delete(t);
        s.clearCache();
        s.layers.deinit(s.gpa);
        s.styles.deinit(s.gpa);
        c.ts_parser_delete(s.parser);
        c.ts_parser_delete(s.inject_parser);
    }

    /// Takes the tree of a finished worker parse if it is this syntax's
    /// job; returns false if it is not.
    pub fn receive(s: *Syntax, id: u64, tree: ?*c.TSTree) !bool {
        const j = s.job orelse return false;
        if (j.id != id) return false;
        j.finish(s.gpa);
        s.job = null;
        s.tree = tree orelse return error.ParseFailed;
        return true;
    }

    fn clearCache(s: *Syntax) void {
        for (s.layers.items) |l| c.ts_tree_delete(l.tree);
        s.layers.clearRetainingCapacity();
        s.styles_range = null;
    }

    /// Brings the tree up to date with the buffer's recorded edits.
    pub fn update(s: *Syntax, buf: *Buffer) !void {
        const tree = s.tree orelse return;
        if (buf.edits.items.len == 0) return;
        for (buf.edits.items) |e| {
            c.ts_tree_edit(tree, &.{
                .start_byte = @intCast(e.start),
                .old_end_byte = @intCast(e.old_end),
                .new_end_byte = @intCast(e.new_end),
                .start_point = point(e.start_point),
                .old_end_point = point(e.old_end_point),
                .new_end_point = point(e.new_end_point),
            });
        }
        buf.edits.clearRetainingCapacity();
        s.tree = try parse(s.parser, tree, buf);
        c.ts_tree_delete(tree);
        s.clearCache();
    }

    /// Styles for bytes `start..end`: each is a `Theme.highlight` index, or
    /// 0 for unstyled. Empty until the
    /// tree exists. Valid until the next call or edit. `arena` holds
    /// temporary data.
    pub fn highlight(s: *Syntax, ls: *Languages, io: Io, buf: *Buffer, arena: Allocator, start: usize, end: usize) ![]const u16 {
        const tree = s.tree orelse return &.{};
        if (s.styles_range) |r| if (r[0] == start and r[1] == end) return s.styles.items;
        s.styles_range = null;
        try s.styles.resize(s.gpa, end - start);
        @memset(s.styles.items, 0);
        var p: Painter = .{
            .syn = s,
            .ls = ls,
            .io = io,
            .buf = buf,
            .arena = arena,
            .start = start,
            .end = end,
        };
        try p.layer(s.lang, c.ts_tree_root_node(tree));
        // Drop the injections that scrolled out of view.
        var i: usize = 0;
        while (i < s.layers.items.len) {
            const l = &s.layers.items[i];
            if (l.used) {
                l.used = false;
                i += 1;
            } else {
                c.ts_tree_delete(l.tree);
                _ = s.layers.swapRemove(i);
            }
        }
        s.styles_range = .{ start, end };
        return s.styles.items;
    }

    /// Whether the cursor at `pos` is inside a string or a comment, going by
    /// the grammar's node names: the byte before it is in a comment, or in a
    /// string that goes on past it. False until the tree exists.
    pub fn inStringOrComment(s: *const Syntax, pos: usize) bool {
        const tree = s.tree orelse return false;
        if (pos == 0) return false;
        const p: u32 = @intCast(pos);
        var node = c.ts_node_descendant_for_byte_range(c.ts_tree_root_node(tree), p - 1, p);
        while (!c.ts_node_is_null(node)) : (node = c.ts_node_parent(node)) {
            const kind = std.mem.span(c.ts_node_type(node));
            if (std.mem.indexOf(u8, kind, "comment") != null) return true;
            if (std.mem.indexOf(u8, kind, "string") != null and c.ts_node_end_byte(node) > p) return true;
        }
        return false;
    }

    /// vim's `at` (`inner` false) and `it`: the bytes of the `count`th tag
    /// block around `pos`, or between its start and end tags. Tag blocks are
    /// the grammar's `element` nodes (`script_element` and so on too).
    pub fn tagBlock(s: *const Syntax, pos: usize, inner: bool, count: u32) ?[2]usize {
        const tree = s.tree orelse return null;
        const p: u32 = @intCast(pos);
        var node = c.ts_node_descendant_for_byte_range(c.ts_tree_root_node(tree), p, p + 1);
        var found: u32 = 0;
        while (!c.ts_node_is_null(node)) : (node = c.ts_node_parent(node)) {
            const kind = std.mem.span(c.ts_node_type(node));
            if (!std.mem.eql(u8, kind, "element") and !std.mem.endsWith(u8, kind, "_element")) continue;
            found += 1;
            if (found == count) break;
        } else return null;
        const start = c.ts_node_start_byte(node);
        const end = c.ts_node_end_byte(node);
        if (!inner) return .{ start, end };
        var from = end;
        var to = end;
        for (0..c.ts_node_child_count(node)) |i| {
            const child = c.ts_node_child(node, @intCast(i));
            const kind = std.mem.span(c.ts_node_type(child));
            if (std.mem.eql(u8, kind, "start_tag")) from = c.ts_node_end_byte(child);
            if (std.mem.eql(u8, kind, "end_tag")) to = c.ts_node_start_byte(child);
        }
        return .{ from, @max(from, to) };
    }

    /// Whether a line starting at `pos` is inside the text of a string or
    /// comment spanning lines, where indent is part of the text; a closing
    /// delimiter at `pos` is not.
    pub fn inStringBody(s: *const Syntax, pos: usize) bool {
        const tree = s.tree orelse return false;
        const p: u32 = @intCast(pos);
        var node = c.ts_node_descendant_for_byte_range(c.ts_tree_root_node(tree), p, p + 1);
        const parent = c.ts_node_parent(node);
        if (!c.ts_node_is_named(node) and !c.ts_node_is_null(parent) and
            c.ts_node_end_byte(node) == c.ts_node_end_byte(parent)) return false;
        while (!c.ts_node_is_null(node)) : (node = c.ts_node_parent(node)) {
            const kind = std.mem.span(c.ts_node_type(node));
            const text = std.mem.indexOf(u8, kind, "string") != null or std.mem.indexOf(u8, kind, "comment") != null;
            if (text and c.ts_node_start_byte(node) < p) return true;
        }
        return false;
    }

    /// The indent levels the language's indent query gives lines
    /// `first..last`, measured at each line's first non-blank, or at its
    /// start for a blank line; allocated in `arena`. Null if the tree does
    /// not exist yet or the language has no indent query.
    pub fn indentLevels(s: *const Syntax, buf: *Buffer, arena: Allocator, first: usize, last: usize) !?[]u32 {
        var ind = try Indenter.init(s, buf, arena, first, last) orelse return null;
        const levels = try arena.alloc(u32, last - first + 1);
        for (levels, first..) |*level, n| {
            const text = try buf.line(n);
            const col = std.mem.indexOfNone(u8, text, " \t") orelse 0;
            level.* = try ind.level(buf.lineStart(n) + col, n);
        }
        return levels;
    }

    /// The tree of injected text `ranges` in `lang`, parsed or kept from
    /// the last frame.
    fn layerTree(s: *Syntax, buf: *const Buffer, lang: *Language, ranges: []const c.TSRange) !*c.TSTree {
        const key: Layer = .{
            .lang = lang,
            .start = ranges[0].start_byte,
            .end = ranges[ranges.len - 1].end_byte,
            .count = ranges.len,
            .tree = undefined,
        };
        for (s.layers.items) |*l| {
            if (l.lang == key.lang and l.start == key.start and l.end == key.end and l.count == key.count) {
                l.used = true;
                return l.tree;
            }
        }
        try s.layers.ensureUnusedCapacity(s.gpa, 1);
        if (!c.ts_parser_set_language(s.inject_parser, lang.ts)) return error.IncompatibleGrammar;
        if (!c.ts_parser_set_included_ranges(s.inject_parser, ranges.ptr, @intCast(ranges.len))) return error.InvalidRanges;
        var l = key;
        l.tree = try parse(s.inject_parser, null, buf);
        l.used = true;
        s.layers.appendAssumeCapacity(l);
        return l.tree;
    }
};

/// Frees a tree from a worker that no syntax took.
pub fn deleteTree(tree: ?*c.TSTree) void {
    if (tree) |t| c.ts_tree_delete(t);
}

/// An injection's tree, identified by its language and text ranges.
const Layer = struct {
    lang: *Language,
    start: u32,
    end: u32,
    count: usize,
    tree: *c.TSTree,
    used: bool = false,
};

/// A first parse on a worker thread, over a copy of the text. Allocated so
/// that it stays put while the thread uses it.
const Job = struct {
    id: u64,
    lang: *const c.TSLanguage,
    text: []u8,
    queue: *Queue,
    cancel: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(gpa: Allocator, queue: *Queue, lang: *const c.TSLanguage, buf: *const Buffer) !*Job {
        const text = try gpa.alloc(u8, buf.len() + @intFromBool(buf.eol));
        errdefer gpa.free(text);
        var at: usize = 0;
        for (buf.table.pieces.items) |p| {
            const b = buf.table.bytes(p);
            @memcpy(text[at..][0..b.len], b);
            at += b.len;
        }
        if (buf.eol) text[at] = '\n';
        const j = try gpa.create(Job);
        errdefer gpa.destroy(j);
        j.* = .{ .id = try queue.reserve(gpa), .lang = lang, .text = text, .queue = queue };
        j.thread = try std.Thread.spawn(.{}, run, .{j});
        return j;
    }

    /// Waits for the thread and frees the job. Its message may still be in
    /// the queue; `receive` will not match its id again.
    fn finish(j: *Job, gpa: Allocator) void {
        j.thread.join();
        gpa.free(j.text);
        gpa.destroy(j);
    }

    fn run(j: *Job) void {
        const parser = c.ts_parser_new().?;
        defer c.ts_parser_delete(parser);
        // The main thread already checked the language version.
        _ = c.ts_parser_set_language(parser, j.lang);
        var r: StringReader = .{ .text = j.text };
        const input: c.TSInput = .{ .payload = &r, .read = StringReader.read, .encoding = c.TSInputEncodingUTF8, .decode = null };
        const tree = c.ts_parser_parse_with_options(parser, null, input, .{ .payload = &j.cancel, .progress_callback = cancelled });
        j.queue.post(.{ .parsed = .{ .id = j.id, .tree = tree } });
    }

    fn cancelled(state: [*c]c.TSParseState) callconv(.c) bool {
        const flag: *std.atomic.Value(bool) = @ptrCast(@alignCast(state.*.payload));
        return flag.load(.monotonic);
    }
};

const StringReader = struct {
    text: []const u8,

    fn read(payload: ?*anyopaque, byte_index: u32, _: c.TSPoint, bytes_read: [*c]u32) callconv(.c) [*c]const u8 {
        const r: *StringReader = @ptrCast(@alignCast(payload));
        const rest = r.text[@min(byte_index, r.text.len)..];
        bytes_read.* = @intCast(rest.len);
        return rest.ptr;
    }
};

fn point(p: @import("../buffer/buffer.zig").Point) c.TSPoint {
    return .{ .row = @intCast(p.row), .column = @intCast(p.col) };
}

fn parse(parser: *c.TSParser, old: ?*c.TSTree, buf: *const Buffer) !*c.TSTree {
    var r: Reader = .{ .buf = buf };
    const input: c.TSInput = .{
        .payload = &r,
        .read = Reader.read,
        .encoding = c.TSInputEncodingUTF8,
        .decode = null,
    };
    return c.ts_parser_parse(parser, old, input) orelse error.ParseFailed;
}

/// Feeds the parser the buffer one piece at a time, plus the final newline
/// the piece table does not hold.
const Reader = struct {
    buf: *const Buffer,
    /// The piece the last read ended in, and its offset in the text.
    index: usize = 0,
    offset: usize = 0,

    fn read(payload: ?*anyopaque, byte_index: u32, _: c.TSPoint, bytes_read: [*c]u32) callconv(.c) [*c]const u8 {
        const r: *Reader = @ptrCast(@alignCast(payload));
        const table = &r.buf.table;
        const pos: usize = byte_index;
        if (pos >= table.len) {
            const nl = r.buf.eol and pos == table.len;
            bytes_read.* = @intFromBool(nl);
            return "\n";
        }
        if (pos < r.offset) {
            r.index = 0;
            r.offset = 0;
        }
        while (pos >= r.offset + table.pieces.items[r.index].len) {
            r.offset += table.pieces.items[r.index].len;
            r.index += 1;
        }
        const bytes = table.bytes(table.pieces.items[r.index])[pos - r.offset ..];
        bytes_read.* = @intCast(bytes.len);
        return bytes.ptr;
    }
};

/// Paints the styles of one layer of the tree, then of the languages
/// injected into it.
const Painter = struct {
    syn: *Syntax,
    ls: *Languages,
    io: Io,
    buf: *Buffer,
    arena: Allocator,
    start: usize,
    end: usize,

    const Capture = struct { start: u32, end: u32, pattern: u16, style: u16 };

    // Injected layers recurse back here, so the error set cannot be inferred.
    fn layer(p: *Painter, lang: *Language, root: c.TSNode) anyerror!void {
        if (lang.highlights) |*q| try p.paint(q, root);
        if (lang.injections) |*q| try p.inject(q, root);
    }

    fn paint(p: *Painter, q: *const Query, root: c.TSNode) !void {
        const cursor = c.ts_query_cursor_new().?;
        defer c.ts_query_cursor_delete(cursor);
        _ = c.ts_query_cursor_set_byte_range(cursor, @intCast(p.start), @intCast(p.end));
        c.ts_query_cursor_exec(cursor, q.ts, root);
        var caps: std.ArrayList(Capture) = .empty;
        var m: c.TSQueryMatch = undefined;
        while (c.ts_query_cursor_next_match(cursor, &m)) {
            if (!try q.accepts(&m, p.buf, p.arena)) continue;
            for (language.matchCaptures(&m)) |cap| {
                const style = q.styles[cap.index];
                if (style == 0) continue;
                try caps.append(p.arena, .{
                    .start = c.ts_node_start_byte(cap.node),
                    .end = c.ts_node_end_byte(cap.node),
                    .pattern = m.pattern_index,
                    .style = style,
                });
            }
        }
        // Inner nodes paint over the nodes containing them, and for the same
        // node the later pattern wins, as in Helix.
        std.mem.sort(Capture, caps.items, {}, struct {
            fn lessThan(_: void, a: Capture, b: Capture) bool {
                if (a.start != b.start) return a.start < b.start;
                if (a.end != b.end) return a.end > b.end;
                return a.pattern < b.pattern;
            }
        }.lessThan);
        for (caps.items) |cap| {
            const s = @max(cap.start, p.start);
            const e = @min(cap.end, p.end);
            if (s < e) @memset(p.syn.styles.items[s - p.start .. e - p.start], cap.style);
        }
    }

    fn inject(p: *Painter, q: *const Query, root: c.TSNode) !void {
        const content_id = q.content orelse return;
        const cursor = c.ts_query_cursor_new().?;
        defer c.ts_query_cursor_delete(cursor);
        _ = c.ts_query_cursor_set_byte_range(cursor, @intCast(p.start), @intCast(p.end));
        c.ts_query_cursor_exec(cursor, q.ts, root);

        // Ranges of combined injections, by pattern, parsed as one text.
        var combined: std.AutoArrayHashMapUnmanaged(u16, struct { lang: *Language, ranges: std.ArrayList(c.TSRange) }) = .empty;
        var m: c.TSQueryMatch = undefined;
        while (c.ts_query_cursor_next_match(cursor, &m)) {
            if (!try q.accepts(&m, p.buf, p.arena)) continue;
            const content = language.captured(&m, content_id) orelse continue;
            const pattern = q.patterns[m.pattern_index];
            const name = pattern.language orelse if (q.language) |id|
                if (language.captured(&m, id)) |n| try language.nodeText(p.buf, p.arena, n) else continue
            else
                continue;
            const index = try p.ls.forName(name, p.arena) orelse continue;
            // A language still loading is drawn once it arrives.
            const lang = switch (try p.ls.get(p.syn.gpa, p.io, index)) {
                .ready => |l| l,
                .loading, .missing => continue,
            };
            if (pattern.combined) {
                const entry = try combined.getOrPut(p.arena, m.pattern_index);
                if (!entry.found_existing) entry.value_ptr.* = .{ .lang = lang, .ranges = .empty };
                try addRanges(p.arena, &entry.value_ptr.ranges, content, pattern.children);
            } else {
                var ranges: std.ArrayList(c.TSRange) = .empty;
                try addRanges(p.arena, &ranges, content, pattern.children);
                try p.parseLayer(lang, ranges.items);
            }
        }
        for (combined.values()) |v| try p.parseLayer(v.lang, v.ranges.items);
    }

    fn parseLayer(p: *Painter, lang: *Language, ranges: []const c.TSRange) !void {
        // No ranges would mean the whole text to the parser.
        if (ranges.len == 0) return;
        const tree = try p.syn.layerTree(p.buf, lang, ranges);
        try p.layer(lang, c.ts_tree_root_node(tree));
    }
};

/// Appends the text of `node` to `ranges`, leaving out the children that
/// `children` excludes.
fn addRanges(arena: Allocator, ranges: *std.ArrayList(c.TSRange), node: c.TSNode, children: language.Children) !void {
    var r: c.TSRange = .{
        .start_byte = c.ts_node_start_byte(node),
        .start_point = c.ts_node_start_point(node),
        .end_byte = c.ts_node_end_byte(node),
        .end_point = c.ts_node_end_point(node),
    };
    if (children != .all) {
        for (0..c.ts_node_child_count(node)) |i| {
            const child = c.ts_node_child(node, @intCast(i));
            if (children == .unnamed and !c.ts_node_is_named(child)) continue;
            const cs = c.ts_node_start_byte(child);
            if (cs > r.start_byte) {
                try ranges.append(arena, .{
                    .start_byte = r.start_byte,
                    .start_point = r.start_point,
                    .end_byte = cs,
                    .end_point = c.ts_node_start_point(child),
                });
            }
            r.start_byte = c.ts_node_end_byte(child);
            r.start_point = c.ts_node_end_point(child);
        }
    }
    if (r.end_byte > r.start_byte) try ranges.append(arena, r);
}

const testing = std.testing;

/// Checks that `index` styles the bytes as theme scope `name` or one of
/// its sub-scopes (`type` for `type.builtin`).
fn expectScope(f: *const Fixture, name: []const u8, index: u16) !void {
    try testing.expect(index != 0);
    const scope = f.theme.scopes.keys()[index - 1];
    if (std.mem.eql(u8, scope, name)) return;
    if (std.mem.startsWith(u8, scope, name) and scope[name.len] == '.') return;
    std.debug.print("expected scope {s}, found {s}\n", .{ name, scope });
    return error.TestUnexpectedResult;
}

const Fixture = struct {
    langs: Languages = .{},
    theme: theme_mod.Theme = .{},
    buf: Buffer,
    syn: Syntax = undefined,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),

    fn init(f: *Fixture, lang: []const u8) !void {
        try f.loadLangs();
        const l = (try f.langs.get(testing.allocator, testing.io, (try f.langs.forName(lang, f.arena.allocator())).?)).ready;
        f.syn = try Syntax.init(testing.allocator, l, &f.buf, null);
    }

    fn loadLangs(f: *Fixture) !void {
        var diag: language.Diagnostic = .{};
        f.langs = try Languages.init(testing.allocator, testing.io, &.{"runtime"}, null, &diag);
        var td: theme_mod.Diagnostic = .{};
        f.theme = try theme_mod.load(f.arena.allocator(), testing.io, &.{"runtime"}, "catppuccin_mocha", &td);
        f.langs.theme = &f.theme;
    }

    fn deinit(f: *Fixture) void {
        f.syn.deinit();
        f.buf.deinit(testing.io);
        f.langs.deinit(testing.allocator);
        f.arena.deinit();
    }

    fn highlight(f: *Fixture) ![]const u16 {
        try f.syn.update(&f.buf);
        return f.syn.highlight(&f.langs, testing.io, &f.buf, f.arena.allocator(), 0, f.buf.len());
    }

    /// The tree as an S-expression, in the arena.
    fn sexp(f: *Fixture, tree: *c.TSTree) ![]const u8 {
        const s = c.ts_node_string(c.ts_tree_root_node(tree));
        defer std.c.free(s);
        return f.arena.allocator().dupe(u8, std.mem.span(s));
    }

    fn expectFreshTree(f: *Fixture) !void {
        const fresh = try parse(f.syn.parser, null, &f.buf);
        defer c.ts_tree_delete(fresh);
        try testing.expectEqualStrings(try f.sexp(fresh), try f.sexp(f.syn.tree.?));
    }
};

test "highlights with inner nodes and later patterns winning" {
    var f: Fixture = .{ .buf = try Buffer.initBytes(testing.allocator, "int FOO = x; // hi") };
    defer f.deinit();
    try f.init("c");
    const s = try f.highlight();
    try expectScope(&f, "type", s[0]);
    // `(identifier) @variable` comes first in the query; the later
    // `#match? "^[A-Z]..."` constant pattern wins.
    try expectScope(&f, "constant", s[4]);
    try expectScope(&f, "variable", s[10]);
    try expectScope(&f, "comment", s[13]);
    try expectScope(&f, "comment", s[17]);
}

test "incremental edits give the same tree as a fresh parse" {
    var f: Fixture = .{ .buf = try Buffer.initBytes(testing.allocator, "const a = 1;\nfn f() void {}\n") };
    defer f.deinit();
    try f.init("zig");
    f.buf.startStep(0);
    try f.buf.insert(0, "pub ");
    try f.buf.insert(f.buf.lineStart(1), "// note\n");
    try f.buf.delete(4, 10);
    try f.buf.insert(f.buf.len(), "\nvar b = \"s\";");
    const s = try f.highlight();
    try f.expectFreshTree();
    try expectScope(&f, "string", s[f.buf.len() - 2]);

    // Undo and redo come through as one edit each.
    _ = try f.buf.undoStep(0);
    try testing.expectEqual(@as(usize, 1), f.buf.edits.items.len);
    _ = try f.highlight();
    try f.expectFreshTree();
    try testing.expectEqual(@as(usize, 0), f.buf.edits.items.len);
    _ = try f.buf.redoStep(0);
    _ = try f.highlight();
    try f.expectFreshTree();

    // Undoing a change inside a piece edits only the changed bytes.
    f.buf.startStep(0);
    try f.buf.insert(f.buf.lineStart(1) + 3, "1 + ");
    _ = try f.highlight();
    _ = try f.buf.undoStep(0);
    try testing.expect(f.buf.edits.items[0].start > 0);
    _ = try f.highlight();
    try f.expectFreshTree();
}

test "highlights a match with no captures" {
    var f: Fixture = .{ .buf = try Buffer.initBytes(testing.allocator, "use std::io::{};\n") };
    defer f.deinit();
    try f.init("rust");
    _ = try f.highlight();
}

test "markdown injects inline markup and fenced code" {
    const text = "# Title\n\nsome *em* text\n\n```zig\nconst x = 1;\n```\n";
    var f: Fixture = .{ .buf = try Buffer.initBytes(testing.allocator, text) };
    defer f.deinit();
    try f.init("markdown");
    const s = try f.highlight();
    try expectScope(&f, "markup.heading", s[2]);
    const em = std.mem.indexOf(u8, text, "em*").?;
    try expectScope(&f, "markup.italic", s[em]);
    const kw = std.mem.indexOf(u8, text, "const").?;
    try expectScope(&f, "keyword", s[kw]);
    try expectScope(&f, "constant", s[std.mem.indexOf(u8, text, "1;").?]);
}

test "styles and injection trees are kept until the text or range changes" {
    const text = "para *one*\n\npara *two*\n";
    var f: Fixture = .{ .buf = try Buffer.initBytes(testing.allocator, text) };
    defer f.deinit();
    try f.init("markdown");
    const first = try f.highlight();
    try testing.expectEqual(@as(usize, 2), f.syn.layers.items.len);
    const tree = f.syn.layers.items[0].tree;
    try testing.expectEqual(first.ptr, (try f.highlight()).ptr);
    try testing.expectEqual(tree, f.syn.layers.items[0].tree);

    // Only the first paragraph in view: the second one's layer is dropped.
    _ = try f.syn.highlight(&f.langs, testing.io, &f.buf, f.arena.allocator(), 0, 10);
    try testing.expectEqual(@as(usize, 1), f.syn.layers.items.len);
    try testing.expectEqual(tree, f.syn.layers.items[0].tree);

    f.buf.startStep(0);
    try f.buf.insert(0, "x");
    const s = try f.highlight();
    try expectScope(&f, "markup.italic", s[std.mem.indexOf(u8, text, "two").? + 1]);
}

test "a large file is parsed on a worker, and edits made meanwhile are applied" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    while (text.items.len <= defaults.background_parse_bytes) try text.appendSlice(testing.allocator, "const a = 1;\n");
    var f: Fixture = .{ .buf = try Buffer.initBytes(testing.allocator, text.items) };
    defer f.deinit();
    var queue = try Queue.init(testing.io);
    defer queue.deinit(testing.allocator);
    try f.loadLangs();
    const l = (try f.langs.get(testing.allocator, testing.io, (try f.langs.forName("zig", f.arena.allocator())).?)).ready;
    f.syn = try Syntax.init(testing.allocator, l, &f.buf, &queue);
    try testing.expect(f.syn.tree == null);
    try testing.expectEqual(@as(usize, 0), (try f.highlight()).len);

    f.buf.startStep(0);
    try f.buf.insert(0, "pub ");
    try f.syn.update(&f.buf);
    try testing.expectEqual(@as(usize, 1), f.buf.edits.items.len);

    var fds = [_]std.os.linux.pollfd{.{ .fd = queue.fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
    _ = std.os.linux.poll(&fds, 1, -1);
    var msgs: std.ArrayList(@import("../loop.zig").Message) = .empty;
    defer msgs.deinit(testing.allocator);
    try queue.take(testing.allocator, &msgs);
    try testing.expect(try f.syn.receive(msgs.items[0].parsed.id, msgs.items[0].parsed.tree));
    const s = try f.highlight();
    try f.expectFreshTree();
    try expectScope(&f, "keyword", s[0]);
}

test "dropping a syntax cancels its worker" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    while (text.items.len <= defaults.background_parse_bytes) try text.appendSlice(testing.allocator, "const a = 1;\n");
    var buf = try Buffer.initBytes(testing.allocator, text.items);
    defer buf.deinit(testing.io);
    var ldiag: language.Diagnostic = .{};
    var langs = try Languages.init(testing.allocator, testing.io, &.{"runtime"}, null, &ldiag);
    defer langs.deinit(testing.allocator);
    var queue = try Queue.init(testing.io);
    defer queue.deinit(testing.allocator);
    const l = (try langs.get(testing.allocator, testing.io, langs.forPath("a.zig").?)).ready;
    var s = try Syntax.init(testing.allocator, l, &buf, &queue);
    const id = s.job.?.id;
    s.deinit();
    // The message stays in the queue and matches nothing.
    var msgs: std.ArrayList(@import("../loop.zig").Message) = .empty;
    defer msgs.deinit(testing.allocator);
    try queue.take(testing.allocator, &msgs);
    try testing.expectEqual(id, msgs.items[0].parsed.id);
    if (msgs.items[0].parsed.tree) |t| c.ts_tree_delete(t);
}

/// Computes indent levels from a language's indent query, following
/// Helix's rules: `@indent` adds a level to the lines of the captured node
/// after its first (scope `tail`), `@outdent` removes one from all of them,
/// its first included (scope `all`), and the captures of nodes starting on
/// the same line count once, unless `.always`. `@extend` and `@align` are
/// not supported.
const Indenter = struct {
    arena: Allocator,
    root: c.TSNode,
    /// Indent captures by node id, for the nodes around the lines asked for.
    captures: std.AutoHashMapUnmanaged(usize, Flags) = .empty,
    rows: std.ArrayList(Row) = .empty,

    const Scope = language.Scope;
    const Flags = struct { indent: ?Scope = null, outdent: ?Scope = null, indent_always: ?Scope = null, outdent_always: ?Scope = null };
    const Row = struct { row: u32, indent: bool = false, outdent: bool = false };

    fn init(s: *const Syntax, buf: *Buffer, arena: Allocator, first: usize, last: usize) !?Indenter {
        const tree = s.tree orelse return null;
        const q = &(s.lang.indents orelse return null);
        var ind: Indenter = .{ .arena = arena, .root = c.ts_tree_root_node(tree) };
        const cursor = c.ts_query_cursor_new().?;
        defer c.ts_query_cursor_delete(cursor);
        _ = c.ts_query_cursor_set_byte_range(cursor, @intCast(buf.lineStart(first)), @intCast(buf.lineEnd(last) + 1));
        c.ts_query_cursor_exec(cursor, q.ts, ind.root);
        var m: c.TSQueryMatch = undefined;
        while (c.ts_query_cursor_next_match(cursor, &m)) {
            if (!try q.accepts(&m, buf, arena)) continue;
            const scope = q.patterns[m.pattern_index].scope;
            for (language.matchCaptures(&m)) |cap| {
                const entry = try ind.captures.getOrPut(arena, @intFromPtr(cap.node.id));
                if (!entry.found_existing) entry.value_ptr.* = .{};
                const f = entry.value_ptr;
                if (cap.index == q.indent) f.indent = scope orelse .tail;
                if (cap.index == q.outdent) f.outdent = scope orelse .all;
                if (cap.index == q.indent_always) f.indent_always = scope orelse .tail;
                if (cap.index == q.outdent_always) f.outdent_always = scope orelse .all;
            }
        }
        return ind;
    }

    /// The level of line `n`, measured at byte `pos` on it.
    fn level(ind: *Indenter, pos: usize, n: usize) !u32 {
        const line: u32 = @intCast(n);
        const p: u32 = @intCast(pos);
        ind.rows.clearRetainingCapacity();
        var always: i32 = 0;
        var node = c.ts_node_descendant_for_byte_range(ind.root, p, p + 1);
        while (!c.ts_node_is_null(node)) : (node = c.ts_node_parent(node)) {
            const f = ind.captures.get(@intFromPtr(node.id)) orelse continue;
            const row = c.ts_node_start_point(node).row;
            if (applies(f.indent_always, row, line)) always += 1;
            if (applies(f.outdent_always, row, line)) always -= 1;
            const in = applies(f.indent, row, line);
            const out = applies(f.outdent, row, line);
            if (!in and !out) continue;
            const r = for (ind.rows.items) |*r| {
                if (r.row == row) break r;
            } else blk: {
                try ind.rows.append(ind.arena, .{ .row = row });
                break :blk &ind.rows.items[ind.rows.items.len - 1];
            };
            r.indent = r.indent or in;
            r.outdent = r.outdent or out;
        }
        var total = always;
        for (ind.rows.items) |r| total += @as(i32, @intFromBool(r.indent)) - @intFromBool(r.outdent);
        return @intCast(@max(total, 0));
    }

    fn applies(scope: ?Scope, start: u32, line: u32) bool {
        const sc = scope orelse return false;
        return sc == .all or start < line;
    }
};
