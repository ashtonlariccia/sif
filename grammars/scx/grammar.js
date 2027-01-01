// Tree-sitter grammar for SCX, following docs/scx-spec.md (version 0.3).

const NAME = /[A-Za-z_][A-Za-z0-9_-]*/;
const VAR_NAME = /[A-Za-z_][A-Za-z0-9_]*/;

const commaSep = (rule) => optional(seq(rule, repeat(seq(',', rule)), optional(',')));

module.exports = grammar({
  name: 'scx',

  // string_content is external so that the scanner knows when it is inside
  // a string and never reads a # there as a comment. _string_end is the
  // closing quote, or nothing at the end of the line, so an unterminated
  // string stops there (spec section 7). _ref_start is a zero-width
  // token before a reference, refused when the name is followed by `=`: that
  // is the next statement after a half-typed one, not a value.
  // _error_sentinel is never used by the grammar: it is only valid during
  // error recovery.
  externals: ($) => [$.comment, $.block_comment, $.string_content, $._string_end, $._ref_start, $._error_sentinel],

  extras: ($) => [/\s/, $.comment, $.block_comment],

  word: ($) => $.name,

  rules: {
    source_file: ($) => repeat(choice($.setting, $.use_statement)),

    use_statement: ($) => seq('use', '[', commaSep($._import_path), ']', ';'),

    _import_path: ($) => choice($.file_path, $.string),

    file_path: (_) => token(seq(choice('./', '../', '/'), /[^\s,;:\[\]{}"#]+/)),

    setting: ($) => seq(field('path', $.path), '=', field('value', $._value), ';'),

    path: ($) => seq($._part, repeat(seq('.', $._part))),
    _part: ($) => choice($.name, $.string, $.variable),

    _value: ($) => choice(
      $.string,
      $.number,
      $.boolean,
      $.variable,
      $.block,
      $.list,
      $.lookup,
      $.reference,
    ),

    block: ($) => seq('{', repeat($.setting), '}'),

    list: ($) => seq('[', commaSep($._item), ']'),

    _item: ($) => choice(
      $.package,
      $.flag,
      $.string,
      $.reference,
      $.number,
      $.boolean,
      $.variable,
      $.block,
      $.list,
      $.lookup,
    ),

    package: ($) => seq(choice($.reference, $.string), $.flags),

    flags: ($) => seq('[', commaSep(choice($.flag, $.lookup)), ']'),

    flag: ($) => seq(
      alias(choice('+', '-'), $.sign),
      alias(token.immediate(NAME), $.name),
    ),

    lookup: ($) => seq(
      'use',
      field('file', $._import_path),
      ':',
      field('name', alias($._lookup_name, $.path)),
    ),
    _lookup_name: ($) => seq($._ref_part, repeat(seq('.', $._ref_part))),

    reference: ($) => seq($._ref_start, $.name, repeat(seq('.', $._ref_part))),
    _ref_part: ($) => choice($.name, $.string),

    name: (_) => NAME,

    variable: (_) => token(seq('$', VAR_NAME)),

    number: ($) => seq(
      token(/-?[0-9]+/),
      optional(alias(token.immediate(/[A-Za-z]+|%/), $.unit)),
    ),

    boolean: (_) => choice('true', 'false'),

    string: ($) => seq(
      '"',
      repeat(choice($.string_content, $.escape_sequence, $.interpolation)),
      $._string_end,
    ),

    escape_sequence: (_) => token.immediate(/\\./),

    interpolation: (_) => token.immediate(seq('$', VAR_NAME)),
  },
});
