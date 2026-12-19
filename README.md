# zinc

A Wayland terminal emulator written in Zig.

<p align="center">
  <img src="assets/showcase.gif" alt="Showcase" />
</p>

Keep in mind this is still experimental and you will surely find issues. If you report them in the issues I would really appreciate it and will work on the fix. I am doing this project to learn, not competing with other terminals, although zinc is faster in some tasks and has niche features.

## Highlights

- **Smooth motion**: configurable cursor glide and scrolling.
- **Kitty graphics**: inline image previews for `yazi`, `chafa`, etc.
- **Adaptive TUI padding**: pads your shell, but drops to 0px edge-to-edge in full-screen apps (`nvim`, `btop`, `yazi`).
- **Smart click**: `Ctrl+click` files to open in your editor, `Ctrl+click` folders to `cd`.
- **Smart selection**: double-click words/URLs, triple-click lines, `Alt+drag` for a rectangular column of text, and drag near the top or bottom edge to auto-scroll through history with hold-to-accelerate speed.
- **Follows your cwd**: optionally start new windows in the last active zinc window's directory with `session-inherit-cwd = true`; `zinc --cwd /path` overrides it.
- **Terminal tabs**: `Ctrl+Shift+T` new tab, `Ctrl+Shift+W` close, `Ctrl+Tab` cycle, `Alt+1..9` jump. New tabs inherit the active tab's cwd; the tab bar auto-hides with a single tab.
- **Settings GUI**: press `Esc` on an empty prompt (or `Ctrl+,` anywhere) to change settings live.
- **Lightweight**: ~14-16MB idle (~23MB maximized).

Full breakdown in [features.md](features.md).

## Indium

Indium (`zinc-gpu` + `indium/`) is the GPU overlay engine behind Zinc's `Esc` / `Ctrl+,` settings menu and custom overlays using the Zig SDK (`ESC _ I;... ESC \`).

Normally `zinc` only uses CPU shared memory with no OpenGL driver loaded. When an overlay or the settings menu opens, it spawns `zinc-gpu` (DMA-BUF + GLES 3.0) on a Wayland subsurface and kills it again as soon as it closes. Falls back to `ZINC_INDIUM_EGL=1` or `ZINC_INDIUM_CPU=1` if needed.

