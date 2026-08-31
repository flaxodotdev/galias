# galias — global, interactive CLI aliases

`galias` gives you **global, shell-agnostic aliases** that live in **one portable
JSON file** you keep in your dotfiles. No per-shell config for each alias —
define an alias once, and it works in bash, zsh, and fish on any machine that
sources the loader.

```
gst        →  git status
gc         →  git commit
gca        →  git commit --amend
```

## Why not a regular git/zsh alias?

- **One source of truth**: aliases are stored in a single editable JSON file,
  not scattered across `.zshrc`, `.bashrc`, `.gitconfig`, and fish config.
- **Portable**: commit the JSON + the loader to your dotfiles; `git clone` and
  they just work on the new machine (bash, zsh, fish).
- **Interactive editor**: unlike editing config files with a text editor, you
  get a TUI to **add / remove / edit** aliases, then **Apply** or **Cancel**.
  Nothing is written until you hit Apply.
- **No per-alias shell config**: the loader regenerates aliases from the JSON
  automatically, so you never hand-maintain an alias line per shell again.

## Quick install

```sh
curl -fsSL https://raw.githubusercontent.com/flaxodotdev/galias/main/install.sh | bash
# → installs to ~/.local/bin/galias (add to PATH if needed)
# VERSION=0.1.0 INSTALL_DIR=/usr/local/bin bash install.sh  # custom
```

Or download a prebuilt binary from [Releases](https://github.com/flaxodotdev/galias/releases/tag/0.1.0) (`galias-aarch64-macos`, `galias-x86_64-linux-musl`, etc.).

## Build & install

A Zig implementation is included (the reference Python version lives in
`galias`). Build it with:

```sh
zig build --release=fast        # or plain `zig build` == ReleaseFast by default
```

The binary is produced at `zig-out/bin/galias`.

## Install

1. Put `galias` somewhere on your `PATH`, e.g. `~/bin/galias`, and make it
   executable (the `zig-out/bin/galias` build artifact).

2. Generate the loader snippet for your shell and add it to your shell config
   (append to `~/.zshrc`, `~/.bashrc`, or fish config):

   ```sh
   galias --install zsh     # or: sh, bash, fish
   ```

   That's the **only** line you add per machine/shell. New shells will pick up
   your aliases automatically.

   > Pro tip: keep `galias` and the loader in your dotfiles repo so a fresh
   > machine gets everything with a single clone + one-line source.

3. Open the editor and **Apply** the defaults (or just use the built-in ones):

   ```sh
   galias
   ```

## Usage

```
galias                 interactive editor (add / remove / edit → Apply / Cancel)
galias --list          print current aliases
galias --emit sh|zsh|bash|fish|csh   print alias source (used by the loader)
galias --reset         restore built-in defaults
galias --install [sh|zsh|bash|fish]  print the loader snippet for your shell
galias --file PATH     use a custom JSON file (also honors $GALIAS_FILE)
```

The editor keys:

| key         | action                         |
|-------------|--------------------------------|
| `j` / `k`   | move up / down                 |
| `a`         | add a new alias                |
| `d`         | delete selected alias          |
| `e` / `⏎`   | edit selected alias            |
| `r`         | reset to defaults              |
| **`s`**     | **Apply** (save)               |
| **`c`**     | **Cancel** (discard)           |

Editing moves the real terminal cursor into the cell: type to insert, `←`/`→`
to move, `⌫` to backspace, `⏎` to move to the next field (`alias` → `command`),
`Tab` to switch fields, `Esc` to stop editing.

## How it works

```text
dotfiles/aliases.json   ← the single source of truth (edit with the TUI)
        │
        │  galias --ensure-hook   (regenerates only when the JSON changes)
        ▼
~/.cache/galias/aliases.sh  ← generated `alias x='y'` lines
        │
        ▼  sourced by the one-liner loader
your interactive shell (bash / zsh / fish)
```

The loader in your shell config calls `galias --ensure-hook` (which skips the
write if nothing changed) and then sources the cached `.sh` file. The JSON can
therefore live in a read-only dotfiles checkout — the generated file goes to
`$XDG_CACHE_HOME`.

- **JSON file location**: `$GALIAS_FILE`, else `$XDG_CONFIG_HOME/galias/aliases.json`
  (default `~/.config/galias/aliases.json`).
- **Generated source**: `$XDG_CACHE_HOME/galias/aliases.sh`.

## Built-in defaults (all git)

`g`, `gs`/`gst`, `ga`, `gaa`, `gc`, `gca`, `gcb`, `gp`, `gl`, `gd`, `glog`, `gr`.
Remove any you don't want with `d` in the editor, or `galias --reset` to bring
them back.

## Requirements

To build: Zig 0.16 (links system libc; it is built with `link_libc = true` and
does its I/O via libc syscalls, so it does not depend on the newer `std.Io`/`std.fs`
async APIs). To run: any POSIX system with a shell you want to hook.

The binary detects a TTY and runs the interactive editor; with no TTY it falls
back to a plain-text prompt menu.
