//! Zero-dependency configuration loader for Zinc.
//! Resolves `$XDG_CONFIG_HOME/zinc/config` or `~/.config/zinc/config`.
//! Automatically creates a pre-commented template once on first launch if missing.

const std = @import("std");
const linux = std.os.linux;
const config_mod = @import("../config.zig");
pub const parser = @import("parser.zig");
pub const RuntimeConfig = parser.RuntimeConfig;

/// Schema version of DEFAULT_CONFIG_TEMPLATE. Bump this AND the template
/// stamp whenever new settings ship (else users never get a config.new).
/// Checklist for a new key: parser arm + RuntimeConfig field + template
/// entry + template test asserts + bump here. Guard tests below enforce
/// everything except the bump itself.
pub const CURRENT_CONFIG_VERSION: u32 = 11;

/// True when content predates CURRENT_CONFIG_VERSION (a missing or
/// unparseable stamp counts as v0). Pure helper for headless tests.
pub fn needsMigration(content: []const u8) bool {
    var line_it = std.mem.splitScalar(u8, content, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or (line.len >= 2 and line[0] == '/' and line[1] == '/')) continue;
        const eq_idx = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq_idx], " \t");
        if (std.ascii.eqlIgnoreCase(key, "config-version") or std.ascii.eqlIgnoreCase(key, "config_version")) {
            const val = std.mem.trim(u8, line[eq_idx + 1 ..], " \t\"'");
            const v = std.fmt.parseInt(u32, val, 10) catch return true;
            return v < CURRENT_CONFIG_VERSION;
        }
    }
    return true;
}

