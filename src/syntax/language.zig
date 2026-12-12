//! Languages from languages.toml, and their grammars and queries, loaded
//! from the runtime directories the first time each is used.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");
const Buffer = @import("../buffer/buffer.zig").Buffer;
const Queue = @import("../loop.zig").Queue;
const toml = @import("../config/toml.zig");
const Theme = @import("../config/theme.zig").Theme;

pub const Language = struct {
    info: *const Info,
    lib: std.DynLib,
    ts: *const c.TSLanguage,
    highlights: ?Query,
    injections: ?Query,
    indents: ?Query,

    fn deinit(l: *Language) void {
        if (l.highlights) |*q| q.deinit();
        if (l.injections) |*q| q.deinit();
        if (l.indents) |*q| q.deinit();
        l.lib.close();
    }
};

/// A `[[language]]` entry of languages.toml.
pub const Info = struct {
    name: []const u8,
    /// runtime/grammars/<grammar>.so, with symbol tree_sitter_<grammar>.
    grammar: []const u8,
    /// `file-types`: extensions or whole file names, and `{ glob = ... }`
    /// patterns.
    file_types: []const []const u8,
    globs: []const []const u8,
    /// `injection-regex`, matched against the whole name an injection gives.
    injection: ?*c.regex_t,
    indent: Indent,
    /// `language-servers`, in order of preference.
    servers: []const Server,
    /// `language-id`, the name servers know the language by: `name` if unset.
    language_id: []const u8,
};

/// A `[language-server]` entry of languages.toml.
pub const Server = struct {
    name: []const u8,
    command: []const u8,
    args: []const []const u8,
};

pub const Indent = struct {
    tab_width: u8 = 4,
    /// One level of indent: a tab, or spaces.
    unit: []const u8 = "\t",
};

