//! Zero-dependency streaming key-value configuration parser (Ghostty/Foot style).
//! Parses `key = value` format with `#` comments, hex colors, numbers, booleans, and enums.

const std = @import("std");
const config_mod = @import("../config.zig");
const input_kb = @import("../input/keyboard.zig");
pub const CursorStyle = config_mod.CursorStyle;
pub const DecorationMode = config_mod.DecorationMode;
pub const TabBarMode = config_mod.TabBarMode;

pub const RuntimeConfig = struct {
    font_size: ?f32 = null,
    font_subpixel: ?bool = null,
    font_nerd_symbols: ?bool = null,
    linear_blending: ?bool = null,
    font_family: ?[]const u8 = null,
    shell: ?[]const u8 = null,
    login_shell: ?bool = null,
    session_inherit_cwd: ?bool = null,
    window_width: ?u16 = null,
    window_height: ?u16 = null,
    decorations: ?DecorationMode = null,
    pad_x: ?u32 = null,
    pad_y: ?u32 = null,
    alt_pad_x: ?u32 = null,
    alt_pad_y: ?u32 = null,
    bg: ?u32 = null,
    fg: ?u32 = null,
    selection_bg: ?u32 = null,
    selection_fg: ?u32 = null,
    cursor_color: ?u32 = null,
    cursor_text_color: ?u32 = null,
    link_color: ?u32 = null,
    /// Palette overrides for all 256 indexed colors (0-7 regular, 8-15
    /// bright, 16-255 extended). null keeps the built-in default.
    palette: [256]?u32 = @splat(null),
    bg_opacity: ?u8 = null,
    cursor_style: ?CursorStyle = null,
    cursor_blink: ?bool = null,
    cursor_thick_px: ?f32 = null,
    selection_single_cell: ?bool = null,
    click_to_move: ?bool = null,
    cursor_glide: ?bool = null,
    cursor_glide_ms: ?u16 = null,
    cursor_overshoot: ?f32 = null,
    cursor_trail_ms: ?u16 = null,
    smooth_scroll: ?bool = null,
    smooth_scroll_ms: ?u16 = null,
    selection_autoscroll: ?bool = null,
    scroll_step: ?u32 = null,
    find_match_numbers: ?bool = null,
    find_number_scale: ?u8 = null,
    editor_command: ?[]const u8 = null,
    editor_command_terminal: ?[]const u8 = null,
    dir_cd_mod: ?input_kb.Mods = null,
    dir_open_mod: ?input_kb.Mods = null,
    dir_cd_ls: ?bool = null,
    tab_bar: ?TabBarMode = null,
    tab_inherit_cwd: ?bool = null,
    tab_close_confirm: ?bool = null,
    tab_alt_digits: ?bool = null,

    pub fn deinit(self: *RuntimeConfig, gpa: std.mem.Allocator) void {
        if (self.shell) |s| {
            gpa.free(s);
            self.shell = null;
        }
        if (self.font_family) |f| {
            gpa.free(f);
            self.font_family = null;
        }
        if (self.editor_command) |e| {
            gpa.free(e);
            self.editor_command = null;
        }
        if (self.editor_command_terminal) |e| {
            gpa.free(e);
            self.editor_command_terminal = null;
        }
    }
};

pub fn parseColor(raw: []const u8) ?u32 {
    var s = std.mem.trim(u8, raw, " \t\r\n\"'");
    if (std.mem.startsWith(u8, s, "#")) {
        s = s[1..];
    } else if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) {
        s = s[2..];
    }
    if (s.len == 6) {
        return std.fmt.parseInt(u32, s, 16) catch null;
    } else if (s.len == 3) {
        const r = std.fmt.parseInt(u8, s[0..1], 16) catch return null;
        const g = std.fmt.parseInt(u8, s[1..2], 16) catch return null;
        const b = std.fmt.parseInt(u8, s[2..3], 16) catch return null;
        return (@as(u32, r * 0x11) << 16) | (@as(u32, g * 0x11) << 8) | @as(u32, b * 0x11);
    }
    return null;
}

pub fn parseOpacity(raw: []const u8) ?u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n\"'");
    if (std.mem.indexOfScalar(u8, s, '.') != null) {
        const f = std.fmt.parseFloat(f32, s) catch return null;
        const clamped = @max(0.0, @min(1.0, f));
        return @intFromFloat(@round(clamped * 255.0));
    }
    if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) {
        return std.fmt.parseInt(u8, s[2..], 16) catch null;
    }
    return std.fmt.parseInt(u8, s, 10) catch null;
}

pub fn parseBool(raw: []const u8) ?bool {
    const s = std.mem.trim(u8, raw, " \t\r\n\"'");
    if (std.ascii.eqlIgnoreCase(s, "true") or std.ascii.eqlIgnoreCase(s, "yes") or std.mem.eql(u8, s, "1")) {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(s, "false") or std.ascii.eqlIgnoreCase(s, "no") or std.mem.eql(u8, s, "0")) {
        return false;
    }
    return null;
}

pub fn parseCursorStyle(raw: []const u8) ?CursorStyle {
    const s = std.mem.trim(u8, raw, " \t\r\n\"'");
    if (std.ascii.eqlIgnoreCase(s, "bar") or std.ascii.eqlIgnoreCase(s, "beam") or std.ascii.eqlIgnoreCase(s, "line")) {
        return .bar;
    }
    if (std.ascii.eqlIgnoreCase(s, "block")) {
        return .block;
    }
    if (std.ascii.eqlIgnoreCase(s, "underline") or std.ascii.eqlIgnoreCase(s, "under")) {
        return .underline;
    }
    return null;
}

