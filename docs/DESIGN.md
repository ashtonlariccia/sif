# Sif — Design

Status: agreed design, v1. Change this doc first, then the code.

## Scope

**In v1:** vim motions and operators (curated, see MOTIONS.md); tree-sitter syntax highlighting and text objects; the Space+f fuzzy file picker with preview; LSP (completion, diagnostics, go-to-definition, hover); auto-pairing.

**Not in v1:** multiple cursors; plugins or scripting; GUI; Windows or macOS; splits and tabs (to decide after M3).

## Source layout

```
src/
  main.zig            entry, arg parsing, runtime path resolution
  defaults.zig        settings not in the config yet
  config/             TOML reader, config.toml, Helix themes
  term/               raw mode, input decoding, kitty keyboard protocol, output
  render/             cell grid, frame diff, UI components (statusline, gutter, picker, popups)
  buffer/             piece table, line index, undo, file I/O, UTF-8 / grapheme helpers
  vim/                key parser, motions, operators, text objects, registers, modes, dot-repeat
  syntax/             tree-sitter loading, highlighting, ts text objects, auto-pair context
  picker/             file walker, .gitignore, fuzzy scorer, preview
  lsp/                JSON-RPC transport, client state, features
  loop.zig            the poll loop and worker message queue
runtime/
  queries/<lang>/     copied from Helix (MPL-2.0), with LICENSE
  languages.toml      Helix's entries for the curated languages (MPL-2.0)
  themes/             Helix themes; catppuccin_mocha is the default
  grammars/           dev-only: locally built parser .so files (git-ignored)
grammars/scx/         SCX's tree-sitter grammar (docs/scx-spec.md), ours, with its generated parser
```

## 1. Text buffer — piece table

- The original file is mmapped read-only. Typed text goes into one append-only *add* buffer per document. Nothing else is allocated per edit.
- The document is a list of pieces `{source: original|add, start, len}`. v1 keeps them in a flat array. Switch to a balanced tree of pieces only if benchmarks on large files show the flat array is slow.
- A **line-start index** is cached and updated incrementally on edit.
- The file's final newline is not stored in the piece table; the buffer keeps it as a flag (vim's `eol`), so a file with and without one round-trips unchanged. `:w` writes a temporary file next to the target and renames it over it, following symlinks.
- **Undo** saves a copy of the piece list per undo step (one insert-mode session = one step, like vim). Redo is a second stack. The add buffer is never compacted while the file is open. Undoing restores the piece list and rebuilds the line index from it (about 1 ms per MB). Each state has an id; `[+]` compares it with the id that was last saved.
- **Marks** (`a`–`z`), the jumplist and the `gi` position are byte offsets kept by the buffer and shifted on every insert and delete. Undo does not restore them; it only keeps them inside the text.
- "No clutter": a document owns exactly two text stores (the mmap and the add buffer) plus its piece list. Closing the document frees all three. Nothing is ever written to disk except on `:w`. No swap files in v1.
- **Positions are byte offsets** into the UTF-8 document. Cursor movement steps by grapheme cluster. Screen columns come from a precomputed display-width table (East Asian wide characters, zero-width combining marks, emoji). Grapheme and width tables are generated from the Unicode Character Database by `zig build gen-unicode` (`tools/gen_unicode.zig`) and checked in. Invalid UTF-8 is shown as `�`, and the original bytes are kept and saved unchanged.
- Tree-sitter reads the document through `TSInput.read`, a callback over the pieces, so the text is never flattened into one string.

## 2. Vim engine