/// Where languages.toml is wrong: the file and, for a syntax error, its line.
/// It holds a copy of the path because `Languages.init` frees its own.
pub const Diagnostic = struct {
    buf: [Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,
    line: usize = 0,

    pub fn path(d: *const Diagnostic) []const u8 {
        return d.buf[0..d.len];
    }
};

/// Which query failed to compile, and where in its source.
pub const QueryFailure = struct { kind: Kind = .highlights, offset: u32 = 0 };

/// Every language in languages.toml, each loaded on first use.
pub const Languages = struct {
    /// Searched in order; the first directory holding a file wins.
    runtime: []const []const u8 = &.{},
    /// Where load jobs post their results. Without a queue (in tests),
    /// languages load on the calling thread.
    queue: ?*Queue = null,
    /// Styles highlight captures; null leaves text unstyled.
    theme: ?*const Theme = null,
    infos: []const Info = &.{},
    loaded: []State = &.{},
    /// Holds `infos`, `loaded` and the injection regexes.
    arena: ?std.heap.ArenaAllocator = null,
    regexes: std.ArrayList(*c.regex_t) = .empty,

    const State = union(enum) { unloaded, loading: std.Thread, missing, ok: *Language };

    pub const Lookup = union(enum) { ready: *Language, loading, missing };

    /// Reads languages.toml from each runtime directory, the last first,
    /// then from `config_dir`. Each file's keys replace those of the
    /// language with the same name, and new names add languages.
    pub fn init(gpa: Allocator, io: Io, runtime: []const []const u8, config_dir: ?[]const u8, diag: *Diagnostic) !Languages {
        var ls: Languages = .{ .runtime = runtime, .arena = .init(gpa) };
        errdefer ls.deinit(gpa);
        const arena = ls.arena.?.allocator();
        var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        var entries: std.ArrayList(*toml.Table) = .empty;
        var servers: toml.Table = .empty;
        var i = runtime.len;
        while (i > 0) {
            i -= 1;
            const path = try std.fmt.bufPrint(&path_buf, "{s}/languages.toml", .{runtime[i]});
            _ = try readLanguages(arena, io, path, &entries, &servers, diag);
        }
        if (config_dir) |dir| {
            const path = try std.fmt.bufPrint(&path_buf, "{s}/languages.toml", .{dir});
            _ = try readLanguages(arena, io, path, &entries, &servers, diag);
        }
        const infos = try arena.alloc(Info, entries.items.len);
        for (infos, entries.items) |*info, t| info.* = try ls.parseInfo(arena, t, &servers);
        ls.infos = infos;
        ls.loaded = try arena.alloc(State, infos.len);
        @memset(ls.loaded, .unloaded);
        return ls;
    }

    /// Waits for running load jobs; their results stay in the queue.
    pub fn deinit(ls: *Languages, gpa: Allocator) void {
        for (ls.loaded) |*s| switch (s.*) {
            .ok => |l| discard(gpa, l),
            .loading => |t| t.join(),
            else => {},
        };
        for (ls.regexes.items) |r| c.regfree(r);
        if (ls.arena) |*a| a.deinit();
    }

    pub fn discard(gpa: Allocator, l: *Language) void {
        l.deinit();
        gpa.destroy(l);
    }

    fn parseInfo(ls: *Languages, arena: Allocator, t: *const toml.Table, servers: *const toml.Table) !Info {
        const name = try string(t.get("name") orelse return error.LanguageWithoutName);
        var info: Info = .{
            .name = name,
            .grammar = if (t.get("grammar")) |g| try string(g) else name,
            .file_types = &.{},
            .globs = &.{},
            .injection = null,
            .indent = .{},
            .servers = &.{},
            .language_id = if (t.get("language-id")) |id| try string(id) else name,
        };
        if (t.get("language-servers")) |names| {
            if (names != .array) return error.InvalidLanguages;
            const list = try arena.alloc(Server, names.array.items.len);
            for (list, names.array.items) |*s, n| {
                const server_name = try string(n);
                const def = servers.get(server_name) orelse return error.UnknownLanguageServer;
                if (def != .table) return error.InvalidLanguages;
                var args: std.ArrayList([]const u8) = .empty;
                if (def.table.get("args")) |a| {
                    if (a != .array) return error.InvalidLanguages;
                    for (a.array.items) |arg| try args.append(arena, try string(arg));
                }
                s.* = .{
                    .name = server_name,
                    .command = try string(def.table.get("command") orelse return error.InvalidLanguages),
                    .args = args.items,
                };
            }
            info.servers = list;
        }
        if (t.get("file-types")) |ft| {
            if (ft != .array) return error.InvalidLanguages;
            var types: std.ArrayList([]const u8) = .empty;
            var globs: std.ArrayList([]const u8) = .empty;
            for (ft.array.items) |item| switch (item) {
                .string => |s| try types.append(arena, s),
                .table => |g| try globs.append(arena, try string(g.get("glob") orelse return error.InvalidLanguages)),
                else => return error.InvalidLanguages,
            };
            info.file_types = types.items;
            info.globs = globs.items;
        }
        if (t.get("injection-regex")) |re| {
            const anchored = try std.fmt.allocPrint(arena, "^({s})$", .{try string(re)});
            info.injection = try compileRegex(arena, &ls.regexes, anchored);
        }
        if (t.get("indent")) |ind| {
            if (ind != .table) return error.InvalidLanguages;
            const width = ind.table.get("tab-width") orelse return error.InvalidLanguages;
            if (width != .integer or width.integer < 1 or width.integer > 16) return error.InvalidLanguages;
            info.indent = .{ .tab_width = @intCast(width.integer), .unit = try string(ind.table.get("unit") orelse return error.InvalidLanguages) };
        }
        return info;
    }

    /// The language for a file: by extension or whole name, then by glob.
    pub fn forPath(ls: *const Languages, path: []const u8) ?usize {
        const base = std.fs.path.basename(path);
        const ext = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[dot + 1 ..] else null;
        for (ls.infos, 0..) |l, i| {
            for (l.file_types) |t| {
                if (std.mem.eql(u8, t, base)) return i;
                if (ext) |e| if (std.mem.eql(u8, t, e)) return i;
            }
        }
        for (ls.infos, 0..) |l, i| {
            for (l.globs) |g| {
                if (std.mem.indexOfScalar(u8, g, '/') == null) {
                    if (globMatch(g, base)) return i;
                    continue;
                }
                // Like Helix, a relative glob matches the path from any
                // directory on: `ghostty/config` matches ~/.config/ghostty/config.
                var start: usize = 0;
                while (true) {
                    if (globMatch(g, path[start..])) return i;
                    if (g[0] == '/') break;
                    start = 1 + (std.mem.indexOfScalarPos(u8, path, start, '/') orelse break);
                }
            }
        }
        return null;
    }

    /// The language an injection names: by name, then by injection-regex.
    pub fn forName(ls: *const Languages, name: []const u8, arena: Allocator) !?usize {
        for (ls.infos, 0..) |l, i| if (std.ascii.eqlIgnoreCase(l.name, name)) return i;
        const z = try arena.dupeSentinel(u8, name, 0);
        for (ls.infos, 0..) |l, i| {
            const re = l.injection orelse continue;
            if (c.regexec(re, z.ptr, 0, null, 0) == 0) return i;
        }
        return null;
    }

    /// The language at `index` in `infos`. Loading a grammar and compiling
    /// its queries takes up to about 100 ms, so with a queue it runs on a
    /// worker and the result arrives through `finish`.
    pub fn get(ls: *Languages, gpa: Allocator, io: Io, index: usize) !Lookup {
        switch (ls.loaded[index]) {
            .ok => |l| return .{ .ready = l },
            .missing => return .missing,
            .loading => return .loading,
            .unloaded => {},
        }
        if (ls.queue) |q| {
            _ = try q.reserve(gpa);
            ls.loaded[index] = .{ .loading = try std.Thread.spawn(.{}, loadJob, .{ ls.runtime, gpa, io, index, &ls.infos[index], q }) };
            return .loading;
        }
        var failure: QueryFailure = .{};
        const l = try load(ls.runtime, gpa, io, &ls.infos[index], &failure);
        ls.loaded[index] = if (l) |p| .{ .ok = p } else .missing;
        if (l) |p| ls.style(p);
        return if (l) |p| .{ .ready = p } else .missing;
    }

    /// Takes the result of the load job for `index`: the language, null if
    /// its grammar is not installed, or the job's error.
    pub fn finish(ls: *Languages, index: usize, result: anyerror!?*Language) !?*Language {
        ls.loaded[index].loading.join();
        ls.loaded[index] = .missing;
        const l = (try result) orelse return null;
        ls.loaded[index] = .{ .ok = l };
        ls.style(l);
        return l;
    }

    /// Maps the highlight captures to theme styles, on the main thread.
    fn style(ls: *const Languages, l: *Language) void {
        const t = ls.theme orelse return;
        const q = &(l.highlights orelse return);
        for (q.styles, 0..) |*s, i| s.* = t.highlight(captureName(q.ts, @intCast(i)));
    }

    fn loadJob(runtime: []const []const u8, gpa: Allocator, io: Io, index: usize, info: *const Info, q: *Queue) void {
        var failure: QueryFailure = .{};
        const result = load(runtime, gpa, io, info, &failure);
        q.post(.{ .loaded = .{ .index = index, .result = result, .failure = failure } });
    }

    /// Runs on load jobs, so it reads only its arguments; `runtime` and the
    /// infos are never written after startup.
    fn load(runtime: []const []const u8, gpa: Allocator, io: Io, info: *const Info, failure: *QueryFailure) anyerror!?*Language {
        var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = for (runtime) |dir| {
            const p = try std.fmt.bufPrint(&path_buf, "{s}/grammars/{s}.so", .{ dir, info.grammar });
            Io.Dir.cwd().access(io, p, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            break p;
        } else return null;
        // dlopen reports every failure the same way; the file exists, so
        // it is not a valid shared object.
        var lib = std.DynLib.open(path) catch return error.InvalidGrammar;
        errdefer lib.close();
        var sym_buf: [64]u8 = undefined;
        const sym = try std.fmt.bufPrintSentinel(&sym_buf, "tree_sitter_{s}", .{info.grammar}, 0);
        const func = lib.lookup(*const fn () callconv(.c) *const c.TSLanguage, sym) orelse return error.InvalidGrammar;
        const ts = func();

        const l = try gpa.create(Language);
        errdefer gpa.destroy(l);
        l.* = .{ .info = info, .lib = lib, .ts = ts, .highlights = null, .injections = null, .indents = null };
        l.highlights = try loadQuery(runtime, gpa, io, l, .highlights, failure);
        errdefer if (l.highlights) |*q| q.deinit();
        l.injections = try loadQuery(runtime, gpa, io, l, .injections, failure);
        errdefer if (l.injections) |*q| q.deinit();
        l.indents = try loadQuery(runtime, gpa, io, l, .indents, failure);
        return l;
    }

    fn loadQuery(runtime: []const []const u8, gpa: Allocator, io: Io, l: *const Language, kind: Kind, failure: *QueryFailure) !?Query {
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(gpa);
        if (!try readQuery(runtime, gpa, io, l.info.name, @tagName(kind), &source)) return null;
        failure.* = .{ .kind = kind };
        return try Query.init(gpa, l.ts, source.items, kind, &failure.offset);
    }

    /// Appends runtime/queries/<lang>/<kind>.scm to `out`, with each
    /// `; inherits: a,b` line replaced by those languages' queries.
    /// Returns false if no runtime directory has the file.
    pub fn readQuery(runtime: []const []const u8, gpa: Allocator, io: Io, lang: []const u8, kind: []const u8, out: *std.ArrayList(u8)) !bool {
        var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const text = for (runtime) |dir| {
            const p = try std.fmt.bufPrint(&path_buf, "{s}/queries/{s}/{s}.scm", .{ dir, lang, kind });
            break Io.Dir.cwd().readFileAlloc(io, p, gpa, .unlimited) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
        } else return false;
        defer gpa.free(text);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const prefix = "; inherits:";
            if (std.mem.startsWith(u8, line, prefix)) {
                var names = std.mem.tokenizeAny(u8, line[prefix.len..], ", ");
                while (names.next()) |name| _ = try readQuery(runtime, gpa, io, name, kind, out);
            } else {
                try out.appendSlice(gpa, line);
                try out.append(gpa, '\n');
            }
        }
        return true;
    }
};

/// Appends the `[[language]]` tables of the file at `path` to `entries`,
/// merging one whose name is already there into it, and its
/// `[language-server]` entries to `servers` the same way. False if there is
/// no such file.
fn readLanguages(arena: Allocator, io: Io, path: []const u8, entries: *std.ArrayList(*toml.Table), servers: *toml.Table, diag: *Diagnostic) !bool {
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 22)) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    diag.* = .{ .len = path.len };
    @memcpy(diag.buf[0..path.len], path);
    var tdiag: toml.Diagnostic = .{};
    const doc = toml.parse(arena, text, &tdiag) catch |err| {
        diag.line = tdiag.line;
        return err;
    };
    if (doc.root.get("language-server")) |table| {
        if (table != .table) return error.InvalidLanguages;
        for (table.table.keys(), table.table.values()) |name, v| {
            if (v != .table) return error.InvalidLanguages;
            const entry = try servers.getOrPut(arena, name);
            if (!entry.found_existing or entry.value_ptr.* != .table) {
                entry.value_ptr.* = v;
                continue;
            }
            for (v.table.keys(), v.table.values()) |k, x| try entry.value_ptr.table.put(arena, k, x);
        }
    }
    const list = doc.root.get("language") orelse return true;
    if (list != .array) return error.InvalidLanguages;
    for (list.array.items) |item| {
        if (item != .table) return error.InvalidLanguages;
        const name = try string(item.table.get("name") orelse return error.LanguageWithoutName);
        for (entries.items) |e| {
            if (!std.mem.eql(u8, (e.get("name") orelse continue).string, name)) continue;
            for (item.table.keys(), item.table.values()) |k, v| try e.put(arena, k, v);
            break;
        } else try entries.append(arena, item.table);
    }
    diag.* = .{};
    return true;
}

