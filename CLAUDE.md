# CLAUDE.md — Sif

Sif is a terminal text editor written in Zig. Its commands and motions come only from vim. Its UI and the way it is built underneath (tree-sitter, LSP, picker) are modeled on Helix. The binary is `sf`.

Priorities, in order: **fast, lightweight, simple.** If a feature works against these, flag it before building it.

Read `docs/DESIGN.md` before you write any code. It is the source of truth for architecture. `docs/MOTIONS.md` is the list of vim commands Ashton has approved.

## Toolchain

- **Zig 0.17, pinned** through `flake.nix` (`zig_0_17`, `zls_0_17`). Run `nix develop` to get the toolchain.
- 0.16 broke a lot of the standard library and 0.17 keeps those changes. It has the `std.Io` interface, and `main` takes `std.process.Init` ("juicy main"). Most Zig code you've seen is 0.15 or older (`std.io.getStdOut()`, `GeneralPurposeAllocator` boilerplate in main, and so on). **Don't write from memory.** When you're unsure of an API, look in the 0.17 std source at the `std_dir` that `zig env` prints.
- For terminal and event-loop syscalls (`poll`, `signalfd`, `eventfd`, `ioctl` for the window size, `termios`), call `std.os.linux` directly. v1 runs on **Linux only**.
- Tree-sitter: link nixpkgs' `libtree-sitter` and import its header through `b.addTranslateC` (`src/syntax/c.h`, imported as `c`); 0.17 has no `@cImport`. Don't vendor it or write bindings.

## Hard rules

1. **Vim commands only.** Implement only what `docs/MOTIONS.md` lists as approved. Don't add Helix keybindings, Helix selection-first editing, or motions that aren't on the list. To propose one, add it to the "Proposed" section of MOTIONS.md and ask.
2. **No multiple cursors.** One cursor, plus vim's visual, visual-line and visual-block modes.
3. **The main thread owns all editor state.** Workers (LSP, picker, big initial parses) never touch it. They send messages through a queue and wake the main loop with an `eventfd`. No mutexes on editor state.
4. **No fixed frame rate.** Redraw only after input, a resize, or a worker message.
5. **Every allocation has an obvious owner.** Long-lived data uses the general-purpose allocator. Each frame's temporary data goes in a per-frame arena that is reset after drawing. Buffers own their memory. Tests run with `std.testing.allocator`, so leaks fail the build.
6. **Each milestone ends in a usable build.** Don't start the next milestone until the current one builds, passes its tests, and Ashton has tried it.
7. **No new dependencies** beyond libc and libtree-sitter without asking.
8. **Files under `runtime/queries/` come from Helix (MPL-2.0).** Keep their license headers and `runtime/queries/LICENSE`. Don't reformat them.

## Suggesting Helix features

Don't build Helix features that aren't on the plan. At the end of each milestone, if a Helix feature would fit naturally right then (for example: diagnostics gutter, jumplist UI, `gr` references picker, inlay hints, surround via tree-sitter), list at most three with a one-line cost estimate each, and let Ashton pick.

## Commands

```sh
nix develop                 # toolchain shell
zig build                   # debug build
zig build run -- <file>     # run against ./runtime (dev mode)
zig build test              # all unit tests
zig build -Doptimize=ReleaseFast
nix build                   # system package: bin/sf + share/sif/runtime
```

## Performance budgets (check at every milestone)

- Cold start to first frame on a 1 MB file: **< 30 ms** (ReleaseFast). Measure with `hyperfine`.
- Keypress to written frame: **< 1 ms** typical, never > 16 ms.
- Resident memory with a 1 MB file open and no LSP: **< 20 MB** without highlighting. With highlighting the syntax tree alone is about 35 MB per MB of source; the budget for highlighted files is set after the stress tests.
- Report these numbers in each milestone summary.

## Style

- One concept per file, roughly. `src/buffer/piece_table.zig`, `src/vim/motions.zig`, and so on.
- Put tests in the same file as the code (`test "..." {}` blocks). Every motion and operator gets tests.
- Prefer plain structs and functions. Use generics or comptime tricks only where they remove real duplication.
- Don't write commit messages, READMEs or comments longer than they need to be.
