# SCX language specification

Version 0.3 (draft). The language is still being designed, and anything here may change.

SCX is the configuration language of the Scorpion Linux distribution. One set of `.scx` files describes a whole system: packages, services, users, firewall, disks and boot. The main file is `/etc/scorpion/config.scx`. `scx rebuild` builds the system from it, and `scx check` checks it without building.

SCX only holds data. It has no functions, loops, conditions or arithmetic.

Words in this document:

- **must** / **error**: a file that breaks the rule is invalid, and the checker reports an error.
- **Checker**: whatever applies these rules. `scx check` and the language server `scx-lsp` both do.
- **(D1)**, **(D2)**, ...: a small point the answers didn't cover, where this draft took the stricter option. They are listed in "Decisions taken in the draft" at the end.

### Changes from 0.2

- Nothing is pending any more.
- `system.memorySwap` takes `%` or a size.
- Ranges in the schema (`min=`, `max=`), and `%` is always 1 to 100 (E31).
- `every = "month"` needs `at`. `at` values are checked as `"HH:MM"` (E32).
- Group and user name clashes (E33, E34). `users.root` is allowed.
- A lookup that gives a list is spliced into any list.
- No variables in import or lookup paths (E30). A stray `$` in a string is S19.
- How a file is checked depends on how its root uses it (§3.10). New W04 and H01.
- `+x` with `-x` is an error (E35); the same flag twice is a warning (W03).
- `scx-lsp` carries a built-in schema; Scorpion's file and `--schema` override it.
- `"git"` and `git` are the same package.

### Changes from 0.1

- Names start with a letter or `_`. Variable names use only letters, digits and `_`. A package whose name starts with a digit is written in quotes.
- Lookups are values and work anywhere a value does, with dotted names after `:`. E21 (lookup outside a flag list) is gone.
- A fixed set of units. Escapes `\"`, `\\`, `\$`. Negative whole numbers.
- Import paths may start with `./`, `../` or `/`, or be quoted.
- Users are strings; only `tmp.user.<name>` is bare. Groups come from the schema, declarations, and one per user.
- Services must be configured to be referenced. `waitFor` can name a `dinit.service`.
- Lists join in reading order, within a file too.
- Defaults in the schema, including conditional ones. Trigger rules for `every` and `at`.
- `beforeApply` is now `beforeRebuild`.
- New diagnostics: S18, E14 (new meaning), E21–E29, W02's flags rule (E28).

## 1. Lexical structure

A file is UTF-8 text. Outside strings and comments, only ASCII is allowed.

### 1.1 Whitespace and newlines

Space, tab, CR and LF separate tokens and mean nothing else. Newlines matter in one place only: block comment markers (§1.2).

### 1.2 Comments

- `#` starts a line comment that runs to the end of the line. It is not a comment inside a string.
- A **block comment** starts with a line whose only content, apart from spaces and tabs, is `#-`, and ends with the next line whose only content is `-#`. Both marker lines belong to the comment.
- `#-` or `-#` with anything else on its line is not a marker. `#-----` and `#- note` are ordinary line comments.
- Block comments don't nest. A `#-` line inside a block comment is part of the comment.
- A block comment that reaches the end of the file is an error (S02). It still runs to the end of the file.
- A `-#` line outside a block comment is an error (S03).

### 1.3 Tokens

```ebnf
letter      = "A".."Z" | "a".."z" ;
digit       = "0".."9" ;

NAME        = ( letter | "_" ) { letter | digit | "-" | "_" } ;
VAR_NAME    = ( letter | "_" ) { letter | digit | "_" } ;
VARIABLE    = "$" VAR_NAME ;
FLAG        = ( "+" | "-" ) NAME ;
NUMBER      = [ "-" ] digit { digit } [ unit ] ;
unit        = letter { letter } | "%" ;
STRING      = '"' { str_char | escape | interp } '"' ;
str_char    = any character except '"', "\", "$" and newline ;
escape      = '\"' | "\\" | "\$" ;
interp      = "$" VAR_NAME ;
FILE_PATH   = ( "./" | "../" | "/" ) path_char { path_char } ;
path_char   = any character except whitespace, ",", ";", ":", "[", "]",
              "{", "}", '"', "#" ;
PUNCT       = "=" | ";" | "." | "," | ":" | "{" | "}" | "[" | "]" ;
KEYWORD     = "use" | "true" | "false" ;          (* a NAME with this text *)
```

Rules the lexer follows:

- Longest match. `linux-zen` is one NAME. `14d` is one NUMBER with unit `d`. `256MB` is one NUMBER with unit `MB`.
- A NAME whose text is a keyword is that keyword. `use`, `true` and `false` can't be names. A quoted part (`."use"`) can.
- `-` followed by a digit starts a NUMBER (`-1`).
- `+` or `-` followed by a letter or `_` is a FLAG, but only where a list item or flag item starts (after `[` or `,`). Anywhere else it is an error (S05).
- `FILE_PATH` is only produced right after `use`, or after `[`/`,` inside a `use [ ... ]` statement.
- Strings can't span lines. A newline before the closing `"` ends the string with an error (S01).
- Inside a string, `$` starts a variable and the name is the longest VAR_NAME after it: `"$myUser-backup"` is `$myUser` followed by `-backup`. A `$` not followed by a letter or `_` is an error (S19) that suggests `\$`.
- Any `\` other than `\"`, `\\` and `\$` is an error (S04).
- The lexer accepts any letters as a unit. The checker allows only the units in §3.3 (E21). So `7zip` lexes as the number `7` with unit `zip`; a package with that name is written `"7zip"`.

## 2. Grammar

```ebnf
file        = { statement } EOF ;
statement   = use_stmt | setting ;

use_stmt    = "use" "[" [ import_path { "," import_path } [ "," ] ] "]" ";" ;
import_path = FILE_PATH | STRING ;

setting     = path "=" value ";" ;
path        = part { "." part } ;
part        = NAME | STRING | VARIABLE ;

value       = STRING
            | NUMBER
            | "true" | "false"
            | VARIABLE
            | block
            | list
            | lookup
            | reference ;

block       = "{" { setting } "}" ;

list        = "[" [ item { "," item } [ "," ] ] "]" ;
item        = ( reference | STRING ) [ flags ]
            | FLAG
            | NUMBER | "true" | "false" | VARIABLE
            | block | list | lookup ;

flags       = "[" [ flag_item { "," flag_item } [ "," ] ] "]" ;
flag_item   = FLAG | lookup ;

lookup      = "use" import_path ":" ref_part { "." ref_part } ;

reference   = NAME { "." ref_part } ;
ref_part    = NAME | STRING ;
```

Notes:

- `use_stmt` is a statement and only appears at the top level of a file. `use [ ... ];` inside a block is an error (S14).
- `use ./a.scx;` is an error (S18) that suggests `use [ ./a.scx ];`. A lookup written as a statement (`use ./f.scx : vim;`) is S18 too.
- A quoted import path must start with `./`, `../` or `/` (S16). It is the way to write a path with a space or a `:` in it: `use [ "./my file.scx" ];`.
- Import paths and lookup paths can't use variables (E30): the variables come from the imported files, so the import graph would depend on itself. A quoted path is not interpolated, and a `$` in any import path, quoted or not, is E30 (D1). `\$` in a quoted path is a literal `$`.
- `flags` only follows a reference or string inside a list. `shell = zsh [ +x ];` is a syntax error (S12). Whether the item before the flags is a package is checked later (E19).
- The first part of a reference is a NAME, so a value that starts with `"` is always a STRING. In a `package` position, a string names a package (§3.6).
- A trailing comma is allowed once. `[ a,, b ]` and `[ , a ]` are errors (S09).
- An empty list `[ ]` and an empty block `{ }` are valid.
- Strings in paths and references interpolate variables like any other string: `sites."$domain".root`.

