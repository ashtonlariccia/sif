//! Editor state, owned by the main thread.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Buffer = @import("buffer/buffer.zig").Buffer;
const grapheme = @import("buffer/grapheme.zig");
const case = @import("buffer/case.zig");
const input = @import("term/input.zig");
const motions = @import("vim/motions.zig");
const operators = @import("vim/operators.zig");
const textobjects = @import("vim/textobjects.zig");
const surround = @import("vim/surround.zig");
const pending = @import("vim/pending.zig");
const search = @import("vim/search.zig");
const command_line = @import("vim/command_line.zig");
const defaults = @import("defaults.zig");
const tab_width = defaults.tab_width;
const language = @import("syntax/language.zig");
const config = @import("config/config.zig");
const syntax = @import("syntax/syntax.zig");
const Syntax = syntax.Syntax;
const loop = @import("loop.zig");
const Picker = @import("picker/picker.zig").Picker;
const lsp_client = @import("lsp/client.zig");
const Client = lsp_client.Client;
const Diagnostics = @import("lsp/diagnostics.zig").Diagnostics;
const completion = @import("lsp/completion.zig");

/// What `run` and `repeat`, which call each other, can fail with: typing
/// updates the syntax tree for auto-pairs.
const Error = Allocator.Error || error{ParseFailed};

pub const Mode = enum { normal, insert, replace, visual, command, search };

/// A `/` or `?` prompt, and the operator waiting for its pattern.
const Prompt = struct {
    op: ?motions.Op,
    args: motions.Args,
    backward: bool,
    /// The prompt was opened from visual mode, which it returns to.
    visual: bool,
};

/// The size of the last visual selection an operator used, so `.` can act
/// on the same amount of text from the cursor.
const VisualSize = struct {
    kind: pending.VisualKind,
    lines: usize,
    /// Bytes on the last line; for a one-line selection, from its start.
    /// For a block, its width in columns, `maxInt` after `$`.
    last_cols: usize,
};

/// A visual block: lines `first..last` and display columns `left..right`,
/// `right` exclusive and `maxInt` after `$`.
pub const Block = struct { first: usize, last: usize, left: usize, right: usize };

/// An insert started by visual-block `I A c`: on leaving it, the text typed
/// on line `first` is inserted at column `col` of the lines after it up to
/// `last`. Lines shorter than `col` are padded with spaces when `pad` is
/// set and skipped otherwise.
const BlockInsert = struct { first: usize, last: usize, col: usize, pad: bool };

/// A request to a language server whose answer the editor waits for.
const Request = struct {
    server: u64,
    id: i64,
    kind: Kind,

    const Kind = enum { definition, hover };
};