pub const DEFAULT_CONFIG_TEMPLATE =
    \\# Zinc configuration
    \\# Changes take effect immediately. Shell, font family and decorations
    \\# still require a new window.
    \\# When new settings ship, Zinc writes an updated reference file to
    \\# config.new next to this file without changing your config.
    \\config-version = 11
    \\
    \\# Shell
    \\# Command or binary to run, such as "fish" or "/bin/zsh".
    \\# Leave empty to read your login shell from /etc/passwd.
    \\shell = ""
    \\# Run the shell as a login shell by prepending "-" to argv[0].
    \\login-shell = false
    \\
    \\# Window size in character cells (for floating windows; tiling compositors override this)
    \\# Both Ghostty-style and Foot-style formats are supported:
    \\# window-width = 80
    \\# window-height = 24
    \\# Or combined (columns x rows):
    \\# window-size = 80x24
    \\
    \\# Fonts
    \\# Font family name or TTF path. Leave empty to use system Nerd Fonts.
    \\font-family = ""
    \\font-size = 12.0
    \\# Subpixel antialiasing: sharper text on RGB LCD panels. Only applies
    \\# when background-opacity is 1.0, translucent windows get color fringes.
    \\font-subpixel = false
    \\# Draw box-drawing lines and Nerd icons with the Nerd Font fallback
    \\# face instead of the primary font. Off = primary font. Requires a
    \\# separate Nerd Font fallback; no effect when the primary is Nerd.
    \\font-nerd-symbols = false
    \\# Text blending: native (default) or linear. Linear is gamma-correct and
    \\# makes light text on dark backgrounds look brighter and bolder.
    \\alpha-blending = native
    \\
    \\# Padding in pixels
    \\# Normal window padding.
    \\padding-x = 25
    \\padding-y = 25
    \\# Fullscreen and alt-screen padding for terminal apps like Neovim and btop.
    \\alt-padding-x = 0
    \\alt-padding-y = 0
    \\
    \\# Window decorations
    \\# Options: auto, none, csd, server.
    \\# auto uses server decorations on KDE and Sway, and client decorations on GNOME.
    \\decorations = auto
    \\
    \\# Colors (hex format: #RRGGBB)
    \\background = #0b0f11
    \\foreground = #dcdccc
    \\selection-background = #dcdccc
    \\selection-foreground = #0b0f11
    \\cursor-color = #dcdccc
    \\link-color = #8cd0d3
    \\
    \\# Color palette (hex format: #RRGGBB). Unset entries keep the
    \\# built-in palette shown below. Theme-file spellings all work:
    \\#   regular0-7 / bright0-7   (foot: colors 0-7 and 8-15)
    \\#   color0-255               (kitty, incl. the 256-color range)
    \\#   palette = N=#rrggbb      (Ghostty, N = 0-255)
    \\# Apps may still recolor at runtime (OSC 4); they reset to these
    \\# values (OSC 104), and editing a key here always takes effect.
    \\# regular0 = #222222
    \\# regular1 = #cc9393
    \\# regular2 = #7f9f7f
    \\# regular3 = #d0bf8f
    \\# regular4 = #6ca0a3
    \\# regular5 = #dc8cc3
    \\# regular6 = #93e0e3
    \\# regular7 = #dcdccc
    \\# bright0 = #666666
    \\# bright1 = #dca3a3
    \\# bright2 = #bfebbf
    \\# bright3 = #f0dfaf
    \\# bright4 = #8cd0d3
    \\# bright5 = #fcace3
    \\# bright6 = #b3ffff
    \\# bright7 = #ffffff
    \\
    \\# Background opacity from 0.0 (transparent) to 1.0 (opaque).
    \\background-opacity = 0.78
    \\
    \\# Cursor
    \\# Shape options: bar, block, underline.
    \\cursor-style = bar
    \\cursor-blink = true
    \\cursor-thickness = 1.5
    \\
    \\# Animation
    \\# Glide the cursor smoothly to new positions instead of jumping.
    \\cursor-glide = true
    \\cursor-glide-ms = 60
    \\# Overshoot bounce past target cell: 0.0 is smooth glide with no bounce, 1.0 is full bounce.
    \\cursor-overshoot = 1.0
    \\# Afterimage trail duration in milliseconds. 0 disables the trail.
    \\cursor-trail-ms = 0
    \\# Smooth scroll animation for scrollback jumps.
    \\smooth-scroll = true
    \\smooth-scroll-ms = 110
    \\# Rows scrolled per mouse wheel tick (1 to 100).
    \\scroll-step = 5
    \\
    \\# Selection
    \\# Set to true to show a 1-cell highlight on a single click before dragging.
    \\selection-single-cell = false
    \\
    \\# Search bar (Ctrl+Shift+F)
    \\# Show match index numbers on screen.
    \\find-match-numbers = false
    \\# Badge digit scale: 1 is small, 2 is medium, 3 is large.
    \\find-number-scale = 2
    \\
    \\# File and directory clicks
    \\# Command for opening file paths on Ctrl+click.
    \\# Leave empty to use $EDITOR, then xdg-open.
    \\# Supports {file}, {line}, and {col} substitutions.
    \\# Examples:
    \\# editor-command = "code --goto {file}:{line}:{col}"
    \\# editor-command = "zed {file}:{line}:{col}"
    \\editor-command = ""
    \\# In-terminal editor command executed directly inside the current shell session.
    \\# Examples:
    \\# editor-command-terminal = "nvim +{line} {file}"
    \\# editor-command-terminal = "nano +{line} {file}"
    \\editor-command-terminal = ""
    \\# Modifiers for clicking directories: ctrl, shift, ctrl+shift, or off.
    \\# dir-cd-mod changes directory in the current shell.
    \\dir-cd-mod = ctrl
    \\# dir-open-mod opens the directory in your graphical file manager.
    \\dir-open-mod = shift
    \\# Run ls automatically after changing directory with a gesture.
    \\dir-cd-ls = true
    \\
    \\# Session Settings
    \\# Inherit working directory from the last focused Zinc window for new windows.
    \\# When false (default), new windows start in your launcher's directory (~).
    \\session-inherit-cwd = false
    \\
    \\# Tabs (Ctrl+Shift+T new, Ctrl+Shift+W close, Ctrl+Tab / Ctrl+Shift+Tab
    \\# or Ctrl+PageDown/PageUp cycle, Alt+1..9 jump, Ctrl+Shift+N new window)
    \\# Tab bar visibility: auto (show with 2+ tabs), always, never.
    \\tab-bar = auto
    \\# New tabs inherit the active tab's working directory (Ghostty-style).
    \\tab-inherit-cwd = true
    \\# Confirm before closing a tab or window with a running command.
    \\tab-close-confirm = true
    \\# Alt+1..9 jumps to tabs (9 = last). Off keeps Alt+digit for the shell.
    \\tab-alt-digits = true
    \\
;

/// Resolve the zinc config directory into `out`. Shared by the loader and the
/// live-reload watcher so both watch/read the exact same location.
pub fn resolveDir(out: *[512:0]u8) ?[:0]const u8 {
    if (std.c.getenv("XDG_CONFIG_HOME")) |xdg| {
        const xdg_s = std.mem.span(xdg);
        if (xdg_s.len > 0) {
            return std.mem.printSentinel(out, "{s}/zinc", .{xdg_s}, 0) catch null;
        }
    }
    if (std.c.getenv("HOME")) |home| {
        const home_s = std.mem.span(home);
        if (home_s.len > 0) {
            return std.mem.printSentinel(out, "{s}/.config/zinc", .{home_s}, 0) catch null;
        }
    }
    return null;
}