## 3. Meaning

### 3.1 Files and the import graph

- **Root file.** To check a file, the checker walks up from the file's own folder to the nearest folder that contains `config.scx`, and that file is the root. `scx check` and `scx rebuild` use `/etc/scorpion/config.scx`. If no root is found, the file is checked alone (§3.10).
- **`use [ p1, p2 ];`** imports each file whole. A path that starts with `./` or `../` is relative to the folder of the file that contains the statement; a path that starts with `/` is absolute. The path is then made canonical (symlinks resolved). Two paths that resolve to the same file are the same file.
- **Whole files (W).** W is the root file plus every file reachable from it through `use` statements.
- **Each file loads once.** A file imported a second time is not loaded again, and the second `use` entry gets a warning (W01).
- **Reading order.** The root file is read from top to bottom, and an imported file's contents count as sitting where its `use` statement is, in the order the statement lists them. A file imported twice sits at its first `use`. Reading order decides the order of joined lists (§3.4) and which place a diagnostic calls "first".
- **Import cycles.** A `use` entry that names a file already on the current import path (the chain of imports from the root to the file being read) is an error (E16) at that entry. The file is not read again there, and everything else is checked as usual.
- **Missing files.** A path that doesn't exist or can't be read is an error (E15) at the path.
- **Lookup files (L).** A file named by a lookup and not in W. Its settings never become part of the system. It may have any top-level names, and unknown-setting checks don't apply to it. It may use the variables of W, but may not define variables (E23) or contain `use [ ... ];` statements (E24). It may contain lookups.
- A file in W that is also named by a lookup follows the rules for W, and lookups into it still work.

### 3.2 Settings and blocks

A setting assigns a value to a path. A block is shorthand for a common path prefix:

```
a = { b = 1; c = { d = 2; }; };
```

means exactly

```
a.b = 1;
a.c.d = 2;
```

Flattening a statement produces:

- one **leaf** for every path whose value is not a block (`a.b`, `a.c.d`), and
- one **node** for every path whose value is a block (`a`, `a.c`), and for every prefix of a leaf's path (`a` and `a.c` above, from the second form too).

An empty block only produces a node: `users.guest = { };` declares the user `guest` with defaults.

Path parts compare by their text after variables are substituted. `users.ashton`, `users."ashton"` and `users.$myUser` (with `vars.myUser = "ashton"`) are the same path.

### 3.3 Values

| Written | Value |
|---|---|
| `"text"` | string, after escapes and interpolation |
| `42`, `-1`, `14d`, `50%` | number: a whole number and an optional unit |
| `true`, `false` | boolean |
| `$name` | the variable's value |
| `{ ... }` | block (§3.2) |
| `[ ... ]` | list |
| `git`, `my-packages.my-tool`, `services.openssh`, `dinit.service.my-bot`, `tmp.user.bot` | reference (§3.6) |
| `ripgrep [ +debug ]`, `"7zip" [ -gui ]` | package with flags (§3.7) |
| `+python`, `-x11` | flag (§3.7) |
| `use ./f.scx : vim` | lookup (§3.8) |

**Units.** These are the only units. They are case-sensitive.

| Group | Units |
|---|---|
| time | `s` seconds, `m` minutes, `h` hours, `d` days, `w` weeks |
| size | `KB`, `MB`, `GB`, `TB`, counted in 1024s (`1KB` = 1024 bytes) |
| share | `%` |

Any other unit is an error (E21). Which units a setting takes comes from its schema type (§4.2).

### 3.4 Merging

All leaves and nodes from every file in W form one tree. For each path:

- Set once: that value.
- Set more than once, every time to a list: the lists are **joined** in reading order (§3.1), whether the settings are in one file or several.
- Set more than once, at least once to a non-list: error E04, reported at every place after the first. The message names the first place.
- A leaf in one place and a node in another (`a = 1;` and `a.b = 2;`): error E05.
- Nodes never conflict with each other. `users.guest = { };` and `users.guest.shell = zsh;` together are fine.

### 3.5 Variables

- A variable is defined by a leaf `vars.<name> = value;` (or `vars = { name = value; };`) in a file of W. The name must be a VAR_NAME: letters, digits and `_`, starting with a letter or `_` (E22).
- All files in W share one set of variables, and lookup files can use them. Order doesn't matter: a variable can be used before its definition, or in another file.
- A variable holds a plain value: a string, number or boolean. A list, block, reference or lookup is an error (E11).
- A variable can't refer to another variable. `$` in a `vars` value is an error (E29). `\$` is a literal `$` there as anywhere.
- Defining the same variable twice is E04, like any other single value.
- Using a variable that isn't defined is an error (E10), wherever it is used.

Where a variable can be used:

- **As a value** (`allowedUsers = [ $myUser ];`): replaced by its value.
- **As a path part** (`users.$myUser`): replaced by its value, which must be a string (E12).
- **Inside a string** (`"/home/$myUser"`): replaced by its text. A number keeps its unit (`14d`), a boolean becomes `true` or `false`.

### 3.6 References and names

A reference is resolved by these rules, first match wins:

1. A **special name** from the schema: `network.online`, or `tmp.user.<name>` with any `<name>`.
2. `services.<name>`: a service Scorpion ships. If the schema has no `services.<name>`, it is E13 (unknown service). If the config has no setting under `services.<name>` (block or path form), it is E14 (shipped but not configured).
3. `dinit.service.<name>`: a service the user defines. It must have a setting under `dinit.service.<name>` in the config (E13).
4. Two parts, and the first names an entry of `inputs`: a package from that repo.
5. One part: a package from Scorpion's own repo.
6. Otherwise: E13. A two-part reference whose first part is not an input gets the message that the repo is unknown.

Package names aren't checked against a package index; the checker has none. In a `package` position:

- a string names a package from Scorpion's own repo (`"7zip"`, `"python3.12"`). Any package may be quoted, and `"git"` and `git` are the same package, in every check,
- a number gets E02 with a hint to quote it (`7zip` lexes as a number).

Users and groups are strings, never bare names:

- A **user** is a string naming a declared user (`users.<name>`) or `"root"`, which always exists. Where the type is `account`, a `tmp.user.<name>` reference is also accepted. Anything else is E18.
- A **group** exists if it is built in (a `group` line in the schema), declared under `groups`, or named after a declared user (every user gets a group with their own name). Anything else is E13.

Name clashes between users and groups:

- `groups.<name>` where `users.<name>` is declared is E33: that group is created automatically.
- `groups.<name>` where `<name>` is a built-in group is E33 too (D2).
- `users.<name>` where `<name>` is a built-in group is E34, since the user's own group would clash with it. `users.root` is the exception: it is allowed, so root's shell and ssh keys can be set.

