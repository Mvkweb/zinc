# Features

A list of what zinc does.

## Visuals and layout

* **Cursor glide.** The cursor moves smoothly to its target cell instead of jumping instantly.
* **Cursor trails.** A brief fading trail follows the cursor when it moves quickly.
* **Cursor shapes.** Supports block, beam, and underline. Switches to a hollow wireframe box when the window loses focus.
* **Smooth scrolling.** The screen scrolls smoothly per pixel instead of jumping full lines at a time.
* **Auto-hiding scrollbar.** A thin scrollbar appears on the right edge while scrolling and fades away after a second of idle.
* **Window transparency.** Background opacity lets wallpaper or desktop blur show through, while text and colored blocks stay solid.
* **Adaptive padding.** Uses 25px padding in the shell, then drops to 0px in full-screen apps like Neovim, btop, and yazi so they reach the window edge.
* **Font zooming.** `Ctrl + '+'` and `Ctrl + '-'` (or `Ctrl + Mouse Wheel`) resize the font live.

## Clicks and interaction

* **Smart text selection.** Double-click selects words, file paths, or URLs across wrapped lines. Triple-click selects the full line. Holding a drag near the top or bottom edge auto-scrolls through history and accelerates the longer you hold, so a selection can span more than one screenful.
* **Column selection.** Hold `Alt` and drag to select a rectangle: only the cells between the start and end columns are highlighted and copied on each row, never the whole line. `Alt` bypasses app mouse tracking, and pressing it mid-drag switches the active selection to rectangle mode. `Alt+double-click` / `Alt+triple-click` keep the word/line columns as a rectangle.
* **Click to move.** Click on the current shell input line to move the editing cursor there. Dragging still selects text, and clicks elsewhere select as usual. Disable with `click-to-move = false`.
* **Clickable links and paths.** `Ctrl + Click` opens URLs in your browser and files in your editor. `Ctrl + Click` on a folder runs `cd` into it. `Shift + Click` on a folder opens your file manager.
* **Mouse tracking.** Supports mouse events in apps like tmux and htop. Hold `Shift` to bypass tracking and select text directly.
* **In-terminal search.** Press `Ctrl + Shift + F` to search through the screen and scrollback history.
* **Vim copy mode.** Press `Ctrl + Shift + Space` to move around history with `hjkl`, start a selection with `v`, and copy with `y`.
* **IME support.** Input method preedit overlays work via Wayland `text-input-v3`.

## Terminal and rendering

* **Software rendering.** Draws straight to Wayland shared memory without needing GPU drivers or heavy UI toolkits.
* **Font fallbacks.** Auto-discovers fonts on your system with fallback for Nerd Font icons, CJK characters, and emoji.
* **Clean box drawing.** Box drawing characters and block elements align with zero pixel gaps between cells.
* **Underline styles and colors.** Supports curly, dotted, and dashed underlines, 24-bit TrueColor, and separate underline colors.
* **Text rendering options.** Optional subpixel antialiasing (`font-subpixel`, opaque windows only) and gamma-correct blending (`alpha-blending = linear`). Both are off by default.
* **Consistent box glyphs.** `font-nerd-symbols = true` draws box-drawing lines and private-use icons with the Nerd Font fallback face, so adjacent cells align and borders have no seams. Off by default.
* **Keycap emoji.** Renders compound keycap symbols (like `1️⃣`) as a unit without splitting them across lines.

## Tabs

* **Terminal tabs.** Multiple terminals per window, each with its own shell, scrollback, images and overlays. Background tabs keep parsing so their history stays live. `Ctrl+Shift+T` opens a tab, `Ctrl+Shift+W` closes it, `Ctrl+Tab` / `Ctrl+Shift+Tab` (or `Ctrl+PageDown` / `Ctrl+PageUp`) cycle, `Alt+1..9` jumps (9 = last), `Ctrl+Shift+PageUp` / `PageDown` reorders, and `Ctrl+Shift+N` opens a new window.
* **Auto-hiding tab bar.** The strip appears with two or more tabs (`tab-bar = auto`), merges into the client-side header on GNOME, and sits above the terminal elsewhere. `always` / `never` override. Click a tab to focus, middle-click or the × to close, the + button for a new tab, and scroll over the strip to cycle.
* **Inherited cwd.** New tabs start in the active tab's working directory (OSC 7 / `/proc` fallback), independent of the cross-window `session-inherit-cwd`. Toggle with `tab-inherit-cwd`.
* **Close confirmation.** Closing a tab or window with a running command asks first (`tab-close-confirm`). Enter closes, Esc cancels.
* **Activity dot.** A background tab that produces output gets a dot on its tab label until you view it.
* **Per-tab state.** Selection, search, copy mode, scroll position and hover persist across tab switches; font zoom and theme stay window-wide.

## Sessions

* **Shared working directory.** When `session-inherit-cwd = true` is enabled in `~/.config/zinc/config`, a new window starts its shell in the directory of the last focused zinc window (from the shell's OSC 7 report or `/proc/<pid>/cwd`). Off by default. The handoff record lives in `$XDG_RUNTIME_DIR/zinc/cwd`, falling back to `~/.cache/zinc/cwd`; records from dead windows or removed directories are ignored. Pass `zinc --cwd /path` (or `-D /path`) to start in an explicit directory instead.
* **Command-line options.** `zinc [OPTIONS...] command [ARGS...]` runs a command in the first tab instead of the shell (direct exec, no shell wrapping; the window exits when it does unless `-H`/`--hold`). `-t` sets the `TERM` value, `-T` the title, `-a`/`--class` the app ID, `-D`/`--cwd` the start directory. `-m` and `-F` start maximized or fullscreen, and `-W`/`-w` set the initial size in character cells or pixels. The `.desktop` file carries the `X-TerminalArg*` keys so xdg-terminal-exec file managers can launch commands here (`zinc -e micro`).

## Scrollback and reflow

* **Text reflow.** Resizing the window rewraps lines without breaking spacing, ASCII art, or shell prompts.
* **Low memory scrollback.** Allocates scrollback rows on demand so memory usage stays around 14MB even with a large history.
* **Prompt tracking.** Recognizes shell prompt markers (OSC 133) so resizing the window does not duplicate the prompt line.

## Images

* **Kitty graphics protocol.** Shows inline images in tools like yazi and ratatui apps (PNG, RGB, RGBA).
* **Sixel.** Basic Sixel image decoding.

## Configuration

* **Config file.** Settings live in `~/.config/zinc/config` with simple `key = value` lines. Zinc creates it on first launch.
* **Live reload.** Saving the config applies colors, cursor, animation, padding, font size and text rendering right away. Shell, font family and decorations need a new window.
* **Color palette.** All 256 indexed colors are configurable, in foot (`regular0-7`/`bright0-7`), kitty (`color0-255`) or Ghostty (`palette = N=#rrggbb`) spelling, so existing theme files and generators work as-is. Unset entries keep the built-in foot palette. Apps can recolor at runtime (OSC 4/10/11/12) and reset back to your configured colors (OSC 104/110/111/112, RIS).
* **Install and uninstall.** `zig build -Doptimize=ReleaseSafe --prefix ~/.local` installs it. `zig build uninstall --prefix ~/.local` removes it.
