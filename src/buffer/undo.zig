//! Undo history: a copy of the piece list for each step. The add buffer is
//! append-only, so old piece lists stay valid.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Piece = @import("piece_table.zig").Piece;

pub const Snapshot = struct {
    pieces: []Piece,
    len: usize,
    eol: bool,
    empty: bool,
    /// Where the cursor was when this state was left.
    cursor: usize,
    /// Identifies the text state, so a save can be matched against it.
    id: u64,

    pub fn deinit(s: Snapshot, gpa: Allocator) void {
        gpa.free(s.pieces);
    }
};

pub const History = struct {
    undo: std.ArrayList(Snapshot) = .empty,
    redo: std.ArrayList(Snapshot) = .empty,

    pub fn deinit(h: *History, gpa: Allocator) void {
        for (h.undo.items) |s| s.deinit(gpa);
        for (h.redo.items) |s| s.deinit(gpa);
        h.undo.deinit(gpa);
        h.redo.deinit(gpa);
    }

    pub fn clearRedo(h: *History, gpa: Allocator) void {
        for (h.redo.items) |s| s.deinit(gpa);
        h.redo.clearRetainingCapacity();
    }
};