pub const Target = struct {
    /// Directory holding the config file (inotify watch target).
    dir: [:0]const u8,
    /// Full config file path.
    file: [:0]const u8,
    /// Basename used to filter inotify events.
    name: []const u8,
    /// True for the implicit XDG config: create the directory, template and
    /// config.new. False for an explicit `-c` file: never create anything.
    create: bool,
};

/// Resolve the config target. With `explicit` set (from `-c`), use that file
/// as-is; otherwise use `$XDG_CONFIG_HOME/zinc/config` or the HOME fallback.
pub fn resolveTarget(
    dir_buf: *[512:0]u8,
    file_buf: *[512:0]u8,
    explicit: ?[]const u8,
) ?Target {
    if (explicit) |raw| {
        const path = std.mem.trim(u8, raw, " \t\r\n");
        if (path.len == 0 or path.len >= file_buf.len) return null;
        const slash = std.mem.lastIndexOfScalar(u8, path, '/');
        const name_off = if (slash) |s| s + 1 else 0;
        if (name_off >= path.len) return null;
        const dir_text: []const u8 = if (slash) |s| (if (s == 0) "/" else path[0..s]) else ".";
        const dir = std.mem.printSentinel(dir_buf, "{s}", .{dir_text}, 0) catch return null;
        const file = std.mem.printSentinel(file_buf, "{s}", .{path}, 0) catch return null;
        return .{
            .dir = dir,
            .file = file,
            .name = file[name_off..],
            .create = false,
        };
    }
    const dir = resolveDir(dir_buf) orelse return null;
    const file = std.mem.printSentinel(file_buf, "{s}/config", .{dir}, 0) catch return null;
    return .{ .dir = dir, .file = file, .name = "config", .create = true };
}

pub fn fileExists(path: []const u8) bool {
    var buf: [1024:0]u8 = undefined;
    if (path.len == 0 or path.len >= buf.len) return false;
    const p = std.mem.printSentinel(&buf, "{s}", .{path}, 0) catch return false;
    const rc = linux.open(p.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(rc) != .SUCCESS) return false;
    _ = linux.close(@intCast(rc));
    return true;
}

fn ensureDir(dir_path: [:0]const u8) void {
    if (std.mem.lastIndexOfScalar(u8, dir_path, '/')) |slash| {
        var parent_buf: [512:0]u8 = undefined;
        if (std.mem.printSentinel(&parent_buf, "{s}", .{dir_path[0..slash]}, 0) catch null) |parent| {
            _ = linux.mkdir(parent.ptr, 0o755);
        }
    }
    _ = linux.mkdir(dir_path.ptr, 0o755);
}

