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
- [x] `=` (M4, needs tree-sitter indents)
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
- [x] `it at` (tags, M4 via tree-sitter)
- [ ] tree-sitter: `if af` (function), `ic ac` (class), `ia aa` (argument), `]f [f` jumps — *borrowed behavior, vim-style keys*

## Surround (vim-surround, see its `:h surround`)
- [x] `ds{target}` `cs{target}{replacement}`: targets `( ) b { } B [ ] r < > a`, `' " `` ` ``, `t`; an opening bracket also trims the white space inside
- [x] `ys{motion}{replacement}` `yss{replacement}`, visual `S{replacement}` (linewise puts the marks on their own lines)
- [ ] replacements that prompt: `t` `<` (tags), `f` `F` (function call); and `yS` `ySS` `cS` `gS`, insert-mode `<C-g>s`

## Insert entry
- [x] `i a I A o O`
- [x] `gi`
- [x] insert-mode: `<C-w> <C-u> <C-h>`
- [ ] insert-mode: `<C-r>{reg}`
- [x] insert-mode completion (M6): the LSP popup opens by itself as you type, nothing selected; `<C-n> <C-p>` (or `<C-j> <C-k>`, sif's addition) select and insert an item (`<C-n>` also asks for the menu when none is open), `<C-y>` accepts, `<C-e>` cancels and restores the typed text; any other key, Esc and Enter included, keeps the selected item and does its usual job

## Visual
- [x] `v V`
- [x] `<C-v>`
- [x] `o` (swap ends), `gv`
- [x] visual `u` `U`
- [x] visual-block `I A`

## Edit / history
- [x] `u <C-r>`
- [x] `.`
- [ ] registers `"{reg}`
- [ ] macros `q{reg}` / `@{reg}` / `@@`
- [ ] `<C-a> <C-x>`

## Command line
- [x] `:w :q :wq :x :q! :e {file}`
- [x] `:e` with no file name: reopen the file, reloading languages.toml, grammars and queries
- [x] `:{n}` (goto line)
- [x] `:s` / `:%s` substitute (literal pattern, `g` flag)
- [x] `:noh`

## Sif-specific (Helix-borrowed UI, leader = Space)
- [x] `<Space>f` file picker: opens in the current file's directory; type to filter, `<C-n>`/`<C-p>`, `<C-j>`/`<C-k>` or Up/Down to move, Enter opens a file or goes into a directory (Space too while the query is empty), Left goes up a directory, Esc closes; Space alone does nothing
- [x] `<Space>|` toggles a ruler on display column 80, the full height of the text area; off at start
- [x] `gd` go-to-definition (LSP)
- [x] `K` hover (LSP)
- [x] `]d` `[d` next / previous diagnostic (LSP), with a count; no wrapping

## Clipboard (not vim: the terminal convention)
- [x] Ctrl+Shift+C: copy the visual selection, or the cursor's line, to the system clipboard (OSC 52); the registers are not touched
- [x] Ctrl+Shift+V: the terminal's paste (bracketed paste), inserted as is in every mode

## Proposed