fn string(v: toml.Value) ![]const u8 {
    return if (v == .string) v.string else error.InvalidLanguages;
}

/// A glob with `*` (any run of characters) and `?` (one character).
fn globMatch(glob: []const u8, text: []const u8) bool {
    if (glob.len == 0) return text.len == 0;
    switch (glob[0]) {
        '*' => {
            var i: usize = 0;
            while (i <= text.len) : (i += 1) if (globMatch(glob[1..], text[i..])) return true;
            return false;
        },
        '?' => return text.len > 0 and globMatch(glob[1..], text[1..]),
        else => return text.len > 0 and text[0] == glob[0] and globMatch(glob[1..], text[1..]),
    }
}

/// Compiles a Rust-syntax regex from Helix as a POSIX extended regex,
/// translating the `\d` and `\w` classes POSIX lacks. `regexes` collects
/// it for `regfree`.
fn compileRegex(arena: Allocator, regexes: *std.ArrayList(*c.regex_t), pattern: []const u8) !*c.regex_t {
    var out: std.ArrayList(u8) = .empty;
    var in_bracket = false;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        const ch = pattern[i];
        if (ch == '\\' and i + 1 < pattern.len and (pattern[i + 1] == 'd' or pattern[i + 1] == 'w')) {
            const class = if (pattern[i + 1] == 'd') "0-9" else "[:alnum:]_";
            if (in_bracket) try out.appendSlice(arena, class) else try out.print(arena, "[{s}]", .{class});
            i += 1;
            continue;
        }
        if (ch == '\\' and i + 1 < pattern.len) {
            try out.appendSlice(arena, pattern[i..][0..2]);
            i += 1;
            continue;
        }
        if (ch == '[' and !in_bracket) {
            in_bracket = true;
        } else if (ch == ']' and in_bracket) {
            in_bracket = false;
        }
        try out.append(arena, ch);
    }
    try out.append(arena, 0);
    const mem = try arena.alignedAlloc(u8, .fromByteUnits(c.SIF_REGEX_ALIGN), c.SIF_REGEX_SIZE);
    const r: *c.regex_t = @ptrCast(mem.ptr);
    if (c.regcomp(r, @ptrCast(out.items.ptr), c.REG_EXTENDED | c.REG_NOSUB) != 0) return error.InvalidRegex;
    try regexes.append(arena, r);
    return r;
}