fn readAll(gpa: std.mem.Allocator, file_path: [:0]const u8) ?[]u8 {
    const rc = linux.open(file_path.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [4096]u8 = undefined;
    while (out.items.len < 256 * 1024) {
        const r = linux.read(fd, &chunk, chunk.len);
        const err = linux.errno(r);
        if (err == .INTR) continue;
        if (err != .SUCCESS) {
            out.deinit(gpa);
            return null;
        }
        if (r == 0) break;
        out.appendSlice(gpa, chunk[0..r]) catch {
            out.deinit(gpa);
            return null;
        };
    }
    return out.toOwnedSlice(gpa) catch {
        out.deinit(gpa);
        return null;
    };
}

fn writeConfigNew(dir_path: [:0]const u8) void {
    var new_buf: [512:0]u8 = undefined;
    const new_path = std.mem.printSentinel(&new_buf, "{s}/config.new", .{dir_path}, 0) catch return;
    var stale = true;
    const nrc = linux.open(new_path.ptr, .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(nrc) == .SUCCESS) {
        const nfd: i32 = @intCast(nrc);
        var nbuf: [2048]u8 = undefined;
        var ntotal: usize = 0;
        while (ntotal < nbuf.len) {
            const r = linux.read(nfd, nbuf[ntotal..].ptr, nbuf.len - ntotal);
            if (linux.errno(r) != .SUCCESS or r == 0) break;
            ntotal += r;
        }
        _ = linux.close(nfd);
        stale = needsMigration(nbuf[0..ntotal]);
    }
    if (!stale) return;
    _ = linux.unlink(new_path.ptr);
    const wrc = linux.open(new_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    if (linux.errno(wrc) != .SUCCESS) return;
    const wfd: i32 = @intCast(wrc);
    defer _ = linux.close(wfd);
    _ = linux.write(wfd, DEFAULT_CONFIG_TEMPLATE.ptr, DEFAULT_CONFIG_TEMPLATE.len);
}

fn writeDefaultTemplate(file_path: [:0]const u8) void {
    const wrc = linux.open(file_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    if (linux.errno(wrc) != .SUCCESS) return;
    const wfd: i32 = @intCast(wrc);
    defer _ = linux.close(wfd);
    _ = linux.write(wfd, DEFAULT_CONFIG_TEMPLATE.ptr, DEFAULT_CONFIG_TEMPLATE.len);
}

fn loadTargetInto(gpa: std.mem.Allocator, cfg: *RuntimeConfig, target: Target) void {
    if (target.create) ensureDir(target.dir);
    if (readAll(gpa, target.file)) |content| {
        defer gpa.free(content);
        if (content.len > 0) parser.parse(content, cfg, gpa);
        if (target.create and needsMigration(content)) writeConfigNew(target.dir);
    } else if (target.create) {
        // Missing implicit config: write the template once.
        writeDefaultTemplate(target.file);
    }
}

fn applyOverrides(gpa: std.mem.Allocator, cfg: *RuntimeConfig, overrides: []const []const u8) void {
    for (overrides) |entry| {
        const line = std.fmt.allocPrint(gpa, "{s}\n", .{entry}) catch continue;
        defer gpa.free(line);
        parser.parse(line, cfg, gpa);
    }
}

/// Load the config file plus ordered `-o key=value` overrides. Missing explicit
/// files load as defaults; use `fileExists` first when that should be an error.
pub fn load(
    gpa: std.mem.Allocator,
    explicit: ?[]const u8,
    overrides: []const []const u8,
) RuntimeConfig {
    var dir_buf: [512:0]u8 = undefined;
    var file_buf: [512:0]u8 = undefined;
    const target = resolveTarget(&dir_buf, &file_buf, explicit) orelse return RuntimeConfig{};
    var cfg = RuntimeConfig{};
    loadTargetInto(gpa, &cfg, target);
    applyOverrides(gpa, &cfg, overrides);
    return cfg;
}

pub fn loadOrCreate(gpa: std.mem.Allocator) RuntimeConfig {
    return load(gpa, null, &.{});
}

/// Load from an explicit zinc dir (used by tests with a scratch dir — no env
/// manipulation needed).
pub fn loadOrCreateAt(gpa: std.mem.Allocator, dir_path: [:0]const u8) RuntimeConfig {
    var cfg = RuntimeConfig{};
    var file_buf: [512:0]u8 = undefined;
    const file_path = std.mem.printSentinel(&file_buf, "{s}/config", .{dir_path}, 0) catch return cfg;
    loadTargetInto(gpa, &cfg, .{
        .dir = dir_path,
        .file = file_path,
        .name = "config",
        .create = true,
    });
    return cfg;
}

pub const CheckReport = struct {
    messages: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *CheckReport, gpa: std.mem.Allocator) void {
        for (self.messages.items) |m| gpa.free(m);
        self.messages.deinit(gpa);
    }

    pub fn ok(self: *const CheckReport) bool {
        return self.messages.items.len == 0;
    }

    fn add(self: *CheckReport, gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(gpa, fmt, args) catch return;
        self.messages.append(gpa, msg) catch gpa.free(msg);
    }
};

fn runtimeChanged(cfg: *const RuntimeConfig) bool {
    const empty = RuntimeConfig{};
    const info = @typeInfo(RuntimeConfig).@"struct";
    inline for (info.field_names, info.field_types) |name, FieldType| {
        const a = @field(cfg, name);
        const b = @field(empty, name);
        if (FieldType == ?[]const u8) {
            if ((a == null) != (b == null)) return true;
        } else if (!std.meta.eql(a, b)) {
            return true;
        }
    }
    return false;
}

/// True when a key/value pair parsed cleanly but intentionally leaves the
/// field at its default (empty strings and "auto" sizes).
fn acceptedNoOp(key: []const u8, val: []const u8) bool {
    const v = std.mem.trim(u8, val, " \t\r\n\"'");
    if (v.len == 0) {
        const text_keys = [_][]const u8{
            "font-family", "font",           "shell",                   "command",
            "editor",      "editor-command", "editor-command-terminal",
        };
        for (text_keys) |k| if (parser.keyIs(key, k)) return true;
        return false;
    }
    if (std.ascii.eqlIgnoreCase(v, "auto")) {
        const size_keys = [_][]const u8{
            "window-width", "window-height", "window-size", "initial-window-size",
        };
        for (size_keys) |k| if (parser.keyIs(key, k)) return true;
    }
    if (parser.keyIs(key, "config-version")) {
        _ = std.fmt.parseInt(u32, v, 10) catch return false;
        return true;
    }
    return false;
}

fn lineApplied(gpa: std.mem.Allocator, key: []const u8, val: []const u8) bool {
    const line = std.fmt.allocPrint(gpa, "{s} = {s}\n", .{ key, val }) catch return true;
    defer gpa.free(line);
    var scratch = RuntimeConfig{};
    defer scratch.deinit(gpa);
    parser.parse(line, &scratch, gpa);
    return runtimeChanged(&scratch);
}

fn checkEntry(
    rep: *CheckReport,
    gpa: std.mem.Allocator,
    where: []const u8,
    key: []const u8,
    val: []const u8,
) void {
    if (!parser.isKnownKey(key)) {
        rep.add(gpa, "{s}: unknown key '{s}'", .{ where, key });
        return;
    }
    if (!lineApplied(gpa, key, val) and !acceptedNoOp(key, val)) {
        rep.add(gpa, "{s}: invalid value for '{s}'", .{ where, key });
    }
}

/// Validate only `-o` overrides (used before starting the live window, where
/// existing config-file problems keep their historical tolerant behavior).
pub fn checkOverrides(gpa: std.mem.Allocator, overrides: []const []const u8) CheckReport {
    var rep = CheckReport{};
    checkOverrideList(&rep, gpa, overrides);
    return rep;
}

fn checkOverrideList(rep: *CheckReport, gpa: std.mem.Allocator, overrides: []const []const u8) void {
    for (overrides) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse {
            rep.add(gpa, "-o '{s}': expected key=value", .{entry});
            continue;
        };
        const key = std.mem.trim(u8, entry[0..eq], " \t");
        const val = std.mem.trim(u8, entry[eq + 1 ..], " \t");
        var where_buf: [600]u8 = undefined;
        const where = std.fmt.bufPrint(&where_buf, "-o '{s}'", .{entry}) catch "-o";
        if (key.len == 0) {
            rep.add(gpa, "{s}: empty key", .{where});
            continue;
        }
        checkEntry(rep, gpa, where, key, val);
    }
}
pub fn check(
    gpa: std.mem.Allocator,
    explicit: ?[]const u8,
    overrides: []const []const u8,
) CheckReport {
    var rep = CheckReport{};

    var dir_buf: [512:0]u8 = undefined;
    var file_buf: [512:0]u8 = undefined;
    const target = resolveTarget(&dir_buf, &file_buf, explicit) orelse {
        rep.add(gpa, "invalid config path", .{});
        return rep;
    };

    if (readAll(gpa, target.file)) |content| {
        defer gpa.free(content);
        var line_no: usize = 0;
        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |raw| {
            line_no += 1;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#' or (line.len >= 2 and line[0] == '/' and line[1] == '/')) continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
                var where_buf: [600]u8 = undefined;
                const where = std.fmt.bufPrint(&where_buf, "{s}:{d}", .{ target.file, line_no }) catch target.file;
                rep.add(gpa, "{s}: expected key = value", .{where});
                continue;
            };
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
            var where_buf: [600]u8 = undefined;
            const where = std.fmt.bufPrint(&where_buf, "{s}:{d}", .{ target.file, line_no }) catch target.file;
            if (key.len == 0) {
                rep.add(gpa, "{s}: empty key", .{where});
                continue;
            }
            checkEntry(&rep, gpa, where, key, val);
        }
    } else if (explicit != null) {
        rep.add(gpa, "{s}: cannot read config", .{target.file});
    }

    checkOverrideList(&rep, gpa, overrides);

    return rep;
}