/// Strip a trailing ` #comment` (hash outside quotes): lets users annotate
/// values without breaking quote stripping downstream. A leading `#`
/// (colors) and quoted hashes are left alone.
fn stripInlineComment(val: []const u8) []const u8 {
    var q: u8 = 0;
    var i: usize = 0;
    while (i < val.len) {
        const b = val[i];
        if (q == 0 and (b == '\'' or b == '"')) {
            q = b;
        } else if (q != 0 and b == q) {
            q = 0;
        } else if (b == '#' and q == 0 and i > 0 and (val[i - 1] == ' ' or val[i - 1] == '\t')) {
            return std.mem.trim(u8, val[0..i], " \t");
        }
        i += 1;
    }
    return val;
}

fn trimQuotes(val: []const u8) []const u8 {
    var s = std.mem.trim(u8, val, " \t\r\n");
    if (s.len >= 2) {
        if ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '\'' and s[s.len - 1] == '\'')) {
            return s[1 .. s.len - 1];
        }
    }
    return s;
}

/// Palette index from a per-color key, in the spellings theme files for
/// other terminals use: `regular0`..`regular7` / `bright0`..`bright7`
/// (foot) and `color0`..`color255` (kitty). Case-insensitive like every
/// other key; the number must be plain decimal.
pub fn paletteKeyIndex(key: []const u8) ?u8 {
    const families = [_]struct { prefix: []const u8, base: u16, count: u16 }{
        .{ .prefix = "regular", .base = 0, .count = 8 },
        .{ .prefix = "bright", .base = 8, .count = 8 },
        .{ .prefix = "color", .base = 0, .count = 256 },
    };
    for (families) |f| {
        if (key.len <= f.prefix.len or key.len > f.prefix.len + 3) continue;
        if (!std.ascii.eqlIgnoreCase(key[0..f.prefix.len], f.prefix)) continue;
        const n = parseDecimal(key[f.prefix.len..]) orelse return null;
        if (n >= f.count) return null;
        return @intCast(f.base + n);
    }
    return null;
}

/// 1-3 ASCII digits, nothing else (no sign, no `_`, unlike parseInt).
fn parseDecimal(s: []const u8) ?u16 {
    if (s.len == 0 or s.len > 3) return null;
    var n: u16 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return null;
        n = n * 10 + (ch - '0');
    }
    return n;
}

/// Palette index a config line sets, in any supported spelling. `val` is
/// everything after the line's first `=`.
pub fn paletteLineIndex(key: []const u8, val: []const u8) ?u8 {
    if (std.ascii.eqlIgnoreCase(key, "palette")) {
        const e = parsePaletteEntry(std.mem.trim(u8, val, " \t")) orelse return null;
        return e.idx;
    }
    return paletteKeyIndex(key);
}

/// Ghostty form: `palette = N=#rrggbb` (value is everything after the
/// key's `=`). N is decimal, or 0x/0o/0b-prefixed like Ghostty allows.
fn parsePaletteEntry(val: []const u8) ?struct { idx: u8, color: u32 } {
    const eq = std.mem.indexOfScalar(u8, val, '=') orelse return null;
    const idx_str = std.mem.trim(u8, val[0..eq], " \t");
    const idx: u8 = if (parseDecimal(idx_str)) |n|
        (if (n > 255) return null else @intCast(n))
    else if (idx_str.len > 2 and idx_str[0] == '0')
        std.fmt.parseInt(u8, idx_str, 0) catch return null
    else
        return null;
    const color = parseColor(stripInlineComment(std.mem.trim(u8, val[eq + 1 ..], " \t"))) orelse return null;
    return .{ .idx = idx, .color = color };
}