pub const Editor = struct {
    gpa: Allocator,
    io: Io,
    buf: Buffer,
    config: *const config.Config = &config.default,
    langs: language.Languages = .{},
    /// The buffer's language, as an index into `langs.infos`, whether or
    /// not its grammar is installed.
    lang: ?usize = null,
    /// The buffer's syntax tree; null when its language is unknown or not installed.
    syntax: ?Syntax = null,
    /// Where workers post their results; null in tests, which then parse on
    /// the main thread.
    queue: ?*loop.Queue = null,
    /// The buffer's language while it loads on a worker.
    waiting_lang: ?usize = null,
    cursor: motions.Cursor = .{ .pos = 0, .want = 0 },
    mode: Mode = .normal,
    pending: pending.Pending = .{},
    cmdline: std.ArrayList(u8) = .empty,
    message: std.ArrayList(u8) = .empty,
    message_is_error: bool = false,
    /// First visible line and display column.
    top: usize = 0,
    left: usize = 0,
    /// Rows of text on screen, set when drawing.
    view_height: usize = 1,
    quit: bool = false,

    /// The unnamed register.
    register: std.ArrayList(u8) = .empty,
    register_linewise: bool = false,

    /// The last search pattern; empty when there is none.
    search_pattern: std.ArrayList(u8) = .empty,
    search_whole_word: bool = false,
    search_backward: bool = false,
    /// `:noh` hides match highlighting until the next search.
    search_hidden: bool = false,
    prompt: ?Prompt = null,
    /// Matches counted by the last search command, while the text is the
    /// same as it was then (`id` is the buffer state).
    search_count: ?struct { count: search.Count, id: u64 } = null,
    /// Every match of the search pattern, kept until the pattern or the text
    /// changes so that `n` does not rescan the buffer.
    matches: std.ArrayList(usize) = .empty,
    matches_id: ?u64 = null,

    /// The last `f F t T`, for `;` and `,`.
    last_find: ?struct { kind: motions.FindKind, ch: u21 } = null,
    /// Lines `<C-d>` and `<C-u>` scroll; set by their count.
    scroll_lines: ?usize = null,

    /// Where visual mode started; the cursor is the other end.
    visual_anchor: usize = 0,
    visual_kind: pending.VisualKind = .char,
    visual_size: VisualSize = .{ .kind = .char, .lines = 1, .last_cols = 1 },
    /// The last visual selection, for `gv`. Edits since do not move it.
    last_visual: ?struct { anchor: usize, cursor: motions.Cursor, kind: pending.VisualKind } = null,
    block_insert: ?BlockInsert = null,

    /// Where the current insert or replace session started, for <C-w> and <C-u>.
    insert_start: usize = 0,
    /// Where the indent added to a new line ends, until something else is
    /// typed; vim removes it if the line stays blank.
    auto_indent: ?usize = null,
    /// What replace mode overwrote, so Backspace can put it back: for each
    /// typed character, how many bytes it inserted and the bytes it replaced.
    replaced: std.ArrayList(struct { inserted: usize, original: usize }) = .empty,
    replaced_bytes: std.ArrayList(u8) = .empty,

    /// The last change and the keys typed in the insert session it started,
    /// replayed by `.`.
    last_change: ?pending.Command = null,
    change_keys: std.ArrayList(input.Key) = .empty,
    replaying: bool = false,
    /// Text pasted during the last change's insert session; `.paste` keys in
    /// `change_keys` take their bytes from it in order.
    change_paste: std.ArrayList(u8) = .empty,
    paste_replayed: usize = 0,

    /// Text for the system clipboard, sent by the loop (OSC 52).
    clipboard: std.ArrayList(u8) = .empty,

    /// The open file picker.
    picker: ?Picker = null,
    /// The last picker's session, so results meant for a closed one are dropped.
    picker_session: u64 = 0,
    /// `<Space>|` shows the ruler.
    ruler: bool = false,
    /// Running language servers, at most one per language, kept until exit.
    clients: std.ArrayList(Client) = .empty,
    /// Whether opening a file starts its language server. Set by main;
    /// tests leave it off so that they never run one.
    lsp: bool = false,
    /// The language server that has the buffer open, the URI it knows it by,
    /// and the version of the last change sent.
    doc_server: ?u64 = null,
    doc_uri: ?[]u8 = null,
    doc_version: i64 = 0,
    /// The open document's diagnostics from that server.
    diagnostics: Diagnostics = .{},
    /// The newest diagnostics sent during insert or replace mode, shown on
    /// leaving it so that they don't flash while a word is half typed.
    held: ?Diagnostics = null,
    /// The newest `gd` or `K` request; answers to older ones are dropped.
    request: ?Request = null,
    /// The text `K` shows, until the next key.
    hover: ?[]u8 = null,
    /// The completion menu, while one is open in insert mode.
    menu: ?completion.Menu = null,
    /// The newest completion request, and where the word it completes starts.
    completion_request: ?struct { server: u64, id: i64, start: usize } = null,
    /// The signature of the call being typed, until `)` or leaving insert.
    signature: ?lsp_client.Signature = null,
    signature_request: ?struct { server: u64, id: i64 } = null,

    /// Takes ownership of `langs`; `cfg` must outlive the editor.
    pub fn init(gpa: Allocator, io: Io, path: ?[]const u8, cfg: *const config.Config, langs: language.Languages, queue: ?*loop.Queue) !Editor {
        var ls = langs;
        const opened = if (path) |p| Buffer.open(gpa, io, p) else Buffer.initBytes(gpa, "");
        const buf = opened catch |err| {
            ls.deinit(gpa);
            return err;
        };
        ls.queue = queue;
        ls.theme = &cfg.theme;
        // From here `ed` owns `ls`.
        var ed: Editor = .{ .gpa = gpa, .io = io, .buf = buf, .config = cfg, .langs = ls, .queue = queue };
        errdefer ed.deinit();
        try ed.loadSyntax();
        return ed;
    }

    pub fn deinit(ed: *Editor) void {
        if (ed.picker) |*p| p.close();
        if (ed.syntax) |*s| s.deinit();
        for (ed.clients.items) |*c| c.stop();
        ed.clients.deinit(ed.gpa);
        if (ed.doc_uri) |u| ed.gpa.free(u);
        ed.diagnostics.deinit(ed.gpa);
        if (ed.held) |*h| h.deinit(ed.gpa);
        if (ed.hover) |h| ed.gpa.free(h);
        if (ed.menu) |*m| m.deinit(ed.gpa);
        ed.closeSignature();
        ed.langs.deinit(ed.gpa);
        // Every worker has been joined; free what they posted that was not taken.
        if (ed.queue) |q| {
            for (q.items.items) |m| switch (m) {
                .parsed => |p| syntax.deleteTree(p.tree),
                // A failed load left nothing to free.
                .loaded => |l| if (l.result catch null) |lang| language.Languages.discard(ed.gpa, lang),
                .picked => |r| r.destroy(ed.gpa),
                .lsp => |l| l.msg.deinit(),
                .lsp_closed => {},
            };
            q.items.clearRetainingCapacity();
        }
        ed.buf.deinit(ed.io);
        ed.cmdline.deinit(ed.gpa);
        ed.message.deinit(ed.gpa);
        ed.register.deinit(ed.gpa);
        ed.search_pattern.deinit(ed.gpa);
        ed.change_keys.deinit(ed.gpa);
        ed.matches.deinit(ed.gpa);
        ed.replaced.deinit(ed.gpa);
        ed.replaced_bytes.deinit(ed.gpa);
        ed.change_paste.deinit(ed.gpa);
        ed.clipboard.deinit(ed.gpa);
    }

    pub fn handleKey(ed: *Editor, key: input.Key) !void {
        // The hover text closes on any key; Esc does nothing else.
        if (ed.hover) |h| {
            ed.gpa.free(h);
            ed.hover = null;
            if (key.code == .esc) return;
        }
        if (ed.picker != null) return ed.pickerKey(key);
        // Ctrl+Shift+C copies to the system clipboard, apart from the registers.
        const m = key.mods;
        if (key.code == .char and key.code.char == 'c' and m.ctrl and m.shift and !m.alt and !m.super and ed.mode != .command and ed.mode != .search) return ed.copy();
        switch (ed.mode) {
            .normal => if (ed.pending.feed(key, false)) |cmd| try ed.run(cmd),
            .visual => {
                if (key.code == .esc) {
                    ed.pending = .{};
                    ed.leaveVisual();
                } else if (ed.pending.feed(key, true)) |cmd| try ed.runVisual(cmd);
            },
            .insert => try ed.insertKey(key),
            .replace => try ed.replaceKey(key),
            .command, .search => try ed.promptKey(key),
        }
    }

    /// Ctrl+Shift+C: the visual selection, or else the cursor's line, goes
    /// to the system clipboard. The registers are not touched.
    fn copy(ed: *Editor) !void {
        const b = &ed.buf;
        ed.clipboard.clearRetainingCapacity();
        if (ed.mode == .visual) {
            var start: usize = undefined;
            if (ed.visual_kind == .block) {
                const blk = try ed.block();
                try ed.blockText(blk, &ed.clipboard);
                start = (try blockSpan(b, blk.first, blk)).start;
            } else {
                const reg = try ed.selection();
                try ed.clipboard.appendSlice(ed.gpa, try b.table.slice(ed.gpa, reg.start, reg.end, &b.scratch));
                if (reg.linewise) try ed.clipboard.append(ed.gpa, '\n');
                start = reg.start;
            }
            ed.leaveVisual();
            ed.cursor.pos = try motions.clampNormal(b, start);
            try ed.resetWant();
        } else {
            try ed.clipboard.appendSlice(ed.gpa, try b.line(b.lineOf(ed.cursor.pos)));
            try ed.clipboard.append(ed.gpa, '\n');
        }
    }

    /// Enter in the picker: browses the selected directory, or opens the
    /// selected file and closes the picker.
    fn pickerChoose(ed: *Editor) !void {
        const p = &ed.picker.?;
        const sel = p.selection() orelse return;
        if (std.mem.endsWith(u8, sel, "/")) return p.enter(sel);
        // The path points into results that closing frees.
        const path = try ed.gpa.dupe(u8, sel);
        defer ed.gpa.free(path);
        p.close();
        ed.picker = null;
        if (ed.buf.isModified()) return command_line.notSaved(ed);
        ed.open(path) catch |err| return ed.setMessage(true, "\"{s}\" {s}", .{ path, @errorName(err) });
        try ed.setMessage(false, "\"{s}\" {d}L", .{ path, ed.buf.lineCount() });
    }

    /// A key while the file picker is open.
    fn pickerKey(ed: *Editor, key: input.Key) !void {
        const p = &ed.picker.?;
        const m = key.mods;
        switch (key.code) {
            .esc => {
                p.close();
                ed.picker = null;
            },
            .enter => try ed.pickerChoose(),
            .left => try p.up(),
            .up => p.move(-1),
            .down => p.move(1),
            .backspace => {
                const q = &p.query;
                if (q.items.len == 0) return;
                var i = q.items.len - 1;
                while (i > 0 and q.items[i] & 0xc0 == 0x80) i -= 1;
                q.shrinkRetainingCapacity(i);
                try p.queryChanged();
            },
            .char => |c| {
                if (m.alt or m.super) return;
                if (m.ctrl) {
                    if (c == 'n' or c == 'j') p.move(1);
                    if (c == 'p' or c == 'k') p.move(-1);
                    return;
                }
                // While browsing, Space is Enter; in a query it separates terms.
                if (c == ' ' and p.query.items.len == 0) return ed.pickerChoose();
                var utf8: [4]u8 = undefined;
                try p.query.appendSlice(ed.gpa, utf8[0 .. std.unicode.utf8Encode(c, &utf8) catch unreachable]);
                try p.queryChanged();
            },
            else => {},
        }
    }

    /// A bracketed paste (the terminal's Ctrl+Shift+V), inserted as is:
    /// at the cursor in insert, replace and normal mode, over the selection
    /// in visual mode, and its first line into a `:` or `/` prompt or the
    /// picker's query.
    pub fn paste(ed: *Editor, raw: []const u8) !void {
        const b = &ed.buf;
        // Terminals send line breaks as \r.
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(ed.gpa);
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] == '\r') {
                if (i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
                try text.append(ed.gpa, '\n');
            } else try text.append(ed.gpa, raw[i]);
        }
        if (text.items.len == 0) return;
        if (ed.picker) |*p| {
            try p.query.appendSlice(ed.gpa, text.items[0 .. std.mem.indexOfScalar(u8, text.items, '\n') orelse text.items.len]);
            return p.queryChanged();
        }
        switch (ed.mode) {
            .insert, .replace => {
                if (!ed.replaying) {
                    try ed.change_keys.append(ed.gpa, .{ .code = .{ .paste = @intCast(text.items.len) } });
                    try ed.change_paste.appendSlice(ed.gpa, text.items);
                }
                try ed.insertText(text.items);
            },
            .normal, .visual => {
                var at = ed.cursor.pos;
                b.startStep(ed.cursor.pos);
                if (ed.mode == .visual) {
                    if (ed.visual_kind == .block) {
                        at = try ed.deleteBlock(try ed.block());
                    } else {
                        const reg = try ed.selection();
                        try b.delete(reg.start, reg.end);
                        at = reg.start;
                    }
                    ed.leaveVisual();
                }
                try b.insert(at, text.items);
                ed.cursor.pos = try motions.clampNormal(b, at + text.items.len - 1);
                try ed.resetWant();
            },
            .command, .search => {
                const line = text.items[0 .. std.mem.indexOfScalar(u8, text.items, '\n') orelse text.items.len];
                try ed.cmdline.appendSlice(ed.gpa, line);
            },
        }
    }

    pub fn setMessage(ed: *Editor, is_error: bool, comptime fmt: []const u8, args: anytype) !void {
        ed.message.clearRetainingCapacity();
        try ed.message.print(ed.gpa, fmt, args);
        ed.message_is_error = is_error;
    }

    /// Replaces the buffer with `path`.
    pub fn open(ed: *Editor, path: []const u8) !void {
        var buf = try Buffer.open(ed.gpa, ed.io, path);
        errdefer buf.deinit(ed.io);
        try ed.closeDocument();
        if (ed.syntax) |*s| s.deinit();
        ed.syntax = null;
        ed.waiting_lang = null;
        ed.lang = null;
        ed.buf.deinit(ed.io);
        ed.buf = buf;
        // Match positions and counts belong to the old buffer.
        ed.matches_id = null;
        ed.search_count = null;
        ed.cursor = .{ .pos = 0, .want = 0 };
        ed.top = 0;
        ed.left = 0;
        try ed.loadSyntax();
    }

    /// For `:e` with no file name: re-reads languages.toml and unloads every
    /// grammar, query and language server, so that reopening the file loads
    /// them again. A languages.toml that fails to read is reported, and
    /// false returned with nothing changed.
    pub fn reloadLanguages(ed: *Editor) !bool {
        var diag: language.Diagnostic = .{};
        var ls = language.Languages.init(ed.gpa, ed.io, ed.langs.runtime, ed.config.dir, &diag) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                try ed.setMessage(true, "{s}:{d}: {s}", .{ diag.path(), diag.line, @errorName(err) });
                return false;
            },
        };
        ls.queue = ed.queue;
        ls.theme = ed.langs.theme;
        try ed.closeDocument();
        for (ed.clients.items) |*c| c.stop();
        ed.clients.clearRetainingCapacity();
        if (ed.syntax) |*s| s.deinit();
        ed.syntax = null;
        ed.waiting_lang = null;
        ed.lang = null;
        // Trees of finished parses point into the old grammars, so they go
        // before the grammars are unloaded. Load results arrive until the
        // old languages' deinit has joined their jobs.
        ed.dropQueued(.parsed);
        ed.langs.deinit(ed.gpa);
        ed.dropQueued(.loaded);
        ed.langs = ls;
        return true;
    }

    /// Frees and removes the queued messages of one kind.
    fn dropQueued(ed: *Editor, kind: std.meta.Tag(loop.Message)) void {
        const q = ed.queue orelse return;
        q.mutex.lockUncancelable(q.io);
        defer q.mutex.unlock(q.io);
        var i: usize = 0;
        while (i < q.items.items.len) {
            const m = q.items.items[i];
            if (m != kind) {
                i += 1;
                continue;
            }
            switch (m) {
                .parsed => |p| syntax.deleteTree(p.tree),
                .loaded => |l| if (l.result catch null) |lang| language.Languages.discard(ed.gpa, lang),
                else => unreachable,
            }
            _ = q.items.orderedRemove(i);
        }
    }

    /// Reports a query that failed to compile, with the text where it fails.
    fn queryFailed(ed: *Editor, lang: []const u8, err: anyerror, failure: language.QueryFailure) !void {
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(ed.gpa);
        _ = try language.Languages.readQuery(ed.langs.runtime, ed.gpa, ed.io, lang, @tagName(failure.kind), &source);
        const rest = source.items[@min(failure.offset, source.items.len)..];
        const line = rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
        try ed.setMessage(true, "{s} {s}.scm: {s} at \"{s}\"", .{ lang, @tagName(failure.kind), @errorName(err), line });
    }

    /// Parses the buffer if its file type has a grammar. A grammar or query
    /// that fails to load is reported, and the text is shown unhighlighted.
    fn loadSyntax(ed: *Editor) !void {
        const index = ed.langs.forPath(ed.buf.path orelse return) orelse return;
        ed.lang = index;
        try ed.startClient(index);
        try ed.openDocument();
        switch (try ed.langs.get(ed.gpa, ed.io, index)) {
            .ready => |l| ed.syntax = try Syntax.init(ed.gpa, l, &ed.buf, ed.queue),
            .loading => ed.waiting_lang = index,
            .missing => try ed.setMessage(true, "no grammar for {s}", .{ed.langs.infos[index].name}),
        }
    }

    /// One level of indent for the buffer's language, from languages.toml;
    /// a tab without one.
    fn indentUnit(ed: *const Editor) operators.Indent {
        const i = ed.langs.infos[ed.lang orelse return .{}].indent;
        return .{ .tab_width = i.tab_width, .unit = i.unit };
    }

    /// Brings the syntax tree up to date with the buffer's edits.
    pub fn updateSyntax(ed: *Editor) !void {
        try ed.sendChanges();
        for (ed.buf.edits.items) |e| {
            ed.diagnostics.edited(e);
            if (ed.held) |*h| h.edited(e);
        }
        if (ed.syntax) |*s| return s.update(&ed.buf);
        ed.buf.edits.clearRetainingCapacity();
    }

    pub fn handleMessage(ed: *Editor, msg: loop.Message) !void {
        switch (msg) {
            .parsed => |p| {
                const taken = if (ed.syntax) |*s| try s.receive(p.id, p.tree) else false;
                // The parse was for a buffer that has since been closed.
                if (!taken) syntax.deleteTree(p.tree);
            },
            .loaded => |l| {
                const name = ed.langs.infos[l.index].name;
                const lang = ed.langs.finish(l.index, l.result) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    error.QuerySyntax, error.QueryNodeType, error.QueryField, error.QueryCapture, error.QueryStructure, error.QueryLanguage => return ed.queryFailed(name, err, l.failure),
                    else => return ed.setMessage(true, "{s}: {s}", .{ name, @errorName(err) }),
                };
                if (ed.waiting_lang == l.index) {
                    ed.waiting_lang = null;
                    const lg = lang orelse return ed.setMessage(true, "no grammar for {s}", .{name});
                    // The tree starts from the text as it is now.
                    ed.buf.edits.clearRetainingCapacity();
                    ed.syntax = try Syntax.init(ed.gpa, lg, &ed.buf, ed.queue);
                } else if (ed.syntax) |*s| {
                    // An injected language: draw it.
                    s.styles_range = null;
                }
            },
            .picked => |r| {
                if (ed.picker) |*p| if (p.session == r.session) return p.receive(r);
                r.destroy(ed.gpa);
            },
            .lsp => |l| {
                defer l.msg.deinit();
                // A server that was stopped may have left messages behind.
                const i = ed.clientFor(l.server) orelse return;
                const c = &ed.clients.items[i];
                const event = c.handle(l.msg.value) catch |err| return ed.lspFailed(c, err);
                switch (event) {
                    .none => {},
                    .ready => try ed.openDocument(),
                    .diagnostics => |params| {
                        if (ed.doc_server != c.server.id) return;
                        const uri = lsp_client.field(params, "uri") orelse return ed.lspFailed(c, error.BadMessage);
                        if (uri != .string or !std.mem.eql(u8, uri.string, ed.doc_uri.?)) return;
                        const into = if (ed.mode == .insert or ed.mode == .replace) blk: {
                            if (ed.held == null) ed.held = .{};
                            break :blk &ed.held.?;
                        } else &ed.diagnostics;
                        into.set(ed.gpa, &ed.buf, c.encoding, params) catch |err| return ed.lspFailed(c, err);
                    },
                    .failed => |text| {
                        try ed.setMessage(true, "{s}: {s}", .{ c.name, text });
                        ed.removeClient(i);
                    },
                    .response => |r| {
                        if (ed.signature_request) |sr| if (sr.server == c.server.id and sr.id == r.id) {
                            ed.signature_request = null;
                            if (r.err) |text| return ed.setMessage(true, "{s}: {s}", .{ c.name, text });
                            if (ed.mode != .insert) return;
                            const sig = lsp_client.signature(ed.gpa, r.result, c.encoding) catch |err| return ed.lspFailed(c, err);
                            ed.closeSignature();
                            ed.signature = sig;
                            return;
                        };
                        if (ed.completion_request) |cr| if (cr.server == c.server.id and cr.id == r.id) {
                            ed.completion_request = null;
                            if (r.err) |text| return ed.setMessage(true, "{s}: {s}", .{ c.name, text });
                            return ed.openMenu(c, r.result, cr.start);
                        };
                        const req = ed.request orelse return;
                        if (req.server != c.server.id or req.id != r.id) return;
                        ed.request = null;
                        if (r.err) |text| return ed.setMessage(true, "{s}: {s}", .{ c.name, text });
                        switch (req.kind) {
                            .definition => {
                                const loc = lsp_client.location(r.result) catch |err| return ed.lspFailed(c, err);
                                try ed.gotoLocation(loc orelse return ed.setMessage(true, "no definition found", .{}), c.encoding);
                            },
                            .hover => {
                                ed.hover = lsp_client.hoverText(ed.gpa, r.result) catch |err| return ed.lspFailed(c, err);
                                if (ed.hover == null) try ed.setMessage(true, "no hover information", .{});
                            },
                        }
                    },
                }
            },
            .lsp_closed => |l| {
                const i = ed.clientFor(l.server) orelse return;
                const name = ed.clients.items[i].name;
                ed.removeClient(i);
                if (l.err) |err| return ed.setMessage(true, "{s}: {s}", .{ name, @errorName(err) });
                try ed.setMessage(true, "{s} exited", .{name});
            },
        }
    }

    fn clientFor(ed: *const Editor, server: u64) ?usize {
        for (ed.clients.items, 0..) |c, i| if (c.server.id == server) return i;
        return null;
    }

    /// Sends a `gd` or `K` request for the symbol at the cursor, with the
    /// changes made since the last frame ahead of it.
    fn ask(ed: *Editor, kind: Request.Kind) Allocator.Error!void {
        try ed.sendChanges();
        const c = ed.docClient() orelse return ed.setMessage(true, "no language server", .{});
        const pos = ed.buf.syncPoint(ed.cursor.pos, c.encoding);
        const sent = switch (kind) {
            .definition => c.definition(ed.doc_uri.?, pos),
            .hover => c.hover(ed.doc_uri.?, pos),
        };
        const id = sent catch |err| return ed.lspFailed(c, err);
        ed.request = .{ .server = c.server.id, .id = id, .kind = kind };
    }

    /// `]d` `[d`: moves to the start of the `count`th diagnostic after or
    /// before the cursor, or the farthest there is, recording a jump.
    fn jumpDiagnostic(ed: *Editor, next: bool, count: u32) Error!void {
        const items = ed.diagnostics.items.items;
        const pos = ed.cursor.pos;
        var target: ?usize = null;
        var left = count;
        var i: usize = 0;
        while (i < items.len and left > 0) : (i += 1) {
            const d = items[if (next) i else items.len - 1 - i];
            const ahead = if (next) d.start > pos else d.start < pos;
            // Diagnostics that start at the same place are one stop.
            if (!ahead or (target != null and d.start == target.?)) continue;
            target = d.start;
            left -= 1;
        }
        const t = target orelse return ed.setMessage(true, "no more diagnostics", .{});
        try ed.buf.marks.pushJump(ed.gpa, &ed.buf.lines, pos);
        ed.cursor.pos = try motions.clampNormal(&ed.buf, t);
        try ed.resetWant();
    }

    /// Moves the cursor to `pos` (in `enc`) in the file at `uri`, opening
    /// it in place of the current one if it is another.
    fn gotoLocation(ed: *Editor, loc: lsp_client.Location, enc: @import("buffer/buffer.zig").Encoding) !void {
        if (!std.mem.eql(u8, loc.uri, ed.doc_uri.?)) {
            if (ed.buf.isModified()) return command_line.notSaved(ed);
            const abs = lsp_client.uriPath(ed.gpa, loc.uri) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return ed.setMessage(true, "can't open {s}", .{loc.uri}),
            };
            defer ed.gpa.free(abs);
            // Paths below the directory sif was started from are shown
            // relative to it.
            var rel: std.ArrayList(u8) = .empty;
            defer rel.deinit(ed.gpa);
            var cwd: [Io.Dir.max_path_bytes]u8 = undefined;
            const n = try Io.Dir.cwd().realPath(ed.io, &cwd);
            try std.fs.path.relativeAppendPosix(ed.gpa, &rel, cwd[0..n], ".", abs);
            const path = if (std.mem.startsWith(u8, rel.items, "../")) abs else rel.items;
            ed.open(path) catch |err| return ed.setMessage(true, "\"{s}\" {s}", .{ path, @errorName(err) });
        } else {
            try ed.buf.marks.pushJump(ed.gpa, &ed.buf.lines, ed.cursor.pos);
        }
        ed.cursor.pos = try motions.clampNormal(&ed.buf, try ed.buf.syncOffset(loc.pos, enc));
        try ed.resetWant();
    }

    fn removeClient(ed: *Editor, i: usize) void {
        var c = ed.clients.orderedRemove(i);
        if (ed.doc_server == c.server.id) ed.forgetDocument();
        c.stop();
    }

    /// Reports a failed exchange with a language server. Running out of
    /// memory is the editor's problem, not the server's.
    fn lspFailed(ed: *Editor, c: *const Client, err: anyerror) Allocator.Error!void {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try ed.setMessage(true, "{s}: {s}", .{ c.name, @errorName(err) });
    }

    /// The client that has the buffer open.
    fn docClient(ed: *Editor) ?*Client {
        const i = ed.clientFor(ed.doc_server orelse return null) orelse return null;
        return &ed.clients.items[i];
    }

    /// The whole text as a language server sees it, final newline included.
    fn documentText(ed: *Editor) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(ed.gpa);
        errdefer out.deinit();
        // An allocating writer fails only when it runs out of memory.
        ed.buf.table.write(&out.writer) catch return error.OutOfMemory;
        if (ed.buf.eol) out.writer.writeByte('\n') catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    /// Opens the buffer in its language's server, once that server is
    /// ready. From then on the buffer records its changes for it.
    fn openDocument(ed: *Editor) !void {
        if (ed.doc_server != null) return;
        const lang = ed.lang orelse return;
        const path = ed.buf.path orelse return;
        const c = for (ed.clients.items) |*c| {
            if (c.lang == lang and c.state == .ready) break c;
        } else return;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const cwd = buf[0..try Io.Dir.cwd().realPath(ed.io, &buf)];
        const abs = try std.fs.path.resolveAlloc(ed.gpa, &.{ cwd, path });
        defer ed.gpa.free(abs);
        const uri = try lsp_client.fileUri(ed.gpa, abs);
        errdefer ed.gpa.free(uri);
        const text = try ed.documentText();
        defer ed.gpa.free(text);
        c.didOpen(uri, ed.langs.infos[lang].language_id, text) catch |err| return ed.lspFailed(c, err);
        ed.doc_server = c.server.id;
        ed.doc_uri = uri;
        ed.doc_version = 0;
        ed.buf.sync = c.encoding;
    }

    /// Sends the buffer's changes since the last call to its server.
    fn sendChanges(ed: *Editor) !void {
        if (ed.buf.changes.items.len == 0) return;
        defer ed.buf.clearChanges();
        const c = ed.docClient() orelse return;
        ed.doc_version += 1;
        const text = if (c.sync == .full) try ed.documentText() else "";
        defer if (c.sync == .full) ed.gpa.free(text);
        c.didChange(ed.doc_uri.?, ed.doc_version, ed.buf.changes.items, text) catch |err| return ed.lspFailed(c, err);
    }

    /// Tells the buffer's server that the file was written.
    pub fn documentSaved(ed: *Editor) !void {
        try ed.sendChanges();
        const c = ed.docClient() orelse return;
        c.didSave(ed.doc_uri.?) catch |err| return ed.lspFailed(c, err);
    }

    /// Closes the buffer in its server, before another file replaces it.
    fn closeDocument(ed: *Editor) !void {
        if (ed.docClient()) |c| c.didClose(ed.doc_uri.?) catch |err| try ed.lspFailed(c, err);
        ed.forgetDocument();
    }

    fn forgetDocument(ed: *Editor) void {
        if (ed.doc_uri) |u| ed.gpa.free(u);
        ed.doc_uri = null;
        ed.doc_server = null;
        ed.buf.sync = null;
        ed.buf.clearChanges();
        ed.diagnostics.clear(ed.gpa);
        if (ed.held) |*h| h.deinit(ed.gpa);
        ed.held = null;
    }

    /// Starts the first of the language's servers that is installed, unless
    /// one is running already or `lsp` is off.
    pub fn startClient(ed: *Editor, lang: usize) !void {
        if (!ed.lsp) return;
        const q = ed.queue.?;
        for (ed.clients.items) |c| if (c.lang == lang) return;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const root = buf[0..try Io.Dir.cwd().realPath(ed.io, &buf)];
        for (ed.langs.infos[lang].servers) |s| {
            const c = Client.start(ed.gpa, ed.io, q, lang, s, root) catch |err| switch (err) {
                error.FileNotFound => continue,
                error.OutOfMemory => return err,
                else => return ed.setMessage(true, "{s}: {s}", .{ s.name, @errorName(err) }),
            };
            try ed.clients.append(ed.gpa, c);
            return;
        }
    }

    /// Moves to the first non-blank of line `n` (`:{n}`), recording a jump.
    pub fn gotoLine(ed: *Editor, n: usize) !void {
        try ed.buf.marks.pushJump(ed.gpa, &ed.buf.lines, ed.cursor.pos);
        ed.cursor.pos = try motions.firstNonBlankOf(&ed.buf, @min(n, ed.buf.lineCount() - 1));
        try ed.resetWant();
    }

    /// The pattern to highlight and search for, if there is one.
    pub fn searchPattern(ed: *const Editor) ?search.Pattern {
        if (ed.search_pattern.items.len == 0) return null;
        return .{ .text = ed.search_pattern.items, .whole_word = ed.search_whole_word };
    }

    /// The pattern whose matches are highlighted, if any.
    pub fn highlightPattern(ed: *const Editor) ?search.Pattern {
        return if (ed.search_hidden) null else ed.searchPattern();
    }

    /// The match count for the statusline, if it still describes the text.
    pub fn searchCount(ed: *const Editor) ?search.Count {
        const c = ed.search_count orelse return null;
        if (ed.search_hidden or c.id != ed.buf.id) return null;
        return c.count;
    }

    pub fn setSearchPattern(ed: *Editor, text: []const u8, whole_word: bool) !void {
        ed.search_pattern.clearRetainingCapacity();
        try ed.search_pattern.appendSlice(ed.gpa, text);
        ed.search_whole_word = whole_word;
        ed.search_hidden = false;
        ed.matches_id = null;
    }

    /// The bytes visual mode has selected; a block's whole lines.
    pub fn selection(ed: *Editor) !operators.Region {
        const b = &ed.buf;
        const lo = @min(ed.visual_anchor, ed.cursor.pos);
        const hi = @max(ed.visual_anchor, ed.cursor.pos);
        if (ed.visual_kind != .char) {
            return .{ .start = b.lineStart(b.lineOf(lo)), .end = b.lineEnd(b.lineOf(hi)), .linewise = true };
        }
        const n = b.lineOf(hi);
        var end = hi;
        if (hi < b.lineEnd(n) and !(hi == ed.cursor.pos and ed.cursor.want == std.math.maxInt(usize))) {
            end += grapheme.next(try b.line(n), hi - b.lineStart(n));
        } else if (b.lineEnd(n) < b.len()) {
            // On an empty line, or after `$`: the line break is selected too.
            end = b.lineEnd(n) + 1;
        } else {
            end = b.lineEnd(n);
        }
        return .{ .start = lo, .end = end, .linewise = false };
    }

    /// The visual block between the anchor and the cursor.
    pub fn block(ed: *Editor) !Block {
        const b = &ed.buf;
        const a = try cellAt(b, ed.visual_anchor);
        const c = try cellAt(b, ed.cursor.pos);
        const a_line = b.lineOf(ed.visual_anchor);
        const c_line = b.lineOf(ed.cursor.pos);
        return .{
            .first = @min(a_line, c_line),
            .last = @max(a_line, c_line),
            .left = @min(a[0], c[0]),
            .right = if (ed.cursor.want == std.math.maxInt(usize)) std.math.maxInt(usize) else @max(a[0] + a[1], c[0] + c[1]),
        };
    }

    /// The display column and width of the cell at `pos`; 1 wide at a line end.
    fn cellAt(b: *Buffer, pos: usize) ![2]usize {
        const n = b.lineOf(pos);
        const text = try b.line(n);
        const i = pos - b.lineStart(n);
        const col = grapheme.columnOf(text, i, tab_width);
        if (i == text.len) return .{ col, 1 };
        return .{ col, grapheme.width(text[i..][0..grapheme.next(text, i)], col, tab_width) };
    }

    /// The bytes of line `n` inside `blk`: the clusters that start in its columns.
    fn blockSpan(b: *Buffer, n: usize, blk: Block) !operators.Region {
        const text = try b.line(n);
        const start = b.lineStart(n);
        const end = if (blk.right == std.math.maxInt(usize)) text.len else byteFromColumn(text, blk.right);
        return .{ .start = start + @min(byteFromColumn(text, blk.left), end), .end = start + end, .linewise = false };
    }

    /// The first cluster that starts at or after column `col`.
    fn byteFromColumn(text: []const u8, col: usize) usize {
        const i = grapheme.byteAtColumn(text, col, tab_width);
        if (i < text.len and grapheme.columnOf(text, i, tab_width) < col) return i + grapheme.next(text, i);
        return i;
    }

    /// Appends each line of `blk`, joined by line breaks.
    fn blockText(ed: *Editor, blk: Block, out: *std.ArrayList(u8)) !void {
        const b = &ed.buf;
        for (blk.first..blk.last + 1) |n| {
            if (n > blk.first) try out.append(ed.gpa, '\n');
            const r = try blockSpan(b, n, blk);
            try out.appendSlice(ed.gpa, try b.table.slice(ed.gpa, r.start, r.end, &b.scratch));
        }
    }

    /// Deletes `blk`. Returns where its first line's part was.
    fn deleteBlock(ed: *Editor, blk: Block) !usize {
        const b = &ed.buf;
        var n = blk.last + 1;
        while (n > blk.first) {
            n -= 1;
            const r = try blockSpan(b, n, blk);
            try b.delete(r.start, r.end);
        }
        return (try blockSpan(b, blk.first, blk)).start;
    }

    /// Ends visual mode, keeping the selection for `gv`.
    fn leaveVisual(ed: *Editor) void {
        ed.last_visual = .{ .anchor = ed.visual_anchor, .cursor = ed.cursor, .kind = ed.visual_kind };
        ed.mode = .normal;
    }

    fn run(ed: *Editor, cmd: pending.Command) Error!void {
        switch (cmd) {
            .target => |t| try ed.runTarget(t.op, t.target, t.args),
            .insert => |kind| {
                ed.buf.startStep(ed.cursor.pos);
                ed.record(cmd);
                try ed.startInsert(kind);
            },
            .put => |p| {
                ed.buf.startStep(ed.cursor.pos);
                ed.record(cmd);
                try ed.put(p.before, p.count);
            },
            .undo => |n| try ed.undo(n, false),
            .redo => |n| try ed.undo(n, true),
            .repeat => |count| try ed.repeat(count),
            .command_line => ed.openCommandLine(),
            .replace_char => |r| {
                ed.buf.startStep(ed.cursor.pos);
                const pos = try operators.replaceChars(&ed.buf, ed.cursor.pos, r.count, r.ch) orelse return;
                ed.record(cmd);
                ed.cursor.pos = pos;
                try ed.resetWant();
            },
            .replace_mode => {
                ed.buf.startStep(ed.cursor.pos);
                ed.record(cmd);
                ed.replaced.clearRetainingCapacity();
                ed.replaced_bytes.clearRetainingCapacity();
                ed.insert_start = ed.cursor.pos;
                ed.message.clearRetainingCapacity();
                ed.mode = .replace;
            },
            .join => |j| {
                ed.buf.startStep(ed.cursor.pos);
                const pos = try operators.join(&ed.buf, ed.buf.lineOf(ed.cursor.pos), j.count, j.spaces) orelse return;
                ed.record(cmd);
                ed.cursor.pos = try motions.clampNormal(&ed.buf, pos);
                try ed.resetWant();
            },
            .toggle_char => |count| {
                const b = &ed.buf;
                const n = b.lineOf(ed.cursor.pos);
                const start = b.lineStart(n);
                const text = try b.line(n);
                var end = ed.cursor.pos - start;
                if (end == text.len) return;
                for (0..count) |_| {
                    if (end == text.len) break;
                    end += grapheme.next(text, end);
                }
                b.startStep(ed.cursor.pos);
                ed.record(cmd);
                const new_end = try operators.changeCase(b, .{ .start = ed.cursor.pos, .end = start + end, .linewise = false }, .toggle);
                // After the last character changed, but not past the line end.
                ed.cursor.pos = try motions.clampNormal(b, new_end);
                try ed.resetWant();
            },
            .scroll => |s| try ed.scroll(s.kind, s.count),
            .picker => {
                // Browsing starts in the file's directory if it is below
                // the one sif was started from.
                var start: std.ArrayList(u8) = .empty;
                defer start.deinit(ed.gpa);
                if (ed.buf.path) |path| {
                    var cwd: [std.Io.Dir.max_path_bytes]u8 = undefined;
                    const n = std.Io.Dir.cwd().realPath(ed.io, &cwd) catch |err| return ed.setMessage(true, "{s}", .{@errorName(err)});
                    try std.fs.path.relativeAppendPosix(ed.gpa, &start, cwd[0..n], ".", std.fs.path.dirname(path) orelse ".");
                    if (std.mem.eql(u8, start.items, "..") or std.mem.startsWith(u8, start.items, "../")) start.clearRetainingCapacity();
                }
                ed.picker_session += 1;
                ed.picker = Picker.open(ed.gpa, ed.io, ed.queue.?, ed.picker_session, ".", start.items) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return ed.setMessage(true, "{s}", .{@errorName(err)}),
                };
            },
            .ruler => ed.ruler = !ed.ruler,
            .definition => try ed.ask(.definition),
            .hover => try ed.ask(.hover),
            .diagnostic => |d| try ed.jumpDiagnostic(d.next, d.count),
            .set_mark => |name| ed.buf.marks.named[name - 'a'] = ed.cursor.pos,
            .jump => |j| {
                const pos = if (j.newer)
                    ed.buf.marks.newer(j.count)
                else
                    try ed.buf.marks.older(ed.gpa, &ed.buf.lines, ed.cursor.pos, j.count);
                ed.cursor.pos = try motions.clampNormal(&ed.buf, @min(pos orelse return, ed.buf.len()));
                try ed.resetWant();
            },
            .visual_mode => |kind| {
                ed.visual_anchor = ed.cursor.pos;
                ed.visual_kind = kind;
                ed.message.clearRetainingCapacity();
                ed.mode = .visual;
            },
            .reselect => {
                const v = ed.last_visual orelse return;
                const b = &ed.buf;
                ed.visual_anchor = @min(v.anchor, b.len());
                ed.cursor.pos = try motions.clampNormal(b, @min(v.cursor.pos, b.len()));
                try ed.resetWant();
                if (v.cursor.want == std.math.maxInt(usize)) ed.cursor.want = v.cursor.want;
                ed.visual_kind = v.kind;
                ed.message.clearRetainingCapacity();
                ed.mode = .visual;
            },
            .surround => |s| {
                const b = &ed.buf;
                const pair = (if (s.target == 't') try ed.tagPair(s.count) else try surround.find(b, ed.cursor.pos, s.target, s.count)) orelse return;
                b.startStep(ed.cursor.pos);
                ed.record(cmd);
                ed.cursor.pos = if (s.with) |w| try surround.change(b, pair, surround.marks(w).?) else try surround.delete(b, pair);
                try ed.resetWant();
            },
            .surround_add => |s| {
                const b = &ed.buf;
                const r = try ed.targetRange(s.target, s.args) orelse return;
                var reg = try operators.region(b, r);
                // `yss` and other linewise motions leave out the leading indent.
                if (reg.linewise) reg.start = try motions.firstNonBlankOf(b, b.lineOf(reg.start));
                // Trailing white space, as `w` and `W` take, stays outside.
                while (reg.end > reg.start and (b.table.byteAt(reg.end - 1) == ' ' or b.table.byteAt(reg.end - 1) == '\t')) reg.end -= 1;
                b.startStep(ed.cursor.pos);
                ed.record(cmd);
                ed.cursor.pos = try surround.add(b, reg.start, reg.end, surround.marks(s.ch).?);
                try ed.resetWant();
            },
            .visual, .swap_ends => unreachable,
        }
    }

    /// The tags of the `count`th tag block around the cursor, as a pair for
    /// `dst` and `cst`.
    fn tagPair(ed: *Editor, count: u32) !?surround.Pair {
        try ed.updateSyntax();
        const s = if (ed.syntax) |*s| s else return null;
        const outer = s.tagBlock(ed.cursor.pos, false, count) orelse return null;
        const inner = s.tagBlock(ed.cursor.pos, true, count).?;
        return .{ .open = .{ .start = outer[0], .end = inner[0] }, .close = .{ .start = inner[1], .end = outer[1] } };
    }

    fn openCommandLine(ed: *Editor) void {
        ed.cmdline.clearRetainingCapacity();
        ed.message.clearRetainingCapacity();
        ed.mode = .command;
    }

    fn runVisual(ed: *Editor, cmd: pending.Command) !void {
        switch (cmd) {
            .target => |t| {
                if (t.target == .object) {
                    const r = try ed.selectObject(t.target.object.kind, t.target.object.inner, t.args.count) orelse return;
                    if (r.kind == .linewise) ed.visual_kind = .line;
                    const reg = try operators.region(&ed.buf, r);
                    ed.visual_anchor = reg.start;
                    ed.cursor.pos = try lastChar(&ed.buf, reg);
                    try ed.resetWant();
                    return;
                }
                try ed.runTarget(null, t.target, t.args);
            },
            .visual => |v| {
                if (v.action == .block_insert and ed.visual_kind != .block) return;
                try ed.applyVisual(v.action, v.count, null);
            },
            .visual_mode => |kind| {
                if (kind == ed.visual_kind) ed.leaveVisual() else ed.visual_kind = kind;
            },
            .swap_ends => {
                std.mem.swap(usize, &ed.visual_anchor, &ed.cursor.pos);
                try ed.resetWant();
            },
            .scroll => |s| try ed.scroll(s.kind, s.count),
            .command_line => {
                ed.leaveVisual();
                ed.openCommandLine();
            },
            else => {},
        }
    }

    /// Start of the last character of `reg` (the cursor after selecting it).
    fn lastChar(b: *Buffer, reg: operators.Region) !usize {
        if (reg.end <= reg.start) return reg.start;
        const n = b.lineOf(reg.end - 1);
        const start = b.lineStart(n);
        if (reg.end - 1 == b.lineEnd(n)) return reg.end - 1;
        return start + grapheme.prev(try b.line(n), reg.end - start);
    }

    /// Applies an operator key to the visual selection, or with `size` (for
    /// `.`) to that much text from the cursor.
    fn applyVisual(ed: *Editor, action: pending.VisualAction, count: u32, size: ?VisualSize) !void {
        const b = &ed.buf;
        if (size) |s| {
            ed.visual_anchor = ed.cursor.pos;
            ed.visual_kind = s.kind;
            const n = @min(b.lineOf(ed.cursor.pos) + s.lines - 1, b.lineCount() - 1);
            if (s.kind == .block) {
                if (s.last_cols == std.math.maxInt(usize)) {
                    ed.cursor.pos = b.lineEnd(n);
                    ed.cursor.want = s.last_cols;
                } else {
                    const col = (try cellAt(b, ed.cursor.pos))[0];
                    ed.cursor.pos = b.lineStart(n) + grapheme.byteAtColumn(try b.line(n), col + s.last_cols - 1, tab_width);
                    try ed.resetWant();
                }
            } else {
                const base = if (s.lines == 1) ed.cursor.pos else b.lineStart(n);
                ed.cursor.pos = @min(base + s.last_cols -| 1, b.lineEnd(n));
            }
        }
        if (ed.visual_kind == .block) {
            switch (action) {
                // `D X C` run to the line ends; `Y` takes whole lines.
                .op => |o| switch (o.op) {
                    .delete, .change, .lower, .upper, .toggle_case => return ed.applyBlock(action, o.linewise),
                    .yank => if (!o.linewise) return ed.applyBlock(action, false),
                    .indent, .outdent, .reindent => {},
                },
                .replace, .block_insert => return ed.applyBlock(action, false),
                // The rest act on the block's whole lines.
                .join, .surround => {},
            }
        }
        var reg = try ed.selection();
        const lo = @min(ed.visual_anchor, ed.cursor.pos);
        ed.leaveVisual();

        const forced_lines = action == .op and action.op.linewise;
        if (forced_lines and !reg.linewise) {
            reg = .{ .start = b.lineStart(b.lineOf(reg.start)), .end = b.lineEnd(b.lineOf(reg.end -| 1)), .linewise = true };
        }
        const first = b.lineOf(reg.start);
        const last = b.lineOf(if (reg.end > reg.start) reg.end - 1 else reg.end);
        ed.visual_size = .{
            .kind = if (reg.linewise) .line else .char,
            .lines = last - first + 1,
            .last_cols = if (last == first) reg.end - reg.start else reg.end - b.lineStart(last),
        };
        const is_change = !(action == .op and action.op.op == .yank);
        if (is_change) {
            b.startStep(ed.cursor.pos);
            ed.record(.{ .visual = .{ .action = action, .count = count } });
        }
        switch (action) {
            .op => |o| try ed.applyOp(o.op, reg, lo, count),
            .join => |spaces| {
                const pos = try operators.join(b, first, @max(2, @as(u32, @intCast(last - first + 1))), spaces) orelse return;
                ed.cursor.pos = try motions.clampNormal(b, pos);
                try ed.resetWant();
            },
            .replace => |ch| {
                try operators.replaceRegion(b, reg, ch);
                ed.cursor.pos = try motions.clampNormal(b, reg.start);
                try ed.resetWant();
            },
            .surround => |ch| {
                const m = surround.marks(ch).?;
                ed.cursor.pos = if (reg.linewise) try surround.addLines(b, first, last, m, ed.indentUnit()) else try surround.add(b, reg.start, reg.end, m);
                try ed.resetWant();
            },
            .block_insert => unreachable,
        }
    }

    /// Applies a visual-block operator; `to_eol` runs the block to the line ends.
    /// A yank is plain text, the block's lines joined by line breaks.
    fn applyBlock(ed: *Editor, action: pending.VisualAction, to_eol: bool) !void {
        const b = &ed.buf;
        const max = std.math.maxInt(usize);
        var blk = try ed.block();
        if (to_eol) blk.right = max;
        ed.leaveVisual();
        ed.visual_size = .{ .kind = .block, .lines = blk.last - blk.first + 1, .last_cols = if (blk.right == max) max else blk.right - blk.left };
        if (!(action == .op and action.op.op == .yank)) {
            b.startStep(ed.cursor.pos);
            ed.record(.{ .visual = .{ .action = action, .count = 1 } });
        }
        switch (action) {
            .op => |o| switch (o.op) {
                .yank, .delete, .change => {
                    ed.register.clearRetainingCapacity();
                    try ed.blockText(blk, &ed.register);
                    ed.register_linewise = false;
                    if (o.op == .yank) {
                        ed.cursor.pos = (try blockSpan(b, blk.first, blk)).start;
                    } else {
                        const at = try ed.deleteBlock(blk);
                        if (o.op == .change) return ed.startBlockInsert(blk, at, blk.left, false);
                        ed.cursor.pos = at;
                    }
                },
                .lower, .upper, .toggle_case => {
                    const mode: case.Mode = switch (o.op) {
                        .lower => .lower,
                        .upper => .upper,
                        else => .toggle,
                    };
                    for (blk.first..blk.last + 1) |n| _ = try operators.changeCase(b, try blockSpan(b, n, blk), mode);
                    ed.cursor.pos = (try blockSpan(b, blk.first, blk)).start;
                },
                .indent, .outdent, .reindent => unreachable,
            },
            .replace => |ch| {
                for (blk.first..blk.last + 1) |n| try operators.replaceRegion(b, try blockSpan(b, n, blk), ch);
                ed.cursor.pos = (try blockSpan(b, blk.first, blk)).start;
            },
            .block_insert => |append| {
                if (!append) return ed.startBlockInsert(blk, (try blockSpan(b, blk.first, blk)).start, blk.left, false);
                if (blk.right == max) return ed.startBlockInsert(blk, b.lineEnd(blk.first), max, true);
                return ed.startBlockInsert(blk, try ed.padTo(blk.first, blk.right), blk.right, true);
            },
            .join, .surround => unreachable,
        }
        ed.cursor.pos = try motions.clampNormal(b, ed.cursor.pos);
        try ed.resetWant();
    }

    fn startBlockInsert(ed: *Editor, blk: Block, at: usize, col: usize, pad: bool) !void {
        ed.cursor.pos = at;
        ed.insert_start = at;
        ed.block_insert = .{ .first = blk.first, .last = blk.last, .col = col, .pad = pad };
        ed.message.clearRetainingCapacity();
        ed.mode = .insert;
        try ed.resetWant();
    }

    /// Where column `col` starts on line `n`, padding the line with spaces
    /// to reach it.
    fn padTo(ed: *Editor, n: usize, col: usize) !usize {
        const b = &ed.buf;
        const text = try b.line(n);
        const width = grapheme.columnOf(text, text.len, tab_width);
        if (width >= col) return b.lineStart(n) + byteFromColumn(text, col);
        const end = b.lineEnd(n);
        const spaces = try ed.gpa.alloc(u8, col - width);
        defer ed.gpa.free(spaces);
        @memset(spaces, ' ');
        try b.insert(end, spaces);
        return end + spaces.len;
    }

    /// Inserts the text typed on the first line of a block insert into the
    /// other lines. Nothing is copied if the insert left that line.
    fn finishBlockInsert(ed: *Editor, bi: BlockInsert) !void {
        const b = &ed.buf;
        const start = ed.insert_start;
        if (ed.cursor.pos <= start or b.lineOf(start) != bi.first or b.lineOf(ed.cursor.pos) != bi.first) return;
        const text = try ed.gpa.dupe(u8, try b.table.slice(ed.gpa, start, ed.cursor.pos, &b.scratch));
        defer ed.gpa.free(text);
        for (bi.first + 1..bi.last + 1) |n| {
            const at = if (bi.col == std.math.maxInt(usize))
                b.lineEnd(n)
            else if (bi.pad or grapheme.columnOf(try b.line(n), b.lineEnd(n) - b.lineStart(n), tab_width) >= bi.col)
                try ed.padTo(n, bi.col)
            else
                continue;
            try b.insert(at, text);
        }
    }

    fn record(ed: *Editor, cmd: pending.Command) void {
        if (ed.replaying) return;
        ed.last_change = cmd;
        ed.change_keys.clearRetainingCapacity();
        ed.change_paste.clearRetainingCapacity();
    }

    fn isJump(target: pending.Target) bool {
        return switch (target) {
            .motion => |e| e.jump,
            .search, .mark, .screen => true,
            else => false,
        };
    }

    fn runTarget(ed: *Editor, op: ?motions.Op, target: pending.Target, args: motions.Args) !void {
        if (target == .prompt) {
            ed.prompt = .{ .op = op, .args = args, .backward = target.prompt, .visual = ed.mode == .visual };
            ed.openCommandLine();
            ed.mode = .search;
            return;
        }
        const r = try ed.targetRange(target, args) orelse return;
        const o = op orelse {
            if (isJump(target)) try ed.buf.marks.pushJump(ed.gpa, &ed.buf.lines, ed.cursor.pos);
            ed.cursor.pos = try motions.clampNormal(&ed.buf, r.end);
            const want = if (target == .motion) target.motion.want else .reset;
            switch (want) {
                .reset => try ed.resetWant(),
                .keep => {},
                .eol => ed.cursor.want = std.math.maxInt(usize),
            }
            return;
        };
        const reg = try operators.region(&ed.buf, r);
        if (o != .yank) {
            ed.buf.startStep(ed.cursor.pos);
            ed.record(.{ .target = .{ .op = o, .target = target, .args = args } });
        }
        try ed.applyOp(o, reg, @min(r.start, r.end), 1);
    }

    /// Runs operator `op` on `reg`. `start` is where yank and case operators
    /// leave the cursor; `times` is how many levels `>` and `<` shift.
    fn applyOp(ed: *Editor, op: motions.Op, reg: operators.Region, start: usize, times: u32) !void {
        const b = &ed.buf;
        switch (op) {
            .yank => {
                try ed.yank(reg);
                ed.cursor.pos = try motions.clampNormal(b, start);
            },
            .delete => {
                try ed.yank(reg);
                ed.cursor.pos = try operators.delete(b, reg);
            },
            .change => {
                try ed.yank(reg);
                ed.cursor.pos = try operators.change(b, reg);
                ed.insert_start = ed.cursor.pos;
                ed.message.clearRetainingCapacity();
                ed.mode = .insert;
            },
            .indent, .outdent => {
                const last = b.lineOf(if (reg.end > reg.start) reg.end - 1 else reg.end);
                ed.cursor.pos = try operators.shift(b, b.lineOf(reg.start), @max(last, b.lineOf(reg.start)), op == .outdent, times, ed.indentUnit());
            },
            .reindent => {
                const first = b.lineOf(reg.start);
                const last = @max(b.lineOf(if (reg.end > reg.start) reg.end - 1 else reg.end), first);
                try ed.updateSyntax();
                var arena = std.heap.ArenaAllocator.init(ed.gpa);
                defer arena.deinit();
                if (try ed.indentCols(arena.allocator(), first, last, true)) |cols| {
                    // Blank lines stay blank.
                    for (cols, first..) |*c, n| {
                        if (std.mem.indexOfNone(u8, try b.line(n), " \t") == null) c.* = null;
                    }
                    ed.cursor.pos = try operators.setIndent(b, first, cols, ed.indentUnit());
                } else {
                    try ed.setMessage(true, "no indent rules for this file", .{});
                }
            },
            .lower, .upper, .toggle_case => {
                const mode: case.Mode = switch (op) {
                    .lower => .lower,
                    .upper => .upper,
                    else => .toggle,
                };
                _ = try operators.changeCase(b, reg, mode);
                ed.cursor.pos = try motions.clampNormal(b, @min(start, b.len()));
            },
        }
        try ed.resetWant();
    }

    /// The text object at the cursor. Tag blocks come from the syntax tree.
    fn selectObject(ed: *Editor, kind: textobjects.Kind, inner: bool, count: u32) !?motions.Range {
        if (kind != .tag) return textobjects.select(&ed.buf, ed.cursor.pos, kind, inner, count);
        try ed.updateSyntax();
        const s = if (ed.syntax) |*s| s else return null;
        const r = s.tagBlock(ed.cursor.pos, inner, count) orelse return null;
        return .{ .start = r[0], .end = r[1], .kind = .charwise, .inclusive = false };
    }

    fn targetRange(ed: *Editor, target: pending.Target, args: motions.Args) !?motions.Range {
        const b = &ed.buf;
        return switch (target) {
            .motion => |e| e.func(b, ed.cursor, args),
            .lines => ed.currentLines(args.count),
            .search => |k| ed.searchRange(k, args),
            .prompt => unreachable,
            .find => |f| {
                ed.last_find = .{ .kind = f.kind, .ch = f.ch };
                return motions.findChar(b, ed.cursor, args.count, f.kind, f.ch, false);
            },
            .find_repeat => |reverse| {
                const f = ed.last_find orelse return null;
                const kind: motions.FindKind = if (!reverse) f.kind else switch (f.kind) {
                    .f => .F,
                    .F => .f,
                    .t => .T,
                    .T => .t,
                };
                return motions.findChar(b, ed.cursor, args.count, kind, f.ch, true);
            },
            .object => |o| ed.selectObject(o.kind, o.inner, args.count),
            .mark => |m| {
                const pos = @min(b.marks.named[m.name - 'a'] orelse {
                    try ed.setMessage(true, "E20: Mark not set", .{});
                    return null;
                }, b.len());
                if (m.exact) return .{ .start = ed.cursor.pos, .end = pos, .kind = .charwise, .inclusive = false };
                return .{ .start = ed.cursor.pos, .end = try motions.firstNonBlankOf(b, b.lineOf(pos)), .kind = .linewise, .inclusive = true };
            },
            .screen => |s| {
                const last = b.lineCount() - 1;
                const top = @min(ed.top, last);
                const bottom = @min(top + ed.view_height - 1, last);
                const n = switch (s) {
                    .top => @min(top + args.count - 1, bottom),
                    .bottom => @max(bottom -| (args.count - 1), top),
                    .middle => top + (bottom - top) / 2,
                };
                return .{ .start = ed.cursor.pos, .end = try motions.firstNonBlankOf(b, n), .kind = .linewise, .inclusive = true };
            },
        };
    }

    /// The range `dd` acts on. Like `j`, it fails if there is no line to
    /// move to, unless the count is 1.
    fn currentLines(ed: *Editor, count: u32) ?motions.Range {
        const first = ed.buf.lineOf(ed.cursor.pos);
        const last = ed.buf.lineCount() - 1;
        if (count > 1 and first == last) return null;
        const end_line = @min(last, first + count - 1);
        return .{ .start = ed.cursor.pos, .end = ed.buf.lineStart(end_line), .kind = .linewise, .inclusive = true };
    }

    fn searchRange(ed: *Editor, key: pending.SearchKey, args: motions.Args) !?motions.Range {
        var from = ed.cursor.pos;
        if (key == .star or key == .hash) {
            const word = try search.wordAt(&ed.buf, ed.cursor.pos) orelse {
                try ed.setMessage(true, "E348: No string under cursor", .{});
                return null;
            };
            // Start at the word itself so the search skips it, like vim.
            from = word.start;
            try ed.setSearchPattern(word.text, true);
            ed.search_backward = key == .hash;
        }
        const pat = ed.searchPattern() orelse {
            try ed.setMessage(true, "E35: No previous regular expression", .{});
            return null;
        };
        ed.search_hidden = false;
        const backward = if (key == .prev) !ed.search_backward else ed.search_backward;
        var wrapped = false;
        for (0..args.count) |_| {
            const m = try search.find(&ed.buf, from, pat, backward) orelse {
                try ed.setMessage(true, "E486: Pattern not found: {s}", .{pat.text});
                return null;
            };
            from = m.pos;
            wrapped = wrapped or m.wrapped;
        }
        if (ed.matches_id != ed.buf.id) {
            ed.matches.clearRetainingCapacity();
            try search.collect(&ed.buf, pat, &ed.matches);
            ed.matches_id = ed.buf.id;
        }
        ed.search_count = .{ .count = search.countAt(ed.matches.items, from), .id = ed.buf.id };
        if (wrapped) {
            const text = if (backward) "search hit TOP, continuing at BOTTOM" else "search hit BOTTOM, continuing at TOP";
            try ed.setMessage(true, "{s}", .{text});
        } else {
            try ed.setMessage(false, "{c}{s}", .{ @as(u8, if (backward) '?' else '/'), pat.text });
        }
        return .{ .start = ed.cursor.pos, .end = from, .kind = .charwise, .inclusive = false };
    }

    fn scroll(ed: *Editor, kind: pending.Scroll, count: ?u32) !void {
        const b = &ed.buf;
        const last = b.lineCount() - 1;
        const h = @max(ed.view_height, 1);
        const line = b.lineOf(ed.cursor.pos);
        var target = line;
        switch (kind) {
            .half_down, .half_up => {
                if (count) |c| ed.scroll_lines = c;
                const amount = ed.scroll_lines orelse @max(h / 2, 1);
                if (kind == .half_down) {
                    // The view scrolls on past the end until the last line is at the top.
                    if (ed.top >= last) return;
                    ed.top = @min(ed.top + amount, last);
                    target = @min(line + amount, last);
                } else {
                    if (line == 0) return;
                    ed.top -|= amount;
                    target = line -| amount;
                }
            },
            .page_down => {
                ed.top = @min(ed.top + (count orelse 1) * @max(h -| 2, 1), last);
                target = @max(line, ed.top);
            },
            .page_up => {
                ed.top -|= (count orelse 1) * @max(h -| 2, 1);
                target = @min(line, ed.top + h - 1);
            },
            .center, .top, .bottom => {
                if (count) |c| target = @min(c -| 1, last);
                ed.top = switch (kind) {
                    .center => target -| h / 2,
                    .top => target,
                    else => target -| (h - 1),
                };
                if (count == null) return;
            },
        }
        ed.cursor.pos = try motions.firstNonBlankOf(b, target);
        try ed.resetWant();
    }

    /// A mouse wheel step: scrolls the view, down until the last line is at
    /// the top, and moves the cursor only as far as it takes to stay on screen.
    pub fn wheel(ed: *Editor, down: bool) !void {
        const b = &ed.buf;
        const last = b.lineCount() - 1;
        ed.top = if (down) @min(ed.top + defaults.wheel_lines, last) else ed.top -| defaults.wheel_lines;
        const line = b.lineOf(ed.cursor.pos);
        const target = std.math.clamp(line, ed.top, @min(ed.top + @max(ed.view_height, 1) - 1, last));
        if (target == line) return;
        ed.cursor.pos = b.lineStart(target) + grapheme.byteAtColumn(try b.line(target), ed.cursor.want, tab_width);
        if (ed.mode != .insert and ed.mode != .replace) ed.cursor.pos = try motions.clampNormal(b, ed.cursor.pos);
    }

    fn yank(ed: *Editor, reg: operators.Region) !void {
        const text = try ed.buf.table.slice(ed.gpa, reg.start, reg.end, &ed.buf.scratch);
        ed.register.clearRetainingCapacity();
        try ed.register.appendSlice(ed.gpa, text);
        ed.register_linewise = reg.linewise;
    }

    fn put(ed: *Editor, before: bool, count: u32) !void {
        const b = &ed.buf;
        const text = ed.register.items;
        if (text.len == 0 and !ed.register_linewise) {
            return ed.setMessage(true, "E353: Nothing in register \"", .{});
        }
        const n = b.lineOf(ed.cursor.pos);
        if (ed.register_linewise) {
            var at = if (before) b.lineStart(n) else b.lineEnd(n);
            for (0..count) |_| {
                if (!before) {
                    try b.insert(at, "\n");
                    at += 1;
                }
                try b.insert(at, text);
                at += text.len;
                if (before) {
                    try b.insert(at, "\n");
                    at += 1;
                }
            }
            ed.cursor.pos = try motions.firstNonBlankOf(b, if (before) n else n + 1);
        } else {
            var at = ed.cursor.pos;
            if (!before and at < b.lineEnd(n)) at += grapheme.next(try b.line(n), at - b.lineStart(n));
            const start = at;
            for (0..count) |_| {
                try b.insert(at, text);
                at += text.len;
            }
            // On the last character pasted, or at the start of multi-line text.
            ed.cursor.pos = if (std.mem.indexOfScalar(u8, text, '\n') != null)
                start
            else
                at - (text.len - grapheme.prev(text, text.len));
        }
        try ed.resetWant();
    }

    fn undo(ed: *Editor, count: u32, redo: bool) !void {
        for (0..count) |_| {
            const pos = (if (redo) try ed.buf.redoStep(ed.cursor.pos) else try ed.buf.undoStep(ed.cursor.pos)) orelse {
                try ed.setMessage(true, "Already at {s} change", .{if (redo) "newest" else "oldest"});
                break;
            };
            ed.cursor.pos = pos;
        }
        ed.cursor.pos = try motions.clampNormal(&ed.buf, @min(ed.cursor.pos, ed.buf.len()));
        try ed.resetWant();
    }

    fn repeat(ed: *Editor, count: ?u32) Error!void {
        var cmd = ed.last_change orelse return;
        if (count) |c| switch (cmd) {
            .target => |*t| {
                t.args.count = c;
                t.args.has_count = true;
            },
            .put => |*p| p.count = c,
            .replace_char => |*r| r.count = c,
            .join => |*j| j.count = c,
            .toggle_char => |*n| n.* = c,
            .visual => |*v| v.count = c,
            else => {},
        };
        ed.replaying = true;
        ed.paste_replayed = 0;
        defer ed.replaying = false;
        if (cmd == .visual) {
            try ed.applyVisual(cmd.visual.action, cmd.visual.count, ed.visual_size);
        } else {
            try ed.run(cmd);
        }
        if (ed.mode == .insert or ed.mode == .replace) {
            for (ed.change_keys.items) |k| try ed.handleKey(k);
        }
    }

    fn startInsert(ed: *Editor, kind: pending.Insert) !void {
        const b = &ed.buf;
        const n = b.lineOf(ed.cursor.pos);
        switch (kind) {
            .i => {},
            .a => if (ed.cursor.pos < b.lineEnd(n)) {
                const text = try b.line(n);
                ed.cursor.pos += grapheme.next(text, ed.cursor.pos - b.lineStart(n));
            },
            .I => ed.cursor.pos = try motions.firstNonBlankOf(b, n),
            .A => ed.cursor.pos = b.lineEnd(n),
            .o => {
                const end = b.lineEnd(n);
                try b.insert(end, "\n");
                ed.cursor.pos = end + 1;
                try ed.indentLine(n + 1);
            },
            .O => {
                const start = b.lineStart(n);
                try b.insert(start, "\n");
                ed.cursor.pos = start;
                try ed.indentLine(n);
            },
            .gi => if (b.marks.last_insert) |p| {
                ed.cursor.pos = @min(p, b.len());
            },
        }
        ed.insert_start = ed.cursor.pos;
        ed.message.clearRetainingCapacity();
        ed.mode = .insert;
    }

    /// Leaves insert or replace mode: the cursor steps back onto the last
    /// character typed, like vim.
    fn leaveInsert(ed: *Editor) !void {
        const b = &ed.buf;
        try ed.dropAutoIndent();
        if (ed.block_insert) |bi| {
            ed.block_insert = null;
            try ed.finishBlockInsert(bi);
        }
        b.marks.last_insert = ed.cursor.pos;
        ed.mode = .normal;
        if (ed.held) |h| {
            ed.diagnostics.deinit(ed.gpa);
            ed.diagnostics = h;
            ed.held = null;
        }
        const n = b.lineOf(ed.cursor.pos);
        const start = b.lineStart(n);
        if (ed.cursor.pos > start) {
            ed.cursor.pos = start + grapheme.prev(try b.line(n), ed.cursor.pos - start);
        }
        try ed.resetWant();
    }

    /// Opens the completion menu with a server's answer, filtered by what
    /// was typed since the request, unless the cursor has left the word.
    fn openMenu(ed: *Editor, c: *const Client, result: std.json.Value, start: usize) !void {
        if (ed.mode != .insert or ed.menu != null) return;
        if (!ed.inWord(start)) return;
        var m = (completion.Menu.init(ed.gpa, result, start) catch |err| return ed.lspFailed(c, err)) orelse return;
        errdefer m.deinit(ed.gpa);
        try m.filter(ed.gpa, try ed.buf.table.slice(ed.gpa, start, ed.cursor.pos, &ed.buf.scratch));
        if (m.shown.items.len == 0) return m.deinit(ed.gpa);
        ed.menu = m;
    }

    /// Whether the text from `start` to the cursor, on the cursor's line,
    /// is all word characters.
    fn inWord(ed: *Editor, start: usize) bool {
        const b = &ed.buf;
        const pos = ed.cursor.pos;
        if (pos < start or b.lineOf(start) != b.lineOf(pos)) return false;
        return ed.wordStart(pos) <= start;
    }

    /// Where the word that ends at `pos` starts; `pos` if none does.
    fn wordStart(ed: *Editor, pos: usize) usize {
        const b = &ed.buf;
        const n = b.lineOf(pos);
        const line_start = b.lineStart(n);
        const text = b.line(n) catch return pos;
        var i = pos - line_start;
        while (i > 0) {
            const p = grapheme.prev(text, i);
            if (!isWordAt(text, p)) break;
            i = p;
        }
        return line_start + i;
    }

    pub fn closeMenu(ed: *Editor) void {
        if (ed.menu) |*m| m.deinit(ed.gpa);
        ed.menu = null;
    }

    /// The menu's keys. Returns whether `key` was one; any other key takes
    /// the selected item as it stands and then does its usual job.
    fn menuKey(ed: *Editor, key: input.Key) !bool {
        if (key.mods.ctrl and key.code == .char) switch (key.code.char) {
            'n', 'p', 'j', 'k' => {
                try ed.menuMove(key.code.char == 'n' or key.code.char == 'j');
                return true;
            },
            'y' => {
                try ed.menuAccept();
                return true;
            },
            'e' => {
                const m = &ed.menu.?;
                if (m.selected != null) {
                    const typed = try ed.gpa.dupe(u8, m.typed.items);
                    defer ed.gpa.free(typed);
                    try ed.replaceWord(typed);
                }
                ed.closeMenu();
                return true;
            },
            else => {},
        };
        if (ed.menu.?.selected != null) {
            try ed.menuAccept();
        } else if (key.code == .enter or key.code == .esc) ed.closeMenu();
        return false;
    }

    /// Selects the next or previous item and puts its text in place of
    /// the word, or the typed text back when the selection reaches none.
    fn menuMove(ed: *Editor, down: bool) !void {
        const m = &ed.menu.?;
        if (m.selected == null) {
            m.typed.clearRetainingCapacity();
            try m.typed.appendSlice(ed.gpa, try ed.buf.table.slice(ed.gpa, m.start, ed.cursor.pos, &ed.buf.scratch));
        }
        m.move(down);
        const text = if (m.selectedItem()) |it| it.text else m.typed.items;
        const text_copy = try ed.gpa.dupe(u8, text);
        defer ed.gpa.free(text_copy);
        try ed.replaceWord(text_copy);
    }

    /// Replaces the menu's word, up to the cursor, with `text`.
    fn replaceWord(ed: *Editor, text: []const u8) !void {
        const start = ed.menu.?.start;
        try ed.buf.delete(start, ed.cursor.pos);
        try ed.buf.insert(start, text);
        ed.cursor.pos = start + text.len;
        try ed.resetWant();
    }

    /// Takes the selected item, whose text is in place already: makes its
    /// extra edits and closes the menu.
    fn menuAccept(ed: *Editor) !void {
        const m = &ed.menu.?;
        const it = m.selectedItem() orelse return ed.closeMenu();
        // `.` repeats the word as completed: the typed text deleted, the
        // item's text pasted.
        if (!ed.replaying) {
            var n: usize = 0;
            var i: usize = 0;
            while (i < m.typed.items.len) : (n += 1) i += grapheme.next(m.typed.items, i);
            for (0..n) |_| try ed.change_keys.append(ed.gpa, .{ .code = .backspace });
            try ed.change_keys.append(ed.gpa, .{ .code = .{ .paste = @intCast(it.text.len) } });
            try ed.change_paste.appendSlice(ed.gpa, it.text);
        }
        if (it.edits.len > 0) if (ed.docClient()) |c| {
            // Last first, so that the earlier positions still hold.
            const edits = try ed.gpa.dupe(completion.Edit, it.edits);
            defer ed.gpa.free(edits);
            std.mem.sort(completion.Edit, edits, {}, struct {
                fn later(_: void, a: completion.Edit, b: completion.Edit) bool {
                    return a.start.row > b.start.row or (a.start.row == b.start.row and a.start.col > b.start.col);
                }
            }.later);
            for (edits) |e| {
                const from = try ed.buf.syncOffset(e.start, c.encoding);
                const to = @max(from, try ed.buf.syncOffset(e.end, c.encoding));
                try ed.buf.delete(from, to);
                try ed.buf.insert(from, e.text);
                if (to <= ed.cursor.pos) ed.cursor.pos = ed.cursor.pos - (to - from) + e.text.len;
            }
        };
        ed.closeMenu();
    }

    /// After a key in insert mode: filters the open menu by the word typed
    /// so far, or closes it once the cursor leaves the word; asks for a new
    /// menu when a word starts, a trigger character is typed, or `<C-n>`
    /// is pressed without one.
    fn complete(ed: *Editor, key: input.Key) !void {
        if (ed.mode != .insert) return ed.closeMenu();
        if (ed.menu) |*m| {
            if (!ed.inWord(m.start)) return ed.closeMenu();
            try m.filter(ed.gpa, try ed.buf.table.slice(ed.gpa, m.start, ed.cursor.pos, &ed.buf.scratch));
            if (m.shown.items.len == 0) ed.closeMenu();
            return;
        }
        if (key.code != .char or key.mods.alt or key.mods.super) return;
        const c = ed.docClient() orelse return;
        if (!c.completes) return;
        const ch = key.code.char;
        const pos = ed.cursor.pos;
        const ws = ed.wordStart(pos);
        const asked = key.mods.ctrl and ch == 'n';
        const trigger: ?u8 = if (!key.mods.ctrl and ch < 0x80 and std.mem.indexOfScalar(u8, c.triggers, @intCast(ch)) != null) @intCast(ch) else null;
        // The character typed is the word's first. Keys decode to valid
        // code points.
        const len: usize = std.unicode.utf8CodepointSequenceLength(ch) catch unreachable;
        const starts = !key.mods.ctrl and motions.isWordChar(ch) and pos >= len and ws == pos - len;
        if (!asked and trigger == null and !starts) return;
        try ed.sendChanges();
        const sent = c.completion(ed.doc_uri.?, ed.buf.syncPoint(pos, c.encoding), trigger);
        const id = sent catch |err| return ed.lspFailed(c, err);
        ed.completion_request = .{ .server = c.server.id, .id = id, .start = if (trigger != null) pos else ws };
    }

    /// After a key in insert mode: asks for signature help when one of the
    /// server's characters for it is typed, and closes it on `)` or on
    /// leaving insert mode.
    fn signatureKey(ed: *Editor, key: input.Key) !void {
        if (ed.mode != .insert) return ed.closeSignature();
        if (key.code != .char or key.mods.ctrl or key.mods.alt or key.mods.super) return;
        const ch = key.code.char;
        if (ch == ')') return ed.closeSignature();
        const c = ed.docClient() orelse return;
        if (ch >= 0x80 or std.mem.indexOfScalar(u8, c.signature_triggers, @intCast(ch)) == null) return;
        try ed.sendChanges();
        const id = c.signatureHelp(ed.doc_uri.?, ed.buf.syncPoint(ed.cursor.pos, c.encoding)) catch |err| return ed.lspFailed(c, err);
        ed.signature_request = .{ .server = c.server.id, .id = id };
    }

    fn closeSignature(ed: *Editor) void {
        if (ed.signature) |s| s.deinit(ed.gpa);
        ed.signature = null;
    }

    fn insertKey(ed: *Editor, key: input.Key) !void {
        if (!ed.replaying) try ed.change_keys.append(ed.gpa, key);
        if (ed.menu != null and try ed.menuKey(key)) return;
        try ed.editInsert(key);
        if (ed.replaying) return;
        try ed.complete(key);
        try ed.signatureKey(key);
    }

    fn editInsert(ed: *Editor, key: input.Key) !void {
        if (key.mods.alt or key.mods.super) return;
        if (key.mods.ctrl) {
            if (key.code != .char) return;
            switch (key.code.char) {
                'h' => try ed.backspace(),
                'w' => try ed.deleteBefore(.word),
                'u' => try ed.deleteBefore(.line),
                else => return,
            }
            return ed.resetWant();
        }
        switch (key.code) {
            .esc => return ed.leaveInsert(),
            .left, .right, .up, .down => return ed.arrow(key.code, .{ .insert = .i }),
            .enter => try ed.newline(),
            .tab => try ed.insertTab(),
            .backspace => try ed.backspace(),
            .delete => try ed.deleteForward(),
            .paste => |len| {
                const text = ed.change_paste.items[ed.paste_replayed..][0..len];
                ed.paste_replayed += len;
                try ed.insertText(text);
            },
            .char => |c| try ed.typeChar(c),
            else => return,
        }
        try ed.resetWant();
    }

    /// Inserts `ch` with auto-pairs: typing a closing character in front of
    /// the same one steps over it, and an opening bracket or quote gets its
    /// closing one too, except inside strings and comments, and for a quote
    /// after a word character.
    fn typeChar(ed: *Editor, ch: u21) !void {
        const b = &ed.buf;
        const pos = ed.cursor.pos;
        if (ch < 0x80) {
            const byte: u8 = @intCast(ch);
            const is_closer = byte == ')' or byte == ']' or byte == '}' or closing(byte) == byte;
            if (is_closer and pos < b.len() and b.table.byteAt(pos) == byte) {
                ed.cursor.pos += 1;
                return;
            }
            if (closing(byte)) |close| {
                try ed.updateSyntax();
                const in_text = if (ed.syntax) |*s| s.inStringOrComment(pos) else false;
                const start = b.lineStart(b.lineOf(pos));
                const text = try b.line(b.lineOf(pos));
                const after_word = close == byte and pos > start and isWordAt(text, grapheme.prev(text, pos - start));
                if (!in_text and !after_word) {
                    try ed.insertText(&.{ byte, close });
                    ed.cursor.pos -= 1;
                    return;
                }
            }
        }
        var utf8: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(ch, &utf8) catch unreachable;
        try ed.insertText(utf8[0..len]);
    }

    /// The character auto-pairs inserts after `ch`, if it is an opening
    /// bracket or a quote.
    fn closing(ch: u8) ?u8 {
        return switch (ch) {
            '(' => ')',
            '[' => ']',
            '{' => '}',
            '"', '\'', '`' => ch,
            else => null,
        };
    }

    /// An arrow key in insert or replace mode moves the cursor and, like vim,
    /// ends the undo step and the text `.` repeats: what follows is a new
    /// insert (`restart`).
    fn arrow(ed: *Editor, code: input.Code, restart: pending.Command) !void {
        const b = &ed.buf;
        const n = b.lineOf(ed.cursor.pos);
        const start = b.lineStart(n);
        const col = ed.cursor.pos - start;
        switch (code) {
            .left => if (col > 0) {
                ed.cursor.pos = start + grapheme.prev(try b.line(n), col);
            },
            .right => if (ed.cursor.pos < b.lineEnd(n)) {
                ed.cursor.pos += grapheme.next(try b.line(n), col);
            },
            .up, .down => {
                const target = if (code == .up) n -| 1 else @min(n + 1, b.lineCount() - 1);
                ed.cursor.pos = b.lineStart(target) + grapheme.byteAtColumn(try b.line(target), ed.cursor.want, tab_width);
            },
            else => unreachable,
        }
        if (code == .left or code == .right) try ed.resetWant();
        b.startStep(ed.cursor.pos);
        ed.insert_start = ed.cursor.pos;
        ed.replaced.clearRetainingCapacity();
        ed.replaced_bytes.clearRetainingCapacity();
        ed.record(restart);
    }

    /// Enter in insert mode: breaks the line and indents the new one. Between
    /// an empty pair of brackets the closing one goes on a line of its own,
    /// like Helix.
    fn newline(ed: *Editor) !void {
        const b = &ed.buf;
        try ed.dropAutoIndent();
        const pos = ed.cursor.pos;
        const between = pos > 0 and pos < b.len() and switch (b.table.byteAt(pos - 1)) {
            '(' => b.table.byteAt(pos) == ')',
            '[' => b.table.byteAt(pos) == ']',
            '{' => b.table.byteAt(pos) == '}',
            else => false,
        };
        try ed.insertText("\n");
        if (between) {
            const keep = ed.cursor.pos;
            try ed.insertText("\n");
            try ed.indentLine(b.lineOf(ed.cursor.pos));
            ed.cursor.pos = keep;
        }
        try ed.indentLine(b.lineOf(ed.cursor.pos));
    }

    /// Indent widths in columns for lines `first..last`, like Helix's
    /// default "hybrid" heuristic: the nearest non-blank line above keeps
    /// its indent, and each line is indented from the one before by the
    /// difference of their levels in the indent query. Without a line above,
    /// the levels are used as they are. With `keep_text`, lines inside a
    /// string or comment spanning lines get null: their indent is part of
    /// the text. Null without an indent query.
    fn indentCols(ed: *Editor, arena: Allocator, first: usize, last: usize, keep_text: bool) !?[]?usize {
        const b = &ed.buf;
        try ed.updateSyntax();
        const s = if (ed.syntax) |*s| s else return null;
        var anchor: ?usize = null;
        var r = first;
        while (r > 0) {
            r -= 1;
            if (std.mem.indexOfNone(u8, try b.line(r), " \t") != null) {
                anchor = r;
                break;
            }
        }
        const from = anchor orelse first;
        const levels = try s.indentLevels(b, arena, from, last) orelse return null;
        const ind = ed.indentUnit();
        const unit: i64 = @intCast(operators.unitCols(ind));
        var prev_cols: i64 = 0;
        var prev_level: i64 = 0;
        if (anchor) |a| {
            const text = try b.line(a);
            prev_cols = @intCast(operators.indentCols(text[0..std.mem.indexOfNone(u8, text, " \t").?], ind.tab_width));
            prev_level = levels[0];
        }
        const cols = try arena.alloc(?usize, last - first + 1);
        for (cols, levels[first - from ..], first..) |*c, level, n| {
            const text = try b.line(n);
            if (keep_text and s.inStringBody(b.lineStart(n) + (std.mem.indexOfNone(u8, text, " \t") orelse 0))) {
                c.* = null;
                continue;
            }
            const w = @max(0, prev_cols + (@as(i64, level) - prev_level) * unit);
            c.* = @intCast(w);
            prev_cols = w;
            prev_level = level;
        }
        return cols;
    }

    /// Sets the indent of line `n`, just opened, from the language's indent
    /// query (see `indentCols`). Without one the line is left alone, as in
    /// vim by default. A cursor in the old indent moves to the end of the
    /// new one.
    fn indentLine(ed: *Editor, n: usize) !void {
        const b = &ed.buf;
        var arena = std.heap.ArenaAllocator.init(ed.gpa);
        defer arena.deinit();
        const cols = (try ed.indentCols(arena.allocator(), n, n, false)) orelse return;
        const text = try b.line(n);
        const old = std.mem.indexOfNone(u8, text, " \t") orelse text.len;
        const start = b.lineStart(n);
        const in_indent = ed.cursor.pos >= start and ed.cursor.pos <= start + old;
        _ = try operators.setIndent(b, n, cols, ed.indentUnit());
        const new = (std.mem.indexOfNone(u8, try b.line(n), " \t") orelse b.lineEnd(n) - start);
        if (in_indent) {
            ed.cursor.pos = start + new;
            ed.auto_indent = ed.cursor.pos;
        } else if (ed.cursor.pos > start) {
            ed.cursor.pos = ed.cursor.pos + new - old;
        }
    }

    /// Removes the indent `indentLine` gave the cursor's line if nothing was
    /// typed on it, like vim.
    fn dropAutoIndent(ed: *Editor) !void {
        const pos = ed.auto_indent orelse return;
        ed.auto_indent = null;
        const b = &ed.buf;
        const n = b.lineOf(pos);
        if (pos != ed.cursor.pos or pos != b.lineEnd(n)) return;
        const start = b.lineStart(n);
        if (std.mem.indexOfNone(u8, try b.line(n), " \t") != null) return;
        try b.delete(start, pos);
        ed.cursor.pos = start;
    }

    fn insertText(ed: *Editor, text: []const u8) !void {
        ed.auto_indent = null;
        try ed.buf.insert(ed.cursor.pos, text);
        ed.cursor.pos += text.len;
    }

    fn deleteBack(ed: *Editor, from: usize) !void {
        ed.auto_indent = null;
        try ed.buf.delete(from, ed.cursor.pos);
        ed.cursor.pos = from;
        ed.insert_start = @min(ed.insert_start, from);
    }

    /// <Del>: deletes the character under the cursor; at the end of a line
    /// it joins the next one, like vim.
    fn deleteForward(ed: *Editor) !void {
        const b = &ed.buf;
        const pos = ed.cursor.pos;
        if (pos == b.len()) return;
        const n = b.lineOf(pos);
        const start = b.lineStart(n);
        const end = if (pos == b.lineEnd(n)) pos + 1 else pos + grapheme.next(try b.line(n), pos - start);
        ed.auto_indent = null;
        try b.delete(pos, end);
    }

    /// Tab: a tab, or with a spaces indent unit, spaces to the next multiple
    /// of it, like vim's expandtab with softtabstop.
    fn insertTab(ed: *Editor) !void {
        const ind = ed.indentUnit();
        if (std.mem.eql(u8, ind.unit, "\t")) return ed.insertText("\t");
        const b = &ed.buf;
        const n = b.lineOf(ed.cursor.pos);
        const col = grapheme.columnOf(try b.line(n), ed.cursor.pos - b.lineStart(n), ind.tab_width);
        const spaces = ind.unit.len - col % ind.unit.len;
        const text = try ed.gpa.alloc(u8, spaces);
        defer ed.gpa.free(text);
        @memset(text, ' ');
        try ed.insertText(text);
    }

    fn backspace(ed: *Editor) !void {
        const b = &ed.buf;
        if (ed.cursor.pos == 0) return;
        // Between an empty pair, delete both.
        if (ed.cursor.pos < b.len()) {
            if (closing(b.table.byteAt(ed.cursor.pos - 1))) |close| {
                if (b.table.byteAt(ed.cursor.pos) == close) try b.delete(ed.cursor.pos, ed.cursor.pos + 1);
            }
        }
        const n = b.lineOf(ed.cursor.pos);
        const start = b.lineStart(n);
        // With a spaces indent unit, spaces go back to the previous stop,
        // like vim's softtabstop.
        const ind = ed.indentUnit();
        if (!std.mem.eql(u8, ind.unit, "\t") and ed.cursor.pos > start and b.table.byteAt(ed.cursor.pos - 1) == ' ') {
            var col = grapheme.columnOf(try b.line(n), ed.cursor.pos - start, ind.tab_width);
            const stop = col - ((col - 1) % ind.unit.len + 1);
            var from = ed.cursor.pos;
            while (col > stop and from > start and b.table.byteAt(from - 1) == ' ') {
                from -= 1;
                col -= 1;
            }
            return ed.deleteBack(from);
        }
        const from = if (ed.cursor.pos == start)
            ed.cursor.pos - 1
        else
            start + grapheme.prev(try b.line(n), ed.cursor.pos - start);
        try ed.deleteBack(from);
    }

    /// <C-w> (a word) and <C-u> (the line) in insert mode. Both stop once at
    /// the point where this insert started, like vim, and join lines at a
    /// line start.
    fn deleteBefore(ed: *Editor, what: enum { word, line }) !void {
        const b = &ed.buf;
        const n = b.lineOf(ed.cursor.pos);
        const start = b.lineStart(n);
        if (ed.cursor.pos == start) return ed.backspace();
        const text = try b.line(n);
        const col = ed.cursor.pos - start;
        var to: usize = switch (what) {
            .line => blk: {
                const indent = (try motions.firstNonBlankOf(b, n)) - start;
                break :blk if (col > indent) indent else 0;
            },
            .word => blk: {
                var c = col;
                while (c > 0 and (text[c - 1] == ' ' or text[c - 1] == '\t')) c -= 1;
                if (c == 0) break :blk 0;
                const p = grapheme.prev(text, c);
                const word = isWordAt(text, p);
                c = p;
                while (c > 0) {
                    const q = grapheme.prev(text, c);
                    if (text[q] == ' ' or text[q] == '\t' or isWordAt(text, q) != word) break;
                    c = q;
                }
                break :blk c;
            },
        };
        if (ed.insert_start > start and ed.insert_start < ed.cursor.pos and start + to < ed.insert_start) {
            to = ed.insert_start - start;
        }
        try ed.deleteBack(start + to);
    }

    fn isWordAt(text: []const u8, i: usize) bool {
        return motions.isWordChar(grapheme.decode(text[i..]).cp orelse return true);
    }

    fn replaceKey(ed: *Editor, key: input.Key) !void {
        if (!ed.replaying) try ed.change_keys.append(ed.gpa, key);
        const b = &ed.buf;
        if (key.mods.ctrl or key.mods.alt or key.mods.super) return;
        var utf8: [4]u8 = undefined;
        const typed: []const u8 = switch (key.code) {
            .esc => return ed.leaveInsert(),
            .left, .right, .up, .down => return ed.arrow(key.code, .replace_mode),
            .backspace => {
                const r = ed.replaced.pop() orelse {
                    // Before the replaced text Backspace only moves left.
                    if (ed.cursor.pos > ed.buf.lineStart(b.lineOf(ed.cursor.pos))) {
                        const n = b.lineOf(ed.cursor.pos);
                        ed.cursor.pos = b.lineStart(n) + grapheme.prev(try b.line(n), ed.cursor.pos - b.lineStart(n));
                    }
                    return ed.resetWant();
                };
                const original = ed.replaced_bytes.items[ed.replaced_bytes.items.len - r.original ..];
                ed.cursor.pos -= r.inserted;
                try b.delete(ed.cursor.pos, ed.cursor.pos + r.inserted);
                try b.insert(ed.cursor.pos, original);
                ed.replaced_bytes.shrinkRetainingCapacity(ed.replaced_bytes.items.len - r.original);
                return ed.resetWant();
            },
            .enter => "\n",
            .tab => "\t",
            .char => |c| utf8[0 .. std.unicode.utf8Encode(c, &utf8) catch unreachable],
            else => return,
        };
        const n = b.lineOf(ed.cursor.pos);
        const col = ed.cursor.pos - b.lineStart(n);
        const text = try b.line(n);
        // A line break is inserted, not typed over a character.
        const over = if (typed[0] != '\n' and col < text.len) grapheme.next(text, col) else 0;
        try ed.replaced_bytes.appendSlice(ed.gpa, text[col..][0..over]);
        try ed.replaced.append(ed.gpa, .{ .inserted = typed.len, .original = over });
        try b.delete(ed.cursor.pos, ed.cursor.pos + over);
        try ed.insertText(typed);
        try ed.resetWant();
    }

    /// Keys typed at the `:` or `/` prompt.
    fn promptKey(ed: *Editor, key: input.Key) !void {
        if (key.mods.ctrl or key.mods.alt or key.mods.super) return;
        switch (key.code) {
            .esc => ed.closePrompt(),
            .enter => {
                const mode = ed.mode;
                const prompt = ed.prompt;
                ed.closePrompt();
                if (mode == .command) {
                    try command_line.run(ed, ed.cmdline.items);
                    ed.cursor.pos = try motions.clampNormal(&ed.buf, @min(ed.cursor.pos, ed.buf.len()));
                    return;
                }
                const p = prompt.?;
                if (p.visual) ed.mode = .visual;
                // An empty pattern searches for the last one again.
                if (ed.cmdline.items.len > 0) try ed.setSearchPattern(ed.cmdline.items, false);
                ed.search_backward = p.backward;
                try ed.runTarget(p.op, .{ .search = .next }, p.args);
            },
            .backspace => {
                const items = ed.cmdline.items;
                if (items.len == 0) {
                    ed.closePrompt();
                } else {
                    ed.cmdline.shrinkRetainingCapacity(grapheme.prev(items, items.len));
                }
            },
            .char => |c| {
                var utf8: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(c, &utf8) catch unreachable;
                try ed.cmdline.appendSlice(ed.gpa, utf8[0..len]);
            },
            else => {},
        }
    }

    fn closePrompt(ed: *Editor) void {
        ed.mode = if (ed.prompt) |p| (if (p.visual) .visual else .normal) else .normal;
        ed.prompt = null;
    }

    fn resetWant(ed: *Editor) !void {
        const n = ed.buf.lineOf(ed.cursor.pos);
        const text = try ed.buf.line(n);
        ed.cursor.want = grapheme.columnOf(text, ed.cursor.pos - ed.buf.lineStart(n), tab_width);
    }
};