**flakefetch** (companion program, separate repo: https://github.com/Mvkweb/flakefetch) showcases the 3D side of Indium: run `flakefetch` inside Zinc for a fastfetch-style panel with a live animated 3D Blockbench pet floating beside it. Zinc's part is the server side — the `|M` mesh op, `ZPK1` pet upload decoding, vsync skeletal animation evaluation, and GLES/CPU rendering; the client program (loaders, layout, `--print`/`--shot` modes) lives in its own repo.

<details>
<summary><b>Default configuration (<code>~/.config/zinc/config</code>)</b></summary>

```ini
# Zinc configuration
# Changes take effect immediately. Shell, font family and decorations still
# require a new window.
# When new settings ship, Zinc writes an updated reference file to
# config.new next to this file without changing your config.
config-version = 10

# Shell
# Command or binary to run, such as "fish" or "/bin/zsh".
# Leave empty to read your login shell from /etc/passwd.
shell = ""
# Run the shell as a login shell by prepending "-" to argv[0].
login-shell = false

# Window size in character cells (for floating windows; tiling compositors override this)
# Both Ghostty-style and Foot-style formats are supported:
# window-width = 80
# window-height = 24
# Or combined (columns x rows):
# window-size = 80x24

# Fonts
# Font family name or TTF path. Leave empty to use system Nerd Fonts.
font-family = ""
font-size = 12.0
# Subpixel antialiasing: sharper text on RGB LCD panels. Only applies
# when background-opacity is 1.0, translucent windows get color fringes.
font-subpixel = false
# Draw box-drawing lines and Nerd icons with the Nerd Font fallback
# face instead of the primary font. Off = primary font. Requires a
# separate Nerd Font fallback; no effect when the primary is Nerd.
font-nerd-symbols = false
# Text blending: native (default) or linear. Linear is gamma-correct and
# makes light text on dark backgrounds look brighter and bolder.
alpha-blending = native

# Padding in pixels
# Normal window padding.
padding-x = 25
padding-y = 25
# Fullscreen and alt-screen padding for terminal apps like Neovim and btop.
alt-padding-x = 0
alt-padding-y = 0

# Window decorations
# Options: auto, none, csd, server.
# auto uses server decorations on KDE and Sway, and client decorations on GNOME.
decorations = auto

# Colors (hex format: #RRGGBB)
background = #0b0f11
foreground = #dcdccc
selection-background = #dcdccc
selection-foreground = #0b0f11
cursor-color = #dcdccc
link-color = #8cd0d3

# Color palette (hex format: #RRGGBB). Unset entries keep the
# built-in palette shown below. Theme-file spellings all work:
#   regular0-7 / bright0-7   (foot: colors 0-7 and 8-15)
#   color0-255               (kitty, incl. the 256-color range)
#   palette = N=#rrggbb      (Ghostty, N = 0-255)
# Apps may still recolor at runtime (OSC 4); they reset to these
# values (OSC 104), and editing a key here always takes effect.
# regular0 = #222222
# regular1 = #cc9393
# regular2 = #7f9f7f
# regular3 = #d0bf8f
# regular4 = #6ca0a3
# regular5 = #dc8cc3
# regular6 = #93e0e3
# regular7 = #dcdccc
# bright0 = #666666
# bright1 = #dca3a3
# bright2 = #bfebbf
# bright3 = #f0dfaf
# bright4 = #8cd0d3
# bright5 = #fcace3
# bright6 = #b3ffff
# bright7 = #ffffff

# Background opacity from 0.0 (transparent) to 1.0 (opaque).
background-opacity = 0.78

# Cursor
# Shape options: bar, block, underline.
cursor-style = bar
cursor-blink = true
cursor-thickness = 1.5

# Animation
# Glide the cursor smoothly to new positions instead of jumping.
cursor-glide = true
cursor-glide-ms = 60
# Overshoot bounce past target cell: 0.0 is smooth glide with no bounce, 1.0 is full bounce.
cursor-overshoot = 1.0
# Afterimage trail duration in milliseconds. 0 disables the trail.
cursor-trail-ms = 0
# Smooth scroll animation for scrollback jumps.
smooth-scroll = true
smooth-scroll-ms = 110
# Rows scrolled per mouse wheel tick (1 to 100).
scroll-step = 5

# Selection
# Set to true to show a 1-cell highlight on a single click before dragging.
selection-single-cell = false

# Search bar (Ctrl+Shift+F)
# Show match index numbers on screen.
find-match-numbers = false
# Badge digit scale: 1 is small, 2 is medium, 3 is large.
find-number-scale = 2

# File and directory clicks
# Command for opening file paths on Ctrl+click.
# Leave empty to use $EDITOR, then xdg-open.
# Supports {file}, {line}, and {col} substitutions.
# Examples:
# editor-command = "code --goto {file}:{line}:{col}"
# editor-command = "zed {file}:{line}:{col}"
editor-command = ""
# In-terminal editor command executed directly inside the current shell session.
# Examples:
# editor-command-terminal = "nvim +{line} {file}"
# editor-command-terminal = "nano +{line} {file}"
editor-command-terminal = ""
# Modifiers for clicking directories: ctrl, shift, ctrl+shift, or off.
# dir-cd-mod changes directory in the current shell.
dir-cd-mod = ctrl
# dir-open-mod opens the directory in your graphical file manager.
dir-open-mod = shift
# Run ls automatically after changing directory with a gesture.
dir-cd-ls = true

# Session
# Inherit working directory from the last focused Zinc window for new windows.
# When false (default), new windows start in your launcher's directory (~).
session-inherit-cwd = false

# Tabs (Ctrl+Shift+T new, Ctrl+Shift+W close, Ctrl+Tab cycle, Alt+1..9 jump)
# Tab bar visibility: auto (show with 2+ tabs), always, never.
tab-bar = auto
# New tabs inherit the active tab's working directory (Ghostty-style).
tab-inherit-cwd = true
# Confirm before closing a tab or window with a running command.
tab-close-confirm = true
# Alt+1..9 jumps to tabs (9 = last). Off keeps Alt+digit for the shell.
tab-alt-digits = true
```

</details>


## Dependencies

- Zig 0.17.0
- wayland-client
- libxkbcommon
- freetype2
- fontconfig
- hicolor-icon-theme

On Arch:

```bash
sudo pacman -S zig wayland libxkbcommon freetype2 fontconfig hicolor-icon-theme
```

Note: built with Zig 0.17.0.

## Build

Build the release binary:

```bash
zig build -Doptimize=ReleaseSafe
```

Run the binary:

```bash
./zig-out/bin/zinc
```

## Command line

Run a command instead of the shell:

```bash
zinc htop
zinc --cwd /path -- some-command --flag
```

Common options:

| Option | Meaning |
| --- | --- |
| `-c, --config=PATH` | Load a specific config file instead of `~/.config/zinc/config`. |
| `-C, --check-config` | Validate the config file and `-o` overrides, then exit. |
| `-o, --override=KEY=VALUE` | Override one config key for this run only. Repeatable; later values win. |
| `-f, --font=FONT[:size=N]` | Set the font family and optional point size. |
| `-t, --term=TERM` | Set the `TERM` environment value. |
| `-T, --title=TITLE` | Set the initial window title. |
| `-a, --app-id=ID` | Set the Wayland application ID. |
| `-m, --maximized` / `-F, --fullscreen` | Start maximized or fullscreen. |
| `-L, --login-shell` | Start the shell as a login shell. |
| `-D, --working-directory=DIR` | Start in `DIR` (`--cwd` is an alias). |
| `-e COMMAND [ARGS...]` | Run a command; everything after `-e` becomes its arguments. |
| `-W, --window-size-chars=WxH` | Initial size in character cells. |
| `-w, --window-size-pixels=WxH` | Initial size in pixels. |
| `-H, --hold` | Keep the window open after the child exits. |
| `-v, --version` / `-h, --help` | Print version or usage and exit. |

`-o` accepts any key from the config file. Overrides are applied after the file, are never written back, and are re-applied after a live reload. Zinc rejects an unknown key or invalid value before the window opens.

To compile-check without installing or running anything:

```bash
zig build check
```

## Install

### Arch Linux

Available on the AUR as [`zinc-term`](https://aur.archlinux.org/packages/zinc-term) (release) or [`zinc-term-git`](https://aur.archlinux.org/packages/zinc-term-git) (git):

```bash
paru -S zinc-term
# or
yay -S zinc-term
```

For the latest git master:

```bash
paru -S zinc-term-git
# or
yay -S zinc-term-git
```

### Nix

A Cachix binary cache is available. Just type `y` in the extra-subsituters and extra-public-keys sections of installation.

```
nix run github:Mvkweb/zinc
nix profile add github:Mvkweb/zinc 
```

See more in [Nix docs](nix/README.md).

### From source

To install for your user only (no root required):

```bash
zig build -Doptimize=ReleaseSafe --prefix ~/.local
update-desktop-database ~/.local/share/applications
```

This installs the binary to `~/.local/bin/zinc` and registers the desktop launcher, multi-res transparent icons, and AppStream metadata in `~/.local/share/`.

Make sure `~/.local/bin` is in your `PATH`:
- **fish**: `fish_add_path ~/.local/bin`
- **bash / zsh**: add `export PATH="$HOME/.local/bin:$PATH"` to your `~/.bashrc` or `~/.zshrc`

For system-wide installation:

```bash
sudo zig build -Doptimize=ReleaseSafe --prefix /usr/local
sudo update-desktop-database /usr/local/share/applications
```

## Uninstall

To uninstall, run the built-in uninstall command pointing to your prefix:

```bash
zig build uninstall -Duninstall-prefix=$HOME/.local
update-desktop-database ~/.local/share/applications
```

Or for system-wide installs:

```bash
sudo zig build uninstall -Duninstall-prefix=/usr/local
sudo update-desktop-database /usr/local/share/applications
```

Your configuration at `~/.config/zinc/config` stays untouched.