pub fn parse(content: []const u8, cfg: *RuntimeConfig, gpa: std.mem.Allocator) void {
    var line_it = std.mem.splitScalar(u8, content, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or (line.len >= 2 and line[0] == '/' and line[1] == '/')) {
            continue;
        }
        const eq_idx = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq_idx], " \t");
        const val = stripInlineComment(std.mem.trim(u8, line[eq_idx + 1 ..], " \t"));
        if (key.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(key, "font-size") or std.ascii.eqlIgnoreCase(key, "font_size")) {
            if (std.fmt.parseFloat(f32, trimQuotes(val))) |fs| {
                if (fs >= 1.0 and fs <= 128.0) cfg.font_size = fs;
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "font-subpixel") or std.ascii.eqlIgnoreCase(key, "font_subpixel")) {
            if (parseBool(val)) |b| cfg.font_subpixel = b;
        } else if (std.ascii.eqlIgnoreCase(key, "font-nerd-symbols") or std.ascii.eqlIgnoreCase(key, "font_nerd_symbols")) {
            if (parseBool(val)) |b| cfg.font_nerd_symbols = b;
        } else if (std.ascii.eqlIgnoreCase(key, "alpha-blending") or std.ascii.eqlIgnoreCase(key, "alpha_blending")) {
            const mode = trimQuotes(val);
            if (std.ascii.eqlIgnoreCase(mode, "linear")) {
                cfg.linear_blending = true;
            } else if (std.ascii.eqlIgnoreCase(mode, "native")) {
                cfg.linear_blending = false;
            }
        } else if (std.ascii.eqlIgnoreCase(key, "font-family") or std.ascii.eqlIgnoreCase(key, "font_family") or std.ascii.eqlIgnoreCase(key, "font")) {
            const font_name = trimQuotes(val);
            if (cfg.font_family) |old| gpa.free(old);
            cfg.font_family = if (font_name.len > 0) (gpa.dupe(u8, font_name) catch null) else null;
        } else if (std.ascii.eqlIgnoreCase(key, "padding-x") or std.ascii.eqlIgnoreCase(key, "pad-x") or std.ascii.eqlIgnoreCase(key, "padding_x") or std.ascii.eqlIgnoreCase(key, "pad_x")) {
            if (std.fmt.parseInt(u32, trimQuotes(val), 10)) |p| cfg.pad_x = p else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "padding-y") or std.ascii.eqlIgnoreCase(key, "pad-y") or std.ascii.eqlIgnoreCase(key, "padding_y") or std.ascii.eqlIgnoreCase(key, "pad_y")) {
            if (std.fmt.parseInt(u32, trimQuotes(val), 10)) |p| cfg.pad_y = p else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "alt-padding-x") or std.ascii.eqlIgnoreCase(key, "alt-pad-x") or std.ascii.eqlIgnoreCase(key, "alt_padding_x") or std.ascii.eqlIgnoreCase(key, "alt_pad_x")) {
            if (std.fmt.parseInt(u32, trimQuotes(val), 10)) |p| cfg.alt_pad_x = p else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "alt-padding-y") or std.ascii.eqlIgnoreCase(key, "alt-pad-y") or std.ascii.eqlIgnoreCase(key, "alt_padding_y") or std.ascii.eqlIgnoreCase(key, "alt_pad_y")) {
            if (std.fmt.parseInt(u32, trimQuotes(val), 10)) |p| cfg.alt_pad_y = p else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "background") or std.ascii.eqlIgnoreCase(key, "bg")) {
            if (parseColor(val)) |c| cfg.bg = c;
        } else if (std.ascii.eqlIgnoreCase(key, "foreground") or std.ascii.eqlIgnoreCase(key, "fg")) {
            if (parseColor(val)) |c| cfg.fg = c;
        } else if (std.ascii.eqlIgnoreCase(key, "selection-background") or std.ascii.eqlIgnoreCase(key, "selection-bg") or std.ascii.eqlIgnoreCase(key, "selection_background") or std.ascii.eqlIgnoreCase(key, "selection_bg")) {
            if (parseColor(val)) |c| cfg.selection_bg = c;
        } else if (std.ascii.eqlIgnoreCase(key, "selection-foreground") or std.ascii.eqlIgnoreCase(key, "selection-fg") or std.ascii.eqlIgnoreCase(key, "selection_foreground") or std.ascii.eqlIgnoreCase(key, "selection_fg")) {
            if (parseColor(val)) |c| cfg.selection_fg = c;
        } else if (std.ascii.eqlIgnoreCase(key, "cursor-color") or std.ascii.eqlIgnoreCase(key, "cursor_color")) {
            if (parseColor(val)) |c| cfg.cursor_color = c;
        } else if (std.ascii.eqlIgnoreCase(key, "cursor-text-color") or std.ascii.eqlIgnoreCase(key, "cursor_text_color") or std.ascii.eqlIgnoreCase(key, "cursor-text") or std.ascii.eqlIgnoreCase(key, "cursor_text")) {
            if (parseColor(val)) |c| cfg.cursor_text_color = c;
        } else if (std.ascii.eqlIgnoreCase(key, "cursor")) {
            // Foot two-color form (`cursor = <text> <bg>`) or Kitty single-color (`cursor = #bg`).
            const trimmed = trimQuotes(val);
            var it = std.mem.tokenizeAny(u8, trimmed, " \t");
            if (it.next()) |first| {
                if (it.next()) |second| {
                    if (parseColor(first)) |ct| cfg.cursor_text_color = ct;
                    if (parseColor(second)) |cb| cfg.cursor_color = cb;
                } else if (parseColor(first)) |cb| {
                    cfg.cursor_color = cb;
                }
            }
        } else if (std.ascii.eqlIgnoreCase(key, "link-color") or std.ascii.eqlIgnoreCase(key, "link_color")) {
            if (parseColor(val)) |c| cfg.link_color = c;
        } else if (std.ascii.eqlIgnoreCase(key, "palette")) {
            // Raw value: `N = #rrggbb` must not lose its color to the
            // inline-comment stripper (it only sees the color part).
            if (parsePaletteEntry(std.mem.trim(u8, line[eq_idx + 1 ..], " \t"))) |e| cfg.palette[e.idx] = e.color;
        } else if (paletteKeyIndex(key)) |idx| {
            if (parseColor(val)) |c| cfg.palette[idx] = c;
        } else if (std.ascii.eqlIgnoreCase(key, "background-opacity") or std.ascii.eqlIgnoreCase(key, "opacity") or std.ascii.eqlIgnoreCase(key, "background_opacity")) {
            if (parseOpacity(val)) |o| cfg.bg_opacity = o;
        } else if (std.ascii.eqlIgnoreCase(key, "cursor-style") or std.ascii.eqlIgnoreCase(key, "cursor_style")) {
            if (parseCursorStyle(val)) |cs| cfg.cursor_style = cs;
        } else if (std.ascii.eqlIgnoreCase(key, "cursor-blink") or std.ascii.eqlIgnoreCase(key, "cursor_blink")) {
            if (parseBool(val)) |b| cfg.cursor_blink = b;
        } else if (std.ascii.eqlIgnoreCase(key, "cursor-thickness") or std.ascii.eqlIgnoreCase(key, "cursor-thick") or std.ascii.eqlIgnoreCase(key, "cursor_thickness") or std.ascii.eqlIgnoreCase(key, "cursor_thick_px")) {
            if (std.fmt.parseFloat(f32, trimQuotes(val))) |ct| {
                if (ct >= 0.5 and ct <= 16.0) cfg.cursor_thick_px = ct;
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "selection-single-cell") or std.ascii.eqlIgnoreCase(key, "selection_single_cell")) {
            if (parseBool(val)) |b| cfg.selection_single_cell = b;
        } else if (std.ascii.eqlIgnoreCase(key, "click-to-move") or std.ascii.eqlIgnoreCase(key, "click_to_move")) {
            if (parseBool(val)) |b| cfg.click_to_move = b;
        } else if (std.ascii.eqlIgnoreCase(key, "cursor-glide") or std.ascii.eqlIgnoreCase(key, "cursor_glide")) {
            if (parseBool(val)) |b| cfg.cursor_glide = b;
        } else if (std.ascii.eqlIgnoreCase(key, "cursor-glide-ms") or std.ascii.eqlIgnoreCase(key, "cursor_glide_ms")) {
            if (std.fmt.parseInt(u16, trimQuotes(val), 10)) |m| {
                if (m <= 1000) cfg.cursor_glide_ms = m;
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "cursor-overshoot") or std.ascii.eqlIgnoreCase(key, "cursor_overshoot")) {
            if (std.fmt.parseFloat(f32, trimQuotes(val))) |f| {
                cfg.cursor_overshoot = @max(0.0, @min(2.0, f));
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "cursor-trail-ms") or std.ascii.eqlIgnoreCase(key, "cursor_trail_ms")) {
            if (std.fmt.parseInt(u16, trimQuotes(val), 10)) |m| {
                if (m <= 2000) cfg.cursor_trail_ms = m;
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "smooth-scroll") or std.ascii.eqlIgnoreCase(key, "smooth_scroll")) {
            if (parseBool(val)) |b| cfg.smooth_scroll = b;
        } else if (std.ascii.eqlIgnoreCase(key, "smooth-scroll-ms") or std.ascii.eqlIgnoreCase(key, "smooth_scroll_ms")) {
            if (std.fmt.parseInt(u16, trimQuotes(val), 10)) |m| {
                if (m <= 1000) cfg.smooth_scroll_ms = m;
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "selection-autoscroll") or std.ascii.eqlIgnoreCase(key, "selection_autoscroll")) {
            if (parseBool(val)) |b| cfg.selection_autoscroll = b;
        } else if (std.ascii.eqlIgnoreCase(key, "scroll-step") or std.ascii.eqlIgnoreCase(key, "scroll_step")) {
            if (std.fmt.parseInt(u32, trimQuotes(val), 10)) |s| {
                if (s >= 1 and s <= 100) cfg.scroll_step = s;
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "find-match-numbers") or std.ascii.eqlIgnoreCase(key, "find_match_numbers")) {
            if (parseBool(val)) |b| cfg.find_match_numbers = b;
        } else if (std.ascii.eqlIgnoreCase(key, "find-number-scale") or std.ascii.eqlIgnoreCase(key, "find_number_scale")) {
            if (std.fmt.parseInt(u8, trimQuotes(val), 10)) |s| {
                if (s >= 1 and s <= 3) cfg.find_number_scale = s;
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "decorations") or std.ascii.eqlIgnoreCase(key, "decoration") or std.ascii.eqlIgnoreCase(key, "window-decorations") or std.ascii.eqlIgnoreCase(key, "window_decorations")) {
            const v = trimQuotes(val);
            if (std.ascii.eqlIgnoreCase(v, "auto")) {
                cfg.decorations = .auto;
            } else if (std.ascii.eqlIgnoreCase(v, "none") or std.ascii.eqlIgnoreCase(v, "false") or std.ascii.eqlIgnoreCase(v, "no") or std.ascii.eqlIgnoreCase(v, "0")) {
                cfg.decorations = .none;
            } else if (std.ascii.eqlIgnoreCase(v, "csd") or std.ascii.eqlIgnoreCase(v, "client")) {
                cfg.decorations = .csd;
            } else if (std.ascii.eqlIgnoreCase(v, "server") or std.ascii.eqlIgnoreCase(v, "ssd") or std.ascii.eqlIgnoreCase(v, "true") or std.ascii.eqlIgnoreCase(v, "yes") or std.ascii.eqlIgnoreCase(v, "1")) {
                cfg.decorations = .server;
            }
        } else if (std.ascii.eqlIgnoreCase(key, "editor-command") or std.ascii.eqlIgnoreCase(key, "editor_command") or std.ascii.eqlIgnoreCase(key, "editor")) {
            const cmd = trimQuotes(val);
            if (cfg.editor_command) |old| gpa.free(old);
            cfg.editor_command = if (cmd.len > 0) (gpa.dupe(u8, cmd) catch null) else null;
        } else if (std.ascii.eqlIgnoreCase(key, "editor-command-terminal") or std.ascii.eqlIgnoreCase(key, "editor_command_terminal")) {
            const cmd = trimQuotes(val);
            if (cfg.editor_command_terminal) |old| gpa.free(old);
            cfg.editor_command_terminal = if (cmd.len > 0) (gpa.dupe(u8, cmd) catch null) else null;
        } else if (std.ascii.eqlIgnoreCase(key, "dir-cd-mod") or std.ascii.eqlIgnoreCase(key, "dir_cd_mod")) {
            if (parseDirMods(val)) |m| cfg.dir_cd_mod = m;
        } else if (std.ascii.eqlIgnoreCase(key, "dir-open-mod") or std.ascii.eqlIgnoreCase(key, "dir_open_mod")) {
            if (parseDirMods(val)) |m| cfg.dir_open_mod = m;
        } else if (std.ascii.eqlIgnoreCase(key, "dir-cd-ls") or std.ascii.eqlIgnoreCase(key, "dir_cd_ls")) {
            if (parseBool(val)) |b| cfg.dir_cd_ls = b;
        } else if (std.ascii.eqlIgnoreCase(key, "shell") or std.ascii.eqlIgnoreCase(key, "command")) {
            const sh = trimQuotes(val);
            if (cfg.shell) |old| gpa.free(old);
            cfg.shell = if (sh.len > 0) (gpa.dupe(u8, sh) catch null) else null;
        } else if (std.ascii.eqlIgnoreCase(key, "login-shell") or std.ascii.eqlIgnoreCase(key, "login_shell")) {
            if (parseBool(val)) |b| cfg.login_shell = b;
        } else if (std.ascii.eqlIgnoreCase(key, "session-inherit-cwd") or std.ascii.eqlIgnoreCase(key, "session_inherit_cwd")) {
            if (parseBool(val)) |b| cfg.session_inherit_cwd = b;
        } else if (std.ascii.eqlIgnoreCase(key, "tab-bar") or std.ascii.eqlIgnoreCase(key, "tab_bar")) {
            const v = trimQuotes(val);
            if (std.ascii.eqlIgnoreCase(v, "auto")) {
                cfg.tab_bar = .auto;
            } else if (std.ascii.eqlIgnoreCase(v, "always") or std.ascii.eqlIgnoreCase(v, "true") or std.ascii.eqlIgnoreCase(v, "yes") or std.mem.eql(u8, v, "1")) {
                cfg.tab_bar = .always;
            } else if (std.ascii.eqlIgnoreCase(v, "never") or std.ascii.eqlIgnoreCase(v, "hidden") or std.ascii.eqlIgnoreCase(v, "false") or std.ascii.eqlIgnoreCase(v, "no") or std.mem.eql(u8, v, "0")) {
                cfg.tab_bar = .never;
            }
        } else if (std.ascii.eqlIgnoreCase(key, "tab-inherit-cwd") or std.ascii.eqlIgnoreCase(key, "tab_inherit_cwd")) {
            if (parseBool(val)) |b| cfg.tab_inherit_cwd = b;
        } else if (std.ascii.eqlIgnoreCase(key, "tab-close-confirm") or std.ascii.eqlIgnoreCase(key, "tab_close_confirm")) {
            if (parseBool(val)) |b| cfg.tab_close_confirm = b;
        } else if (std.ascii.eqlIgnoreCase(key, "tab-alt-digits") or std.ascii.eqlIgnoreCase(key, "tab_alt_digits")) {
            if (parseBool(val)) |b| cfg.tab_alt_digits = b;
        } else if (std.ascii.eqlIgnoreCase(key, "window-width") or std.ascii.eqlIgnoreCase(key, "window_width")) {
            const w_s = trimQuotes(val);
            if (std.ascii.eqlIgnoreCase(w_s, "auto")) {
                cfg.window_width = null;
            } else if (std.fmt.parseInt(u16, w_s, 10)) |w| {
                if (w >= 15 and w <= 1000) cfg.window_width = w;
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "window-height") or std.ascii.eqlIgnoreCase(key, "window_height")) {
            const h_s = trimQuotes(val);
            if (std.ascii.eqlIgnoreCase(h_s, "auto")) {
                cfg.window_height = null;
            } else if (std.fmt.parseInt(u16, h_s, 10)) |h| {
                if (h >= 3 and h <= 500) cfg.window_height = h;
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(key, "window-size") or std.ascii.eqlIgnoreCase(key, "window_size") or std.ascii.eqlIgnoreCase(key, "initial-window-size") or std.ascii.eqlIgnoreCase(key, "initial_window_size")) {
            const s = trimQuotes(val);
            if (std.mem.indexOfScalar(u8, s, 'x') orelse std.mem.indexOfScalar(u8, s, 'X')) |x_idx| {
                const w_str = std.mem.trim(u8, s[0..x_idx], " \t");
                const h_str = std.mem.trim(u8, s[x_idx + 1 ..], " \t");
                const w = std.fmt.parseInt(u16, w_str, 10) catch 0;
                const h = std.fmt.parseInt(u16, h_str, 10) catch 0;
                if (w >= 15 and w <= 1000) cfg.window_width = w;
                if (h >= 3 and h <= 500) cfg.window_height = h;
            }
        }
    }
}

