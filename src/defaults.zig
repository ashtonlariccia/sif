//! Settings that are not in the config yet.

pub const esc_timeout_ms = 25;
/// Files larger than this are parsed on a worker so the first frame does
/// not wait for the tree. Parsing takes about 130 ms per MB.
pub const background_parse_bytes = 128 * 1024;
/// How wide a tab is drawn.
pub const tab_width = 4;
/// Lines one mouse wheel step scrolls.
pub const wheel_lines = 3;