pub const Kind = enum { highlights, injections, indents };

/// Which children of an injection's content node are part of the injected
/// text (Helix's `injection.include-children` properties).
pub const Children = enum { none, unnamed, all };

pub const Pattern = struct {
    predicates: []Predicate,
    /// `#set!` properties of injection patterns.
    language: ?[]const u8 = null,
    combined: bool = false,
    children: Children = .none,
    /// `#set! "scope"` of indent patterns: whether `@indent` and `@outdent`
    /// apply to the captured node's first line too (`all`), or only to the
    /// lines after it (`tail`). Null means each capture's default.
    scope: ?Scope = null,
};

pub const Scope = enum { all, tail };

const Predicate = struct {
    capture: u32,
    negate: bool,
    check: union(enum) {
        eq: []const u8,
        eq_capture: u32,
        match: *c.regex_t,
        any_of: []const []const u8,
        kind_eq: []const u8,
        /// Both captures start on the same line.
        same_line: u32,
        one_line,
    },
};

pub const Query = struct {
    ts: *c.TSQuery,
    /// Holds `patterns`, `styles` and the compiled regexes.
    arena: std.heap.ArenaAllocator,
    regexes: std.ArrayList(*c.regex_t) = .empty,
    patterns: []Pattern = &.{},
    /// For each capture of a highlights query, its `Theme.highlight` index,
    /// or 0 for none. Set on the main thread by `Languages.style`.
    styles: []u16 = &.{},
    /// Capture ids of `@injection.content` and `@injection.language`.
    content: ?u32 = null,
    language: ?u32 = null,
    /// Capture ids of an indents query.
    indent: ?u32 = null,
    outdent: ?u32 = null,
    indent_always: ?u32 = null,
    outdent_always: ?u32 = null,

    /// Compiles `source`. On a syntax or node-type error, `err_offset` is
    /// set to where in `source` it is.
    pub fn init(gpa: Allocator, lang: *const c.TSLanguage, source: []const u8, kind: Kind, err_offset: *u32) !Query {
        var err_type: c.TSQueryError = c.TSQueryErrorNone;
        const ts = c.ts_query_new(lang, source.ptr, @intCast(source.len), err_offset, &err_type) orelse
            return switch (err_type) {
                c.TSQueryErrorNodeType => error.QueryNodeType,
                c.TSQueryErrorField => error.QueryField,
                c.TSQueryErrorCapture => error.QueryCapture,
                c.TSQueryErrorStructure => error.QueryStructure,
                c.TSQueryErrorLanguage => error.QueryLanguage,
                else => error.QuerySyntax,
            };
        var q: Query = .{ .ts = ts, .arena = .init(gpa) };
        errdefer q.deinit();
        const arena = q.arena.allocator();

        const captures = c.ts_query_capture_count(ts);
        if (kind == .highlights) {
            q.styles = try arena.alloc(u16, captures);
            @memset(q.styles, 0);
        } else {
            for (0..captures) |i| {
                const name = captureName(ts, @intCast(i));
                const id: ?u32 = @intCast(i);
                if (std.mem.eql(u8, name, "injection.content")) q.content = id;
                if (std.mem.eql(u8, name, "injection.language")) q.language = id;
                if (std.mem.eql(u8, name, "indent")) q.indent = id;
                if (std.mem.eql(u8, name, "outdent")) q.outdent = id;
                if (std.mem.eql(u8, name, "indent.always")) q.indent_always = id;
                if (std.mem.eql(u8, name, "outdent.always")) q.outdent_always = id;
            }
        }

        q.patterns = try arena.alloc(Pattern, c.ts_query_pattern_count(ts));
        for (q.patterns, 0..) |*p, i| p.* = try q.parsePattern(@intCast(i));
        return q;
    }

    pub fn deinit(q: *Query) void {
        for (q.regexes.items) |r| c.regfree(r);
        c.ts_query_delete(q.ts);
        q.arena.deinit();
    }

    fn parsePattern(q: *Query, index: u32) !Pattern {
        const arena = q.arena.allocator();
        var count: u32 = 0;
        const steps_ptr = c.ts_query_predicates_for_pattern(q.ts, index, &count);
        const steps = if (count == 0) &[_]c.TSQueryPredicateStep{} else steps_ptr[0..count];
        var pattern: Pattern = .{ .predicates = &.{} };
        var preds: std.ArrayList(Predicate) = .empty;
        var i: usize = 0;
        while (i < steps.len) {
            var end = i;
            while (steps[end].type != c.TSQueryPredicateStepTypeDone) end += 1;
            const args = steps[i + 1 .. end];
            const name = q.stringValue(steps[i].value_id);
            i = end + 1;

            if (std.mem.eql(u8, name, "set!")) {
                const key = q.stringValue(args[0].value_id);
                if (std.mem.eql(u8, key, "injection.language")) {
                    pattern.language = q.stringValue(args[1].value_id);
                } else if (std.mem.eql(u8, key, "injection.combined")) {
                    pattern.combined = true;
                } else if (std.mem.eql(u8, key, "injection.include-children")) {
                    pattern.children = .all;
                } else if (std.mem.eql(u8, key, "injection.include-unnamed-children")) {
                    pattern.children = .unnamed;
                } else if (std.mem.eql(u8, key, "scope")) {
                    pattern.scope = std.meta.stringToEnum(Scope, q.stringValue(args[1].value_id)) orelse return error.UnknownQueryProperty;
                } else return error.UnknownQueryProperty;
                continue;
            }
            // Helix uses `#is-not? local` to skip local variables. Sif does
            // not track locals, so nothing is local and it always holds.
            if (std.mem.eql(u8, name, "is-not?")) continue;

            const negate = std.mem.startsWith(u8, name, "not-");
            const base = if (negate) name[4..] else name;
            const capture = args[0].value_id;
            const rest = args[1..];
            const check: @FieldType(Predicate, "check") = if (std.mem.eql(u8, base, "eq?"))
                if (rest[0].type == c.TSQueryPredicateStepTypeCapture)
                    .{ .eq_capture = rest[0].value_id }
                else
                    .{ .eq = q.stringValue(rest[0].value_id) }
            else if (std.mem.eql(u8, base, "match?"))
                .{ .match = try compileRegex(arena, &q.regexes, q.stringValue(rest[0].value_id)) }
            else if (std.mem.eql(u8, base, "any-of?")) blk: {
                const values = try arena.alloc([]const u8, rest.len);
                for (values, rest) |*v, s| v.* = q.stringValue(s.value_id);
                break :blk .{ .any_of = values };
            } else if (std.mem.eql(u8, base, "kind-eq?"))
                .{ .kind_eq = q.stringValue(rest[0].value_id) }
            else if (std.mem.eql(u8, base, "same-line?"))
                .{ .same_line = rest[0].value_id }
            else if (std.mem.eql(u8, base, "one-line?"))
                .one_line
            else
                return error.UnknownQueryPredicate;
            try preds.append(arena, .{ .capture = capture, .negate = negate, .check = check });
        }
        pattern.predicates = preds.items;
        return pattern;
    }

    fn stringValue(q: *const Query, id: u32) []const u8 {
        var len: u32 = 0;
        const p = c.ts_query_string_value_for_id(q.ts, id, &len);
        return p[0..len];
    }

    /// Whether `m` satisfies its pattern's predicates. Node text is copied
    /// into `arena`.
    pub fn accepts(q: *const Query, m: *const c.TSQueryMatch, buf: *Buffer, arena: Allocator) !bool {
        for (q.patterns[m.pattern_index].predicates) |p| {
            const node = captured(m, p.capture) orelse continue;
            const ok = switch (p.check) {
                .eq => |s| std.mem.eql(u8, try nodeText(buf, arena, node), s),
                .eq_capture => |id| if (captured(m, id)) |other|
                    std.mem.eql(u8, try nodeText(buf, arena, node), try nodeText(buf, arena, other))
                else
                    false,
                .match => |r| c.regexec(r, (try nodeText(buf, arena, node)).ptr, 0, null, 0) == 0,
                .any_of => |values| blk: {
                    const text = try nodeText(buf, arena, node);
                    for (values) |v| {
                        if (std.mem.eql(u8, text, v)) break :blk true;
                    }
                    break :blk false;
                },
                .kind_eq => |k| std.mem.eql(u8, std.mem.span(c.ts_node_type(node)), k),
                .same_line => |id| if (captured(m, id)) |other|
                    c.ts_node_start_point(node).row == c.ts_node_start_point(other).row
                else
                    false,
                .one_line => c.ts_node_start_point(node).row == c.ts_node_end_point(node).row,
            };
            if (ok == p.negate) return false;
        }
        return true;
    }
};