/// Parse a modifier set: "ctrl", "shift", "ctrl+shift" (any order, `+`
/// or `,` separated), "off"/"none"/"" for empty. Unknown tokens are
/// ignored; a value with no known token leaves the config untouched.
pub fn parseDirMods(raw: []const u8) ?input_kb.Mods {
    var s = std.mem.trim(u8, raw, " \t\r\n\"'");
    if (s.len == 0) return input_kb.Mods{};
    if (std.ascii.eqlIgnoreCase(s, "off") or std.ascii.eqlIgnoreCase(s, "none")) return input_kb.Mods{};
    var m = input_kb.Mods{};
    var seen = false;
    while (s.len > 0) {
        var tok = s;
        if (std.mem.indexOfAny(u8, s, "+,")) |i| {
            tok = s[0..i];
            s = s[i + 1 ..];
        } else {
            s = s[0..0];
        }
        tok = std.mem.trim(u8, tok, " \t");
        if (std.ascii.eqlIgnoreCase(tok, "ctrl") or std.ascii.eqlIgnoreCase(tok, "control")) {
            m.ctrl = true;
            seen = true;
        } else if (std.ascii.eqlIgnoreCase(tok, "shift")) {
            m.shift = true;
            seen = true;
        } else if (tok.len > 0) {
            return null;
        }
    }
    if (!seen) return null;
    return m;
}