test "default template parses valid config" {
    var cfg = RuntimeConfig{};
    defer cfg.deinit(std.testing.allocator);
    parser.parse(DEFAULT_CONFIG_TEMPLATE, &cfg, std.testing.allocator);

    // Verify template defaults match current Zinc defaults 100%
    try std.testing.expectEqual(@as(?f32, 12.0), cfg.font_size);
    try std.testing.expectEqual(@as(?bool, false), cfg.font_subpixel);
    try std.testing.expectEqual(@as(?bool, false), cfg.font_nerd_symbols);
    try std.testing.expectEqual(@as(?bool, false), cfg.linear_blending);
    try std.testing.expectEqual(@as(?u32, 25), cfg.pad_x);
    try std.testing.expectEqual(@as(?u32, 25), cfg.pad_y);
    try std.testing.expectEqual(@as(?u32, 0), cfg.alt_pad_x);
    try std.testing.expectEqual(@as(?u32, 0), cfg.alt_pad_y);
    try std.testing.expectEqual(@as(?u32, 0x0B0F11), cfg.bg);
    try std.testing.expectEqual(@as(?u32, 0xDCDCCC), cfg.fg);
    try std.testing.expectEqual(@as(?u32, 0xDCDCCC), cfg.selection_bg);
    try std.testing.expectEqual(@as(?u32, 0x0B0F11), cfg.selection_fg);
    try std.testing.expectEqual(@as(?u32, 0xDCDCCC), cfg.cursor_color);
    try std.testing.expectEqual(@as(?u32, 0x8CD0D3), cfg.link_color);
    try std.testing.expectEqual(@as(?u8, 199), cfg.bg_opacity);
    try std.testing.expectEqual(@as(?parser.CursorStyle, .bar), cfg.cursor_style);
    try std.testing.expectEqual(@as(?bool, true), cfg.cursor_blink);
    try std.testing.expectEqual(@as(?f32, 1.5), cfg.cursor_thick_px);
    try std.testing.expectEqual(@as(?bool, false), cfg.selection_single_cell);
    try std.testing.expectEqual(@as(?bool, true), cfg.cursor_glide);
    try std.testing.expectEqual(@as(?u16, 60), cfg.cursor_glide_ms);
    try std.testing.expectEqual(@as(?f32, 1.0), cfg.cursor_overshoot);
    try std.testing.expectEqual(@as(?u16, 0), cfg.cursor_trail_ms);
    try std.testing.expectEqual(@as(?bool, true), cfg.smooth_scroll);
    try std.testing.expectEqual(@as(?u16, 110), cfg.smooth_scroll_ms);
    try std.testing.expectEqual(@as(?u32, 5), cfg.scroll_step);
    try std.testing.expectEqual(@as(?bool, false), cfg.find_match_numbers);
    try std.testing.expectEqual(@as(?u8, 2), cfg.find_number_scale);
    try std.testing.expectEqual(@as(?[]const u8, null), cfg.shell);
    try std.testing.expectEqual(@as(?bool, false), cfg.login_shell);
    try std.testing.expectEqual(@as(?u16, null), cfg.window_width);
    try std.testing.expectEqual(@as(?u16, null), cfg.window_height);
    try std.testing.expectEqual(@as(?parser.TabBarMode, .auto), cfg.tab_bar);
    try std.testing.expectEqual(@as(?bool, true), cfg.tab_inherit_cwd);
    try std.testing.expectEqual(@as(?bool, true), cfg.tab_close_confirm);
    try std.testing.expectEqual(@as(?bool, true), cfg.tab_alt_digits);
    // Palette entries are documentation only: nothing is pinned, so a
    // fresh config tracks the built-in palette.
    for (cfg.palette) |entry| try std.testing.expect(entry == null);
}

