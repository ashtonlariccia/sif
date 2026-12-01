[
  (block)
  (switch_expression)
  (initializer_list)
] @indent

[
  "}"
  "]"
  ")"
] @outdent

; sif: container bodies, argument and parameter lists, a variable's value
; and an operator's right side continued on the next line are indented too.
[
  (struct_declaration)
  (enum_declaration)
  (union_declaration)
  (opaque_declaration)
  (error_set_declaration)
  (call_expression)
  (parameters)
  (variable_declaration)
  (binary_expression)
] @indent
(if_expression "else" @outdent)
