# Approved vim commands

Ashton curates this list. Claude Code implements **only** `[x]` items. To propose something, add it under *Proposed* with one line on why.

The list below is a starting draft of common vim commands, all unchecked. Check what you want, and delete what you don't.

## Movement
- [x] `h j k l`
- [x] `w b e ge` / `W B E gE`
- [x] `0 ^ $ g_`
- [x] `gg G` / `{count}G`
- [x] `f F t T ; ,`
- [x] `{ }` (paragraph)
- [x] `%` (matching bracket)
- [x] `H M L`
- [x] `<C-d> <C-u> <C-f> <C-b>`
- [x] `zz zt zb`
- [x] `/ ? n N * #`
- [x] marks: `m{a-z}`, `` `{a-z} ``, `'{a-z}`
- [x] `<C-o> <C-i>` (jumplist)
- [x] arrow keys `<Left> <Right> <Up> <Down>` (normal and visual: `h l k j`; insert: move, starting a new undo step like vim)

## Operators
- [x] `d`
- [x] `c y`
- [x] `dd`
- [x] `cc yy`
- [x] `D C Y` (`Y` is `yy`)
- [x] `> <` (indent with one tab)
- [ ] `=` (M4, needs tree-sitter indents)
- [x] `gu gU g~ ~`
- [x] `x`
- [x] `X s S r R`
- [x] `J gJ`
- [x] `p P`

## Text objects
- [x] `iw aw iW aW`
- [x] `is as ip ap`
- [x] `i( a( i[ a[ i{ a{ i< a<` (+ `ib ab iB aB`)
- [x] `i" a" i' a' i\` a\``
- [ ] `it at` (tags, M4 via tree-sitter)
- [ ] tree-sitter: `if af` (function), `ic ac` (class), `ia aa` (argument), `]f [f` jumps — *borrowed behavior, vim-style keys*

## Insert entry
- [x] `i a I A o O`
- [x] `gi`
- [x] insert-mode: `<C-w> <C-u> <C-h>`
- [ ] insert-mode: `<C-r>{reg}`, `<C-n> <C-p>` (completion, M6)

## Visual
- [x] `v V`
- [ ] `<C-v>`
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
- [x] `:{n}` (goto line)
- [x] `:s` / `:%s` substitute (literal pattern, `g` flag)
- [x] `:noh`

## Sif-specific (Helix-borrowed UI, leader = Space)
- [ ] `<Space>f` file picker
- [ ] `gd` go-to-definition (LSP)
- [ ] `K` hover (LSP)

## Proposed
- visual `u` `U`: lowercase and uppercase the selection (vim's visual forms of `gu` `gU`). Without them, `u` in visual mode does nothing.