test "template palette comments match built-in defaults" {
    // Guards drift between the commented examples and config.ansi.
    const defaults = (config_mod.Config{}).ansi;
    for (defaults, 0..) |color, i| {
        var buf: [64]u8 = undefined;
        const line = if (i < 8)
            try std.fmt.bufPrint(&buf, "# regular{d} = #{x:0>6}\n", .{ i, color })
        else
            try std.fmt.bufPrint(&buf, "# bright{d} = #{x:0>6}\n", .{ i - 8, color });
        try std.testing.expect(std.mem.indexOf(u8, DEFAULT_CONFIG_TEMPLATE, line) != null);
    }
}

test "needsMigration stamps" {
    try std.testing.expect(needsMigration("background = #0b0f11\n"));
    try std.testing.expect(needsMigration("config-version = 0\n"));
    try std.testing.expect(needsMigration("config-version = 1\n"));
    try std.testing.expect(needsMigration("config-version = 2\n"));
    try std.testing.expect(needsMigration("config-version = 3\n"));
    try std.testing.expect(needsMigration("config-version = 4\n"));
    try std.testing.expect(needsMigration("config-version = 5\n"));
    try std.testing.expect(needsMigration("config-version = 6\n"));
    try std.testing.expect(needsMigration("config-version = 7\n"));
    try std.testing.expect(needsMigration("config-version = 8\n"));
    try std.testing.expect(needsMigration("config-version = 9\n"));
    try std.testing.expect(needsMigration("config-version = 10\n"));
    try std.testing.expect(!needsMigration("config-version = 11\n"));
    try std.testing.expect(needsMigration("config-version = banana\n"));
    try std.testing.expect(!needsMigration("config-version = 12\n"));
    try std.testing.expect(!needsMigration("# c\nconfig_version = 99\n"));
    try std.testing.expect(!needsMigration(DEFAULT_CONFIG_TEMPLATE));
}