- **Key parser.** One `Pending` struct `{count, register, operator, operator_count, partial_keys}`. Each key either moves this state forward, completes a `Command`, or cancels. Counts multiply (`2d3w` = delete 6 words).
- **Motions** are plain functions: `fn(buf: *Buffer, cur: Cursor, args: Args) !?Range`. `Cursor = {pos, want}` carries the column `j`/`k` aim for; `Args = {count, has_count, op}` says whether a count was typed and whether an operator is pending (`w` stops at end of line under an operator). `Range = {start, end, kind: .charwise|.linewise, inclusive: bool}`; `.blockwise` arrives with visual-block. Motions take `*Buffer` because reading a line may copy it into the buffer's scratch space. A table maps keys to motion functions.
- **Operators** work on a `Region`, the bytes a `Range` covers after vim's inclusive/exclusive rules: `operators.region(buf, range)`, then `fn(buf: *Buffer, region: Region) !usize`, which returns the new cursor. The editor copies the region into the register before `d` or `c` runs.
- **Text objects** (`iw`, `a(`, `i"`, and so on) return a `Range` the same way motions do. `it`/`at` find tag blocks in the syntax tree and return the same `Range`. Only classic vim objects are built (see MOTIONS.md).
- **Dot-repeat** replays the last change `Command` plus the text typed in insert mode, not raw keystrokes.
- **Registers:** unnamed, `0`–`9`, `a`–`z` (uppercase appends), `_`, `+`/`*` for the system clipboard (OSC 52 when running over SSH, `wl-copy` locally). Only the unnamed register exists until the rest are approved in MOTIONS.md.
- **Modes:** normal, insert, visual, visual-line, visual-block, operator-pending, command-line (`:`), and replace.
- Every command must be listed in MOTIONS.md. The engine should make adding one a single table entry plus a function.

## 3. Rendering

- Raw mode, alternate screen, hidden cursor while drawing, 24-bit color.
- Two `Cell` grids `{grapheme, fg, bg, attrs}`: the previous frame and the next. Each frame, compare them and send only the cells that changed in **one** `write()`, wrapped in synchronized output (`CSI ? 2026 h/l`).
- Redraw only when something happened. The loop does nothing while idle.
- **Keyboard:** at startup, query `CSI ? u`. If the terminal answers, enable the kitty keyboard protocol (progressive enhancement flag 1: disambiguate escape codes). Ghostty supports it. Over SSH the escape sequences pass straight through to whatever terminal is on the other end, so the same detection works there. Without kitty support, fall back to legacy decoding with an Esc timeout (default 25 ms; Ashton will make it configurable later). Under tmux, kitty mode only works with `extended-keys` turned on, so the fallback covers that case too.
- Every frame's temporary allocations go in an arena that is reset after `write()`.

## 4. Concurrency

```
main thread: poll([stdin, signalfd(SIGWINCH,SIGTERM...), eventfd(worker wake)])
  └─ owns Editor (buffers, vim state, syntax trees, UI state)
workers → Queue(Message) + eventfd write
  - two threads per LSP server: one reads its stdout, parses and posts each message; one writes what the main thread queued, since a busy server stops reading and a full pipe would block
  - picker: file walk + scoring (cancelled and restarted on each query change)
  - initial parse of files > 128 KB (`defaults.background_parse_bytes`; show plain text until the tree arrives)
```

The main thread sends work to a worker as a message, never as a shared pointer. Data that crosses threads is copied, or ownership is handed over with the message.

## 5. Syntax

- Grammars are shared objects loaded with `dlopen` (`tree_sitter_<lang>` symbol). Queries are Helix's `highlights.scm`, `textobjects.scm`, `indents.scm` and `injections.scm`.
- **Runtime lookup**, first match wins:
  1. `$SIF_RUNTIME`
  2. `$XDG_DATA_HOME/sif/runtime` (default `~/.local/share/sif/runtime`): user-added grammars and queries. It is data, not config, so it stays writable when NixOS manages the config directory.
  3. `<exe dir>/../share/sif/runtime` (the system install from `nix build` / NixOS)
  `zig build` installs `runtime/` (grammars included) to `zig-out/share/sif/runtime`, so development builds find it the same way.