Which kinds of value a setting accepts comes from its schema type (§4.2). The wrong kind is E02. `allowedServices` naming a `dinit.service` is E02 with a message saying user services have no ports.

### 3.7 Packages and flags

- A package in a list may be followed by a flag list: `ripgrep [ +debug, -x11 ]`. `+` turns a flag on and `-` turns it off. Flag names aren't checked.
- After lookups are spliced in, `+x` and `-x` on one package is an error (E35), and the same flag twice is a warning (W03).
- Flags on an item that isn't a package is E19.
- A flag list item is a FLAG or a lookup. A lookup in a flag list must produce a list of flags (E20), and its flags are spliced in where the lookup stands: `vim [ use ./flags.scx : vim ]` with `vim = [ +python, -x11 ];` means `vim [ +python, -x11 ]`.
- A FLAG may also be an item of a plain list. That is how a lookup file holds flags for a flag list (as in `flags.scx`). A list of flags set on a setting whose type isn't a flag list is E02.
- **Same package from two repos.** A package's identity is the text of its last part, quoted or not. If package values anywhere in W (every setting of type `package` or `list(package)`, after joining) name the same package from two different repos, that is E07, reported at the second one and naming the first. Scorpion's own repo counts as a repo: `git` and `my-packages.git` conflict.
- **Same package twice in one list** (after joining, same repo): a warning (W02) if both have the same set of flags, after lookups are spliced in. If the sets differ, it is an error (E28). No flags at all is the empty set, so `git` and `git [ +x ]` differ.

### 3.8 Lookups

`use ./flags.scx : vim` loads `./flags.scx` (resolved like `use` paths, §3.1) and takes the value at the path `vim` in that file. The name after `:` may be dotted and reach into blocks: `use ./f.scx : editors.vim`, `use ./boot.scx : kernel.sysctl."vm.swappiness"`.

- The value is the merged value of that path within that one file: lists set twice there are joined, and a node gives a block.
- A lookup is a value and can appear anywhere a value can. A lookup that gives a block, used as a setting's value, sets the settings of that block under the setting's path.
- A lookup that gives a list, used as an item of a list (a flag list or a plain list), is spliced in: its items take the lookup's place. `system.packages = [ git, use ./p.scx : extra ];` with `extra = [ zsh ];` means `[ git, zsh ]`. A lookup that gives anything else is one item.
- The file doesn't exist: E15. It has no such path: E17.
- The looked-up file is parsed and checked for syntax errors. Those are reported in that file, not at the lookup.
- The value is used with the variables of W substituted.
- Lookups can lead to other lookups. A lookup that leads back to itself is E25, at the lookup that closes the cycle.

### 3.9 Defaults and cross-setting rules

Defaults come from the schema (`default` lines, §4.1). The checker fills them in before the rules below run. Defaults don't create nodes: `users.guest = { };` gets `canLogin = true`, but no user appears because of a default.

These rules are checked on the merged tree of W:

- **Forbidden pairs** (`forbid` lines): `system.edition.kind = "desktop"` with `system.edition.libc = "musl"` is E06, at both values, or at the written one if the other is a default. With the current defaults this only happens when both are written, as when someone changes `kind` and leaves an old `libc` line.
- **Direct and raw.** Setting an option directly and through `rawOptions` of the same service (`passwordAuth` and `rawOptions.PasswordAuthentication`) is E08. The pairs come from the schema (`raw=` attribute).
- **Required settings** (`required` attribute): a node whose schema entry has a required child must set it (E09). Now: `asUser` in every `dinit.service.<name>`, `url` and `key` in every `inputs.<name>`.
- **References** in `waitFor`, `allowedServices` (also under `from`), `allowedUsers`, `asUser`, users' `groups`, and package prefixes must point to something that exists (§3.6).
- **Triggers.** In every `trigger` block (`dinit.service.<name>.trigger`, `snapshots.home.trigger`):
  - `every = "hour"` runs on the hour and doesn't take `at` (E26).
  - `every = "day"`, `"month"` and the weekdays `"monday"` to `"sunday"` need `at` (E27). `"month"` runs on the 1st at that time.
  - Every `at` value is `"HH:MM"` on a 24-hour clock, two digits each: hours `00` to `23`, minutes `00` to `59` (E32). `"3:00"` and `"24:00"` are errors.
- **Ranges** (`min=` and `max=` attributes): a number outside its setting's range is E31. For a list, each item is checked. The range is on the number as written, whatever its unit: `deleteAfter = 0d` is out of range (D3).
- **`%` is always 1 to 100**, in any setting and in variables (E31).

### 3.10 How a file is checked

What the checker reports for a file depends on how its root (§3.1) uses it:

- **Imported** (the file is in W): every check in this spec.
- **Only looked up** (the file is in L): syntax, variables (E10, E23, S19) and lookups (E15, E17, E20, E24, E25, E30). Setting names aren't checked, and neither are the types of its values: a looked-up value is checked where it is used, and an error in it is reported at the lookup.
- **Never mentioned** (there is a root, but the file is in neither W nor L): checked like an imported file, against the root's variables, users, groups, services and repos, plus a hint (H01) at line 1 that nothing uses it. Its settings are not merged into the root's tree, so it causes no diagnostics in other files, and E04, E05 and W02 only compare it with itself (D4).
- **No root**: syntax, and unknown settings as warnings (W04). Nothing else.

### 3.11 Safety

The checker reads `.scx` files and the schema, and nothing else:

- It never runs a program, shell command or hook named in a config (`exec`, `rawOptions`, or anything else).
- It never opens, reads or stats the file that `authFile` points to.
- It never touches the network: it doesn't fetch `inputs.*.url` or `config.remote`, and doesn't verify `key`.
- The language server writes no files.

## 4. Settings schema

The settings are data, kept in a schema file apart from the grammar. Adding a setting means adding a line to the schema; the parser never changes. The schema belongs to Scorpion: `scx check` and `scx-lsp` read the same file, so they can't disagree.

Which schema is used:

1. the file given with `scx-lsp --schema <file>`, if given;
2. otherwise `/usr/share/scorpion/schema`, if it exists;
3. otherwise the copy built into `scx-lsp`, so the server also works on machines that don't run Scorpion.

The path `/usr/share/scorpion/schema` is provisional: Scorpion's file layout isn't final. A schema that fails to parse is reported at startup (as a `window/showMessage` error, with the line), and the server then runs only syntax checks (D5).

### 4.1 Schema file format

Line-based UTF-8 text. `#` starts a comment to the end of the line. Blank lines are ignored. Every other line is one entry, with fields separated by one or more spaces:

```
setting <path> <type> [attribute ...]
default <path> <value> [when <condition>]
special <name> <kind>
group   <name>
forbid  <path>=<value> <path>=<value> "<message>"
```

- **`setting`** declares a path. `*` as a path part matches any one part. A path is *known* if it is declared or is a prefix of a declared path. Children of a `raw` path are all known and never checked.
- **Attributes** are `key=value`, where `value` is a bare word or a `"quoted string"`, or a bare key:
  - `required`: the setting must be present whenever its parent node exists (E09).
  - `raw=<Name>`: the key under the sibling `rawOptions` that sets the same thing (E08).
  - `min=<n>`, `max=<n>`: the smallest and largest number allowed, inclusive (E31).
  - `doc="<text>"`: the hover text.
