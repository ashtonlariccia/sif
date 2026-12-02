//! sif's side of one language server: the `initialize` handshake, what the
//! server said it can do, keeping it in step with the open document, and
//! answers to the requests it sends.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;
const build_options = @import("build_options");
const Server = @import("server.zig").Server;
const Queue = @import("../loop.zig").Queue;
const language = @import("../syntax/language.zig");
const buffer = @import("../buffer/buffer.zig");
const Encoding = buffer.Encoding;

/// Written as `{}`; an empty anonymous struct is a tuple, written as `[]`.
const empty: struct {} = .{};

pub const Client = struct {
    server: *Server,
    /// The `[language-server]` name, for messages.
    name: []const u8,
    /// The language it serves, an index into `Languages.infos`.
    lang: usize,
    state: enum { initializing, ready } = .initializing,
    init_id: i64,
    /// How the server counts columns: it picks from the encodings offered.
    encoding: Encoding = .utf16,
    /// What the server wants sent when a document changes.
    sync: enum { none, full, incremental } = .none,
    /// Whether the server completes, and the characters besides those of
    /// words that ask it to; owned by the server's allocator.
    completes: bool = false,
    triggers: []u8 = &.{},
    /// The characters that ask for signature help, or update it; owned
    /// by the server's allocator.
    signature_triggers: []u8 = &.{},

    pub const Event = union(enum) {
        none,
        /// The handshake is over: documents can be opened.
        ready,
        /// `initialize` failed with this text, which lives as long as the
        /// message.
        failed: []const u8,
        /// `publishDiagnostics` params, which live as long as the message.
        diagnostics: std.json.Value,
        /// The answer to a request sif sent: its result, or the server's
        /// error text. Both live as long as the message.
        response: struct { id: i64, result: std.json.Value, err: ?[]const u8 },
    };

    /// Starts the server and sends `initialize` with `root` (an absolute
    /// directory) as the workspace.
    pub fn start(gpa: Allocator, io: Io, queue: *Queue, lang: usize, s: language.Server, root: []const u8) !Client {
        const server = try Server.start(gpa, io, queue, s);
        errdefer server.stop();
        const uri = try fileUri(gpa, root);
        defer gpa.free(uri);
        const id = try server.request("initialize", .{
            .processId = linux.getpid(),
            .clientInfo = .{ .name = "sif", .version = build_options.version },
            .rootUri = uri,
            .capabilities = .{
                .general = .{ .positionEncodings = &[_][]const u8{ "utf-8", "utf-16" } },
                .textDocument = .{
                    .synchronization = .{ .didSave = true },
                    .publishDiagnostics = empty,
                    .completion = .{ .completionItem = .{ .snippetSupport = false } },
                    .hover = .{ .contentFormat = &[_][]const u8{ "plaintext", "markdown" } },
                    .definition = empty,
                    .signatureHelp = .{ .signatureInformation = .{ .parameterInformation = .{ .labelOffsetSupport = true } } },
                },
            },
        });
        return .{ .server = server, .name = s.name, .lang = lang, .init_id = id };
    }

    pub fn stop(c: *Client) void {
        c.server.gpa.free(c.triggers);
        c.server.gpa.free(c.signature_triggers);
        c.server.stop();
    }

    /// Handles one message from the server.
    pub fn handle(c: *Client, msg: std.json.Value) !Event {
        const id = field(msg, "id");
        if (field(msg, "method")) |method| {
            if (method != .string) return error.BadMessage;
            // Requests from the server get an empty answer: sif has no
            // settings to give and does not show progress. Notifications
            // sif does not use are dropped.
            if (id) |i| {
                try c.answer(i, method.string, field(msg, "params"));
                return .none;
            }
            if (std.mem.eql(u8, method.string, "textDocument/publishDiagnostics")) {
                return .{ .diagnostics = field(msg, "params") orelse return error.BadMessage };
            }
            return .none;
        }
        const i = id orelse return error.BadMessage;
        // sif's requests all have integer ids.
        if (i != .integer) return error.BadMessage;
        const err: ?[]const u8 = if (field(msg, "error")) |e| blk: {
            const text = field(e, "message") orelse return error.BadMessage;
            break :blk if (text == .string) text.string else return error.BadMessage;
        } else null;
        if (i.integer != c.init_id) return .{ .response = .{
            .id = i.integer,
            .result = field(msg, "result") orelse .null,
            .err = err,
        } };
        if (err) |text| return .{ .failed = text };
        const caps = field(field(msg, "result") orelse return error.BadMessage, "capabilities") orelse return error.BadMessage;
        if (field(caps, "positionEncoding")) |enc| {
            if (enc == .string and std.mem.eql(u8, enc.string, "utf-8")) c.encoding = .utf8;
        }
        // A number, or an object whose `change` is that number.
        const kind = if (field(caps, "textDocumentSync")) |s| if (s == .object) field(s, "change") else s else null;
        if (kind) |k| if (k == .integer) {
            c.sync = switch (k.integer) {
                1 => .full,
                2 => .incremental,
                else => .none,
            };
        };
        if (field(caps, "completionProvider")) |cp| {
            c.completes = true;
            if (field(cp, "triggerCharacters")) |tc| {
                if (tc != .array) return error.BadMessage;
                var list: std.ArrayList(u8) = .empty;
                errdefer list.deinit(c.server.gpa);
                // Only single ASCII characters can be typed as one key.
                for (tc.array.items) |t| {
                    if (t == .string and t.string.len == 1) try list.append(c.server.gpa, t.string[0]);
                }
                c.triggers = try list.toOwnedSlice(c.server.gpa);
            }
        }
        if (field(caps, "signatureHelpProvider")) |sp| {
            var list: std.ArrayList(u8) = .empty;
            errdefer list.deinit(c.server.gpa);
            for ([_][]const u8{ "triggerCharacters", "retriggerCharacters" }) |name| {
                const tc = field(sp, name) orelse continue;
                if (tc != .array) return error.BadMessage;
                for (tc.array.items) |t| {
                    if (t == .string and t.string.len == 1) try list.append(c.server.gpa, t.string[0]);
                }
            }
            c.signature_triggers = try list.toOwnedSlice(c.server.gpa);
        }
        try c.server.notify("initialized", empty);
        c.state = .ready;
        return .ready;
    }

    pub fn didOpen(c: *Client, uri: []const u8, language_id: []const u8, text: []const u8) !void {
        if (c.sync == .none) return;
        try c.server.notify("textDocument/didOpen", .{ .textDocument = .{
            .uri = uri,
            .languageId = language_id,
            .version = 0,
            .text = text,
        } });
    }

    /// Sends the buffer's recorded changes, or, for a server that only
    /// takes whole documents, the whole of `text`.
    pub fn didChange(c: *Client, uri: []const u8, version: i64, changes: []const buffer.Change, text: []const u8) !void {
        const doc = .{ .uri = uri, .version = version };
        switch (c.sync) {
            .none => {},
            .full => try c.server.notify("textDocument/didChange", .{
                .textDocument = doc,
                .contentChanges = &[_]struct { text: []const u8 }{.{ .text = text }},
            }),
            .incremental => {
                const Json = struct { range: struct { start: Position, end: Position }, text: []const u8 };
                const list = try c.server.gpa.alloc(Json, changes.len);
                defer c.server.gpa.free(list);
                for (list, changes) |*j, ch| j.* = .{
                    .range = .{ .start = .{ .line = ch.start.row, .character = ch.start.col }, .end = .{ .line = ch.end.row, .character = ch.end.col } },
                    .text = ch.text,
                };
                try c.server.notify("textDocument/didChange", .{ .textDocument = doc, .contentChanges = list });
            },
        }
    }

    pub fn didSave(c: *Client, uri: []const u8) !void {
        if (c.sync == .none) return;
        try c.server.notify("textDocument/didSave", .{ .textDocument = .{ .uri = uri } });
    }

    /// Asks for the definition of the symbol at `pos` (in `encoding`);
    /// returns the request's id.
    pub fn definition(c: *Client, uri: []const u8, pos: buffer.Point) !i64 {
        return c.server.request("textDocument/definition", positionParams(uri, pos));
    }

    /// Asks for completions at `pos`, typed after `trigger` if one of the
    /// trigger characters was typed; returns the request's id.
    pub fn completion(c: *Client, uri: []const u8, pos: buffer.Point, trigger: ?u8) !i64 {
        const p = positionParams(uri, pos);
        if (trigger) |t| {
            const ch = [1]u8{t};
            return c.server.request("textDocument/completion", .{
                .textDocument = p.textDocument,
                .position = p.position,
                .context = .{ .triggerKind = 2, .triggerCharacter = &ch },
            });
        }
        return c.server.request("textDocument/completion", .{
            .textDocument = p.textDocument,
            .position = p.position,
            .context = .{ .triggerKind = 1 },
        });
    }

    /// Asks for the signature of the call around `pos`; returns the
    /// request's id.
    pub fn signatureHelp(c: *Client, uri: []const u8, pos: buffer.Point) !i64 {
        return c.server.request("textDocument/signatureHelp", positionParams(uri, pos));
    }

    /// Asks for the hover text at `pos`; returns the request's id.
    pub fn hover(c: *Client, uri: []const u8, pos: buffer.Point) !i64 {
        return c.server.request("textDocument/hover", positionParams(uri, pos));
    }

    pub fn didClose(c: *Client, uri: []const u8) !void {
        if (c.sync == .none) return;
        try c.server.notify("textDocument/didClose", .{ .textDocument = .{ .uri = uri } });
    }

    fn answer(c: *Client, id: std.json.Value, method: []const u8, params: ?std.json.Value) !void {
        if (std.mem.eql(u8, method, "workspace/configuration")) {
            // One null per item asked for.
            const items = field(params orelse return error.BadMessage, "items") orelse return error.BadMessage;
            if (items != .array) return error.BadMessage;
            const nulls = try c.server.gpa.alloc(?u8, items.array.items.len);
            defer c.server.gpa.free(nulls);
            @memset(nulls, null);
            return c.server.respond(id, nulls);
        }
        try c.server.respond(id, null);
    }
};