- **languages.toml** is read from every runtime directory, from the last to the first, then from the config directory (§7). Each file's keys replace those of the entry with the same name, and new names add languages. A broken languages.toml is reported in the message line, and sif starts with no languages.
- **Writing a language:** build its grammar with the `tree-sitter` CLI (`tree-sitter build -o ~/.local/share/sif/runtime/grammars/<name>.so`), put its queries in `queries/<name>/` there, and add a `[[language]]` entry to a languages.toml there. `:e` with no file name re-reads every languages.toml, unloads every grammar and query, stops the language servers and reopens the file, so a rebuilt grammar or an edited query shows without restarting. A languages.toml that fails to read leaves everything as it was. A query that fails to compile is reported with the text where it fails.
- **Curated grammars:** the Nix package installs only the languages on the list below, built by nixpkgs at the revisions Helix pins (`helix.tree-sitter-grammars`), so they match both libtree-sitter and the Helix queries. The latest grammars rename nodes the queries use. To add a language, add it to the list in `flake.nix`. SCX is the exception: its grammar is ours, in `grammars/scx`, regenerated with `tree-sitter generate --js-runtime native` and tested with `tree-sitter test` there; `flake.nix` compiles it, and its queries in `runtime/queries/scx/` are sif's own.
  - Initial list (Ashton to edit): zig, rust, c, cpp, nix, bash, python, json, toml, yaml, markdown, lua, go, javascript, typescript, html, css, sql.
- **Highlighting** keeps the full syntax tree for the whole file and runs the highlight query only on the visible byte range. A jump of any size (`G`, `gg`, `/`, go-to-definition) therefore re-runs one query on about one screen of text, so there's no added delay. Edits re-parse incrementally.
  - Deferred optimization: after an edit, re-run the highlight query only on `ts_tree_get_changed_ranges` and keep the other visible styles. Estimated to cut typing from about 0.9 ms to 0.5 ms per key on a 100 KB file. Do it if M6's per-key work pushes typing over 1 ms.
- Injections (for example, code blocks inside Markdown) go in M4 only if they're cheap. Otherwise later.

## 6. Helix-derived features