const testing = std.testing;

/// Feeds `keys`, where `<esc>`, `<cr>`, `<bs>`, `<tab>` and `<C-x>` name
/// special keys.
fn feed(ed: *Editor, keys: []const u8) !void {
    var i: usize = 0;
    while (i < keys.len) {
        if (std.mem.startsWith(u8, keys[i..], "<C-") and i + 4 < keys.len and keys[i + 4] == '>') {
            try ed.handleKey(.{ .code = .{ .char = keys[i + 3] }, .mods = .{ .ctrl = true } });
            i += 5;
            continue;
        }
        const specials = .{
            .{ "<esc>", input.Code.esc },
            .{ "<cr>", input.Code.enter },
            .{ "<bs>", input.Code.backspace },
            .{ "<tab>", input.Code.tab },
            .{ "<del>", input.Code.delete },
        };
        const code: input.Code = blk: {
            inline for (specials) |s| {
                if (std.mem.startsWith(u8, keys[i..], s[0])) {
                    i += s[0].len;
                    break :blk s[1];
                }
            }
            const n = try std.unicode.utf8ByteSequenceLength(keys[i]);
            const c = try std.unicode.utf8Decode(keys[i..][0..n]);
            i += n;
            break :blk .{ .char = c };
        };
        try ed.handleKey(.{ .code = code });
    }
}

