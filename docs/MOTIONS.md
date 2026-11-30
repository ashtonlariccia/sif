# Approved vim commands

Ashton curates this list. Claude Code implements **only** `[x]` items. To propose something, add it under *Proposed* with one line on why.

The list below is a starting draft of common vim commands, all unchecked. Check what you want, and delete what you don't.

## Movement
- [ ] `h j k l`
- [ ] `w b e ge` / `W B E gE`
- [ ] `0 ^ $ g_`
- [ ] `gg G` / `{count}G`
- [ ] `f F t T ; ,`
- [ ] `{ }` (paragraph)
- [ ] `%` (matching bracket)
- [ ] `H M L`
- [ ] `<C-d> <C-u> <C-f> <C-b>`
- [ ] `zz zt zb`
- [ ] `/ ? n N * #`
- [ ] marks: `m{a-z}`, `` `{a-z} ``, `'{a-z}`
- [ ] `<C-o> <C-i>` (jumplist)

## Operators
- [ ] `d c y`
- [ ] `dd cc yy` / `D C Y`
- [ ] `> < =`
- [ ] `gu gU g~ ~`
- [ ] `x X s S r R`
- [ ] `J gJ`
- [ ] `p P`

## Text objects
- [ ] `iw aw iW aW`
- [ ] `is as ip ap`
- [ ] `i( a( i[ a[ i{ a{ i< a<` (+ `ib ab iB aB`)
- [ ] `i" a" i' a' i\` a\``
- [ ] `it at` (tags)
- [ ] tree-sitter: `if af` (function), `ic ac` (class), `ia aa` (argument), `]f [f` jumps — *borrowed behavior, vim-style keys*

## Insert entry
- [ ] `i a I A o O`
- [ ] `gi`
- [ ] insert-mode: `<C-w> <C-u> <C-h>`, `<C-r>{reg}`, `<C-n> <C-p>` (completion)

## Visual
- [ ] `v V <C-v>`
- [ ] `o` (swap ends), `gv`
- [ ] visual-block `I A`

## Edit / history
- [ ] `u <C-r>`
- [ ] `.`
- [ ] registers `"{reg}`
- [ ] macros `q{reg}` / `@{reg}` / `@@`
- [ ] `<C-a> <C-x>`

## Command line
- [ ] `:w :q :wq :x :q! :e {file}`
- [ ] `:{n}` (goto line)
- [ ] `:s` / `:%s` substitute
- [ ] `:noh`

## Sif-specific (Helix-borrowed UI, leader = Space)
- [ ] `<Space>f` file picker
- [ ] `gd` go-to-definition (LSP)
- [ ] `K` hover (LSP)

## Proposed
_(empty)_