const Position = struct { line: usize, character: usize };

fn positionParams(uri: []const u8, pos: buffer.Point) struct { textDocument: struct { uri: []const u8 }, position: Position } {
    return .{ .textDocument = .{ .uri = uri }, .position = .{ .line = pos.row, .character = pos.col } };
}

/// An LSP `Position`, as a row and a column in the server's encoding.
pub fn position(v: ?std.json.Value) !buffer.Point {
    const line = field(v orelse return error.BadMessage, "line") orelse return error.BadMessage;
    const character = field(v.?, "character") orelse return error.BadMessage;
    if (line != .integer or character != .integer or line.integer < 0 or character.integer < 0) return error.BadMessage;
    return .{ .row = @intCast(line.integer), .col = @intCast(character.integer) };
}

pub const Location = struct { uri: []const u8, pos: buffer.Point };

/// The first place a `definition` result points to: a `Location`, a
/// `LocationLink`, or a list of either. Null if there is none.
pub fn location(result: std.json.Value) !?Location {
    const first = switch (result) {
        .null => return null,
        .array => |a| if (a.items.len == 0) return null else a.items[0],
        else => result,
    };
    const uri = field(first, "uri") orelse field(first, "targetUri") orelse return error.BadMessage;
    const range = field(first, "range") orelse field(first, "targetSelectionRange") orelse return error.BadMessage;
    if (uri != .string) return error.BadMessage;
    return .{ .uri = uri.string, .pos = try position(field(range, "start")) };
}