fn expectText(ed: *Editor, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try ed.buf.table.write(&out.writer);
    try testing.expectEqualStrings(expected, out.written());
}

fn initText(text: []const u8) !Editor {
    return .{ .gpa = testing.allocator, .io = testing.io, .buf = try Buffer.initBytes(testing.allocator, text) };
}

test "insert, escape and backspace" {
    var ed = try initText("ac");
    defer ed.deinit();
    try feed(&ed, "ab<esc>");
    try expectText(&ed, "abc");
    try testing.expectEqual(@as(usize, 1), ed.cursor.pos);
    try feed(&ed, "A!<cr>x<bs><bs>?<esc>");
    try expectText(&ed, "abc!?");
    try feed(&ed, "0ilé<esc>");
    try expectText(&ed, "léabc!?");
    try feed(&ed, "a<bs><esc>");
    try expectText(&ed, "labc!?");
}

test "o O I" {
    var ed = try initText("  a\nb");
    defer ed.deinit();
    try feed(&ed, "ox<esc>");
    try expectText(&ed, "  a\nx\nb");
    try feed(&ed, "ggOy<esc>");
    try expectText(&ed, "y\n  a\nx\nb");
    try feed(&ed, "jI-<esc>");
    try expectText(&ed, "y\n  -a\nx\nb");
    try feed(&ed, "Go<esc>");
    try expectText(&ed, "y\n  -a\nx\nb\n");
    try testing.expectEqual(@as(usize, 5), ed.buf.lineCount());
}

