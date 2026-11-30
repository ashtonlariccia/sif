# Approved vim commands

Ashton curates this list. Claude Code implements **only** `[x]` items. To propose something, add it under *Proposed* with one line on why.

The list below is a starting draft of common vim commands, all unchecked. Check what you want, and delete what you don't.

## Movement
- [x] `h j k l`
- [x] `w b e ge` / `W B E gE`
- [x] `0 ^ $ g_`
- [x] `gg G` / `{count}G`
- [ ] `f F t T ; ,`
- [ ] `{ }` (paragraph)
- [ ] `%` (matching bracket)
- [ ] `H M L`
- [ ] `<C-d> <C-u> <C-f> <C-b>`
- [ ] `zz zt zb`
- [x] `/ ? n N * #`
- [ ] marks: `m{a-z}`, `` `{a-z} ``, `'{a-z}`
- [ ] `<C-o> <C-i>` (jumplist)

## Operators
- [x] `d`
- [x] `c y`
- [x] `dd`
- [x] `cc yy`
- [ ] `D C Y`
- [ ] `> < =`
- [ ] `gu gU g~ ~`
- [x] `x`
- [ ] `X s S r R`
- [ ] `J gJ`
- [x] `p P`

## Text objects
- [ ] `iw aw iW aW`
- [ ] `is as ip ap`
- [ ] `i( a( i[ a[ i{ a{ i< a<` (+ `ib ab iB aB`)
- [ ] `i" a" i' a' i\` a\``
- [ ] `it at` (tags)
- [ ] tree-sitter: `if af` (function), `ic ac` (class), `ia aa` (argument), `]f [f` jumps — *borrowed behavior, vim-style keys*

## Insert entry
- [x] `i a I A o O`
- [ ] `gi`
- [ ] insert-mode: `<C-w> <C-u> <C-h>`, `<C-r>{reg}`, `<C-n> <C-p>` (completion)

## Visual
- [ ] `v V <C-v>`
- [ ] `o` (swap ends), `gv`
- [ ] visual-block `I A`

## Edit / history
- [x] `u <C-r>`
- [x] `.`
- [ ] registers `"{reg}`
- [ ] macros `q{reg}` / `@{reg}` / `@@`
- [ ] `<C-a> <C-x>`

## Command line
- [x] `:w :q :wq :x :q! :e {file}`
- [ ] `:{n}` (goto line)
- [ ] `:s` / `:%s` substitute
- [x] `:noh`

## Sif-specific (Helix-borrowed UI, leader = Space)
- [ ] `<Space>f` file picker
- [ ] `gd` go-to-definition (LSP)
- [ ] `K` hover (LSP)

## Proposed
_(empty)_
