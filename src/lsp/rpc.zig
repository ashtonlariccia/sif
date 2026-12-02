//! LSP base protocol: each JSON-RPC message is a `Content-Length` header,
//! a blank line, then that many bytes of JSON.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Reads one message and returns its body, owned by the caller. Null at the
/// end of the stream.
pub fn read(r: *Io.Reader, gpa: Allocator) !?[]u8 {
    var len: ?usize = null;
    while (true) {
        const line = try r.takeDelimiter('\n') orelse return null;
        const header = std.mem.trimEnd(u8, line, "\r");
        if (header.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, header, ':') orelse return error.BadHeader;
        if (std.ascii.eqlIgnoreCase(header[0..colon], "Content-Length")) {
            len = try std.fmt.parseInt(usize, std.mem.trim(u8, header[colon + 1 ..], " "), 10);
        }
    }
    return try r.readAllocAll(gpa, len orelse return error.NoContentLength);
}

/// Appends `body`, framed, to `out`.
pub fn append(gpa: Allocator, out: *std.ArrayList(u8), body: []const u8) !void {
    try out.print(gpa, "Content-Length: {d}\r\n\r\n", .{body.len});
    try out.appendSlice(gpa, body);
}

const testing = std.testing;

test "reads framed messages and stops at the end" {
    var r: Io.Reader = .fixed("Content-Length: 7\r\nContent-Type: x\r\n\r\n{\"a\":1}content-length:2\r\n\r\n{}");
    const a = (try read(&r, testing.allocator)).?;
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("{\"a\":1}", a);
    const b = (try read(&r, testing.allocator)).?;
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("{}", b);
    try testing.expectEqual(null, try read(&r, testing.allocator));
}

test "a header without a length is an error" {
    var r: Io.Reader = .fixed("Content-Type: x\r\n\r\n{}");
    try testing.expectError(error.NoContentLength, read(&r, testing.allocator));
}

test "frames a message" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try append(testing.allocator, &out, "{}");
    try testing.expectEqualStrings("Content-Length: 2\r\n\r\n{}", out.items);
}