test "parse color formats" {
    try std.testing.expectEqual(@as(?u32, 0x0B0F11), parseColor("#0B0F11"));
    try std.testing.expectEqual(@as(?u32, 0x0B0F11), parseColor("0x0B0F11"));
    try std.testing.expectEqual(@as(?u32, 0xDCDCCC), parseColor("DCDCCC"));
    try std.testing.expectEqual(@as(?u32, 0xFFFFFF), parseColor("#fff"));
    try std.testing.expectEqual(@as(?u32, 0x112233), parseColor("#123"));
}

test "parse palette keys" {
    const text =
        \\regular0 = #45475a
        \\regular7 = bac2de
        \\bright0 = 585b70
        \\bright7 = #a6adc8 # lavender
        \\color4 = 0x89b4fa
        \\color14 = #abcdef
        \\color200 = #102030
        \\palette = 5=#bb78d9
        \\palette = 0x10=#010203
        \\palette = 255 = #fefefe # comment
        \\regular8 = #ffffff
        \\bright9 = #ffffff
        \\color256 = #ffffff
        \\color+1 = #ffffff
        \\color1_0 = #ffffff
        \\palette = 256=#ffffff
        \\palette = #ffffff
        \\palette = 6=nope
    ;
    var cfg = RuntimeConfig{};
    defer cfg.deinit(std.testing.allocator);
    parse(text, &cfg, std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, 0x45475A), cfg.palette[0]);
    try std.testing.expectEqual(@as(?u32, 0xBAC2DE), cfg.palette[7]);
    try std.testing.expectEqual(@as(?u32, 0x585B70), cfg.palette[8]);
    try std.testing.expectEqual(@as(?u32, 0xA6ADC8), cfg.palette[15]);
    try std.testing.expectEqual(@as(?u32, 0x89B4FA), cfg.palette[4]);
    try std.testing.expectEqual(@as(?u32, 0xABCDEF), cfg.palette[14]);
    try std.testing.expectEqual(@as(?u32, 0x102030), cfg.palette[200]);
    try std.testing.expectEqual(@as(?u32, 0xBB78D9), cfg.palette[5]);
    try std.testing.expectEqual(@as(?u32, 0x010203), cfg.palette[16]);
    try std.testing.expectEqual(@as(?u32, 0xFEFEFE), cfg.palette[255]);
    // Rejected spellings leave their slots untouched.
    try std.testing.expect(cfg.palette[1] == null);
    try std.testing.expect(cfg.palette[6] == null);
    try std.testing.expect(cfg.palette[9] == null);
    try std.testing.expect(cfg.palette[10] == null);
}