fn captureName(q: *const c.TSQuery, id: u32) []const u8 {
    var len: u32 = 0;
    const p = c.ts_query_capture_name_for_id(q, id, &len);
    return p[0..len];
}

/// Tree-sitter leaves `captures` null for a match with no captures, and
/// slicing a null C pointer panics even at length 0.
pub fn matchCaptures(m: *const c.TSQueryMatch) []const c.TSQueryCapture {
    if (m.capture_count == 0) return &.{};
    return m.captures[0..m.capture_count];
}

/// The first node `m` captured as `id`.
pub fn captured(m: *const c.TSQueryMatch, id: u32) ?c.TSNode {
    for (matchCaptures(m)) |cap| {
        if (cap.index == id) return cap.node;
    }
    return null;
}

/// A node's text, NUL-terminated for regexec.
pub fn nodeText(buf: *Buffer, arena: Allocator, node: c.TSNode) ![:0]const u8 {
    const len = buf.len();
    const start = @min(c.ts_node_start_byte(node), len);
    const end = c.ts_node_end_byte(node);
    var scratch: std.ArrayList(u8) = .empty;
    const text = try buf.table.slice(arena, start, @min(end, len), &scratch);
    const out = try arena.allocSentinel(u8, text.len + @intFromBool(end > len), 0);
    @memcpy(out[0..text.len], text);
    // The parser sees the final newline, which the piece table does not hold.
    if (end > len) out[text.len] = '\n';
    return out;
}