- **`default`** gives a setting's default. `<value>` is a bare word or a `"quoted string"`, read as the setting's type. `<condition>` is `<path>=<value>` (that setting, after defaults, has that value) or `<path>` alone (that node exists). A `*` in the condition stands for the same part the `*` in `<path>` matched. For each setting, the first `default` line in the file whose condition holds gives the default; a line without `when` always holds.
- **`special`** declares a reference that always exists. `*` matches any one part. `<kind>` is `target` (usable in `waitFor`) or `account` (usable in `asUser` and `allowedUsers`).
- **`group`** declares a group that always exists.
- **`forbid`** declares a pair of values that can't appear together, with the error message (E06).

### 4.2 Types

| Type | Accepts |
|---|---|
| `string` | a string |
| `bool` | `true` or `false` |
| `number` | a whole number without a unit |
| `number(<u>,...)` | a whole number with one of these units. Each `<u>` is a unit or a group name: `time`, `size`, `share` |
| `enum(a,b,...)` | a string equal to one of these words |
| `scalar` | a string, boolean, or number with or without a unit |
| `list(T)` | a list whose items are all of type `T` |
| `block` | a block, or child settings in path form |
| `package` | a package reference or a string (§3.6) |
| `service` | a configured shipped service, `services.<name>` |
| `target` | a configured shipped service, a defined `dinit.service.<name>`, or a `special ... target` |
| `group` | a string naming a group that exists (§3.6) |
| `account` | a string naming a declared user or `"root"`, or a `special ... account` |
| `raw` | any value; children are not checked |

A variable used as a value is checked as the value it holds. A number with a unit where `number` is expected, or without one of the allowed units where `number(...)` is expected, is E21.

Numbers may be negative unless the setting has a `min=`. A `%` value is always 1 to 100, whatever the schema says.

### 4.3 The schema for 0.3

This is also the copy built into `scx-lsp`.

```
# Variables
setting vars.*                          scalar

# Extra package repos
setting inputs.*                        block
setting inputs.*.url                    string           required
setting inputs.*.key                    string           required
setting inputs.*.authFile               string           doc="Never opened by scx-lsp."

setting config.remote                   string

# System
setting system.edition.kind             enum(minimal,desktop)
setting system.edition.libc             enum(musl,glibc)
setting system.timezone                 string
setting system.packages                 list(package)
setting system.memorySwap               number(share,size)  min=1

setting network.hostname                string

# Firewall
setting network.firewall.active                      bool
setting network.firewall.defaultDeny                 bool
setting network.firewall.allowedServices             list(service)
setting network.firewall.allowedTCP                  list(number)     min=1 max=65535
setting network.firewall.allowedUDP                  list(number)     min=1 max=65535
setting network.firewall.blocked                     list(string)
setting network.firewall.from.*                      block
setting network.firewall.from.*.allowedServices      list(service)
setting network.firewall.from.*.allowedTCP           list(number)     min=1 max=65535
setting network.firewall.from.*.allowedUDP           list(number)     min=1 max=65535

# Programs, groups, users
setting programs.*                      block
setting programs.*.active               bool
setting groups.*                        block
setting users.*                         block
setting users.*.canLogin                bool
setting users.*.groups                  list(group)
setting users.*.shell                   package
setting users.*.openssh.keys            list(string)

# Services Scorpion ships
setting services.openssh.autostart      bool
setting services.openssh.rawOptions     raw
setting services.openssh.ports          list(number)     min=1 max=65535
setting services.openssh.passwordAuth   bool             raw=PasswordAuthentication
setting services.openssh.allowedUsers   list(account)
setting services.nginx.autostart        bool
setting services.nginx.rawOptions       raw
setting services.nginx.sites.*          block
setting services.nginx.sites.*.root     string

# Services the user defines
setting dinit.service.*                 block
setting dinit.service.*.autostart       bool
setting dinit.service.*.exec            string
setting dinit.service.*.asUser          account          required
setting dinit.service.*.waitFor         list(target)
setting dinit.service.*.restartIf       enum(failure,always,never)
setting dinit.service.*.environment.*   string
setting dinit.service.*.trigger.every   enum(hour,day,month,monday,tuesday,wednesday,thursday,friday,saturday,sunday)
setting dinit.service.*.trigger.at      list(string)
setting dinit.service.*.trigger.catchUp bool

# Disks
setting disk.system.uuid                string
setting disk.system.encrypted           bool
setting disk.mounts.*                   block
setting disk.mounts.*.uuid              string
setting disk.mounts.*.optional          bool

# Snapshots
setting snapshots.system.keep           number           min=1
setting snapshots.system.deleteAfter    number(time)     min=1
setting snapshots.system.beforeRebuild  bool             doc="Take a snapshot before each scx rebuild."
setting snapshots.home.keep             number           min=1
setting snapshots.home.deleteAfter      number(time)     min=1
setting snapshots.home.trigger.every    enum(hour,day,month,monday,tuesday,wednesday,thursday,friday,saturday,sunday)
setting snapshots.home.trigger.at       list(string)
setting snapshots.home.trigger.catchUp  bool
setting snapshots.boot.keep             number           min=1
setting snapshots.boot.deleteAfter      number(time)     min=1

# Boot
setting boot.loaderTimeout              number           min=1 doc="The boot menu is how you recover from a bad rebuild."
setting kernel.package                  package
setting kernel.params                   list(string)
setting kernel.modules                  list(string)
setting kernel.blockedModules           list(string)
setting kernel.sysctl.*                 scalar

# Defaults
default system.edition.kind             minimal
default system.edition.libc             glibc    when system.edition.kind=desktop
default system.edition.libc             musl
default users.*.canLogin                true
default dinit.service.*.restartIf       never    when dinit.service.*.trigger
default dinit.service.*.restartIf       failure

special network.online                  target
special tmp.user.*                      account

group   root
group   wheel
group   audio
group   video
group   input
group   render
group   kvm

forbid  system.edition.kind=desktop system.edition.libc=musl "A desktop edition needs glibc: set system.edition.libc = \"glibc\"."
```

The `trigger` options are repeated under each setting that has them rather than shared, so the format needs no include mechanism.

## 5. Diagnostics

Every diagnostic has a code, a severity and a message. The range is the token or construct named in the "Where" column. Messages use the real names from the file: `<path>`, `<file>:<line>` and so on are filled in.

sif shows each diagnostic's message on its line but doesn't use `relatedInformation`, so a message that involves two places names the other place in its text, as `file.scx:12`. The path is relative to the root file's folder.

### 5.1 Syntax errors (S)