/// The text of a `hover` result, owned by the caller; null if there is
/// none. Markdown is kept as written, except for code fence lines.
pub fn hoverText(gpa: Allocator, result: std.json.Value) !?[]u8 {
    const contents = field(result, "contents") orelse return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const parts: []const std.json.Value = if (contents == .array) contents.array.items else &.{contents};
    for (parts) |part| {
        // A string, or an object with a `value`: MarkupContent or a
        // language-tagged MarkedString.
        const text = if (part == .string) part else field(part, "value") orelse return error.BadMessage;
        if (text != .string) return error.BadMessage;
        var lines = std.mem.splitScalar(u8, text.string, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```")) continue;
            if (out.items.len > 0) try out.append(gpa, '\n');
            try out.appendSlice(gpa, line);
        }
    }
    const trimmed = std.mem.trim(u8, out.items, "\n");
    if (trimmed.len == 0) {
        out.deinit(gpa);
        return null;
    }
    const copy = try gpa.dupe(u8, trimmed);
    out.deinit(gpa);
    return copy;
}

/// A signature to show: its label, owned, and the byte range of the
/// active parameter in it.
pub const Signature = struct {
    label: []u8,
    active: ?[2]usize,

    pub fn deinit(s: Signature, gpa: Allocator) void {
        gpa.free(s.label);
    }
};

/// The active signature of a `signatureHelp` result; null if there is
/// none. Parameter offsets in the label count in `enc`.
pub fn signature(gpa: Allocator, result: std.json.Value, enc: Encoding) !?Signature {
    const sigs = field(result, "signatures") orelse return null;
    if (sigs != .array) return error.BadMessage;
    const list = sigs.array.items;
    if (list.len == 0) return null;
    const sig = list[@min(try index(field(result, "activeSignature")) orelse 0, list.len - 1)];
    const label = field(sig, "label") orelse return error.BadMessage;
    if (label != .string) return error.BadMessage;
    const text = label.string;
    var active: ?[2]usize = null;
    const param = try index(field(sig, "activeParameter")) orelse try index(field(result, "activeParameter"));
    const params = field(sig, "parameters");
    if (param != null and params != null and params.? == .array and param.? < params.?.array.items.len) {
        const pl = field(params.?.array.items[param.?], "label") orelse return error.BadMessage;
        switch (pl) {
            .string => |s| if (std.mem.indexOf(u8, text, s)) |i| {
                active = .{ i, i + s.len };
            },
            .array => |a| {
                if (a.items.len != 2) return error.BadMessage;
                const from = try index(a.items[0]) orelse return error.BadMessage;
                const to = try index(a.items[1]) orelse return error.BadMessage;
                active = .{ byteOffset(text, from, enc), byteOffset(text, to, enc) };
            },
            else => return error.BadMessage,
        }
    }
    return .{ .label = try gpa.dupe(u8, text), .active = active };
}

/// A non-negative integer, or null if `v` is absent or null.
fn index(v: ?std.json.Value) !?usize {
    const x = v orelse return null;
    return switch (x) {
        .null => null,
        .integer => |i| if (i >= 0) @intCast(i) else error.BadMessage,
        else => error.BadMessage,
    };
}

/// The byte offset in `text` of `units` code units of `enc`, clamped.
fn byteOffset(text: []const u8, units: usize, enc: Encoding) usize {
    if (enc == .utf8) return @min(units, text.len);
    var n: usize = 0;
    for (text, 0..) |byte, i| {
        if (byte & 0xc0 == 0x80) continue;
        if (n >= units) return i;
        n += if (byte >= 0xf0) 2 else 1;
    }
    return text.len;
}

/// The path of a `file://` URI, owned by the caller.
pub fn uriPath(gpa: Allocator, uri: []const u8) ![]u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return error.NotAFile;
    const raw = try gpa.dupe(u8, uri[prefix.len..]);
    defer gpa.free(raw);
    return gpa.dupe(u8, std.Uri.percentDecodeInPlace(raw));
}

/// The field `name` of `v`, if `v` is an object that has it.
pub fn field(v: std.json.Value, name: []const u8) ?std.json.Value {
    return if (v == .object) v.object.get(name) else null;
}

/// `path` (absolute) as a `file://` URI, owned by the caller.
pub fn fileUri(gpa: Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "file://");
    for (path) |b| {
        if (std.ascii.isAlphanumeric(b) or std.mem.indexOfScalar(u8, "-._~/", b) != null) {
            try out.append(gpa, b);
        } else try out.print(gpa, "%{X:0>2}", .{b});
    }
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

test "file URIs escape what is not unreserved, and decode back" {
    const uri = try fileUri(testing.allocator, "/home/a b/c#1/é.zig");
    defer testing.allocator.free(uri);
    try testing.expectEqualStrings("file:///home/a%20b/c%231/%C3%A9.zig", uri);
    const path = try uriPath(testing.allocator, uri);
    defer testing.allocator.free(path);
    try testing.expectEqualStrings("/home/a b/c#1/é.zig", path);
    try testing.expectError(error.NotAFile, uriPath(testing.allocator, "untitled:1"));
}

test "an empty params object is written as {}" {
    const json = try std.json.Stringify.valueAlloc(testing.allocator, .{ .a = empty }, .{});
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"a\":{}}", json);
}

test "definition results: a location, a link, a list, or none" {
    const cases = [_]struct { json: []const u8, uri: ?[]const u8, row: usize = 0, col: usize = 0 }{
        .{ .json = "null", .uri = null },
        .{ .json = "[]", .uri = null },
        .{ .json = "{\"uri\":\"file:///a\",\"range\":{\"start\":{\"line\":3,\"character\":4},\"end\":{\"line\":3,\"character\":5}}}", .uri = "file:///a", .row = 3, .col = 4 },
        .{ .json = "[{\"targetUri\":\"file:///b\",\"targetRange\":{},\"targetSelectionRange\":{\"start\":{\"line\":1,\"character\":2},\"end\":{\"line\":1,\"character\":3}}}]", .uri = "file:///b", .row = 1, .col = 2 },
    };
    for (cases) |t| {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, t.json, .{});
        defer parsed.deinit();
        const loc = try location(parsed.value);
        if (t.uri) |u| {
            try testing.expectEqualStrings(u, loc.?.uri);
            try testing.expectEqual(buffer.Point{ .row = t.row, .col = t.col }, loc.?.pos);
        } else try testing.expectEqual(null, loc);
    }
}