const testing = std.testing;

fn nameOf(ls: *const Languages, i: ?usize) []const u8 {
    return ls.infos[i.?].name;
}

test "languages.toml: file types, globs, injection names and user overrides" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "languages.toml", .data =
        \\[language-server]
        \\nil = { command = "nil", args = ["--verbose"] }
        \\
        \\[[language]]
        \\name = "zig"
        \\indent = { tab-width = 8, unit = "\t" }
        \\
        \\[[language]]
        \\name = "mine"
        \\file-types = ["mn", { glob = "Minefile*" }]
        \\
    });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var diag: Diagnostic = .{};
    var ls = try Languages.init(testing.allocator, testing.io, &.{"runtime"}, dir, &diag);
    defer ls.deinit(testing.allocator);

    try testing.expectEqualStrings("zig", nameOf(&ls, ls.forPath("src/main.zig")));
    try testing.expectEqualStrings("bash", nameOf(&ls, ls.forPath("x.sh")));
    try testing.expectEqualStrings("markdown", nameOf(&ls, ls.forPath("a/PULLREQ_EDITMSG")));
    try testing.expectEqualStrings("mine", nameOf(&ls, ls.forPath("Minefile.lock")));
    try testing.expectEqual(@as(?usize, null), ls.forPath("Makefile"));
    try testing.expectEqualStrings("ghostty", nameOf(&ls, ls.forPath("/home/u/.config/ghostty/config")));
    try testing.expectEqualStrings("ghostty", nameOf(&ls, ls.forPath("ghostty/config")));
    try testing.expectEqual(@as(?usize, null), ls.forPath("/home/u/notghostty/config"));
    try testing.expectEqualStrings("kdl", nameOf(&ls, ls.forPath("niri/config.kdl")));
    try testing.expectEqualStrings("jsonc", nameOf(&ls, ls.forPath("waybar/config.jsonc")));
    const zig = ls.infos[ls.forPath("a.zig").?];
    try testing.expectEqualStrings("\t", zig.indent.unit);
    try testing.expectEqual(@as(u8, 8), zig.indent.tab_width);
    // The override keeps the keys it does not set.
    try testing.expectEqual(@as(usize, 2), zig.file_types.len);
    try testing.expectEqualStrings("    ", ls.infos[ls.forPath("a.rs").?].indent.unit);
    // Server commands come from [language-server]; the user's override wins.
    const nix = ls.infos[ls.forPath("a.nix").?].servers;
    try testing.expectEqual(@as(usize, 2), nix.len);
    try testing.expectEqualStrings("nixd", nix[1].command);
    try testing.expectEqualStrings("nil", nix[0].command);
    try testing.expectEqualStrings("--verbose", nix[0].args[0]);
    const toml_servers = ls.infos[ls.forPath("a.toml").?].servers;
    try testing.expectEqualStrings("stdio", toml_servers[0].args[1]);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("bash", nameOf(&ls, try ls.forName("shell", a)));
    try testing.expectEqualStrings("rust", nameOf(&ls, try ls.forName("rs", a)));
    try testing.expectEqualStrings("markdown.inline", nameOf(&ls, try ls.forName("markdown.inline", a)));
    try testing.expectEqualStrings("c", nameOf(&ls, try ls.forName("c", a)));
    try testing.expectEqualStrings("cpp", nameOf(&ls, try ls.forName("cpp", a)));
    try testing.expectEqual(@as(?usize, null), try ls.forName("cobol", a));
}