| Code | Example | Where | Message |
|---|---|---|---|
| S01 | `a = "abc` | the string | `unterminated string` |
| S02 | `#-` with no `-#` after it | the `#-` line | `block comment is never closed` |
| S03 | `-#` alone, outside a comment | the line | `-# without a matching #-` |
| S04 | `a = "tab\t";` | the `\t` | `unknown escape \t: only \", \\ and \$ are allowed` |
| S05 | `a = 1 + 2;` | the `+` | `unexpected character +` |
| S06 | `a = 1` then `b = 2;` on the next line | end of `1` | `missing ; after this setting` |
| S07 | `a 1;` | `1` | `expected = after a` |
| S08 | `a = ;` | `;` | `expected a value` |
| S09 | `x = [ a,, b ];` | the second `,` | `two commas in a row` |
| S10 | `a = { b = 1;` to end of file | the `{` | `{ is never closed` (same for `[`: `[ is never closed`) |
| S11 | `a = [ 1 };` | `}` | `expected ] to close the list opened at <line>:<col>` |
| S12 | `shell = zsh [ +x ];` | the `[` | `flags can only follow a package in a list` |
| S13 | `x = [ ripgrep [ debug ] ];` | `debug` | `a flag needs a sign: +debug or -debug` |
| S14 | `a = { use [ ./b.scx ]; };` | `use` | `use [ ... ] is only allowed at the top level of a file` |
| S15 | `x = [ v [ use ./f.scx ] ];` | after the path | `expected : and a name after the file` |
| S16 | `use [ services.scx ];` | the path | `expected a file path starting with ./, ../ or /` |
| S17 | `a. = 1;` | `=` | `expected a name after .` (before a number: `names start with a letter or _; quote it: "7x"`) |
| S18 | `use ./a.scx;` | `use` | `use takes a list: use [ ./a.scx ];` (lookup as statement: `a lookup is a value: write <name> = use ./f.scx : vim;`) |
| S19 | `a = "cost $5";` | the `$` | `$ must start a variable name; write \$ for a dollar sign` |

### 5.2 Errors (E)

| Code | Example | Where | Message |
|---|---|---|---|
| E01 | `netwrk.hostname = "x";` | `netwrk` | `unknown setting netwrk` (nested: `unknown setting network.firewall.allowedTCPP`) |
| E02 | `boot.loaderTimeout = "3";` | the value | `boot.loaderTimeout expects a number, found a string` (number as package: `expected a package, found a number; a package name that starts with a digit is written in quotes: "7zip"`; dinit service in allowedServices: `allowedServices can't name dinit.service.my-bot: user services have no ports`) |
| E03 | `system.edition.kind = "server";` | the value | `system.edition.kind must be one of: "minimal", "desktop"` |
| E04 | `network.hostname` set in `config.scx:5` and `disk.scx:2` | the second one | `network.hostname is already set at config.scx:5` |
| E05 | `kernel = 1;` and `kernel.params = [ ];` | the second one | `kernel is set to a value at <file>:<line>, so it can't also hold settings` |
| E06 | `kind = "desktop";` and `libc = "musl";` | both values | the `forbid` message |
| E07 | `git` and `my-packages.git` | the second one | `git is already taken from the main repo at config.scx:20` |
| E08 | `passwordAuth = false;` and `rawOptions = { PasswordAuthentication = "no"; };` | both | `passwordAuth and rawOptions.PasswordAuthentication set the same option (other one at services.scx:5)` |
| E09 | `dinit.service.x = { exec = "/bin/x"; };` | `x` | `dinit.service.x needs asUser` |
| E10 | `shell = $myShell;` with no `vars.myShell` | `$myShell` | `undefined variable $myShell` |
| E11 | `vars.list = [ 1 ];` | the value | `variables hold strings, numbers or booleans only` |
| E12 | `vars.n = 5;` then `users.$n = { };` | `$n` | `$n is a number; a path part needs a string` |
| E13 | `waitFor = [ services.postgres ];` | the reference | `unknown service services.postgres` (user service: `unknown service dinit.service.foo`; group: `unknown group "media"`; prefix: `unknown repo other-repo: add it under inputs`) |
| E14 | `allowedServices = [ services.nginx ];` with no `services.nginx` settings | the reference | `services.nginx ships with Scorpion but isn't configured: add a services.nginx block` |
| E15 | `use [ ./missing.scx ];` | the path | `can't read ./missing.scx: no such file` |
| E16 | `a.scx` uses `./b.scx`, which uses `./a.scx` | the entry in `b.scx` | `import cycle: a.scx -> b.scx -> a.scx` |
| E17 | `use ./flags.scx : emacs` | the name | `./flags.scx has no emacs` |
| E18 | `asUser = "nobody";` | the value | `"nobody" is not a declared user` (in asUser: `asUser must be a declared user, "root" or tmp.user.<name>`) |
| E19 | `x = [ 1 [ +a ] ];` | the `[` | `flags can only follow a package` |
| E20 | `vim [ use ./f.scx : name ]` where `name = "x";` | the lookup | `./f.scx : name is a string; a flag list needs a list of flags` |
| E21 | `system.memorySwap = 8h;` | the value | `system.memorySwap takes %, KB, MB, GB or TB, found h` (no unit allowed: `boot.loaderTimeout takes a number without a unit`; unit missing: `system.memorySwap needs a unit: %, KB, MB, GB or TB`; unknown: `unknown unit days: use s, m, h, d, w, KB, MB, GB, TB or %`) |
| E22 | `vars.my-user = "a";` | `my-user` | `variable names use only letters, digits and _` |
| E23 | `vars.x = "a";` in a lookup file | `vars` | `a lookup file can't define variables; define them in a file imported by <root>` |
| E24 | `use [ ./g.scx ];` in a lookup file | `use` | `a lookup file can't import files` |
| E25 | `a = use ./f.scx : b;` and `b = use ./f.scx : a;` in `f.scx` | the lookup closing the cycle | `lookup cycle: f.scx : a -> f.scx : b -> f.scx : a` |
| E26 | `trigger = { every = "hour"; at = [ "03:00" ]; };` | `at` | `every = "hour" runs on the hour and doesn't take at` |
| E27 | `trigger = { every = "day"; };` | the `every` value | `every = "day" needs at` (month: `every = "month" runs on the 1st and needs at`) |
| E28 | `system.packages = [ git, git [ +x ] ];` | the second one | `git is already in system.packages at config.scx:20 with other flags` |
| E29 | `vars.b = "$a";` | the `$a` | `variables can't use other variables` |
| E30 | `use [ "./$host.scx" ];` | the `$` | `import paths can't use variables` (lookup: `lookup paths can't use variables`) |
| E31 | `services.openssh.ports = [ 0 ];` | the number | `services.openssh.ports takes 1 to 65535` (min only: `keep must be at least 1`; `%`: `a % is 1 to 100`) |
| E32 | `at = [ "3:00" ];` | the string | `at takes "HH:MM" on a 24-hour clock, such as "03:00"` |
| E33 | `groups.ashton = { };` with `users.ashton` declared | `ashton` | `the group ashton is created automatically for users.ashton (config.scx:32)` (built-in: `video is a built-in group`) |
| E34 | `users.video = { };` | `video` | `a user can't be called video: its own group would clash with the built-in group video` |
| E35 | `ripgrep [ +x, -x ]` | the second flag, or the lookup it came from (D7) | `ripgrep has both +x and -x (other one at <file>:<line>)` |

### 5.3 Warnings (W)

| Code | Example | Where | Message |
|---|---|---|---|
| W01 | `./disk.scx` imported in two places | the second entry | `./disk.scx is already imported at config.scx:4` |
| W02 | `git` twice in `system.packages` with the same flags | the second one | `git is already in system.packages at config.scx:20` |
| W03 | `ripgrep [ +x, +x ]` | the second flag | `+x is already set on ripgrep at <file>:<line>` |
| W04 | `netwrk.hostname = "h";` in a file with no root | `netwrk` | `unknown setting netwrk` |

### 5.4 Hints (H)