- **Space+f picker:** walks the directory sif was started from. The walk respects `.gitignore` and `.ignore` files in every directory (not `.git/info/exclude` or the global excludes file) and skips hidden files. The picker browses one directory at a time, starting in the current file's directory when it is below the walked one. With an empty query it lists that directory's entries, built from the walked paths (so empty and fully ignored directories are left out): files first, then directories, each by name ignoring case. Enter or Space on a directory goes into it, and Left goes up, stopping at the walked directory. A query matches every file below the browsed directory with an fzf-style scorer; equal scores fall back to the same order applied level by level. The scoring runs on the worker, which owns the path list, drops stale queries, and sends the best 200 entries every 30 ms during the walk and once per query after it. The preview reads the first 16 KB of the selected file and highlights it on the main thread; for a selected directory it lists the entries, which the worker builds the same way. Directories are drawn in `ui.text.directory`. A status row at the bottom of the list shows the walked directory's absolute path, and one under the preview shows the selected entry's. Enter opens the file in place of the current one, refused with E37 when the buffer has unsaved changes.
- **LSP:** JSON-RPC over stdio, `std.json`. v1 does `initialize`, document sync (incremental), `completion`, `publishDiagnostics`, `definition`, `hover` and `signatureHelp`. The server for each language is the first name in `language-servers` in languages.toml that is on PATH. Diagnostics underline their range in the theme's `diagnostic.*` style; on each line the most severe one colors the line number and shows its message's first line after the text (an "error lens"), in the `error`, `warning`, `info` or `hint` color. They move with edits until the server sends new ones; new ones sent during insert or replace mode are shown on leaving it, like Neovim's default, so they don't flash while a word is half typed. `]d` and `[d` jump to the next and previous one's start. `gd` opens a target in another file in place of the current one, refused with E37 when the buffer has unsaved changes. `K` shows the hover in a popup that any key closes. Typing one of the server's signature help characters (usually `(` and `,`) shows the call's signature on one row over the cursor, the active parameter in `ui.selection`, until `)` or leaving insert mode.
- **Auto-pairs:** `() [] {} "" '' \`\``. Typing over a closing character moves past it instead of doubling it. Backspace deletes the pair when the cursor is between `()`. Tree-sitter decides when not to pair (inside strings and comments, and after a word character for quotes).
- **Auto-indent:** `o`, `O` and Enter indent the new line from the language's `indents.scm` with Helix's default "hybrid" rule: the nearest non-blank line above keeps its indent, and the new line is indented from it by the difference of their levels, one `indent.unit` from languages.toml per level. `=` uses the same rule over its lines and leaves lines inside multi-line strings and comments alone. Enter between `{}`, `()` or `[]` puts the closing bracket on a line of its own. Without an indent query nothing is added, as in vim. Like vim, the added indent is removed if the line is left blank. With a spaces unit, Tab and Backspace move by unit-wide stops (vim's `expandtab` and `softtabstop`).
- **sif's additions to Helix's queries:** Helix never reindents existing lines, so its indent queries leave gaps that `=` exposes. sif appends marked rules at the end of `runtime/queries/nix/indents.scm` (`let … in`, closing `''`, continued bindings) and `runtime/queries/zig/indents.scm` (container bodies, calls, parameters, continued declarations and operators, `else` of an `if` expression). Helix's own lines are unchanged.
- **Completion menu** (M6): popup driven by LSP completions. It is requested when a word's first character or one of the server's trigger characters is typed, or with `<C-n>` when no menu is open, and then filtered on sif's side as the word grows, like Helix; it closes when the cursor leaves the word. A reply that comes after the cursor left the word is dropped. It opens with nothing selected, so typing, Enter and Esc work as without it. Vim's keys: `<C-n>`/`<C-p>` (or `<C-j>`/`<C-k>`) select an item and insert it in place, going back to the typed text after the last one, `<C-y>` accepts (with the item's extra edits), `<C-e>` cancels and restores the typed text. Any other key, Enter and Esc included, accepts the selected item and then does its usual job. `.` repeats the completed word.

## 7. Config

- **Where:** the config directory is the first that exists of `$XDG_CONFIG_HOME/sif` (or `~/.config/sif`) and `/etc/sif`. On NixOS, a module puts the config in `/etc/sif` and links `~/.config/sif` and `/root/.config/sif` to it.
- **config.toml**, with Helix's key names: `theme` (default `catppuccin_mocha`), `[editor] line-number` (`relative` or `absolute`) and `cursorline`, `[editor.cursor-shape] normal`, `insert` and `select` (`block`, `bar`, `underline`, `hidden`). Unknown keys and bad values are reported in the message line, and the defaults stay.
- **Themes** are Helix theme files (`inherits`, `[palette]`, scopes), looked up in `<config dir>/themes/`, then `runtime/themes/`. The UI uses the `ui.*` scopes. Line numbers, the statusline and the message line are bold; the file's text is styled by the theme alone. A block cursor is drawn into its cell with `ui.cursor.primary.<mode>`; a bar or underline cursor is the terminal's, colored with that scope's `bg` (OSC 12).
- **languages.toml** in the config directory changes or adds languages after the runtime's (§5). `indent` (`tab-width`, `unit`) drives `> < =` and auto-indent. Tabs are still drawn 4 columns wide everywhere.
- **Clipboard:** Ctrl+Shift+C copies the visual selection, or the cursor's line, to the system clipboard (OSC 52); the registers are separate. Ctrl+Shift+V is the terminal's paste, taken as bracketed paste and inserted as is.

## Milestones

| # | Deliverable | Done when |
|---|---|---|
| M0 | Repo, flake, `build.zig`, CI-less `zig build test` | `nix develop && zig build run` prints a version |
| M1 | Terminal layer: raw mode, input decoding (kitty + legacy), cell grid + diff, poll loop, resize | A test screen redraws on resize and quits on `q`; idle CPU 0% |
| M2 | Piece table, open/save, normal + insert, basic motions (hjkl, w/b/e, 0/$, gg/G), statusline, line numbers | Ashton can edit and save a real file |
| M3 | Full vim grammar from MOTIONS.md: operators, counts, text objects, visual modes, registers, undo/redo, dot-repeat, `:` commands, search | Ashton's daily editing works without falling back to vim |
| M4 | Tree-sitter: highlighting, ts text objects, auto-pairs, `nix build` installs grammars | Highlighting on all curated langs; jump latency unchanged |
| M5 | Space+f picker with preview | Picker results < 50 ms on a 10k-file repo |
| M6 | LSP: diagnostics, completion menu, goto-def, hover | Works with zls and rust-analyzer |
| M7 | Config (§7): config.toml, Helix themes (catppuccin_mocha default), per-language indentation from languages.toml | Sif looks like Ashton's Helix setup; config errors show in the message line |

The order after M4 is M7, then M5, then M6.

Each milestone ends with the performance numbers from CLAUDE.md and at most three suggested Helix features.