test "every curated language loads, and its queries compile against its grammar" {
    const gpa = testing.allocator;
    var diag: Diagnostic = .{};
    var ls = try Languages.init(gpa, testing.io, &.{"runtime"}, null, &diag);
    defer ls.deinit(gpa);
    try testing.expectEqual(@as(usize, 23), ls.infos.len);
    for (ls.infos, 0..) |info, i| {
        const l = switch (try ls.get(gpa, testing.io, i)) {
            .ready => |l| l,
            else => {
                std.debug.print("no grammar for {s} (run `nix develop` to link runtime/grammars)\n", .{info.name});
                return error.MissingGrammar;
            },
        };
        try testing.expect(l.highlights != null);
        // Textobjects are not evaluated; check that their node and field
        // names exist in the grammar.
        {
            const kind = "textobjects";
            var source: std.ArrayList(u8) = .empty;
            defer source.deinit(gpa);
            if (!try Languages.readQuery(ls.runtime, gpa, testing.io, info.name, kind, &source)) continue;
            var err_offset: u32 = 0;
            var err_type: c.TSQueryError = c.TSQueryErrorNone;
            const q = c.ts_query_new(l.ts, source.items.ptr, @intCast(source.items.len), &err_offset, &err_type) orelse {
                std.debug.print("{s}/{s}.scm: error {d} at: {s}\n", .{ info.name, kind, err_type, source.items[err_offset..@min(err_offset + 60, source.items.len)] });
                return error.InvalidQuery;
            };
            c.ts_query_delete(q);
        }
    }
}