| Code | Example | Where | Message |
|---|---|---|---|
| H01 | a file under a root that never mentions it | line 1 | `nothing uses this file: <root> doesn't import it or look anything up in it` |

## 6. Language server

The server is `scx-lsp`. This section fits it to what sif's LSP client does today (`src/lsp/client.zig`): `initialize`, document sync, `publishDiagnostics`, `completion`, `hover` and `definition`. sif also has signature help, which SCX doesn't need.

**Not covered:** variable rename and formatting (sif has neither), and server-side highlighting (sif highlights with tree-sitter, §6.1).

### 6.1 Highlighting (tree-sitter, in sif)

sif holds a tree-sitter grammar `scx` that mirrors §2, and its `languages.toml` entry. Block comments need an external scanner (`scanner.c`), since `#-` and `-#` only count alone on their line.

Node types and their captures (Helix capture names, which sif's themes use):

| Node | Capture |
|---|---|
| `comment`, `block_comment` | `comment` |
| `string`, `string_content` | `string` |
| `escape_sequence` | `constant.character.escape` |
| `interpolation` (`$name` inside a string) | `variable` |
| `variable` (`$name` outside a string) | `variable` |
| `number` | `constant.numeric` |
| `unit` (child of `number`) | `type` |
| `boolean` | `constant.builtin.boolean` |
| `path` > `name` | `variable.other.member` |
| `reference` | `constant` |
| `flag` > `sign` | `operator` |
| `flag` > `name` | `attribute` |
| `file_path` | `string.special.path` |
| `"use"` | `keyword` |
| `"="` | `operator` |
| `"{" "}" "[" "]"` | `punctuation.bracket` |
| `";" "," "." ":"` | `punctuation.delimiter` |

`indents.scm` indents inside `block`, `list` and `flags`.

```toml
[[language]]
name = "scx"
scope = "source.scx"
file-types = ["scx"]
comment-token = "#"
language-servers = [ "scx-lsp" ]
indent = { tab-width = 4, unit = "    " }
```

### 6.2 Protocol

- **Root.** sif sends its working directory as `rootUri` and no workspace folders. The server ignores it and finds each file's root by walking up from the file (§3.1).
- **Position encoding.** sif offers `utf-8` and `utf-16`. The server should choose `utf-8`.
- **Document sync.** The server should ask for incremental sync (`change: 2`). sif only syncs open buffers. The server reads every other file of W and L from disk, and uses the open buffer's text whenever a file is open. It rereads files from disk on `didSave`.
- **When to check.** After each change, reparse the changed file and recheck its root's W. Publish diagnostics for every file of W and L whose diagnostics changed, including files not open in sif, so they show as soon as the file is opened.
- **Signature help.** SCX has no calls. The server doesn't advertise `signatureHelpProvider`.
- **`workspace/configuration`.** sif answers with nulls. The server needs no settings from the client.
- **Schema.** The server picks its schema at startup as §4 says: `--schema`, then Scorpion's file, then its built-in copy.
- **Hints.** H01 is sent with severity 4 (hint). sif shows it in its `hint` color.

### 6.3 Diagnostics

Every diagnostic in §5, with `source: "scx"` and `code` set to the code (`"E04"`). sif holds new diagnostics while in insert mode and shows them on leaving it, so the server can publish on every change.

### 6.4 Completion

sif requests completion when a word starts or a trigger character is typed, then filters on its own side. It doesn't support snippets, so items use plain `textEdit` or `insertText`.

Trigger characters: `.`, `$`, `"`, `/`, `:`.

| Cursor | Items |
|---|---|
| start of a statement | `use`, top-level schema groups (`system`, `network`, ...) |
| after `<path>.` in a path | the schema's children of that path. Under a `*` part: the names already used there in W (`users.` offers `ashton`, `guest`). Nothing under `raw` paths |
| inside a block for path P | children of P, as above |
| a `bool` value | `true`, `false` |
| inside `"` for an `enum` value | its values |
| `$` | every variable defined in W, with its value as detail |
| a `service` value | configured `services.<name>` |
| a `target` value | configured `services.<name>`, defined `dinit.service.<name>`, `special ... target` names |
| an `account` value | declared users and `"root"` as strings, and `tmp.user.` |
| a `group` value | built-in groups, declared groups and users' names, as strings |
| a `package` value | input names followed by `.`. Scorpion has no package index yet, so no package names |
| after `./`, `../` or `/` in an import path | `.scx` files and folders |
| after `:` in a lookup | top-level names of the looked-up file; after `.`, the names below |

Each item's `detail` is the schema type (`enum(minimal,desktop)`) and its `documentation` is the schema `doc` text.

### 6.5 Hover

Markdown content. sif shows it in a popup on `K`.

| Under the cursor | Hover |
|---|---|
| a path part of a known setting | the full path, its type, default and doc; for a `*` part, the pattern it matched (`users.*`). A conditional default shows its condition |
| a `$variable` | its value and where it is defined (`config.scx:3`) |
| a reference | what it resolved to: `package git (main repo)`, `package my-tool from inputs.my-packages`, `service openssh`, `user service my-bot`, `special target network.online` |
| a user or group string | where it is declared, or `built-in` |
| a number with a size unit | its value in bytes |
| a lookup | the file, the name, and the resolved value |
| an import path | the canonical file path |
| a joined list's path | every place that adds to it, in reading order |

### 6.6 Go to definition

Replies with one `Location`. sif's `gd` opens it, in place of the current buffer when it is another file.

| From | To |
|---|---|
| `$name` | the `vars.name` setting (the path part `name`) |
| an import path | line 1 of that file |
| a lookup's path | line 1 of that file |
| a lookup's name | the setting of that path in the looked-up file |
| a user string | the first `users.<name>` in reading order; none for `"root"` |
| a group string | the first `groups.<name>`, or the user's `users.<name>`; none for built-in groups |
| `services.<name>`, `dinit.service.<name>` | the first setting under it in reading order |
| a package prefix (`my-packages.my-tool`) | the first `inputs.my-packages` |

With no target, the server replies `null`.

## 7. Error recovery

The editor must stay useful while a statement is half typed: a broken statement gets one error and must not hide the rest of the file.

The parser is recursive descent over the token list with a stack of open brackets. It recovers at these points:

1. **Unterminated string.** The string ends at the end of its line (S01). Lexing goes on from the next line.
2. **Unterminated block comment.** Runs to the end of the file (S02). Nothing after it is parsed.
3. **Missing `;`.** If a value is complete and the next token starts a new line and begins a statement (a NAME, STRING or VARIABLE path followed by `.` or `=`, or `use`), report S06 at the end of the value and go on as if the `;` were there.
4. **Unclosed bracket.** While inside `{` or `[`, a line that starts at a column at or left of the line holding the open bracket, and that begins a statement as in rule 3, closes every bracket opened on or after that line. Report S10 at each bracket closed this way. Whitespace means nothing in a valid file; the parser only uses indentation here, to guess where a broken one was meant to end.
5. **Wrong closing bracket** (S11). If the wrong bracket matches one further down the stack, close up to it and report S11 once. Otherwise skip the token.
6. **Bad list item.** Skip to the next `,` or the list's `]` at the same depth. The rest of the list is kept.
7. **Bad setting in a block.** Skip to the next `;` or the block's `}` at the same depth.
8. **Bad top-level statement.** Skip to the next `;` at depth 0, or to the next line that begins a statement (rule 3), whichever comes first.
9. **`use` without a list** (S18). Parse the path (and `:` name, if any) as if written correctly, report S18, and skip to the `;`.

What survives a broken statement:

- A setting whose path parsed but whose value didn't still declares its path, so completion and hover work on it. It produces no leaf, so it causes no E04, type or required-setting errors.
- A list with a bad item keeps its good items.
- Undefined-variable checks (E10) still run on every variable that parsed.
- A file with syntax errors still takes part in W. Its good statements are merged and checked.

The tree-sitter grammar recovers on its own (ERROR and MISSING nodes). Its recovery only affects highlighting.

## 8. Test files

Each test is one or more files and the diagnostics expected, as `code line:col` in the first file unless another file is named. Files in a test share a folder, and the first file is the root.
### 8.1 Valid

Scorpion's current files must check with no diagnostics, loaded together with `config.scx` as the root. They are copied here as the corpus, with `beforeApply` renamed to `beforeRebuild`.

`config.scx`:

```
# config.scx

vars.myUser = "ashton";
use [ 
    ./services.scx,
    ./firewall.scx,
    ./hardware.scx,
    ./disk.scx,
    ./boot.scx
];

# System & Packages

network.hostname = "scorpion";

system.timezone = "America/New_York";

inputs.my-packages = {
    url = "github:ashtonlariccia/my-packages"; # my-tool
    key = "..."; # public key, safe to commit
    # authFile = "..." # for private repos
};

system.packages = [
    git, fastfetch,
    ripgrep [ +debug, +pcre ],
    vim [ use ./flags.scx : vim ],
    my-packages.my-tool
];

# User & Environment
programs.doas.active = true;
users.$myUser = {
    canLogin = true; # default, not needed
    groups = [ "wheel" ]; # can use doas
    shell = zsh;
    openssh.keys = [ "ssh-ed25519 AAAA..." ];
};
users.guest = { }; # Normal user with defaults

# Optional remote repository for sysconfig backups
config.remote = "git@github.com:ashtonlariccia/myScorpion.git";

system.edition = { # Generally the user does not touch this block
    kind = "minimal"; # minimal, desktop
    libc = "musl"; # musl, glibc
};
```

`services.scx`:

```
# services.scx

services.openssh = {
    autostart = true;
    ports = [ 2222 ];
    passwordAuth = false; # also works under rawOptions (PasswordAuthentication)
    allowedUsers = [ $myUser ];
    rawOptions = { X11Forwarding = false; }; # SSH's own options
};

services.nginx = {
    autostart = false;
    sites."example.com".root = "/srv/www";
};

# Custom Services
dinit.service.my-bot = {
    autostart = true;
    exec = "/opt/my-bot/run";
    asUser = tmp.user.bot; # exists only while my-bot runs
    waitFor = [ network.online, services.openssh ];
    restartIf = "failure";
    environment.LOG_LEVEL = "info";
};

dinit.service.backup = {
    exec = "/opt/backup.sh";
    asUser = "root";
    trigger = {
        every = "day";  # hour, day, sunday, month
        at = [ "03:00" ];
        catchUp = true;
    };
};
```

`firewall.scx`:

```
# firewall.scx

network.firewall = {
    active = true;
    defaultDeny = true;

    allowedServices = [ services.nginx ];

    allowedUDP = [ 51820 ]; # For ports that don't belong to a service
    blocked = [ "203.0.113.1" ]; # Always takes precedent

    from."192.168.1.0/24" = {
        allowedServices = [ services.openssh ];
    };
};
```

`disk.scx`:

```
# disk.scx

disk.mounts."/data" = {
    uuid = "2222-bbbb";
    optional = true;  # still boots if it's unplugged
};

system.memorySwap = 50%;  # compressed swap, up to half your ram

snapshots.system = {
    beforeRebuild = true;
    keep = 5;
};

snapshots.home = { # /home/*
    trigger = {
        every = "day";
        at = [ "03:00" ];
        catchUp = true;
    };
    keep = 7;
};
```

`hardware.scx`:

```
# hardware.scx: written by the installation

disk.system = {
    uuid = "1111-aaaa";
    encrypted = true;
};
```

`boot.scx`:

```
# boot.scx

boot.loaderTimeout = 3;

kernel = {
    package = linux-zen; # whatever linux names it
    params = [ "quiet", "nvidia-drm.modeset=1" ];
    modules = [ "kvm-intel" ];
    blockedModules = [ "nouveau" ];
    sysctl."vm.swappiness" = 100;
};

snapshots.boot = {
    keep = 7;
    deleteAfter = 14d;
};
```

`flags.scx` (a lookup file, so `vim` is allowed as a top-level name):

```
# flags.scx

vim = [ +python, -x11 ];
```

Smaller valid cases, each a root file on its own unless it says otherwise:

```
# block and path forms are the same; nodes merge
users.a = { };
users.a.shell = zsh;
users.b = { groups = [ "wheel", "a", ]; };   # a user's own group; one trailing comma
```

```
# lists join, within a file too
system.packages = [ git ];
system.packages = [ ];
system.packages = [ fastfetch ];
```

```
#-
block comment
#-----  ordinary text inside the block comment
-#
#----- an ordinary line comment
network.hostname = "h"; # trailing comment
```

```
# variables, escapes, quoted packages, negative numbers
vars.myUser = "ashton";
users.$myUser = { };
network.hostname = "$myUser-box";
config.remote = "say \"hi\" \\ \$5";
kernel.sysctl."$myUser.x" = 1;
kernel.sysctl."kernel.perf_event_paranoid" = -1;
inputs.r = { url = "github:a/b"; key = "k"; };
system.packages = [ "7zip" [ -gui ], r."python3.12" ];
```

```
# services and triggers
services.openssh.autostart = true;
dinit.service.a = {
    asUser = "root";
    exec = "/bin/a";
    waitFor = [ services.openssh, dinit.service.b ];
};
dinit.service.b = { asUser = tmp.user.b; trigger = { every = "hour"; }; };
dinit.service.c = {
    asUser = "root";
    restartIf = "always";
    trigger = { every = "sunday"; at = [ "04:00" ]; };
};
dinit.service.d = {
    asUser = "root";
    trigger = { every = "month"; at = [ "00:00", "23:59" ]; };
};
```

```
# sizes, ranges, root's own settings
system.memorySwap = 4GB;
services.openssh.ports = [ 1, 65535 ];
boot.loaderTimeout = 1;
snapshots.boot = { keep = 1; deleteAfter = 1w; };
kernel.sysctl."vm.x" = -100;
users.root = { shell = zsh; openssh.keys = [ "ssh-ed25519 AAAA..." ]; };
```

Lookups with dotted names, outside flag lists, spliced into a plain list, through a quoted path. Two files:

```
system.packages = [ git, use "./my flags.scx" : extra, vim [ use "./my flags.scx" : editors.vim ] ];
kernel.params = use "./my flags.scx" : boot.params;
```

```
# my flags.scx
editors.vim = [ +python ];
extra = [ zsh ];
boot.params = [ "quiet" ];
```

### 8.2 Invalid

```
network.hostname = "h"
system.timezone = "UTC";
```
`S06 1:23`

```
network.hostname = "a\tb";
```
`S04 1:22`

```
system.packages = [ git,, zsh ];
```
`S09 1:25`

```
kernel = {
    params = [ "quiet" ];
boot.loaderTimeout = 3;
```
`S10 1:10` (and `boot.loaderTimeout` still parses as a top-level setting)

```
network.hostname = "h;
system.timezone = "UTC";
```
`S01 1:20` (and line 2 parses)

```
#-
never closed
```
`S02 1:1`

```
-#
```
`S03 1:1`

```
users.a.shell = zsh [ +x ];
```
`S12 1:21`

```
system.packages = [ ripgrep [ debug ] ];
```
`S13 1:31`

```
kernel = { use [ ./a.scx ]; };
```
`S14 1:12`

```
use ./a.scx;
```
`S18 1:1`

```
netwrk.hostname = "h";
```
`E01 1:1`

```
boot.loaderTimeout = "3";
```
`E02 1:22`

```
system.packages = [ 7zip ];
```
`E02 1:21`

```
dinit.service.x = { asUser = "root"; };
network.firewall.allowedServices = [ dinit.service.x ];
```
`E02 2:38`

```
system.edition.kind = "server";
```
`E03 1:23`

```
network.hostname = "a";
network.hostname = "b";
```
`E04 2:1`

```
kernel = 1;
kernel.params = [ ];
```
`E05 2:1`

```
system.edition = { kind = "desktop"; libc = "musl"; };
```
`E06 1:27`, `E06 1:45`

```
inputs.r = { url = "github:a/b"; key = "k"; };
system.packages = [ git, r.git ];
```
`E07 2:26`

```
services.openssh = {
    passwordAuth = false;
    rawOptions = { PasswordAuthentication = "no"; };
};
```
`E08 2:5`, `E08 3:20`

```
dinit.service.x = { exec = "/bin/x"; };
```
`E09 1:15`

```
inputs.r = { key = "k"; };
```
`E09 1:8`

```
users.a.shell = $myShell;
```
`E10 1:17`

```
vars.l = [ 1 ];
```
`E11 1:10`

```
vars.n = 5;
users.$n = { };
```
`E12 2:7`

```
dinit.service.x = { asUser = "root"; waitFor = [ services.postgres ]; };
```
`E13 1:50`

```
users.a.groups = [ "media" ];
```
`E13 1:20`

```
system.packages = [ nope.tool ];
```
`E13 1:21`

```
network.firewall.allowedServices = [ services.nginx ];
```
`E14 1:38`

```
use [ ./missing.scx ];
```
`E15 1:7`

Two files, `a.scx` as root:
```
# a.scx
use [ ./b.scx ];
```
```
# b.scx
use [ ./a.scx ];
```
`E16 b.scx 2:7`

Two files:
```
system.packages = [ vim [ use ./f.scx : emacs ] ];
```
```
# f.scx
vim = [ +python ];
```
`E17 1:41`

```
dinit.service.x = { asUser = "nobody"; };
```
`E18 1:30`

```
services.openssh.allowedUsers = [ "bob" ];
```
`E18 1:35`

Two files:
```
system.packages = [ vim [ use ./f.scx : name ] ];
```
```
# f.scx
name = "x";
```
`E20 1:27`

```
system.memorySwap = 8h;
```
`E21 1:21`

```
boot.loaderTimeout = 3s;
```
`E21 1:22`

```
vars.my-user = "a";
```
`E22 1:6`

Two files:
```
system.packages = [ vim [ use ./f.scx : vim ] ];
```
```
# f.scx
vars.x = "a";
vim = [ +python ];
```
`E23 f.scx 2:1`

Two files:
```
system.packages = [ vim [ use ./f.scx : vim ] ];
```
```
# f.scx
use [ ./g.scx ];
vim = [ +python ];
```
`E24 f.scx 2:1`

Two files:
```
system.packages = [ vim [ use ./f.scx : a ] ];
```
```
a = use ./f.scx : b;
b = use ./f.scx : a;
```
`E25 f.scx 2:5`

```
dinit.service.x = {
    asUser = "root";
    trigger = { every = "hour"; at = [ "03:00" ]; };
};
```
`E26 3:33`

```
snapshots.home.trigger.every = "day";
```
`E27 1:32`

```
system.packages = [ git, git [ +x ] ];
```
`E28 1:26`

```
vars.a = "x";
vars.b = "$a";
```
`E29 2:11`

Two files, `a.scx` empty:
```
use [ ./a.scx, ./a.scx ];
```
`W01 1:16`

```
system.packages = [ git, git ];
```
`W02 1:26`

```
system.memorySwap = 150%;
```
`E31 1:21`

```
services.openssh.ports = [ 0 ];
```
`E31 1:28`

```
snapshots.boot.keep = 0;
```
`E31 1:23`

```
boot.loaderTimeout = 0;
```
`E31 1:22`

```
snapshots.home.trigger.every = "month";
```
`E27 1:32`

```
snapshots.home.trigger = { every = "day"; at = [ "3:00" ]; };
```
`E32 1:50`

```
use [ "./$host.scx" ];
```
`E30 1:10`

```
kernel.params = use ./$x.scx : p;
```
`E30 1:23`

```
users.ashton = { };
groups.ashton = { };
```
`E33 2:8`

```
groups.video = { };
```
`E33 1:8`

```
users.video = { };
```
`E34 1:7`

```
system.packages = [ ripgrep [ +x, -x ] ];
```
`E35 1:35`

Two files:
```
system.packages = [ vim [ -python, use ./f.scx : vim ] ];
```
```
# f.scx
vim = [ +python ];
```
`E35 1:36`

```
system.packages = [ ripgrep [ +x, +x ] ];
```
`W03 1:35`

```
system.packages = [ git, "git" ];
```
`W02 1:26`

Checked with no root:
```
netwrk.hostname = "h";
```
`W04 1:1`

Two files, `config.scx` as root:
```
network.hostname = "h";
```
```
# unused.scx
system.timezone = "UTC";
```
`H01 unused.scx 1:1`

## Decisions taken in the draft

Small points the answers didn't cover. Each takes the stricter option.

- **D1.** A `$` in any import or lookup path is E30, quoted or not. Without this, an unquoted `./$x.scx` would quietly mean a file literally named `$x.scx`.
- **D2.** Declaring a built-in group under `groups` (`groups.video = { };`) is E33, like declaring a user's own group.
- **D3.** `min=` and `max=` apply to the number as written, whatever its unit. `deleteAfter` "more than 0" is `min=1`: at least 1 of any time unit.
- **D4.** A file under a root that never mentions it is checked against the root's names, but its settings aren't merged into the root's tree. It can't cause errors in files that are really in use.
- **D5.** If the schema given by `--schema` or Scorpion's schema file fails to parse, the server reports it and runs only syntax checks. It doesn't fall back to its built-in copy, which could quietly disagree with `scx check`.
- **D6.** `memorySwap` has `min=1`, so a size must be at least 1 as well (`0GB` is an error).
- **D7.** A flag error caused by a flag that came from a lookup (E35, W03) is reported at the lookup, since the flag's own file may not be open.
- **D8.** The `%` range of 1 to 100 applies everywhere, including variables and `sysctl` values; otherwise `sysctl` values have no range.