test "ggdG and dd" {
    var ed = try initText("a\nb\nc\nd");
    defer ed.deinit();
    try feed(&ed, "jdd");
    try expectText(&ed, "a\nc\nd");
    try feed(&ed, "2dd");
    try expectText(&ed, "a");
    try feed(&ed, "ix<esc>ggdG");
    try expectText(&ed, "");
    try testing.expect(ed.buf.empty);
}

test "dd on the last line with a count fails" {
    var ed = try initText("a\nb");
    defer ed.deinit();
    try feed(&ed, "G2dd");
    try expectText(&ed, "a\nb");
}

test "j k remember the column" {
    var ed = try initText("abcd\nx\nabcd");
    defer ed.deinit();
    try feed(&ed, "$jj");
    try testing.expectEqual(@as(usize, 10), ed.cursor.pos);
    try feed(&ed, "0llkk");
    try testing.expectEqual(@as(usize, 2), ed.cursor.pos);
}

test "undo and redo" {
    var ed = try initText("one two");
    defer ed.deinit();
    try feed(&ed, "dwihello <esc>");
    try expectText(&ed, "hello two");
    try feed(&ed, "u");
    try expectText(&ed, "two");
    try feed(&ed, "u");
    try expectText(&ed, "one two");
    try testing.expect(!ed.buf.isModified());
    try feed(&ed, "u");
    try testing.expectEqualStrings("Already at oldest change", ed.message.items);
    try feed(&ed, "2<C-r>");
    try expectText(&ed, "hello two");
    try feed(&ed, "2u");
    try expectText(&ed, "one two");
}