test "parse opacity formats" {
    try std.testing.expectEqual(@as(?u8, 199), parseOpacity("0.78"));
    try std.testing.expectEqual(@as(?u8, 255), parseOpacity("1.0"));
    try std.testing.expectEqual(@as(?u8, 0), parseOpacity("0.0"));
    try std.testing.expectEqual(@as(?u8, 0xC7), parseOpacity("0xC7"));
    try std.testing.expectEqual(@as(?u8, 200), parseOpacity("200"));
}

test "parse bools and enums" {
    try std.testing.expectEqual(@as(?bool, true), parseBool("true"));
    try std.testing.expectEqual(@as(?bool, true), parseBool("yes"));
    try std.testing.expectEqual(@as(?bool, true), parseBool("1"));
    try std.testing.expectEqual(@as(?bool, false), parseBool("false"));
    try std.testing.expectEqual(@as(?bool, false), parseBool("no"));
    try std.testing.expectEqual(@as(?bool, false), parseBool("0"));

    try std.testing.expectEqual(@as(?CursorStyle, .bar), parseCursorStyle("bar"));
    try std.testing.expectEqual(@as(?CursorStyle, .bar), parseCursorStyle("beam"));
    try std.testing.expectEqual(@as(?CursorStyle, .block), parseCursorStyle("block"));
    try std.testing.expectEqual(@as(?CursorStyle, .underline), parseCursorStyle("underline"));
}