test "outdated config writes config.new once, leaves config alone" {
    const H = struct {
        fn readAll(path: [*:0]const u8, buf: []u8) usize {
            const r = linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
            if (linux.errno(r) != .SUCCESS) return 0;
            const fd: i32 = @intCast(r);
            defer _ = linux.close(fd);
            var total: usize = 0;
            while (total < buf.len) {
                const n = linux.read(fd, buf[total..].ptr, buf.len - total);
                if (linux.errno(n) != .SUCCESS or n == 0) break;
                total += n;
            }
            return total;
        }
    };
    const tdir: [:0]const u8 = "/tmp/zinc-cfg-migrate-test";
    const tcfg: [:0]const u8 = "/tmp/zinc-cfg-migrate-test/config";
    const tnew: [:0]const u8 = "/tmp/zinc-cfg-migrate-test/config.new";
    _ = linux.unlink(tcfg.ptr);
    _ = linux.unlink(tnew.ptr);
    {
        const w = linux.open(tcfg.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
        // loadOrCreateAt creates the dir itself on first use.
        if (linux.errno(w) != .SUCCESS) {
            _ = linux.mkdir(tdir.ptr, 0o755);
            const w2 = linux.open(tcfg.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
            try std.testing.expect(linux.errno(w2) == .SUCCESS);
            const wfd: i32 = @intCast(w2);
            const seed = "background = #0b0f11\n";
            _ = linux.write(wfd, seed.ptr, seed.len);
            _ = linux.close(wfd);
        } else {
            const wfd: i32 = @intCast(w);
            const seed = "background = #0b0f11\n";
            _ = linux.write(wfd, seed.ptr, seed.len);
            _ = linux.close(wfd);
        }
    }
    {
        var cfg = loadOrCreateAt(std.testing.allocator, tdir);
        defer cfg.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(?u32, 0x0B0F11), cfg.bg);
    }
    // config.new appeared with the current template; original untouched.
    var nbuf: [8192]u8 = undefined;
    const nlen = H.readAll(tnew.ptr, &nbuf);
    try std.testing.expect(nlen > 0);
    try std.testing.expect(std.mem.indexOf(u8, nbuf[0..nlen], "config-version = 11") != null);
    try std.testing.expect(std.mem.indexOf(u8, nbuf[0..nlen], "tab-bar") != null);
    try std.testing.expect(std.mem.indexOf(u8, nbuf[0..nlen], "session-inherit-cwd") != null);
    try std.testing.expect(std.mem.indexOf(u8, nbuf[0..nlen], "find-match-numbers") != null);
    try std.testing.expect(std.mem.indexOf(u8, nbuf[0..nlen], "cursor-glide") != null);
    try std.testing.expect(std.mem.indexOf(u8, nbuf[0..nlen], "window-width") != null);
    try std.testing.expect(std.mem.indexOf(u8, nbuf[0..nlen], "window-size") != null);
    try std.testing.expect(std.mem.indexOf(u8, nbuf[0..nlen], "# regular0 = #222222") != null);
    try std.testing.expect(std.mem.indexOf(u8, nbuf[0..nlen], "# bright7 = #ffffff") != null);
    var cbuf: [256]u8 = undefined;
    const clen = H.readAll(tcfg.ptr, &cbuf);
    try std.testing.expectEqualStrings("background = #0b0f11\n", cbuf[0..clen]);
    // Second load: config.new already current, left alone (same bytes).
    {
        var cfg2 = loadOrCreateAt(std.testing.allocator, tdir);
        defer cfg2.deinit(std.testing.allocator);
    }
    var nbuf2: [8192]u8 = undefined;
    const nlen2 = H.readAll(tnew.ptr, &nbuf2);
    try std.testing.expectEqual(nlen, nlen2);
    try std.testing.expectEqualSlices(u8, nbuf[0..nlen], nbuf2[0..nlen2]);
    _ = linux.unlink(tcfg.ptr);
    _ = linux.unlink(tnew.ptr);
}

test "template stamp matches CURRENT_CONFIG_VERSION" {
    var found: ?u32 = null;
    var it = std.mem.splitScalar(u8, DEFAULT_CONFIG_TEMPLATE, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "config-version")) {
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            found = std.fmt.parseInt(u32, std.mem.trim(u8, line[eq + 1 ..], " \t"), 10) catch null;
        }
    }
    try std.testing.expectEqual(@as(?u32, CURRENT_CONFIG_VERSION), found);
}