test "yank and put" {
    var ed = try initText("a\nb");
    defer ed.deinit();
    try feed(&ed, "yyp");
    try expectText(&ed, "a\na\nb");
    try testing.expectEqual(@as(usize, 2), ed.cursor.pos);
    try feed(&ed, "GP");
    try expectText(&ed, "a\na\na\nb");
    try feed(&ed, "ggyw$2p");
    try expectText(&ed, "aaa\na\na\nb");
    try testing.expectEqual(@as(usize, 2), ed.cursor.pos);

    var e2 = try initText("foo bar");
    defer e2.deinit();
    try feed(&e2, "yw$p");
    try expectText(&e2, "foo barfoo ");
    try testing.expectEqual(@as(usize, 10), e2.cursor.pos);
    try feed(&e2, "0x3p");
    try expectText(&e2, "offfo barfoo ");
    try testing.expectEqual(@as(usize, 3), e2.cursor.pos);
    try feed(&e2, "0yb");
    try testing.expectEqual(@as(usize, 0), e2.cursor.pos);
}

test "change and dot repeat" {
    var ed = try initText("one two three four");
    defer ed.deinit();
    try feed(&ed, "cwONE<esc>w.");
    try expectText(&ed, "ONE ONE three four");
    try feed(&ed, "w2.");
    try expectText(&ed, "ONE ONE ONE");
    try feed(&ed, "u");
    try expectText(&ed, "ONE ONE three four");

    var e2 = try initText("a\nb\nc");
    defer e2.deinit();
    try feed(&e2, "ccx<esc>j.");
    try expectText(&e2, "x\nx\nc");
    try feed(&e2, "ggx.");
    try expectText(&e2, "\nx\nc");
    try feed(&e2, "Gox<esc>.");
    try expectText(&e2, "\nx\nc\nx\nx");
}