test "parse complete config content" {
    const text =
        \\# Test Config
        \\font-size = 14.5
        \\font-subpixel = false
        \\alpha-blending = linear
        \\font-nerd-symbols = true
        \\font-family = "JetBrainsMono Nerd Font"
        \\padding-x = 30
        \\padding-y = 20
        \\alt-padding-x = 0
        \\alt-padding-y = 0
        \\background = #1a1b26
        \\foreground = #c0caf5
        \\selection-background = #33467c
        \\selection-foreground = #c0caf5
        \\background-opacity = 0.85
        \\cursor-style = underline
        \\cursor-blink = false
        \\cursor-thickness = 2.0
        \\selection-single-cell = true
        \\find-match-numbers = true
        \\find-number-scale = 3
        \\cursor-glide = false
        \\cursor-glide-ms = 90
        \\cursor-overshoot = 0.5
        \\cursor-trail-ms = 250
        \\smooth-scroll = false
        \\smooth-scroll-ms = 200
        \\selection-autoscroll = false
        \\scroll-step = 5
        \\dir-cd-mod = ctrl
        \\dir-open-mod = shift
        \\decorations = csd
    ;

    var cfg = RuntimeConfig{};
    defer cfg.deinit(std.testing.allocator);
    parse(text, &cfg, std.testing.allocator);

    try std.testing.expectEqual(@as(?DecorationMode, .csd), cfg.decorations);

    try std.testing.expectEqual(@as(?f32, 14.5), cfg.font_size);
    try std.testing.expectEqual(@as(?bool, false), cfg.font_subpixel);
    try std.testing.expectEqual(@as(?bool, true), cfg.font_nerd_symbols);
    try std.testing.expectEqual(@as(?bool, true), cfg.linear_blending);
    try std.testing.expectEqualStrings("JetBrainsMono Nerd Font", cfg.font_family.?);
    try std.testing.expectEqual(@as(?u32, 30), cfg.pad_x);
    try std.testing.expectEqual(@as(?u32, 20), cfg.pad_y);
    try std.testing.expectEqual(@as(?u32, 0), cfg.alt_pad_x);
    try std.testing.expectEqual(@as(?u32, 0), cfg.alt_pad_y);
    try std.testing.expectEqual(@as(?u32, 0x1A1B26), cfg.bg);
    try std.testing.expectEqual(@as(?u32, 0xC0CAF5), cfg.fg);
    try std.testing.expectEqual(@as(?u32, 0x33467C), cfg.selection_bg);
    try std.testing.expectEqual(@as(?u32, 0xC0CAF5), cfg.selection_fg);
    try std.testing.expectEqual(@as(?u8, 217), cfg.bg_opacity);
    try std.testing.expectEqual(@as(?CursorStyle, .underline), cfg.cursor_style);
    try std.testing.expectEqual(@as(?bool, false), cfg.cursor_blink);
    try std.testing.expectEqual(@as(?f32, 2.0), cfg.cursor_thick_px);
    try std.testing.expectEqual(@as(?bool, true), cfg.selection_single_cell);
    try std.testing.expectEqual(@as(?bool, true), cfg.find_match_numbers);
    try std.testing.expectEqual(@as(?u8, 3), cfg.find_number_scale);
    try std.testing.expectEqual(@as(?bool, false), cfg.cursor_glide);
    try std.testing.expectEqual(@as(?u16, 90), cfg.cursor_glide_ms);
    try std.testing.expectEqual(@as(?f32, 0.5), cfg.cursor_overshoot);
    try std.testing.expectEqual(@as(?u16, 250), cfg.cursor_trail_ms);
    try std.testing.expectEqual(@as(?bool, false), cfg.smooth_scroll);
    try std.testing.expectEqual(@as(?u16, 200), cfg.smooth_scroll_ms);
    try std.testing.expectEqual(@as(?bool, false), cfg.selection_autoscroll);
    try std.testing.expectEqual(@as(?u32, 5), cfg.scroll_step);
    try std.testing.expectEqual(true, cfg.dir_cd_mod.?.ctrl);
    try std.testing.expectEqual(false, cfg.dir_cd_mod.?.shift);
    try std.testing.expectEqual(true, cfg.dir_open_mod.?.shift);
}

test "parse dir mods" {
    try std.testing.expectEqual(input_kb.Mods{ .ctrl = true }, parseDirMods("ctrl").?);
    try std.testing.expectEqual(input_kb.Mods{ .shift = true }, parseDirMods("shift").?);
    const both = parseDirMods("ctrl+shift").?;
    try std.testing.expect(both.ctrl and both.shift);
    const rev = parseDirMods("shift+ctrl").?;
    try std.testing.expect(rev.ctrl and rev.shift);
    try std.testing.expectEqual(input_kb.Mods{}, parseDirMods("off").?);
    try std.testing.expectEqual(input_kb.Mods{}, parseDirMods("").?);
    try std.testing.expect(parseDirMods("bogus") == null);
    try std.testing.expect(parseDirMods("ctrl+bogus") == null);
    var cfg = RuntimeConfig{};
    defer cfg.deinit(std.testing.allocator);
    parse("dir-cd-mod = ctrl+shift\ndir-open-mod = off\ndir-cd-ls = no\n", &cfg, std.testing.allocator);
    try std.testing.expect(cfg.dir_cd_mod.?.ctrl and cfg.dir_cd_mod.?.shift);
    try std.testing.expectEqual(input_kb.Mods{}, cfg.dir_open_mod.?);
    try std.testing.expectEqual(@as(?bool, false), cfg.dir_cd_ls);
}

test "parse find scale clamps + version-agnostic keys" {
    var cfg = RuntimeConfig{};
    defer cfg.deinit(std.testing.allocator);
    parse("find-number-scale = 9\nfind-match-numbers = no\n", &cfg, std.testing.allocator);
    try std.testing.expect(cfg.find_number_scale == null);
    try std.testing.expectEqual(@as(?bool, false), cfg.find_match_numbers);
}

test "parse editor-command" {
    var cfg = RuntimeConfig{};
    defer cfg.deinit(std.testing.allocator);
    parse("editor-command = \"zed {file}:{line}\"\n", &cfg, std.testing.allocator);
    try std.testing.expectEqualStrings("zed {file}:{line}", cfg.editor_command.?);
    parse("editor-command = \"\"\n", &cfg, std.testing.allocator);
    try std.testing.expect(cfg.editor_command == null);
    parse("editor-command-terminal = \"nano +{line} {file}\"\n", &cfg, std.testing.allocator);
    try std.testing.expectEqualStrings("nano +{line} {file}", cfg.editor_command_terminal.?);
}

