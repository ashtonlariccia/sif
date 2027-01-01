; Written for sif (docs/scx-spec.md), not taken from Helix.

[
  (comment)
  (block_comment)
] @comment

(string) @string
(escape_sequence) @constant.character.escape
(interpolation) @variable
(variable) @variable

(number) @constant.numeric
(unit) @type
(boolean) @constant.builtin.boolean

(path (name) @variable.other.member)
(reference) @constant

(flag (sign) @operator)
(flag (name) @attribute)

(file_path) @string.special.path

"use" @keyword
"=" @operator

[ "{" "}" "[" "]" ] @punctuation.bracket
[ ";" "," "." ":" ] @punctuation.delimiter