test "search" {
    var ed = try initText("foo bar\nbar foo\nfoobar");
    defer ed.deinit();
    try feed(&ed, "/foo<cr>");
    try testing.expectEqual(@as(usize, 12), ed.cursor.pos);
    try testing.expectEqualStrings("/foo", ed.message.items);
    try feed(&ed, "n");
    try testing.expectEqual(@as(usize, 16), ed.cursor.pos);
    try feed(&ed, "n");
    try testing.expectEqual(@as(usize, 0), ed.cursor.pos);
    try testing.expectEqualStrings("search hit BOTTOM, continuing at TOP", ed.message.items);
    try feed(&ed, "N");
    try testing.expectEqual(@as(usize, 16), ed.cursor.pos);
    try feed(&ed, "gg*");
    try testing.expectEqual(@as(usize, 12), ed.cursor.pos);
    try feed(&ed, "n");
    try testing.expectEqual(@as(usize, 0), ed.cursor.pos);
    try feed(&ed, "#");
    try testing.expectEqual(@as(usize, 12), ed.cursor.pos);
    try feed(&ed, "?bar<cr>");
    try testing.expectEqual(@as(usize, 8), ed.cursor.pos);
    try feed(&ed, "/zzz<cr>");
    try testing.expectEqualStrings("E486: Pattern not found: zzz", ed.message.items);
    try testing.expectEqual(@as(usize, 8), ed.cursor.pos);

    var e2 = try initText("a b c d");
    defer e2.deinit();
    try feed(&e2, "d/c<cr>");
    try expectText(&e2, "c d");
    try feed(&e2, "/<esc>x");
    try expectText(&e2, " d");
}

test ":noh hides highlighting until the next search" {
    var ed = try initText("a b a");
    defer ed.deinit();
    try feed(&ed, "/a<cr>");
    try testing.expect(ed.highlightPattern() != null);
    try feed(&ed, ":noh<cr>");
    try testing.expectEqual(@as(?search.Pattern, null), ed.highlightPattern());
    try feed(&ed, "n");
    try testing.expect(ed.highlightPattern() != null);
}

test "f t ; , with operators" {
    var ed = try initText("a,b,c,d");
    defer ed.deinit();
    try feed(&ed, "f,;");
    try testing.expectEqual(@as(usize, 3), ed.cursor.pos);
    try feed(&ed, ",");
    try testing.expectEqual(@as(usize, 1), ed.cursor.pos);
    try feed(&ed, "0dt,");
    try expectText(&ed, ",b,c,d");
    // The ',' under the cursor does not count.
    try feed(&ed, "2df,");
    try expectText(&ed, "d");
    try feed(&ed, "u0ct,x<esc>");
    try expectText(&ed, "x,c,d");
}

test "text objects with operators" {
    var ed = try initText("foo(a, b) \"str\" end");
    defer ed.deinit();
    try feed(&ed, "fadi(");
    try expectText(&ed, "foo() \"str\" end");
    try feed(&ed, "fsci\"x<esc>");
    try expectText(&ed, "foo() \"x\" end");
    // No white space on either side of "foo": only the word goes.
    try feed(&ed, "0daw");
    try expectText(&ed, "() \"x\" end");
    try feed(&ed, "$yiw0P");
    try expectText(&ed, "end() \"x\" end");

    var e2 = try initText("a\nb\n\nc");
    defer e2.deinit();
    try feed(&e2, "dap");
    try expectText(&e2, "c");
}

test "visual mode" {
    var ed = try initText("one two\nthree\nfour\nfive");
    defer ed.deinit();
    try feed(&ed, "vlld");
    try expectText(&ed, " two\nthree\nfour\nfive");
    try testing.expectEqual(Mode.normal, ed.mode);
    try feed(&ed, "jVjd");
    try expectText(&ed, " two\nfive");
    try feed(&ed, "uVy");
    try testing.expect(ed.register_linewise);
    try feed(&ed, "gg0v$d");
    try expectText(&ed, "three\nfour\nfive");
    try feed(&ed, "viwgU");
    try expectText(&ed, "THREE\nfour\nfive");
    try feed(&ed, "Vj>");
    try expectText(&ed, "\tTHREE\n\tfour\nfive");
    try feed(&ed, "Vjr-");
    try expectText(&ed, "------\n-----\nfive");
    try feed(&ed, "VjJ");
    try expectText(&ed, "------ -----\nfive");
    try feed(&ed, "vV<esc>");
    try testing.expectEqual(Mode.normal, ed.mode);
}

test "visual repeat acts on the same amount of text" {
    var ed = try initText("a\nb\nc\nd\ne");
    defer ed.deinit();
    try feed(&ed, "Vjd.");
    try expectText(&ed, "e");
    var e2 = try initText("abcdefgh");
    defer e2.deinit();
    try feed(&e2, "vlld.");
    try expectText(&e2, "gh");
}

test "mouse wheel scrolls past the end" {
    var ed = try initText("0\n1\n2\n3\n4\n5\n6\n7\nlast");
    defer ed.deinit();
    ed.view_height = 4;
    try ed.wheel(true);
    try testing.expectEqual(@as(usize, 3), ed.top);
    try testing.expectEqual(@as(usize, 3), ed.buf.lineOf(ed.cursor.pos));
    try ed.wheel(true);
    try ed.wheel(true);
    try ed.wheel(true);
    try testing.expectEqual(@as(usize, 8), ed.top);
    try testing.expectEqual(@as(usize, 8), ed.buf.lineOf(ed.cursor.pos));
    // Back up, the cursor stays where it is until it would leave the screen.
    try ed.wheel(false);
    try testing.expectEqual(@as(usize, 5), ed.top);
    try testing.expectEqual(@as(usize, 8), ed.buf.lineOf(ed.cursor.pos));
    try ed.wheel(false);
    try testing.expectEqual(@as(usize, 5), ed.buf.lineOf(ed.cursor.pos));
}

test "visual u U o gv" {
    var ed = try initText("abc def\nxyz");
    defer ed.deinit();
    try feed(&ed, "veU");
    try expectText(&ed, "ABC def\nxyz");
    try feed(&ed, "gvu");
    try expectText(&ed, "abc def\nxyz");
    // `o` moves the cursor to the other end; `h` then grows the start.
    try feed(&ed, "wvlohd");
    try expectText(&ed, "abcf\nxyz");
    try feed(&ed, "gv<esc>");
    try testing.expectEqual(@as(usize, 5), ed.visual_anchor);
    try testing.expectEqual(@as(usize, 3), ed.cursor.pos);
    try feed(&ed, "Vj<esc>gvd");
    try expectText(&ed, "");
}

test "visual block" {
    var ed = try initText("abcd\nefgh\nij\nklmn");
    defer ed.deinit();
    try feed(&ed, "l<C-v>jjjld");
    try expectText(&ed, "ad\neh\ni\nkn");
    try testing.expectEqualStrings("bc\nfg\nj\nlm", ed.register.items);
    try testing.expect(!ed.register_linewise);
    try feed(&ed, "u");
    try feed(&ed, "gg0<C-v>jlU");
    try expectText(&ed, "ABcd\nEFgh\nij\nklmn");
    try feed(&ed, "<C-v>jjr-");
    try expectText(&ed, "-Bcd\n-Fgh\n-j\nklmn");
    // `$` runs every line to its end; `D` too.
    try feed(&ed, "ll<C-v>j$d");
    try expectText(&ed, "-B\n-F\n-j\nklmn");
    try feed(&ed, "G0l<C-v>kD");
    try expectText(&ed, "-B\n-F\n-\nk");
    try feed(&ed, "gg<C-v>jj>");
    try expectText(&ed, "\t-B\n\t-F\n\t-\nk");
}

test "visual block I A c and repeat" {
    var ed = try initText("ab\ncd\n\nef");
    defer ed.deinit();
    try feed(&ed, "<C-v>jjjI# <esc>");
    try expectText(&ed, "# ab\n# cd\n# \n# ef");
    try feed(&ed, "u");
    // `A` pads the empty line out to the block's right edge.
    try feed(&ed, "gg<C-v>jjjA!<esc>");
    try expectText(&ed, "a!b\nc!d\n !\ne!f");
    try feed(&ed, "u");
    // Lines that do not reach the block are skipped by `I` and `c`.
    try feed(&ed, "ggl<C-v>jjjcX<esc>");
    try expectText(&ed, "aX\ncX\n\neX");
    try feed(&ed, "u");
    try feed(&ed, "gg<C-v>j$A;<esc>");
    try expectText(&ed, "ab;\ncd;\n\nef");
    try feed(&ed, "jj.");
    try expectText(&ed, "ab;\ncd;\n;\nef;");
    try feed(&ed, "u");
    try expectText(&ed, "ab;\ncd;\n\nef");
}

test "replace mode" {
    var ed = try initText("abcd");
    defer ed.deinit();
    try feed(&ed, "lRxyz!<bs><bs><esc>");
    try expectText(&ed, "axyd");
    try testing.expectEqual(@as(usize, 2), ed.cursor.pos);
    try feed(&ed, "u");
    try expectText(&ed, "abcd");
    try feed(&ed, "A efgh<esc>0R12<esc>w.");
    try expectText(&ed, "12cd 12gh");
}

test "J gJ ~ X s S D C Y" {
    var ed = try initText("ab\n  cd\nef");
    defer ed.deinit();
    try feed(&ed, "J");
    try expectText(&ed, "ab cd\nef");
    try testing.expectEqual(@as(usize, 2), ed.cursor.pos);
    try feed(&ed, "gJ");
    try expectText(&ed, "ab cdef");
    try feed(&ed, "0~~");
    try expectText(&ed, "AB cdef");
    try testing.expectEqual(@as(usize, 2), ed.cursor.pos);
    try feed(&ed, "$X");
    try expectText(&ed, "AB cdf");
    try feed(&ed, "0sz<esc>");
    try expectText(&ed, "zB cdf");
    try feed(&ed, "wD");
    try expectText(&ed, "zB ");
    try feed(&ed, "0Cnew<esc>");
    try expectText(&ed, "new");
    try feed(&ed, "Yp");
    try expectText(&ed, "new\nnew");
    try feed(&ed, "Sx<esc>");
    try expectText(&ed, "new\nx");
}

test "shift and case operators" {
    var ed = try initText("a\nb\nc");
    defer ed.deinit();
    try feed(&ed, "2>>");
    try expectText(&ed, "\ta\n\tb\nc");
    try feed(&ed, ">j.");
    try expectText(&ed, "\t\t\ta\n\t\t\tb\nc");
    try feed(&ed, "<G");
    try expectText(&ed, "\t\ta\n\t\tb\nc");
    try feed(&ed, "GgUU");
    try expectText(&ed, "\t\ta\n\t\tb\nC");
    try feed(&ed, "ggg~j");
    try expectText(&ed, "\t\tA\n\t\tB\nC");
    try feed(&ed, "guG");
    try expectText(&ed, "\t\ta\n\t\tb\nc");
}

test "marks and jumps" {
    var ed = try initText("a\n  b\nc\nd");
    defer ed.deinit();
    try feed(&ed, "jlmaG");
    try testing.expectEqual(@as(usize, 8), ed.cursor.pos);
    try feed(&ed, "'a");
    try testing.expectEqual(@as(usize, 4), ed.cursor.pos);
    try feed(&ed, "G`a");
    try testing.expectEqual(@as(usize, 3), ed.cursor.pos);
    try feed(&ed, "gg<C-o>");
    try testing.expectEqual(@as(usize, 3), ed.cursor.pos);
    try feed(&ed, "<C-o>");
    try testing.expectEqual(@as(usize, 8), ed.cursor.pos);
    try feed(&ed, "<tab>");
    try testing.expectEqual(@as(usize, 3), ed.cursor.pos);
    try feed(&ed, "`z");
    try testing.expectEqualStrings("E20: Mark not set", ed.message.items);
    // Marks follow edits above them.
    try feed(&ed, "ggOnew<esc>'a");
    try testing.expectEqual(@as(usize, 8), ed.cursor.pos);
    try feed(&ed, "ggd'a");
    try expectText(&ed, "c\nd");
}

test "screen motions and scrolling" {
    var ed = try initText("0\n1\n2\n3\n4\n5\n6\n7\n8\n9");
    defer ed.deinit();
    ed.view_height = 4;
    try feed(&ed, "L");
    try testing.expectEqual(@as(usize, 3), ed.buf.lineOf(ed.cursor.pos));
    try feed(&ed, "M");
    try testing.expectEqual(@as(usize, 1), ed.buf.lineOf(ed.cursor.pos));
    try feed(&ed, "<C-d>");
    try testing.expectEqual(@as(usize, 2), ed.top);
    try testing.expectEqual(@as(usize, 3), ed.buf.lineOf(ed.cursor.pos));
    try feed(&ed, "<C-f>");
    try testing.expectEqual(@as(usize, 4), ed.top);
    try testing.expectEqual(@as(usize, 4), ed.buf.lineOf(ed.cursor.pos));
    try feed(&ed, "<C-u>");
    try testing.expectEqual(@as(usize, 2), ed.top);
    try feed(&ed, "<C-b>");
    try testing.expectEqual(@as(usize, 0), ed.top);
    try feed(&ed, "Gzz");
    try testing.expectEqual(@as(usize, 7), ed.top);
    try feed(&ed, "zt");
    try testing.expectEqual(@as(usize, 9), ed.top);
    try feed(&ed, "gg");
    ed.top = 0;
    try feed(&ed, "<C-f><C-f><C-f><C-f><C-f>");
    try testing.expectEqual(@as(usize, 9), ed.top);
    // From the last line, <C-d> still scrolls until that line is at the top.
    try feed(&ed, "ggG");
    ed.top = 6;
    try feed(&ed, "<C-d>");
    try testing.expectEqual(@as(usize, 8), ed.top);
    try feed(&ed, "<C-d><C-d>");
    try testing.expectEqual(@as(usize, 9), ed.top);
    try testing.expectEqual(@as(usize, 9), ed.buf.lineOf(ed.cursor.pos));
    try feed(&ed, "5zb");
    try testing.expectEqual(@as(usize, 1), ed.top);
    try testing.expectEqual(@as(usize, 4), ed.buf.lineOf(ed.cursor.pos));
    try feed(&ed, "2H");
    try testing.expectEqual(@as(usize, 2), ed.buf.lineOf(ed.cursor.pos));
}

test "gi and insert-mode deletes" {
    var ed = try initText("foo bar");
    defer ed.deinit();
    try feed(&ed, "A baz qux<C-w><esc>");
    try expectText(&ed, "foo bar baz ");
    try feed(&ed, "0gi!<esc>");
    try expectText(&ed, "foo bar baz !");
    // <C-u> stops once where the insert started, then deletes the rest.
    try feed(&ed, "A new<C-u><esc>");
    try expectText(&ed, "foo bar baz !");
    try feed(&ed, "A<C-u><esc>");
    try expectText(&ed, "");
    try feed(&ed, "ia<cr>b<C-h><C-h><esc>");
    try expectText(&ed, "a");
}

test "paragraph motions with operators" {
    var ed = try initText("a\nb\n\nc");
    defer ed.deinit();
    try feed(&ed, "d}");
    try expectText(&ed, "\nc");
    try feed(&ed, "u}d{");
    try expectText(&ed, "\nc");
}

test "arrow keys" {
    var ed = try initText("abc\nde");
    defer ed.deinit();
    try feed(&ed, "x");
    try ed.handleKey(.{ .code = .right });
    try ed.handleKey(.{ .code = .down });
    try testing.expectEqual(@as(usize, 4), ed.cursor.pos);
    try ed.handleKey(.{ .code = .up });
    try feed(&ed, "d");
    try ed.handleKey(.{ .code = .left });
    try expectText(&ed, "c\nde");

    // In insert mode an arrow starts a new undo step, and `.` repeats only
    // what was typed after it.
    try feed(&ed, "Ax");
    try ed.handleKey(.{ .code = .left });
    try feed(&ed, "y<esc>");
    try expectText(&ed, "cyx\nde");
    try feed(&ed, "u");
    try expectText(&ed, "cx\nde");
    try feed(&ed, "j.");
    try expectText(&ed, "cx\ndye");
}

test "search count" {
    var ed = try initText("a x a\nx a");
    defer ed.deinit();
    try feed(&ed, "/a<cr>");
    try testing.expectEqual(search.Count{ .index = 2, .total = 3 }, ed.searchCount().?);
    try feed(&ed, "n");
    try testing.expectEqual(search.Count{ .index = 3, .total = 3 }, ed.searchCount().?);
    try feed(&ed, "x");
    try testing.expectEqual(@as(?search.Count, null), ed.searchCount());
    try feed(&ed, "N:noh<cr>");
    try testing.expectEqual(@as(?search.Count, null), ed.searchCount());
}