test "hover text from markup, marked strings, or none" {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{"contents":{"kind":"markdown","value":"```zig\nfn f() void\n```\n\nDoes f."}}
    , .{});
    defer parsed.deinit();
    const text = (try hoverText(testing.allocator, parsed.value)).?;
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("fn f() void\n\nDoes f.", text);

    const list = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{"contents":[{"language":"rust","value":"let x"},"note"]}
    , .{});
    defer list.deinit();
    const joined = (try hoverText(testing.allocator, list.value)).?;
    defer testing.allocator.free(joined);
    try testing.expectEqualStrings("let x\nnote", joined);

    const none = try std.json.parseFromSlice(std.json.Value, testing.allocator, "null", .{});
    defer none.deinit();
    try testing.expectEqual(null, try hoverText(testing.allocator, none.value));
}

test "signature help: the active parameter by its text or by offsets" {
    const by_text = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{"signatures":[{"label":"fn add(a: i32, b: i32) i32","parameters":[{"label":"a: i32"},{"label":"b: i32"}]}],"activeParameter":1}
    , .{});
    defer by_text.deinit();
    const s = (try signature(testing.allocator, by_text.value, .utf8)).?;
    defer s.deinit(testing.allocator);
    try testing.expectEqualStrings("b: i32", s.label[s.active.?[0]..s.active.?[1]]);

    // UTF-16 offsets, past a character outside the BMP.
    const by_offsets = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{"signatures":[{"label":"f(😀, x)","parameters":[{"label":[2,4]},{"label":[6,7]}],"activeParameter":1}]}
    , .{});
    defer by_offsets.deinit();
    const t = (try signature(testing.allocator, by_offsets.value, .utf16)).?;
    defer t.deinit(testing.allocator);
    try testing.expectEqualStrings("x", t.label[t.active.?[0]..t.active.?[1]]);

    const none = try std.json.parseFromSlice(std.json.Value, testing.allocator, "null", .{});
    defer none.deinit();
    try testing.expectEqual(null, try signature(testing.allocator, none.value, .utf8));
}