test "template documents every supported key" {
    const keys = [_][]const u8{
        "font-size",           "font-subpixel",           "font-nerd-symbols",     "alpha-blending",       "font-family",
        "padding-x",           "padding-y",               "alt-padding-x",         "alt-padding-y",        "decorations",
        "background",          "foreground",              "selection-background",  "selection-foreground", "cursor-color",
        "link-color",          "background-opacity",      "cursor-style",          "cursor-blink",         "cursor-thickness",
        "cursor-glide",        "cursor-glide-ms",         "cursor-overshoot",      "cursor-trail-ms",      "smooth-scroll",
        "smooth-scroll-ms",    "scroll-step",             "selection-single-cell", "find-match-numbers",   "find-number-scale",
        "editor-command",      "editor-command-terminal", "dir-cd-mod",            "dir-open-mod",         "dir-cd-ls",
        "shell",               "login-shell",             "window-width",          "window-height",        "window-size",
        "session-inherit-cwd", "config-version",          "regular0",              "regular7",             "bright0",
        "bright7",             "color0",                  "palette = ",            "tab-bar",              "tab-inherit-cwd",
        "tab-close-confirm",   "tab-alt-digits",
    };
    for (keys) |k| {
        try std.testing.expect(std.mem.indexOf(u8, DEFAULT_CONFIG_TEMPLATE, k) != null);
    }
}

test "resolveTarget handles explicit and relative paths" {
    var d: [512:0]u8 = undefined;
    var f: [512:0]u8 = undefined;
    const abs = resolveTarget(&d, &f, "/tmp/zinc-rt/config").?;
    try std.testing.expectEqualStrings("/tmp/zinc-rt", abs.dir);
    try std.testing.expectEqualStrings("/tmp/zinc-rt/config", abs.file);
    try std.testing.expectEqualStrings("config", abs.name);
    try std.testing.expect(!abs.create);

    const rel = resolveTarget(&d, &f, "local.conf").?;
    try std.testing.expectEqualStrings(".", rel.dir);
    try std.testing.expectEqualStrings("local.conf", rel.name);
    try std.testing.expect(!rel.create);
}

test "load applies ordered overrides after the file" {
    const path: [:0]const u8 = "/tmp/zinc-override-test.conf";
    const fd = linux.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(fd));
    const seed = "font-size = 10\nbackground = #000000\n";
    _ = linux.write(@intCast(fd), seed.ptr, seed.len);
    _ = linux.close(@intCast(fd));
    defer _ = linux.unlink(path.ptr);

    var cfg = load(std.testing.allocator, path, &.{ "font-size=12", "background=#111111", "font-size=14" });
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?f32, 14), cfg.font_size);
    try std.testing.expectEqual(@as(?u32, 0x111111), cfg.bg);
}

test "check reports unknown keys and bad override values" {
    var cfg_buf: [512:0]u8 = undefined;
    const path: [:0]const u8 = "/tmp/zinc-check-test.conf";
    _ = std.mem.printSentinel(&cfg_buf, "{s}", .{path}, 0) catch unreachable;
    const fd = linux.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(fd));
    const seed = "font-size = 12\nnonsense = 1\n";
    _ = linux.write(@intCast(fd), seed.ptr, seed.len);
    _ = linux.close(@intCast(fd));
    defer _ = linux.unlink(path.ptr);

    var rep = check(std.testing.allocator, path, &.{"font-size=banana"});
    defer rep.deinit(std.testing.allocator);
    try std.testing.expect(!rep.ok());
    var saw_key = false;
    var saw_value = false;
    for (rep.messages.items) |m| {
        if (std.mem.indexOf(u8, m, "nonsense") != null) saw_key = true;
        if (std.mem.indexOf(u8, m, "font-size") != null) saw_value = true;
    }
    try std.testing.expect(saw_key);
    try std.testing.expect(saw_value);

    var ok_rep = checkOverrides(std.testing.allocator, &.{ "font-size=13", "login-shell=true" });
    defer ok_rep.deinit(std.testing.allocator);
    try std.testing.expect(ok_rep.ok());
}