test "a file's language loads on a worker and highlighting starts when it arrives" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const a = 1;\n" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "a.zig" });
    defer testing.allocator.free(path);

    var queue = try loop.Queue.init(io);
    defer queue.deinit(testing.allocator);
    var ed = try Editor.init(testing.allocator, io, path, &config.default, try testLangs(), &queue);
    defer ed.deinit();
    try testing.expect(ed.syntax == null);
    // Typing before the language arrives is fine.
    try feed(&ed, "x");

    var fds = [_]std.os.linux.pollfd{.{ .fd = queue.fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
    _ = std.os.linux.poll(&fds, 1, -1);
    var msgs: std.ArrayList(loop.Message) = .empty;
    defer msgs.deinit(testing.allocator);
    try queue.take(testing.allocator, &msgs);
    for (msgs.items) |m| try ed.handleMessage(m);
    try testing.expect(ed.syntax != null);
    try testing.expectEqual(@as(?usize, null), ed.waiting_lang);
}

test "quitting while a language loads frees its result" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.rs", .data = "fn main() {}\n" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "a.rs" });
    defer testing.allocator.free(path);

    var queue = try loop.Queue.init(io);
    defer queue.deinit(testing.allocator);
    var ed = try Editor.init(testing.allocator, io, path, &config.default, try testLangs(), &queue);
    ed.deinit();
}

test "auto-pairs: brackets and quotes pair, closers step over, backspace deletes an empty pair" {
    var ed = try initText("");
    defer ed.deinit();
    try feed(&ed, "if(x");
    try expectText(&ed, "f(x)");
    try feed(&ed, ")[{");
    try expectText(&ed, "f(x)[{}]");
    try testing.expectEqual(@as(usize, 6), ed.cursor.pos);
    try feed(&ed, "}]");
    try testing.expectEqual(@as(usize, 8), ed.cursor.pos);
    try feed(&ed, " \"a\"");
    try expectText(&ed, "f(x)[{}] \"a\"");
    try feed(&ed, " (<bs><bs><esc>");
    try expectText(&ed, "f(x)[{}] \"a\"");

    // A quote after a word character is an apostrophe.
    try feed(&ed, "odon't<esc>");
    try expectText(&ed, "f(x)[{}] \"a\"\ndon't");

    // Undo removes the pair with the rest of the insert, and `.` repeats it.
    try feed(&ed, "ox(1)<esc>u");
    try expectText(&ed, "f(x)[{}] \"a\"\ndon't");
    try feed(&ed, ".");
    try expectText(&ed, "f(x)[{}] \"a\"\ndon't\nx(1)");
}

test "auto-pairs: no pairing inside strings and comments" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const s = \"\"; // c\n" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "a.zig" });
    defer testing.allocator.free(path);
    var ed = try Editor.init(testing.allocator, io, path, &config.default, try testLangs(), null);
    defer ed.deinit();
    try testing.expect(ed.syntax != null);

    try feed(&ed, "f\"a(<esc>");
    try expectText(&ed, "const s = \"(\"; // c");
    try feed(&ed, "A [<esc>");
    try expectText(&ed, "const s = \"(\"; // c [");
    try feed(&ed, "0i(<esc>");
    try expectText(&ed, "()const s = \"(\"; // c [");
}

/// An editor on a temporary file `name` holding `text`, with highlighting
/// loaded from ./runtime on this thread.
fn initFile(tmp: *testing.TmpDir, name: []const u8, text: []const u8) !Editor {
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = text });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(testing.allocator, &.{ dir, name });
    defer testing.allocator.free(path);
    return Editor.init(testing.allocator, io, path, &config.default, try testLangs(), null);
}

test "= reindents from the indent query" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ed = try initFile(&tmp, "a.zig", "fn f() void {\nif (x) {\n    y();\n\n        }\n}\n");
    defer ed.deinit();
    try feed(&ed, "gg=G");
    try expectText(&ed, "fn f() void {\n    if (x) {\n        y();\n\n    }\n}");
    try testing.expectEqual(@as(usize, 0), ed.cursor.pos);

    // `==` on one line and `.` on another.
    try feed(&ed, "jj0d^jj0d^");
    try expectText(&ed, "fn f() void {\n    if (x) {\ny();\n\n}\n}");
    try feed(&ed, "kk==jj.");
    try expectText(&ed, "fn f() void {\n    if (x) {\n        y();\n\n    }\n}");

    // Visual `=`.
    try feed(&ed, "gg0d^j0d^Vk=");
    try expectText(&ed, "fn f() void {\n    if (x) {\n        y();\n\n    }\n}");
}

test "= without indent rules reports it and changes nothing" {
    var ed = try initText("  a\nb");
    defer ed.deinit();
    try feed(&ed, "=j");
    try expectText(&ed, "  a\nb");
    try testing.expect(ed.message_is_error);
}

test "it and at select tag blocks" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ed = try initFile(&tmp, "a.html", "<div><p>hi</p> x</div>\n");
    defer ed.deinit();
    try feed(&ed, "fhdit");
    try expectText(&ed, "<div><p></p> x</div>");
    try feed(&ed, "u0fhdat");
    try expectText(&ed, "<div> x</div>");
    try feed(&ed, "u0fh2dit");
    try expectText(&ed, "<div></div>");
    try feed(&ed, "u0fhvaty");
    try testing.expectEqualStrings("<p>hi</p>", ed.register.items);
}

test "auto-indent on o, O and Enter" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ed = try initFile(&tmp, "a.zig", "fn f() void {\n}\n");
    defer ed.deinit();
    try feed(&ed, "ox();<esc>");
    try expectText(&ed, "fn f() void {\n    x();\n}");
    try feed(&ed, "jOy();<esc>");
    try expectText(&ed, "fn f() void {\n    x();\n    y();\n}");
    try feed(&ed, ".");
    try expectText(&ed, "fn f() void {\n    x();\n    y();\n    y();\n}");

    // A line left blank loses its indent.
    try feed(&ed, "o<esc>");
    try expectText(&ed, "fn f() void {\n    x();\n    y();\n\n    y();\n}");
    try feed(&ed, "ggA<cr><cr>z();<esc>");
    try expectText(&ed, "fn f() void {\n\n    z();\n    x();\n    y();\n\n    y();\n}");
}

test "Enter between brackets puts the closing one on its own line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ed = try initFile(&tmp, "a.zig", "fn f() void \n");
    defer ed.deinit();
    try feed(&ed, "A{<cr>x();<esc>");
    try expectText(&ed, "fn f() void {\n    x();\n}");
}

test "surround: the vim-surround examples" {
    var ed = try initText("\"Hello world!\"");
    defer ed.deinit();
    try feed(&ed, "fwds\"");
    try expectText(&ed, "Hello world!");

    ed.deinit();
    ed = try initText("[123+456]/2");
    try feed(&ed, "f4cs])");
    try expectText(&ed, "(123+456)/2");
    try feed(&ed, "cs)[");
    try expectText(&ed, "[ 123+456 ]/2");
    try feed(&ed, "ds[");
    try expectText(&ed, "123+456/2");

    ed.deinit();
    ed = try initText("if x>3 {");
    try feed(&ed, "fxysW(");
    try expectText(&ed, "if ( x>3 ) {");

    ed.deinit();
    ed = try initText("Hello world!");
    try feed(&ed, "fwysiw)");
    try expectText(&ed, "Hello (world)!");
    // `.` repeats on the word under the cursor.
    try feed(&ed, "0.");
    try expectText(&ed, "(Hello) (world)!");

    ed.deinit();
    ed = try initText("    Hello world!");
    try feed(&ed, "yssB");
    try expectText(&ed, "    {Hello world!}");

    ed.deinit();
    ed = try initText("my $str = whee!;");
    try feed(&ed, "fwvllllS'");
    try expectText(&ed, "my $str = 'whee!';");
    try feed(&ed, "u");
    try expectText(&ed, "my $str = whee!;");
}

test "surround: linewise S, tags, and characters that are not targets" {
    var ed = try initText("a\nb");
    defer ed.deinit();
    try feed(&ed, "VjS}");
    try expectText(&ed, "{\n\ta\n\tb\n}");
    try feed(&ed, "ggds)");
    try expectText(&ed, "{\n\ta\n\tb\n}");
    try feed(&ed, "ysiwt");
    try testing.expect(ed.pending.isEmpty());
    try expectText(&ed, "{\n\ta\n\tb\n}");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var html = try initFile(&tmp, "a.html", "<div><p>Yo!</p></div>\n");
    defer html.deinit();
    try feed(&html, "fYdst");
    try expectText(&html, "<div>Yo!</div>");
    try feed(&html, "cst\"");
    try expectText(&html, "\"Yo!\"");
}

test "Delete in insert mode deletes forward and joins lines" {
    var ed = try initText("ae\u{301}b\ncd");
    defer ed.deinit();
    try feed(&ed, "a<del>");
    try expectText(&ed, "ab\ncd");
    try feed(&ed, "<del><del>x<esc>");
    try expectText(&ed, "axcd");
    try feed(&ed, "A<del><esc>");
    try expectText(&ed, "axcd");
    try feed(&ed, "0.");
    try expectText(&ed, "axcd");
    try feed(&ed, "0i<del><esc>");
    try expectText(&ed, "xcd");
    try feed(&ed, ".");
    try expectText(&ed, "cd");
}

test "paste goes in as is, and . repeats it" {
    var ed = try initText("x");
    defer ed.deinit();
    try feed(&ed, "i");
    try ed.paste("f(\r\n\tb\r");
    try feed(&ed, "<esc>");
    try expectText(&ed, "f(\n\tb\nx");
    try feed(&ed, "G0.");
    try expectText(&ed, "f(\n\tb\nf(\n\tb\nx");

    // Normal mode: at the cursor, one undo step.
    try feed(&ed, "gg0");
    try ed.paste("[]");
    try expectText(&ed, "[]f(\n\tb\nf(\n\tb\nx");
    try testing.expectEqual(@as(usize, 1), ed.cursor.pos);
    try feed(&ed, "u");
    try expectText(&ed, "f(\n\tb\nf(\n\tb\nx");

    // Visual mode: over the selection.
    try feed(&ed, "vl");
    try ed.paste("g");
    try expectText(&ed, "g\n\tb\nf(\n\tb\nx");
    try testing.expectEqual(Mode.normal, ed.mode);
}

test "Ctrl+Shift+C copies to the clipboard, not the registers" {
    var ed = try initText("one two\nthree");
    defer ed.deinit();
    const copy_key: input.Key = .{ .code = .{ .char = 'c' }, .mods = .{ .ctrl = true, .shift = true } };
    try feed(&ed, "yiw");
    try ed.handleKey(copy_key);
    try testing.expectEqualStrings("one two\n", ed.clipboard.items);
    ed.clipboard.clearRetainingCapacity();
    try feed(&ed, "wve");
    try ed.handleKey(copy_key);
    try testing.expectEqualStrings("two", ed.clipboard.items);
    try testing.expectEqual(Mode.normal, ed.mode);
    try testing.expectEqualStrings("one", ed.register.items);
}

/// The languages in ./runtime.
fn testLangs() !language.Languages {
    var diag: language.Diagnostic = .{};
    return language.Languages.init(testing.allocator, testing.io, &.{"runtime"}, null, &diag);
}

test "nix: = keeps let/in, strings and their contents as nixfmt lays them out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const text =
        \\{ pkgs, ... }:
        \\let
        \\  quiet = pkgs.runCommand "q" { } ''
        \\    substituteInPlace $out \
        \\      --replace-fail a b
        \\  '';
        \\in
        \\{
        \\  programs.zsh = {
        \\    enable = true;
        \\    init = ''
        \\      source x
        \\    '';
        \\  };
        \\  value =
        \\    f 1;
        \\}
    ;
    var ed = try initFile(&tmp, "a.nix", text ++ "\n");
    defer ed.deinit();
    try feed(&ed, "gg=G");
    try expectText(&ed, text);
}

test "nix: typing new lines, Tab and Backspace use two spaces" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ed = try initFile(&tmp, "a.nix", "let\n  s = ''\n    a\n  '';\nin\n{\n  e = {\n  };\n}\n");
    defer ed.deinit();
    // In an attrset.
    try feed(&ed, "7Gox = 1;<esc>");
    try expectText(&ed, "let\n  s = ''\n    a\n  '';\nin\n{\n  e = {\n    x = 1;\n  };\n}");
    // Inside a string, after it, and after `in`.
    try feed(&ed, "3Gob<esc>");
    try expectText(&ed, "let\n  s = ''\n    a\n    b\n  '';\nin\n{\n  e = {\n    x = 1;\n  };\n}");
    try feed(&ed, "5Got = 2;<esc>");
    try expectText(&ed, "let\n  s = ''\n    a\n    b\n  '';\n  t = 2;\nin\n{\n  e = {\n    x = 1;\n  };\n}");
    // Tab and Backspace go by two-space stops.
    try feed(&ed, "Go<tab>y<bs><bs><tab><tab>z<esc>");
    try expectText(&ed, "let\n  s = ''\n    a\n    b\n  '';\n  t = 2;\nin\n{\n  e = {\n    x = 1;\n  };\n}\n    z");
    try feed(&ed, "0i <tab><esc>");
    try expectText(&ed, "let\n  s = ''\n    a\n    b\n  '';\n  t = 2;\nin\n{\n  e = {\n    x = 1;\n  };\n}\n      z");
}

test "zig: = keeps zig fmt's layout of containers, calls and continued lines" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const text =
        \\const S = struct {
        \\    a: u8,
        \\
        \\    fn f(
        \\        x: u8,
        \\    ) void {
        \\        try g(
        \\            "a" ++
        \\                "b",
        \\            x,
        \\        );
        \\        const y = if (x)
        \\            1
        \\        else
        \\            2;
        \\        return a and
        \\            b;
        \\    }
        \\};
    ;
    var ed = try initFile(&tmp, "a.zig", text ++ "\n");
    defer ed.deinit();
    try feed(&ed, "gg=G");
    try expectText(&ed, text);
}

test "completion menu: select in place, wrap to the typed text, cancel, accept, and repeat with ." {
    var ed = try initText("x\n");
    defer ed.deinit();
    try feed(&ed, "ofo");
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{"items":[{"label":"foo"},{"label":"fob","insertText":"fobar"}]}
    , .{});
    defer parsed.deinit();
    const start = ed.buf.lineStart(1);
    ed.menu = (try completion.Menu.init(testing.allocator, parsed.value, start)).?;
    try ed.menu.?.filter(testing.allocator, "fo");
    // Equal scores: the labels decide, "fob" first.
    try feed(&ed, "<C-n>");
    try expectText(&ed, "x\nfobar");
    try feed(&ed, "<C-n>");
    try expectText(&ed, "x\nfoo");
    try feed(&ed, "<C-n>");
    try expectText(&ed, "x\nfo");
    try feed(&ed, "<C-p>");
    try expectText(&ed, "x\nfoo");
    // <C-j> and <C-k> move like <C-n> and <C-p>.
    try feed(&ed, "<C-k>");
    try expectText(&ed, "x\nfobar");
    try feed(&ed, "<C-j>");
    try expectText(&ed, "x\nfoo");
    try feed(&ed, "<C-e>");
    try expectText(&ed, "x\nfo");
    try testing.expectEqual(null, ed.menu);

    ed.menu = (try completion.Menu.init(testing.allocator, parsed.value, start)).?;
    try ed.menu.?.filter(testing.allocator, "fo");
    try feed(&ed, "<C-n><C-y>");
    try testing.expectEqual(null, ed.menu);
    try expectText(&ed, "x\nfobar");
    try testing.expectEqual(start + 5, ed.cursor.pos);
    try feed(&ed, "<esc>.");
    try expectText(&ed, "x\nfobar\nfobar");
}

test "]d and [d jump between diagnostics, with counts, without wrapping" {
    // One diagnostic per line: the jumplist keeps one place per line.
    var ed = try initText("aa\nbb\ncc\ndd");
    defer ed.deinit();
    for ([_]usize{ 3, 3, 6, 9 }) |start| {
        try ed.diagnostics.items.append(testing.allocator, .{ .start = start, .end = start + 2, .severity = .warning, .message = try testing.allocator.dupe(u8, "m") });
    }
    try feed(&ed, "]d");
    try testing.expectEqual(@as(usize, 3), ed.cursor.pos);
    // Two that start together are one stop.
    try feed(&ed, "]d");
    try testing.expectEqual(@as(usize, 6), ed.cursor.pos);
    try feed(&ed, "5]d");
    try testing.expectEqual(@as(usize, 9), ed.cursor.pos);
    try feed(&ed, "]d");
    try testing.expectEqual(@as(usize, 9), ed.cursor.pos);
    try testing.expectEqualStrings("no more diagnostics", ed.message.items);
    try feed(&ed, "2[d");
    try testing.expectEqual(@as(usize, 3), ed.cursor.pos);
    try feed(&ed, "<C-o>");
    try testing.expectEqual(@as(usize, 9), ed.cursor.pos);
}

test "diagnostics sent during insert mode wait for Esc, moving with the text meanwhile" {
    var ed = try initText("ab");
    defer ed.deinit();
    try feed(&ed, "i");
    ed.held = .{};
    try ed.held.?.items.append(testing.allocator, .{ .start = 0, .end = 1, .severity = .err, .message = try testing.allocator.dupe(u8, "m") });
    try feed(&ed, "xy");
    try ed.updateSyntax();
    try testing.expectEqual(@as(usize, 0), ed.diagnostics.items.items.len);
    try feed(&ed, "<esc>");
    try testing.expectEqual(null, ed.held);
    // Typed in front of it, so it moved two bytes on.
    try testing.expectEqual(@as(usize, 2), ed.diagnostics.items.items[0].start);
}
