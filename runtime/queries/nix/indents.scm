[
  (indented_string_expression)
  (string_expression)

  ; these are all direct parents of (binding_set)
  (attrset_expression)
  (let_attrset_expression)
  (rec_attrset_expression)
  (let_expression)

  (list_expression)
  (parenthesized_expression)
] @indent


(if_expression [ "if" "then" "else" ] @align)

[
  "}"
  "]"
  ")"
] @outdent

; sif: `in`, the body of a `let`, and the closing '' of an indented string
; line up with the line they belong to.
(let_expression "in" @outdent)
(let_expression body: (_) @outdent)
(indented_string_expression "''" @outdent)
; sif: a binding's value continued on the next line is indented.
(binding) @indent
