const Color = @import("render/grid.zig").Color;

pub const esc_timeout_ms = 25;
pub const tab_width = 4;
/// Columns per indent level, for `> <` and indent guides. Per file type once
/// the config system exists.
pub const indent_width = tab_width;
pub const indent_guide = "│";

pub const theme = struct {
    pub const text: Color = .default;
    pub const background: Color = .default;
    pub const cursor_line: Color = .{ .rgb = 0x24272e };
    pub const search: Color = .{ .rgb = 0x3e4452 };
    pub const gutter: Color = .{ .rgb = 0x5c6370 };
    pub const indent_guide: Color = .{ .rgb = 0x3b4048 };
    pub const gutter_current: Color = .{ .rgb = 0xabb2bf };
    pub const status_fg: Color = .{ .rgb = 0xabb2bf };
    pub const status_bg: Color = .{ .rgb = 0x2c313a };
    pub const mode_fg: Color = .{ .rgb = 0x1e2127 };
    pub const mode_normal: Color = .{ .rgb = 0x61afef };
    pub const mode_insert: Color = .{ .rgb = 0x98c379 };
    pub const mode_visual: Color = .{ .rgb = 0xc678dd };
    pub const mode_replace: Color = .{ .rgb = 0xe06c75 };
    pub const selection: Color = .{ .rgb = 0x2f4a6d };
    pub const special: Color = .{ .rgb = 0x5c6370 };
    pub const err: Color = .{ .rgb = 0xe06c75 };
};