test "languages.toml: an earlier runtime directory adds to a later one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "languages.toml", .data =
        \\[[language]]
        \\name = "mine"
        \\file-types = ["mn"]
        \\
    });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var diag: Diagnostic = .{};
    var ls = try Languages.init(testing.allocator, testing.io, &.{ dir, "runtime" }, null, &diag);
    defer ls.deinit(testing.allocator);
    try testing.expectEqualStrings("mine", nameOf(&ls, ls.forPath("a.mn")));
    try testing.expectEqualStrings("zig", nameOf(&ls, ls.forPath("a.zig")));
}

test "languages.toml: the diagnostic keeps the broken file's path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "languages.toml", .data = "[[language]\n" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var diag: Diagnostic = .{};
    try testing.expectError(error.TomlSyntax, Languages.init(testing.allocator, testing.io, &.{"runtime"}, dir, &diag));
    const want = try std.fs.path.join(testing.allocator, &.{ dir, "languages.toml" });
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, diag.path());
    try testing.expectEqual(@as(usize, 1), diag.line);
}

test "a query that fails to compile says where" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "queries/zig");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "queries/zig/highlights.scm", .data = "(identifier) @variable\n(no_such_node) @keyword\n" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var diag: Diagnostic = .{};
    var ls = try Languages.init(testing.allocator, testing.io, &.{ dir, "runtime" }, null, &diag);
    defer ls.deinit(testing.allocator);
    var failure: QueryFailure = .{};
    const info = &ls.infos[ls.forPath("a.zig").?];
    try testing.expectError(error.QueryNodeType, Languages.load(ls.runtime, testing.allocator, testing.io, info, &failure));
    try testing.expectEqual(Kind.highlights, failure.kind);
    try testing.expectEqual(@as(u32, 24), failure.offset);
}

test "languages.toml: a language server without a [language-server] entry is an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "languages.toml", .data =
        \\[[language]]
        \\name = "zig"
        \\language-servers = ["nope"]
        \\
    });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var diag: Diagnostic = .{};
    try testing.expectError(error.UnknownLanguageServer, Languages.init(testing.allocator, testing.io, &.{"runtime"}, dir, &diag));
}

test "regexes translate Rust classes to POSIX" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    var regexes: std.ArrayList(*c.regex_t) = .empty;
    defer {
        for (regexes.items) |r| c.regfree(r);
        arena.deinit();
    }
    const r = try compileRegex(arena.allocator(), &regexes, "^[A-Z][A-Z\\d_]*$");
    try testing.expectEqual(@as(c_int, 0), c.regexec(r, "FOO_1", 0, null, 0));
    try testing.expect(c.regexec(r, "Foo", 0, null, 0) != 0);
    const w = try compileRegex(arena.allocator(), &regexes, "^\\w+Phase$");
    try testing.expectEqual(@as(c_int, 0), c.regexec(w, "build_Phase", 0, null, 0));
    try testing.expect(c.regexec(w, "x-Phase", 0, null, 0) != 0);
}