test "inline comments" {
    var cfg = RuntimeConfig{};
    defer cfg.deinit(std.testing.allocator);
    parse("editor-command-terminal = \"nano +{line} {file}\" # my editor\nbackground = #0b0f11 # dark\nfont-family = \"a # b\"\n", &cfg, std.testing.allocator);
    try std.testing.expectEqualStrings("nano +{line} {file}", cfg.editor_command_terminal.?);
    try std.testing.expectEqual(@as(?u32, 0x0B0F11), cfg.bg);
    try std.testing.expectEqualStrings("a # b", cfg.font_family.?);
}

test "parse shell and login-shell" {
    var cfg = RuntimeConfig{};
    defer cfg.deinit(std.testing.allocator);
    parse("shell = \"fish\"\nlogin-shell = yes\n", &cfg, std.testing.allocator);
    try std.testing.expectEqualStrings("fish", cfg.shell.?);
    try std.testing.expectEqual(@as(?bool, true), cfg.login_shell);

    parse("shell = \"\"\nlogin-shell = false\n", &cfg, std.testing.allocator);
    try std.testing.expect(cfg.shell == null);
    try std.testing.expectEqual(@as(?bool, false), cfg.login_shell);
}

test "parse window-width, window-height, and window-size" {
    var cfg = RuntimeConfig{};
    defer cfg.deinit(std.testing.allocator);

    parse("window-width = 120\nwindow-height = 35\n", &cfg, std.testing.allocator);
    try std.testing.expectEqual(@as(?u16, 120), cfg.window_width);
    try std.testing.expectEqual(@as(?u16, 35), cfg.window_height);

    parse("window-size = 100x30\n", &cfg, std.testing.allocator);
    try std.testing.expectEqual(@as(?u16, 100), cfg.window_width);
    try std.testing.expectEqual(@as(?u16, 30), cfg.window_height);

    parse("initial-window-size = \"140 x 40\"\n", &cfg, std.testing.allocator);
    try std.testing.expectEqual(@as(?u16, 140), cfg.window_width);
    try std.testing.expectEqual(@as(?u16, 40), cfg.window_height);

    // Out of bounds / invalid inputs should not override valid settings
    parse("window-width = 5\nwindow-height = 1000\n", &cfg, std.testing.allocator);
    try std.testing.expectEqual(@as(?u16, 140), cfg.window_width);
    try std.testing.expectEqual(@as(?u16, 40), cfg.window_height);
}

test "parse tab keys" {
    var cfg = RuntimeConfig{};
    defer cfg.deinit(std.testing.allocator);
    parser_parse("tab-bar = always\ntab-inherit-cwd = false\ntab-close-confirm = no\ntab-alt-digits = 0\n", &cfg);
    try std.testing.expectEqual(@as(?TabBarMode, .always), cfg.tab_bar);
    try std.testing.expectEqual(@as(?bool, false), cfg.tab_inherit_cwd);
    try std.testing.expectEqual(@as(?bool, false), cfg.tab_close_confirm);
    try std.testing.expectEqual(@as(?bool, false), cfg.tab_alt_digits);
    parser_parse("tab-bar = hidden\n", &cfg);
    try std.testing.expectEqual(@as(?TabBarMode, .never), cfg.tab_bar);
    parser_parse("tab-bar = banana\n", &cfg);
    try std.testing.expectEqual(@as(?TabBarMode, .never), cfg.tab_bar);
}

fn parser_parse(content: []const u8, cfg: *RuntimeConfig) void {
    parse(content, cfg, std.testing.allocator);
}

test "parse session-inherit-cwd" {
    var cfg = RuntimeConfig{};
    defer cfg.deinit(std.testing.allocator);

    parse("session-inherit-cwd = true\n", &cfg, std.testing.allocator);
    try std.testing.expectEqual(@as(?bool, true), cfg.session_inherit_cwd);

    parse("session-inherit-cwd = false\n", &cfg, std.testing.allocator);
    try std.testing.expectEqual(@as(?bool, false), cfg.session_inherit_cwd);
}

test "parse click-to-move" {
    var cfg = RuntimeConfig{};
    defer cfg.deinit(std.testing.allocator);

    parse("click-to-move = false\n", &cfg, std.testing.allocator);
    try std.testing.expectEqual(@as(?bool, false), cfg.click_to_move);

    parse("click_to_move = yes\n", &cfg, std.testing.allocator);
    try std.testing.expectEqual(@as(?bool, true), cfg.click_to_move);
}

test "parse cursor-text-color and foot/kitty cursor forms" {
    var cfg = RuntimeConfig{};
    defer cfg.deinit(std.testing.allocator);

    parse("cursor-text-color = #112233\n", &cfg, std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, 0x112233), cfg.cursor_text_color);

    parse("cursor_text_color = #445566\n", &cfg, std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, 0x445566), cfg.cursor_text_color);

    parse("cursor = 000000 ffffff\n", &cfg, std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, 0x000000), cfg.cursor_text_color);
    try std.testing.expectEqual(@as(?u32, 0xFFFFFF), cfg.cursor_color);

    parse("cursor = #abcdef\n", &cfg, std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, 0xABCDEF), cfg.cursor_color);
}
