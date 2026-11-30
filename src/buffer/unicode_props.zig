//! Per-codepoint properties stored in unicode_tables.zig. Shared with
//! tools/gen_unicode.zig, so changing the layout means regenerating.

pub const Props = packed struct(u16) {
    gcb: Gcb = .other,
    incb: InCb = .none,
    ext_pict: bool = false,
    /// Terminal columns: 0, 1 or 2.
    width: u2 = 1,
    _: u7 = 0,

    pub const Gcb = enum(u4) {
        other,
        cr,
        lf,
        control,
        extend,
        zwj,
        regional_indicator,
        prepend,
        spacing_mark,
        l,
        v,
        t,
        lv,
        lvt,
    };

    pub const InCb = enum(u2) { none, linker, consonant, extend };
};
