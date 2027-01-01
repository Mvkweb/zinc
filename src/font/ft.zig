//! FreeType font backend (default). Bakes grayscale glyphs into the shared
//! atlas. Backend seam mirrors sfte's font hooks (INIT/SCALE/VMETRICS/
//! BOUNDS/BAKE/GET_ID): a pure-Zig TTF backend can replace this file with
//! no changes to render or Wayland code.
//!
//! Discovery: ZINC_FONT env > config.font_path > well-known mono candidates.

const std = @import("std");
const c = @import("c");
const atlas_mod = @import("atlas.zig");
// Bilinear downscale for color-emoji strikes (kitty image path, tested).
const kitty_mod = @import("../gfx/kitty.zig");
// Shared emoji-range rule (bake gate matches the wide-cell rule).
const utf8_mod = @import("../util/utf8.zig");
const trimMemory = @import("../util/malloc.zig").trimMemory;

pub const Error = error{
    NoFont,
    InitFailed,
    LoadFailed,
    SizeFailed,
    RenderFailed,
    AtlasFull,
    InvalidMetrics,
    InvalidSize,
};

pub const Style = enum(u2) {
    regular = 0,
    bold = 1,
    italic = 2,
    bold_italic = 3,
};

const PRIMARY_NERD_CANDIDATES = [_][]const u8{
    "/usr/share/fonts/TTF/JetBrainsMonoNerdFont-Regular.ttf",
    "/usr/share/fonts/TTF/JetBrainsMonoNerdFontMono-Regular.ttf",
    "/usr/share/fonts/TTF/JetBrainsMonoNF-Regular.ttf",
    "/usr/share/fonts/TTF/JetBrainsMonoNFM-Regular.ttf",
    "/usr/share/fonts/TTF/JetBrainsMono/JetBrainsMonoNerdFont-Regular.ttf",
    "/usr/share/fonts/TTF/JetBrainsMono/JetBrainsMonoNerdFontMono-Regular.ttf",
    "/usr/share/fonts/truetype/JetBrainsMono/JetBrainsMonoNerdFont-Regular.ttf",
    "/usr/share/fonts/truetype/JetBrainsMono/JetBrainsMonoNerdFontMono-Regular.ttf",
    "/usr/share/fonts/truetype/jetbrains-mono/JetBrainsMonoNerdFont-Regular.ttf",
    "/usr/share/fonts/truetype/jetbrains-mono/JetBrainsMonoNerdFontMono-Regular.ttf",
    "/usr/share/fonts/truetype/jetbrains-mono-nerd/JetBrainsMonoNerdFont-Regular.ttf",
    "/usr/share/fonts/truetype/jetbrains-mono-nerd/JetBrainsMonoNerdFontMono-Regular.ttf",
    "/usr/share/fonts/truetype/NerdFonts/JetBrainsMonoNerdFont-Regular.ttf",
    "/usr/share/fonts/truetype/NerdFonts/JetBrainsMonoNerdFontMono-Regular.ttf",
    "/usr/share/fonts/OTF/JetBrainsMonoNerdFont-Regular.otf",
    "/usr/share/fonts/OTF/JetBrainsMonoNerdFontMono-Regular.otf",
    "/usr/share/fonts/cachyos/JetBrainsMonoNerdFont-Regular.ttf",
    "/usr/share/fonts/cachyos/JetBrainsMonoNerdFontMono-Regular.ttf",
};

const PRIMARY_HOME_NERD_SUFFIXES = [_][]const u8{
    "/.local/share/fonts/JetBrainsMonoNerdFont-Regular.ttf",
    "/.local/share/fonts/JetBrainsMonoNerdFontMono-Regular.ttf",
    "/.local/share/fonts/JetBrainsMonoNF-Regular.ttf",
    "/.local/share/fonts/JetBrainsMonoNFM-Regular.ttf",
    "/.local/share/fonts/JetBrainsMono/JetBrainsMonoNerdFont-Regular.ttf",
    "/.local/share/fonts/JetBrainsMono/JetBrainsMonoNerdFontMono-Regular.ttf",
    "/.local/share/fonts/JetBrainsMonoNerdFont/JetBrainsMonoNerdFont-Regular.ttf",
    "/.local/share/fonts/JetBrainsMonoNerdFont/JetBrainsMonoNerdFontMono-Regular.ttf",
    "/.local/share/fonts/NerdFonts/JetBrainsMonoNerdFont-Regular.ttf",
    "/.local/share/fonts/NerdFonts/JetBrainsMonoNerdFontMono-Regular.ttf",
    "/.local/share/fonts/TTF/JetBrainsMonoNerdFont-Regular.ttf",
    "/.local/share/fonts/TTF/JetBrainsMonoNerdFontMono-Regular.ttf",
    "/.fonts/JetBrainsMonoNerdFont-Regular.ttf",
    "/.fonts/JetBrainsMonoNerdFontMono-Regular.ttf",
    "/.fonts/JetBrainsMono/JetBrainsMonoNerdFont-Regular.ttf",
    "/.fonts/JetBrainsMono/JetBrainsMonoNerdFontMono-Regular.ttf",
    "/.fonts/NerdFonts/JetBrainsMonoNerdFont-Regular.ttf",
};

const NERD_CANDIDATES = [_][]const u8{
    "/usr/share/fonts/TTF/SymbolsNerdFont-Regular.ttf",
    "/usr/share/fonts/TTF/SymbolsNerdFontMono-Regular.ttf",
    "/usr/share/fonts/TTF/SymbolsNerdFont/SymbolsNerdFont-Regular.ttf",
    "/usr/share/fonts/truetype/SymbolsNerdFont-Regular.ttf",
    "/usr/share/fonts/truetype/SymbolsNerdFontMono-Regular.ttf",
    "/usr/share/fonts/truetype/NerdFonts/SymbolsNerdFont-Regular.ttf",
    "/usr/share/fonts/truetype/NerdFonts/SymbolsNerdFontMono-Regular.ttf",
    "/usr/share/fonts/OTF/SymbolsNerdFont-Regular.otf",
    "/usr/share/fonts/opentype/SymbolsNerdFont-Regular.otf",
};

const UNICODE_FALLBACK_CANDIDATES = [_][]const u8{
    "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
    "/usr/share/fonts/dejavu/DejaVuSansMono.ttf",
    "/usr/share/fonts/TTF/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/noto/NotoSansMono-Regular.ttf",
    "/usr/share/fonts/noto/NotoSans-Regular.ttf",
    "/usr/share/fonts/liberation/LiberationMono-Regular.ttf",
};

const SYMBOLS_FALLBACK_CANDIDATES = [_][]const u8{
    "/usr/share/fonts/noto/NotoSansSymbols2-Regular.ttf",
    "/usr/share/fonts/noto/NotoSansSymbols-Regular.ttf",
    "/usr/share/fonts/TTF/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
};

const NERD_HOME_SUFFIXES = [_][]const u8{
    "/.local/share/fonts/SymbolsNerdFont-Regular.ttf",
    "/.local/share/fonts/SymbolsNerdFontMono-Regular.ttf",
    "/.local/share/fonts/SymbolsNerdFont/SymbolsNerdFont-Regular.ttf",
    "/.local/share/fonts/NerdFonts/SymbolsNerdFont-Regular.ttf",
    "/.fonts/SymbolsNerdFont-Regular.ttf",
    "/.fonts/SymbolsNerdFontMono-Regular.ttf",
    "/.local/share/fonts/JetBrainsMonoNerdFont-Regular.ttf",
    "/.local/share/fonts/JetBrainsMono/JetBrainsMonoNerdFont-Regular.ttf",
};

const GENERIC_CANDIDATES = [_][]const u8{
    "/usr/share/fonts/TTF/JetBrainsMono-Regular.ttf",
    "/usr/share/fonts/TTF/CascadiaMono-Regular.ttf",
    "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
    "/usr/share/fonts/liberation/LiberationMono-Regular.ttf",
    "/usr/share/fonts/noto/NotoSansMono-Regular.ttf",
};

const GENERIC_HOME_SUFFIXES = [_][]const u8{
    "/.local/share/fonts/JetBrainsMono-Regular.ttf",
    "/.fonts/JetBrainsMono-Regular.ttf",
};

/// Color emoji candidates (CBDT/COLR). NotoColorEmoji.ttf is what Linux
/// desktops ship; families cover the rest via fontconfig.
const EMOJI_CANDIDATES = [_][]const u8{
    "/usr/share/fonts/noto/NotoColorEmoji.ttf",
    "/usr/share/fonts/TTF/NotoColorEmoji.ttf",
    "/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf",
    "/usr/share/fonts/opentype/noto/NotoColorEmoji.ttf",
};

const EMOJI_HOME_SUFFIXES = [_][]const u8{
    "/.local/share/fonts/NotoColorEmoji.ttf",
    "/.fonts/NotoColorEmoji.ttf",
};

const EMOJI_FAMILIES = [_][]const u8{
    // Generic alias first (foot parity: fc-match emoji resolves it).
    "emoji",
    "Noto Color Emoji",
    "Twemoji Mozilla",
    "Apple Color Emoji",
    "Segoe UI Emoji",
};

/// CJK candidates (distro layouts vary; .ttc probed per face index).
/// Noto Sans CJK first (clean 2-cell metrics), WenQuanYi as fallback.
const CJK_CANDIDATES = [_][]const u8{
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/TTF/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/opentype/noto/NotoSansMonoCJK-Regular.ttc",
    "/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
    "/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc",
    "/usr/share/fonts/wenquanyi/wqy-microhei/wqy-microhei.ttc",
};

const CJK_HOME_SUFFIXES = [_][]const u8{
    "/.local/share/fonts/NotoSansCJK-Regular.ttc",
    "/.local/share/fonts/NotoSansMonoCJK-Regular.ttc",
    "/.local/share/fonts/wqy-microhei.ttc",
    "/.fonts/NotoSansCJK-Regular.ttc",
    "/.fonts/wqy-microhei.ttc",
};

const CJK_FAMILIES = [_][]const u8{
    "Noto Sans CJK SC",
    "Noto Sans CJK JP",
    "Noto Sans CJK TC",
    "Noto Sans Mono CJK SC",
    "WenQuanYi Micro Hei",
};

/// Fontconfig C API wrapper for font discovery, variant resolution, and fallback sorting.
pub const fc = struct {
    var initialized: bool = false;

    pub const FAMILY_NAME_MAX = 128;

    /// Fixed-capacity family name. The picker keeps these inline so opening
    /// the menu never allocates one string per installed font.
    pub const FamilyEntry = struct {
        name: [FAMILY_NAME_MAX]u8 = @splat(0),
        len: u8 = 0,

        pub fn slice(self: *const FamilyEntry) []const u8 {
            return self.name[0..self.len];
        }
    };

    pub const FamilyList = struct {
        items: std.ArrayList(FamilyEntry) = .empty,

        pub fn deinit(self: *FamilyList, gpa: std.mem.Allocator) void {
            self.items.deinit(gpa);
        }
    };

    pub fn ensureInit() bool {
        if (initialized) return true;
        if (c.FcInit() != c.FcFalse) {
            initialized = true;
            return true;
        }
        return false;
    }

    pub const MatchResult = struct {
        path: []const u8,
        index: c_int,
    };

    fn containsCaseInsensitive(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (haystack.len < needle.len) return false;
        var i: usize = 0;
        while (i + needle.len <= haystack.len) : (i += 1) {
            var ok = true;
            for (0..needle.len) |k| {
                if (std.ascii.toLower(haystack[i + k]) != std.ascii.toLower(needle[k])) {
                    ok = false;
                    break;
                }
            }
            if (ok) return true;
        }
        return false;
    }

    /// Query Fontconfig for the best font matching family + optional weight / slant / spacing.
    /// Writes the resolved file path into out_buf.
    pub fn match(
        family: []const u8,
        weight: ?c_int,
        slant: ?c_int,
        monospace: bool,
        out_buf: *[1024]u8,
    ) ?MatchResult {
        if (!ensureInit()) return null;
        const pat = c.FcPatternCreate() orelse return null;
        defer c.FcPatternDestroy(pat);

        var fam_z: [256:0]u8 = undefined;
        if (family.len + 1 > fam_z.len) return null;
        @memcpy(fam_z[0..family.len], family);
        fam_z[family.len] = 0;

        _ = c.FcPatternAddString(pat, c.FC_FAMILY, @as([*c]const u8, @ptrCast(&fam_z)));
        if (monospace) {
            _ = c.FcPatternAddInteger(pat, c.FC_SPACING, c.FC_MONO);
        }
        _ = c.FcPatternAddBool(pat, c.FC_SCALABLE, c.FcTrue);
        if (weight) |w| {
            _ = c.FcPatternAddInteger(pat, c.FC_WEIGHT, w);
        }
        if (slant) |s| {
            _ = c.FcPatternAddInteger(pat, c.FC_SLANT, s);
        }

        _ = c.FcConfigSubstitute(null, pat, c.FcMatchPattern);
        c.FcDefaultSubstitute(pat);

        var result: c.FcResult = undefined;
        const matched = c.FcFontMatch(null, pat, &result) orelse return null;
        defer c.FcPatternDestroy(matched);

        var file_ptr: [*c]c.FcChar8 = null;
        if (c.FcPatternGetString(matched, c.FC_FILE, 0, &file_ptr) != c.FcResultMatch or file_ptr == null) {
            return null;
        }
        // For specific family queries (not generic "monospace"), verify that fontconfig
        // didn't substitute an unrelated fallback font (e.g. Noto Sans for missing Nerd font).
        if (!std.mem.eql(u8, family, "monospace")) {
            var fam_ptr: [*c]c.FcChar8 = null;
            if (c.FcPatternGetString(matched, c.FC_FAMILY, 0, &fam_ptr) == c.FcResultMatch and fam_ptr != null) {
                const mfam = std.mem.span(@as([*:0]const u8, @ptrCast(fam_ptr)));
                if (!containsCaseInsensitive(mfam, family) and !containsCaseInsensitive(family, mfam)) {
                    return null;
                }
            } else {
                return null;
            }
        }
        var font_index: c_int = 0;
        _ = c.FcPatternGetInteger(matched, c.FC_INDEX, 0, &font_index);

        const span = std.mem.span(@as([*:0]const u8, @ptrCast(file_ptr)));
        if (span.len > out_buf.len) return null;
        @memcpy(out_buf[0..span.len], span);
        return .{
            .path = out_buf[0..span.len],
            .index = font_index,
        };
    }

    /// Sort and collect fallback font paths for a pattern using FcFontSort.
    /// Filters out primary_path to avoid duplicate faces.
    pub fn sortFallbacks(
        family: []const u8,
        primary_path: []const u8,
        out_paths: *[4][512]u8,
        out_lens: *[4]usize,
    ) usize {
        if (!ensureInit()) return 0;
        const pat = c.FcPatternCreate() orelse return 0;
        defer c.FcPatternDestroy(pat);

        var fam_z: [256:0]u8 = undefined;
        if (family.len + 1 <= fam_z.len) {
            @memcpy(fam_z[0..family.len], family);
            fam_z[family.len] = 0;
            _ = c.FcPatternAddString(pat, c.FC_FAMILY, @as([*c]const u8, @ptrCast(&fam_z)));
        }
        _ = c.FcPatternAddBool(pat, c.FC_SCALABLE, c.FcTrue);
        _ = c.FcConfigSubstitute(null, pat, c.FcMatchPattern);
        c.FcDefaultSubstitute(pat);

        var result: c.FcResult = undefined;
        const fs = c.FcFontSort(null, pat, c.FcTrue, null, &result) orelse return 0;
        defer c.FcFontSetDestroy(fs);

        var count: usize = 0;
        var i: usize = 0;
        const n_fonts: usize = @intCast(@max(0, fs.*.nfont));
        while (i < n_fonts and count < 4) : (i += 1) {
            const font_pat = fs.*.fonts[i] orelse continue;
            var file_ptr: [*c]c.FcChar8 = null;
            if (c.FcPatternGetString(font_pat, c.FC_FILE, 0, &file_ptr) != c.FcResultMatch or file_ptr == null) continue;
            const path = std.mem.span(@as([*:0]const u8, @ptrCast(file_ptr)));
            if (std.mem.eql(u8, path, primary_path)) continue;
            // Ensure not already added
            var dup = false;
            for (0..count) |k| {
                if (std.mem.eql(u8, path, out_paths[k][0..out_lens[k]])) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            if (path.len > out_paths[count].len) continue;
            @memcpy(out_paths[count][0..path.len], path);
            out_lens[count] = path.len;
            count += 1;
        }
        return count;
    }

    fn familyLessThan(_: void, a: FamilyEntry, b: FamilyEntry) bool {
        return std.ascii.lessThanIgnoreCase(a.slice(), b.slice());
    }

    /// Collect installed scalable font families for the settings picker.
    /// Families are sorted case-insensitively and deduplicated. The caller
    /// bounds the result with `max`; memory lives in `out` until deinit.
    pub fn listFamilies(gpa: std.mem.Allocator, out: *FamilyList, max: usize) !void {
        if (!ensureInit() or max == 0) return;
        const pat = c.FcPatternCreate() orelse return;
        defer c.FcPatternDestroy(pat);
        _ = c.FcPatternAddBool(pat, c.FC_SCALABLE, c.FcTrue);

        const os = c.FcObjectSetCreate() orelse return;
        defer c.FcObjectSetDestroy(os);
        _ = c.FcObjectSetAdd(os, c.FC_FAMILY);

        const fs = c.FcFontList(null, pat, os) orelse return;
        defer c.FcFontSetDestroy(fs);

        const n_fonts: usize = @intCast(@max(0, fs.*.nfont));
        var i: usize = 0;
        while (i < n_fonts and out.items.items.len < max) : (i += 1) {
            const font_pat = fs.*.fonts[i] orelse continue;
            var fam_ptr: [*c]c.FcChar8 = null;
            if (c.FcPatternGetString(font_pat, c.FC_FAMILY, 0, &fam_ptr) != c.FcResultMatch or fam_ptr == null) continue;
            const fam = std.mem.span(@as([*:0]const u8, @ptrCast(fam_ptr)));
            if (fam.len == 0 or fam.len > FAMILY_NAME_MAX) continue;

            var dup = false;
            for (out.items.items) |entry| {
                if (std.ascii.eqlIgnoreCase(entry.slice(), fam)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;

            var entry = FamilyEntry{ .len = @intCast(fam.len) };
            @memcpy(entry.name[0..fam.len], fam);
            try out.items.append(gpa, entry);
        }
        std.mem.sort(FamilyEntry, out.items.items, {}, familyLessThan);
    }

    /// Tear down Fontconfig and release its internal XML config and font caches from RAM.
    pub fn deinit() void {
        if (initialized) {
            c.FcFini();
            initialized = false;
            trimMemory();
        }
    }
};

/// Candidate load order: ZINC_FONT env > config path > well-known monos.
/// Each entry is tried via FT_New_Face until one loads; nothing is probed
/// through the filesystem API.
pub const HeroGlyph = struct {
    ax: u16 = 0,
    ay: u16 = 0,
    bw: u16 = 0,
    bh: u16 = 0,
    xoff: i16 = 0,
    yoff: i16 = 0,
    adv: i16 = 0,
};

pub const HeroLayout = struct {
    /// Indices: 0='z', 1='i', 2='n', 3='c' (hero word), 4='3', 5='0' (atomic no).
    glyphs: [6]HeroGlyph = @splat(.{}),
    word_ascent: i16 = 0,
    num_ascent: i16 = 0,
    word_px: u16 = 0,
    num_px: u16 = 0,
};

pub const Face = struct {
    lib: c.FT_Library,
    face: c.FT_Face,
    /// Real style variants (optional; synthetic embolden/slant otherwise).
    bold: ?c.FT_Face = null,
    italic: ?c.FT_Face = null,
    bold_italic: ?c.FT_Face = null,
    /// Fallback faces (Nerd symbols, Unicode arrows/math, extended symbols).
    fallbacks: [3]?c.FT_Face = .{ null, null, null },
    cell_w: u16,
    cell_h: u16,
    ascent: i16,
    descent: i16, // negative
    /// Font underline metrics in pixels (0 = missing, use estimates).
    ul_thick_px: u8 = 0,
    ul_pos_px: i8 = 0, // negative: below baseline

    px: u16 = 0,
    gpa: ?std.mem.Allocator = null,
    io: ?std.Io = null,
    ppath_buf: [1024]u8 = undefined,
    ppath_len: usize = 0,
    nerd_path_buf: [1024]u8 = undefined,
    nerd_path_len: usize = 0,
    cjk_path_buf: [1024]u8 = undefined,
    cjk_path_len: usize = 0,
    keycap_gsub_done: bool = false,
    keycap_lig: [12]u32 = @splat(0),
    bold_tried: bool = false,
    italic_tried: bool = false,
    bold_italic_tried: bool = false,
    fallback_tried: [3]bool = @splat(false),
    /// Color emoji face, lazy-loaded on first emoji bake. Null = absent
    /// or unwanted; emoji_enabled=false (minimal profile) skips loading.
    emoji_face: ?c.FT_Face = null,
    emoji_tried: bool = false,
    emoji_enabled: bool = true,
    /// LCD subpixel antialiasing (3x horizontal coverage). The backend
    /// only enables it on opaque windows.
    subpixel: bool = false,
    /// Prefer the Nerd fallback face for box-drawing and PUA glyphs.
    nerd_symbols: bool = false,
    /// CJK face, lazy-loaded on first CJK bake (~16MB/weight, never at
    /// startup). Null = absent or unwanted; cjk_enabled=false (ascii_only
    /// profile) skips loading entirely.
    cjk_face: ?c.FT_Face = null,
    cjk_tried: bool = false,
    cjk_enabled: bool = true,

    pub fn ensureBold(self: *Face) ?c.FT_Face {
        if (self.bold != null or self.bold_tried) return self.bold;
        self.bold_tried = true;
        const ppath = self.ppath_buf[0..self.ppath_len];
        if (ppath.len > 0) {
            self.bold = loadVariant(self.lib, self.px, ppath, &.{"Bold"});
        }
        return self.bold;
    }

    pub fn ensureItalic(self: *Face) ?c.FT_Face {
        if (self.italic != null or self.italic_tried) return self.italic;
        self.italic_tried = true;
        const ppath = self.ppath_buf[0..self.ppath_len];
        if (ppath.len > 0) {
            self.italic = loadVariant(self.lib, self.px, ppath, &.{ "Italic", "Oblique" });
        }
        return self.italic;
    }

    pub fn ensureBoldItalic(self: *Face) ?c.FT_Face {
        if (self.bold_italic != null or self.bold_italic_tried) return self.bold_italic;
        self.bold_italic_tried = true;
        const ppath = self.ppath_buf[0..self.ppath_len];
        if (ppath.len > 0) {
            self.bold_italic = loadVariant(self.lib, self.px, ppath, &.{ "BoldItalic", "BoldOblique" });
        }
        return self.bold_italic;
    }

    pub fn ensureFallback(self: *Face, slot: usize) ?c.FT_Face {
        if (slot >= 3) return null;
        if (self.fallbacks[slot] != null or self.fallback_tried[slot]) return self.fallbacks[slot];
        self.fallback_tried[slot] = true;
        const ppath = self.ppath_buf[0..self.ppath_len];
        switch (slot) {
            0 => {
                if (self.gpa != null and self.io != null) {
                    const npath = self.nerd_path_buf[0..self.nerd_path_len];
                    self.fallbacks[0] = loadNerd(self.lib, self.gpa.?, self.io.?, self.px, npath, ppath);
                }
            },
            1 => {
                self.fallbacks[1] = loadFallback(self.lib, self.px, &UNICODE_FALLBACK_CANDIDATES, ppath, 0);
            },
            2 => {
                self.fallbacks[2] = loadFallback(self.lib, self.px, &SYMBOLS_FALLBACK_CANDIDATES, ppath, 1);
            },
            else => {},
        }
        return self.fallbacks[slot];
    }

    /// Lazily load the color emoji face (once; null when absent or
    /// disabled). Zero cost until the first emoji bake attempt.
    pub fn ensureEmoji(self: *Face) ?c.FT_Face {
        if (!self.emoji_enabled) return null;
        if (self.emoji_face != null or self.emoji_tried) return self.emoji_face;
        self.emoji_tried = true;
        const ppath = self.ppath_buf[0..self.ppath_len];
        self.emoji_face = loadEmoji(self.lib, self.px, ppath);
        return self.emoji_face;
    }

    pub fn init(gpa: std.mem.Allocator, io: std.Io, px: u16, config_path: []const u8, nerd_path: []const u8, cjk_path: []const u8) Error!Face {
        defer fc.deinit();

        var lib: c.FT_Library = undefined;
        if (c.FT_Init_FreeType(&lib) != 0) return error.InitFailed;
        errdefer _ = c.FT_Done_FreeType(lib);
        _ = c.FT_Library_SetLcdFilter(lib, c.FT_LCD_FILTER_DEFAULT);

        var primary: ?Face = null;
        var ppath_buf: [1024]u8 = undefined;
        var ppath_len: usize = 0;
        if (std.c.getenv("ZINC_FONT")) |p| {
            _ = tryPrimary(lib, px, std.mem.span(p), &primary, &ppath_buf, &ppath_len);
        }
        if (primary == null and config_path.len > 0) {
            if (std.mem.indexOfScalar(u8, config_path, '/') != null or hasFontExt(config_path)) {
                _ = tryPrimary(lib, px, config_path, &primary, &ppath_buf, &ppath_len);
            } else {
                var fc_buf: [1024]u8 = undefined;
                if (fc.match(config_path, null, null, false, &fc_buf)) |m| {
                    _ = tryPrimary(lib, px, m.path, &primary, &ppath_buf, &ppath_len);
                }
            }
        }
        // Check user $HOME Nerd Fonts first (custom installs):
        if (primary == null) {
            if (std.c.getenv("HOME")) |h| {
                const home = std.mem.span(h);
                for (PRIMARY_HOME_NERD_SUFFIXES) |suf| {
                    var buf: [512]u8 = undefined;
                    if (home.len + suf.len + 1 > buf.len) continue;
                    @memcpy(buf[0..home.len], home);
                    @memcpy(buf[home.len..][0..suf.len], suf);
                    const full = buf[0 .. home.len + suf.len];
                    if (tryPrimary(lib, px, full, &primary, &ppath_buf, &ppath_len)) break;
                }
                // Exact names missed (custom subdirs, distro renames):
                // bounded recursive scan for *NerdFont* files.
                if (primary == null) {
                    var scan_buf: [1024]u8 = undefined;
                    if (scanHomePath(lib, gpa, io, px, home, false, &scan_buf)) |found| {
                        _ = tryPrimary(lib, px, found, &primary, &ppath_buf, &ppath_len);
                    }
                }
            }
        }
        // Check system Nerd Fonts (preserves rich terminal icon sets):
        if (primary == null) {
            for (PRIMARY_NERD_CANDIDATES) |cand| {
                if (tryPrimary(lib, px, cand, &primary, &ppath_buf, &ppath_len)) break;
            }
        }
        // Query fontconfig for system/rice default monospace font:
        if (primary == null) {
            var fc_buf: [1024]u8 = undefined;
            if (fc.match("monospace", null, null, true, &fc_buf)) |m| {
                _ = tryPrimary(lib, px, m.path, &primary, &ppath_buf, &ppath_len);
            }
        }
        // Generic monospace fallbacks only if no Nerd Font found and fontconfig missed:
        if (primary == null) {
            for (GENERIC_CANDIDATES) |cand| {
                if (tryPrimary(lib, px, cand, &primary, &ppath_buf, &ppath_len)) break;
            }
        }
        if (primary == null) {
            if (std.c.getenv("HOME")) |h| {
                const home = std.mem.span(h);
                for (GENERIC_HOME_SUFFIXES) |suf| {
                    var buf: [512]u8 = undefined;
                    if (home.len + suf.len + 1 > buf.len) continue;
                    @memcpy(buf[0..home.len], home);
                    @memcpy(buf[home.len..][0..suf.len], suf);
                    const full = buf[0 .. home.len + suf.len];
                    if (tryPrimary(lib, px, full, &primary, &ppath_buf, &ppath_len)) break;
                }
            }
        }
        var self = primary orelse return error.NoFont;
        errdefer self.deinit();
        self.px = px;
        self.gpa = gpa;
        self.io = io;
        const ppath = ppath_buf[0..ppath_len];
        if (ppath.len <= self.ppath_buf.len) {
            @memcpy(self.ppath_buf[0..ppath.len], ppath);
            self.ppath_len = ppath.len;
        }
        if (nerd_path.len <= self.nerd_path_buf.len) {
            @memcpy(self.nerd_path_buf[0..nerd_path.len], nerd_path);
            self.nerd_path_len = nerd_path.len;
        }
        if (cjk_path.len <= self.cjk_path_buf.len) {
            @memcpy(self.cjk_path_buf[0..cjk_path.len], cjk_path);
            self.cjk_path_len = cjk_path.len;
        }
        return self;
    }

    /// Try one primary candidate; records the winning path for variant lookup.
    fn tryPrimary(
        lib: c.FT_Library,
        px: u16,
        path: []const u8,
        primary: *?Face,
        ppath: *[1024]u8,
        plen: *usize,
    ) bool {
        if (primary.* != null) return false;
        if (tryFace(lib, px, path)) |f| {
            std.debug.print("[zinc] font primary: {s}\n", .{path});
            primary.* = f;
            if (path.len <= ppath.len) {
                @memcpy(ppath[0..path.len], path);
                plen.* = path.len;
            }
            return true;
        }
        return false;
    }

    /// Sibling style path: "Regular" -> alt, or insert "-Alt" before the
    /// extension (DejaVuSansMono.ttf -> DejaVuSansMono-Bold.ttf).
    fn siblingPath(base: []const u8, alt: []const u8, insert: bool, out: *[512]u8) ?[]const u8 {
        if (!insert) {
            const idx = std.mem.indexOf(u8, base, "Regular") orelse return null;
            const tail = base[idx + "Regular".len ..];
            if (idx + alt.len + tail.len > out.len) return null;
            @memcpy(out[0..idx], base[0..idx]);
            @memcpy(out[idx..][0..alt.len], alt);
            @memcpy(out[idx + alt.len ..][0..tail.len], tail);
            return out[0 .. idx + alt.len + tail.len];
        }
        const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
        const stem = base[0..dot];
        const ext = base[dot..];
        if (stem.len + 1 + alt.len + ext.len > out.len) return null;
        var n: usize = 0;
        @memcpy(out[n..][0..stem.len], stem);
        n += stem.len;
        out[n] = '-';
        n += 1;
        @memcpy(out[n..][0..alt.len], alt);
        n += alt.len;
        @memcpy(out[n..][0..ext.len], ext);
        n += ext.len;
        return out[0..n];
    }

    /// Load the first existing style sibling (silent when absent).
    fn loadVariant(lib: c.FT_Library, px: u16, base: []const u8, alts: []const []const u8) ?c.FT_Face {
        var buf: [512]u8 = undefined;
        for (alts) |alt| {
            for ([2]bool{ false, true }) |insert| {
                const full = siblingPath(base, alt, insert, &buf) orelse continue;
                if (loadRaw(lib, px, full, true)) |f| {
                    std.debug.print("[zinc] font {s}: {s}\n", .{ alt, full });
                    return f;
                }
            }
        }
        return null;
    }

    /// Font underline metrics scaled to pixels (0 thick = missing).
    const UlMetrics = struct { thick: u8, pos: i8 };
    fn ulMetrics(thick_units: i16, pos_units: i16, asc_px: i64, asc_units: i16) UlMetrics {
        if (thick_units <= 0 or asc_units <= 0 or asc_px <= 0) return .{ .thick = 0, .pos = 0 };
        const funit = @as(f32, @floatFromInt(asc_px)) / @as(f32, @floatFromInt(asc_units));
        const t = @round(@as(f32, @floatFromInt(thick_units)) * funit);
        const p = @round(@as(f32, @floatFromInt(pos_units)) * funit);
        return .{
            .thick = @intFromFloat(@max(1.0, @min(8.0, t))),
            .pos = @intFromFloat(@max(-32.0, @min(0.0, p))),
        };
    }

    /// Load a raw face handle at px (null when the file won't load).
    fn loadRaw(lib: c.FT_Library, px: u16, path: []const u8, check_latin: bool) ?c.FT_Face {
        var path_buf: [512]u8 = undefined;
        if (path.len + 1 > path_buf.len) return null;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        const zpath: [*:0]u8 = @ptrCast(&path_buf);
        var face: c.FT_Face = undefined;
        if (c.FT_New_Face(lib, zpath, 0, &face) != 0) return null;
        if (c.FT_Set_Pixel_Sizes(face, 0, @intCast(px)) != 0) {
            _ = c.FT_Done_Face(face);
            return null;
        }
        _ = c.FT_Select_Charmap(face, c.FT_ENCODING_UNICODE);
        if (check_latin) {
            // Reject faces whose charmap can't resolve basic Latin: a wrong or
            // missing charmap maps every codepoint to .notdef (tofu) instead of
            // failing loudly, so skip to the next candidate.
            if (c.FT_Get_Char_Index(face, 'M') == 0) {
                _ = c.FT_Done_Face(face);
                return null;
            }
        } else {
            // Fallback symbols face: verify it actually contains glyphs.
            if (face.*.num_glyphs == 0) {
                _ = c.FT_Done_Face(face);
                return null;
            }
        }
        return face;
    }

    /// Nerd fallback: explicit override > well-known paths > fontconfig > $HOME fonts.
    fn loadNerd(lib: c.FT_Library, gpa: std.mem.Allocator, io: std.Io, px: u16, nerd_path: []const u8, primary_path: []const u8) ?c.FT_Face {
        if (std.c.getenv("ZINC_FONT_NERD")) |p| {
            if (loadRaw(lib, px, std.mem.span(p), false)) |f| {
                std.debug.print("[zinc] font fallback (nerd): {s}\n", .{std.mem.span(p)});
                return f;
            }
        }
        if (nerd_path.len > 0) {
            if (loadRaw(lib, px, nerd_path, false)) |f| {
                std.debug.print("[zinc] font fallback (nerd): {s}\n", .{nerd_path});
                return f;
            }
        }
        // Primary font already contains patched icons; avoid redundant fallback probes or Fontconfig init.
        if (contains(primary_path, "Nerd") or contains(primary_path, "nerd") or contains(primary_path, "NF")) {
            return null;
        }
        for (NERD_CANDIDATES) |cand| {
            if (std.mem.eql(u8, cand, primary_path)) continue;
            if (loadRaw(lib, px, cand, false)) |f| {
                std.debug.print("[zinc] font fallback (nerd): {s}\n", .{cand});
                return f;
            }
        }
        if (std.c.getenv("HOME")) |h| {
            const home = std.mem.span(h);
            for (NERD_HOME_SUFFIXES) |suf| {
                var buf: [512]u8 = undefined;
                if (home.len + suf.len + 1 > buf.len) continue;
                @memcpy(buf[0..home.len], home);
                @memcpy(buf[home.len..][0..suf.len], suf);
                const full = buf[0 .. home.len + suf.len];
                if (std.mem.eql(u8, full, primary_path)) continue;
                if (loadRaw(lib, px, full, false)) |f| {
                    std.debug.print("[zinc] font fallback (nerd): {s}\n", .{full});
                    return f;
                }
            }
            // Same recursive scan, biased toward Symbols Nerd Font.
            var scan_buf: [1024]u8 = undefined;
            if (scanHomePath(lib, gpa, io, px, home, true, &scan_buf)) |found| {
                if (!std.mem.eql(u8, found, primary_path)) {
                    if (loadRaw(lib, px, found, false)) |f| {
                        std.debug.print("[zinc] font fallback (nerd scan): {s}\n", .{found});
                        return f;
                    }
                }
            }
        }
        // Try fontconfig if candidate paths and $HOME didn't find it:
        var fc_buf: [1024]u8 = undefined;
        if (fc.match("Symbols Nerd Font", null, null, false, &fc_buf)) |m| {
            if (!std.mem.eql(u8, m.path, primary_path)) {
                if (loadRaw(lib, px, m.path, false)) |f| {
                    std.debug.print("[zinc] font fallback (nerd fc): {s}\n", .{m.path});
                    return f;
                }
            }
        }
        return null;
    }

    /// Load the first matching fallback font from a candidate list, then fontconfig.
    fn loadFallback(lib: c.FT_Library, px: u16, candidates: []const []const u8, primary_path: []const u8, slot: usize) ?c.FT_Face {
        for (candidates) |cand| {
            if (std.mem.eql(u8, cand, primary_path)) continue;
            if (loadRaw(lib, px, cand, false)) |f| {
                std.debug.print("[zinc] font fallback: {s}\n", .{cand});
                return f;
            }
        }
        var fc_paths: [4][512]u8 = undefined;
        var fc_lens: [4]usize = .{ 0, 0, 0, 0 };
        const n = fc.sortFallbacks("monospace", primary_path, &fc_paths, &fc_lens);
        if (slot < n and fc_lens[slot] > 0) {
            const p = fc_paths[slot][0..fc_lens[slot]];
            if (loadRaw(lib, px, p, false)) |f| {
                std.debug.print("[zinc] font fallback (fc): {s}\n", .{p});
                return f;
            }
        }
        return null;
    }

    const SCAN_ROOTS = [_][]const u8{ "/.local/share/fonts", "/.fonts" };
    const SCAN_MAX_DEPTH = 4;

    /// Emoji face: ZINC_FONT_EMOJI env > well-known paths > $HOME fonts >
    /// fontconfig families. Acceptance = resolves U+1F631 (proves a
    /// non-BMP charmap; a BMP-only table would tofu every emoji).
    fn loadEmoji(lib: c.FT_Library, px: u16, primary_path: []const u8) ?c.FT_Face {
        if (std.c.getenv("ZINC_FONT_EMOJI")) |p| {
            if (loadEmojiFace(lib, px, std.mem.span(p))) |f| return f;
        }
        for (EMOJI_CANDIDATES) |cand| {
            if (std.mem.eql(u8, cand, primary_path)) continue;
            if (loadEmojiFace(lib, px, cand)) |f| {
                std.debug.print("[zinc] font emoji: {s}\n", .{cand});
                return f;
            }
        }
        if (std.c.getenv("HOME")) |h| {
            const home = std.mem.span(h);
            for (EMOJI_HOME_SUFFIXES) |suf| {
                var buf: [512]u8 = undefined;
                if (home.len + suf.len + 1 > buf.len) continue;
                @memcpy(buf[0..home.len], home);
                @memcpy(buf[home.len..][0..suf.len], suf);
                const full = buf[0 .. home.len + suf.len];
                if (std.mem.eql(u8, full, primary_path)) continue;
                if (loadEmojiFace(lib, px, full)) |f| {
                    std.debug.print("[zinc] font emoji: {s}\n", .{full});
                    return f;
                }
            }
        }
        for (EMOJI_FAMILIES) |fam| {
            var fc_buf: [1024]u8 = undefined;
            if (fc.match(fam, null, null, false, &fc_buf)) |m| {
                if (std.mem.eql(u8, m.path, primary_path)) continue;
                if (loadEmojiFace(lib, px, m.path)) |f| {
                    std.debug.print("[zinc] font emoji: {s}\n", .{m.path});
                    return f;
                }
            }
        }
        return null;
    }

    /// CJK face: ZINC_FONT_CJK env > explicit config path > well-known
    /// files > $HOME fonts > fontconfig families. Acceptance = resolves
    /// U+4E2D (proves Han coverage, not just a valid container). .ttc
    /// collections are probed per face index (Noto CJK ships the SC/JP/TC
    /// variants in one file; index 0 is not always the wanted one).
    fn loadCjk(lib: c.FT_Library, px: u16, cjk_path: []const u8, primary_path: []const u8) ?c.FT_Face {
        if (std.c.getenv("ZINC_FONT_CJK")) |p| {
            if (loadCjkFace(lib, px, std.mem.span(p))) |f| {
                std.debug.print("[zinc] font cjk: {s}\n", .{std.mem.span(p)});
                return f;
            }
        }
        if (cjk_path.len > 0 and !std.mem.eql(u8, cjk_path, primary_path)) {
            if (loadCjkFace(lib, px, cjk_path)) |f| {
                std.debug.print("[zinc] font cjk: {s}\n", .{cjk_path});
                return f;
            }
        }
        for (CJK_CANDIDATES) |cand| {
            if (std.mem.eql(u8, cand, primary_path)) continue;
            if (loadCjkFace(lib, px, cand)) |f| {
                std.debug.print("[zinc] font cjk: {s}\n", .{cand});
                return f;
            }
        }
        if (std.c.getenv("HOME")) |h| {
            const home = std.mem.span(h);
            for (CJK_HOME_SUFFIXES) |suf| {
                var buf: [512]u8 = undefined;
                if (home.len + suf.len + 1 > buf.len) continue;
                @memcpy(buf[0..home.len], home);
                @memcpy(buf[home.len..][0..suf.len], suf);
                const full = buf[0 .. home.len + suf.len];
                if (std.mem.eql(u8, full, primary_path)) continue;
                if (loadCjkFace(lib, px, full)) |f| {
                    std.debug.print("[zinc] font cjk: {s}\n", .{full});
                    return f;
                }
            }
        }
        // Non-monospace match: CJK faces carry proportional Latin, and
        // FC_MONO would reject them (same reason as the emoji families).
        for (CJK_FAMILIES) |fam| {
            var fc_buf: [1024]u8 = undefined;
            if (fc.match(fam, null, null, false, &fc_buf)) |m| {
                if (std.mem.eql(u8, m.path, primary_path)) continue;
                if (loadCjkFace(lib, px, m.path)) |f| {
                    std.debug.print("[zinc] font cjk: {s}\n", .{m.path});
                    return f;
                }
            }
        }
        return null;
    }

    /// Raw CJK load: walk face indices (cheap for .ttf: index 0 hits, the
    /// rest fail fast on open), keep the first face whose charmap resolves
    /// U+4E2D with a real glyph count. UCS-4 charmap handles the SMP
    /// extensions (Ext B+); a BMP-only table would tofu half of CJK.
    fn loadCjkFace(lib: c.FT_Library, px: u16, path: []const u8) ?c.FT_Face {
        var path_buf: [512]u8 = undefined;
        if (path.len + 1 > path_buf.len) return null;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        const zpath: [*:0]u8 = @ptrCast(&path_buf);
        var idx: c_long = 0;
        while (idx < 8) : (idx += 1) {
            var face: c.FT_Face = undefined;
            if (c.FT_New_Face(lib, zpath, idx, &face) != 0) break;
            // Freed on every miss below; committed on success.
            var keep = false;
            defer {
                if (!keep) _ = c.FT_Done_Face(face);
            }
            if (c.FT_Set_Pixel_Sizes(face, 0, @intCast(px)) != 0) continue;
            _ = c.FT_Select_Charmap(face, c.FT_ENCODING_UNICODE);
            if (face.*.num_glyphs == 0) continue;
            if (c.FT_Get_Char_Index(face, 0x4E2D) == 0) continue;
            keep = true;
            return face;
        }
        return null;
    }

    /// Lazily load the CJK face (once; null when absent or disabled).
    /// Zero cost until the first CJK bake attempt; ascii_only builds
    /// never reach here (bake lane gated on cjk_enabled).
    pub fn ensureCjk(self: *Face) ?c.FT_Face {
        if (!self.cjk_enabled) return null;
        if (self.cjk_face != null or self.cjk_tried) return self.cjk_face;
        self.cjk_tried = true;
        const ppath = self.ppath_buf[0..self.ppath_len];
        self.cjk_face = loadCjk(self.lib, self.px, self.cjk_path_buf[0..self.cjk_path_len], ppath);
        return self.cjk_face;
    }

    /// GSUB keycap ligature glyph indices in the emoji face, by base:
    /// 0-9 = digits, 10 = '#', 11 = '*'. 0 = none/absent. Parsed once
    /// from LigatureSubst lookups ([base, U+20E3] pairs); any malformed
    /// table yields zeros and the plate+legend fallback owns rendering.
    /// Storage lives in the Face field block above (keycap_gsub_done,
    /// keycap_lig); lookup + bake helpers follow.
    /// Keycap base slot (UTS#51): digits 0-9, '#' = 10, '*' = 11.
    pub fn keycapSlot(base: u21) ?usize {
        if (base >= '0' and base <= '9') return base - '0';
        if (base == '#') return 10;
        if (base == '*') return 11;
        return null;
    }

    /// Ligature glyph index for [base, U+20E3] in the emoji face
    /// (0 = none). The single scan fills all 12 slots.
    pub fn keycapLigature(self: *Face, base: u21) u32 {
        const slot = keycapSlot(base) orelse return 0;
        if (self.keycap_gsub_done) return self.keycap_lig[slot];
        self.keycap_gsub_done = true;
        const ef = self.ensureEmoji() orelse return 0;
        const gpa = self.gpa orelse return 0;
        const mark_gid = c.FT_Get_Char_Index(ef, 0x20E3);
        if (mark_gid == 0) return 0;
        const bases = [_]u21{ '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', '#', '*' };
        var base_gids: [12]u32 = @splat(0);
        for (bases, 0..) |b, i| base_gids[i] = c.FT_Get_Char_Index(ef, @intCast(b));
        const table = loadSfntTable(gpa, ef, 0x47535542) orelse return 0; // 'GSUB'
        defer gpa.free(table);
        scanKeycapLigatures(table, base_gids, mark_gid, &self.keycap_lig);
        return self.keycap_lig[slot];
    }

    /// Raw sfnt table bytes (bounded 4MB); null when absent/unreadable.
    fn loadSfntTable(gpa: std.mem.Allocator, face: c.FT_Face, tag: c_ulong) ?[]u8 {
        var len: c_ulong = 0;
        if (c.FT_Load_Sfnt_Table(face, tag, 0, null, &len) != 0) return null;
        if (len == 0 or len > 4 * 1024 * 1024) return null;
        const buf = gpa.alloc(u8, @intCast(len)) catch return null;
        errdefer gpa.free(buf);
        var got: c_ulong = len;
        if (c.FT_Load_Sfnt_Table(face, tag, 0, buf.ptr, &got) != 0 or got != len) {
            gpa.free(buf);
            return null;
        }
        return buf;
    }

    fn ru16(data: []const u8, off: usize) ?u16 {
        if (off + 2 > data.len) return null;
        return (@as(u16, data[off]) << 8) | data[off + 1];
    }

    fn coverageGlyph(data: []const u8, cov: usize, index: usize) ?u32 {
        const fmt = ru16(data, cov) orelse return null;
        if (fmt == 1) {
            const count = ru16(data, cov + 2) orelse return null;
            if (index >= count) return null;
            const gid = ru16(data, cov + 4 + 2 * index) orelse return null;
            return @as(u32, gid);
        } else if (fmt == 2) {
            const range_count = ru16(data, cov + 2) orelse return null;
            var r: usize = 0;
            while (r < range_count) : (r += 1) {
                const b = cov + 4 + 6 * r;
                const start = ru16(data, b) orelse return null;
                const end = ru16(data, b + 2) orelse return null;
                const sci = ru16(data, b + 4) orelse return null;
                if (end >= start and index >= sci) {
                    const d = index - sci;
                    if (d <= end - start) return @as(u32, start) + @as(u32, @intCast(d));
                }
            }
            return null;
        }
        return null;
    }

    /// Fill lig[12] from GSUB LigatureSubst subtables matching
    /// [base_gid, mark_gid]. First match per slot wins. Every offset is
    /// bounds-checked: garbage in, zeros out (fallback path renders).
    fn scanKeycapLigatures(data: []const u8, base_gids: [12]u32, mark_gid: u32, lig: *[12]u32) void {
        if (data.len < 10) return;
        const version: u32 = (@as(u32, data[0]) << 24) | (@as(u32, data[1]) << 16) | (@as(u32, data[2]) << 8) | data[3];
        if (version != 0x00010000) return;
        const ll = ru16(data, 8) orelse return;
        const lookup_count = ru16(data, ll) orelse return;
        var li: usize = 0;
        while (li < lookup_count) : (li += 1) {
            const lo_off = ru16(data, ll + 2 + 2 * li) orelse continue;
            const lo = ll + lo_off;
            if (ru16(data, lo) orelse 0 != 4) continue; // LigatureSubst
            const sub_count = ru16(data, lo + 4) orelse continue;
            var si: usize = 0;
            while (si < sub_count) : (si += 1) {
                const sub_off = ru16(data, lo + 6 + 2 * si) orelse continue;
                const sub = lo + sub_off;
                if (ru16(data, sub) orelse 0 != 1) continue; // LigatureSet list
                const cov = sub + (ru16(data, sub + 2) orelse continue);
                const lig_count = ru16(data, sub + 4) orelse continue;
                var k: usize = 0;
                while (k < lig_count) : (k += 1) {
                    const set_off = ru16(data, sub + 6 + 2 * k) orelse continue;
                    const set = sub + set_off;
                    const cov_gid = coverageGlyph(data, cov, k) orelse continue;
                    const n = ru16(data, set) orelse continue;
                    var m: usize = 0;
                    while (m < n) : (m += 1) {
                        const lig_off = ru16(data, set + 2 + 2 * m) orelse continue;
                        const l = set + lig_off;
                        if (ru16(data, l + 2) orelse 0 != 2) continue; // compCount
                        if (ru16(data, l + 4) orelse 0 != mark_gid) continue; // [., mark]
                        const lg = ru16(data, l) orelse continue;
                        if (lg == 0) continue;
                        var s: usize = 0;
                        while (s < 12) : (s += 1) {
                            if (lig[s] == 0 and base_gids[s] != 0 and base_gids[s] == cov_gid) lig[s] = lg;
                        }
                    }
                }
            }
        }
    }

    /// Bake a designed keycap ligature ([base, U+20E3] single glyph).
    /// Null when the face has no ligature (caller falls back to
    /// plate+legend). Color only: mono fonts carry no such sequences.
    pub fn bakeKeycap(self: *Face, color_atlas: ?*atlas_mod.ColorAtlas, base: u21) ?atlas_mod.Baked {
        const ca = color_atlas orelse return null;
        const gid = self.keycapLigature(base);
        if (gid == 0) return null;
        const ef = self.emoji_face orelse return null;
        return self.bakeColorGid(ca, ef, gid, true) catch null;
    }

    /// Size an emoji face: fixed-strike (CBDT) faces need FT_Select_Size
    /// (FT_Set_Pixel_Sizes fails on them); scalable faces (COLR) take
    /// pixel sizes. Prefers the smallest strike at/above target, else
    /// the largest available (downscaling stays sharp).
    fn sizeEmojiFace(face: c.FT_Face, px: u16) bool {
        if (face.*.num_fixed_sizes == 0) {
            // No strike table visible: try strike 0 by convention (served
            // even when the count reads empty), else pixel sizes.
            if (c.FT_Select_Size(face, 0) == 0) return true;
            return c.FT_Set_Pixel_Sizes(face, 0, @intCast(px)) == 0;
        }
        const want: c_long = px;
        var best: c_int = -1;
        var best_ppem: c_long = 0;
        var i: c_int = 0;
        while (i < face.*.num_fixed_sizes) : (i += 1) {
            const ppem: c_long = face.*.available_sizes[@intCast(i)].y_ppem;
            if (ppem >= want and (best < 0 or ppem < best_ppem)) {
                best = i;
                best_ppem = ppem;
            }
        }
        if (best < 0) {
            i = 0;
            while (i < face.*.num_fixed_sizes) : (i += 1) {
                const ppem: c_long = face.*.available_sizes[@intCast(i)].y_ppem;
                if (best < 0 or ppem > best_ppem) {
                    best = i;
                    best_ppem = ppem;
                }
            }
        }
        if (best < 0) return false;
        return c.FT_Select_Size(face, best) == 0;
    }

    /// Raw emoji load: any glyph count, but must resolve non-BMP. Walks
    /// charmaps for a capable table when the default can't (a BMP-only
    /// format-4 default would map every emoji to .notdef).
    fn loadEmojiFace(lib: c.FT_Library, px: u16, path: []const u8) ?c.FT_Face {
        var path_buf: [512]u8 = undefined;
        if (path.len + 1 > path_buf.len) return null;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        var face: c.FT_Face = undefined;
        if (c.FT_New_Face(lib, @ptrCast(&path_buf), 0, &face) != 0) return null;
        if (!sizeEmojiFace(face, px)) {
            _ = c.FT_Done_Face(face);
            return null;
        }
        _ = c.FT_Select_Charmap(face, c.FT_ENCODING_UNICODE);
        if (c.FT_Get_Char_Index(face, 0x1F631) != 0) return face;
        var i: c_int = 0;
        while (i < face.*.num_charmaps) : (i += 1) {
            const cm = face.*.charmaps[@intCast(i)];
            if (c.FT_Set_Charmap(face, cm) != 0) continue;
            if (c.FT_Get_Char_Index(face, 0x1F631) != 0) return face;
        }
        _ = c.FT_Done_Face(face);
        return null;
    }

    fn hasFontExt(name: []const u8) bool {
        const exts = [_][]const u8{ ".ttf", ".otf", ".ttc", ".TTF", ".OTF" };
        for (exts) |e| {
            if (name.len >= e.len and std.mem.eql(u8, name[name.len - e.len ..], e)) return true;
        }
        return false;
    }

    fn contains(name: []const u8, needle: []const u8) bool {
        return std.mem.indexOf(u8, name, needle) != null;
    }

    /// Desirability of a font file found during a $HOME scan.
    fn scoreNerd(name: []const u8, prefer_symbols: bool) ?u8 {
        if (!hasFontExt(name)) return null;
        if (!contains(name, "Nerd") and !contains(name, "nerd")) return null;
        var s: u8 = 10;
        // Non-Mono Nerd Fonts preserve full 1.0 em icon proportions (foot/kitty standard).
        // Deprioritize *Mono variants where icons are horizontally compressed.
        if (contains(name, "NerdFontMono") or contains(name, "SymbolsNerdFontMono") or contains(name, "NFM")) {
            s -= 4;
        }
        if (contains(name, "JetBrainsMono")) s += 4;
        if (contains(name, "Symbols")) s += if (prefer_symbols) 8 else 0;
        if (contains(name, "Regular")) s += 1;
        return s;
    }

    /// Bounded recursive scan of $HOME fonts dirs for the best Nerd Font
    /// path. Best-effort: any I/O error just ends the scan. Writes the
    /// winning path into out and returns it.
    fn scanHomePath(
        lib: c.FT_Library,
        gpa: std.mem.Allocator,
        io: std.Io,
        px: u16,
        home: []const u8,
        prefer_symbols: bool,
        out: *[1024]u8,
    ) ?[]const u8 {
        var best_score: u8 = 0;
        var best_len: usize = 0;
        for (SCAN_ROOTS) |sub| {
            var root_buf: [1024]u8 = undefined;
            const root = std.fmt.bufPrint(&root_buf, "{s}{s}", .{ home, sub }) catch continue;
            var dir = std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var walker = std.Io.Dir.walk(dir, gpa) catch continue;
            defer walker.deinit();
            while (true) {
                const ent = walker.next(io) catch break;
                const e = ent orelse break;
                if (e.kind == .directory) {
                    if (e.depth() >= SCAN_MAX_DEPTH) walker.leave(io);
                    continue;
                }
                if (e.kind != .file) continue;
                if (e.depth() > SCAN_MAX_DEPTH) continue;
                const score = scoreNerd(e.basename[0..e.basename.len], prefer_symbols) orelse continue;
                if (score <= best_score) continue;
                var full_buf: [1024]u8 = undefined;
                const full = std.fmt.bufPrint(&full_buf, "{s}/{s}", .{ root, e.path[0..e.path.len] }) catch continue;
                // Validate the face loads before crowning it.
                if (loadRaw(lib, px, full, !prefer_symbols)) |face| {
                    _ = c.FT_Done_Face(face);
                    if (full.len > out.len) continue;
                    @memcpy(out[0..full.len], full);
                    best_score = score;
                    best_len = full.len;
                }
            }
        }
        if (best_len == 0) return null;
        return out[0..best_len];
    }

    /// Recalculate cell metrics and underline dimensions from the primary face.
    fn updateMetrics(self: *Face) Error!void {
        const m = self.face.*.size.*.metrics;
        const adv: i64 = m.max_advance >> 6;
        const asc: i64 = m.ascender >> 6;
        const desc: i64 = m.descender >> 6; // negative
        const h = asc - desc;
        if (h <= 0 or h > 256) return error.InvalidMetrics;

        // Measure standard character cell width from 'M' or '0',
        // falling back to max_advance. This avoids non-mono nerd fonts
        // doubling the cell width because of 2-cell icons.
        var cw: i64 = 0;
        const midx = c.FT_Get_Char_Index(self.face, 'M');
        if (midx != 0 and c.FT_Load_Glyph(self.face, midx, 0) == 0) {
            cw = self.face.*.glyph.*.advance.x >> 6;
        }
        if (cw <= 0) {
            const zidx = c.FT_Get_Char_Index(self.face, '0');
            if (zidx != 0 and c.FT_Load_Glyph(self.face, zidx, 0) == 0) {
                cw = self.face.*.glyph.*.advance.x >> 6;
            }
        }
        if (cw <= 0) cw = adv;
        if (cw <= 0 or cw > 256) return error.InvalidMetrics;

        const ulm = ulMetrics(self.face.*.underline_thickness, self.face.*.underline_position, asc, self.face.*.ascender);
        self.cell_w = @intCast(cw);
        self.cell_h = @intCast(h);
        self.ascent = @intCast(asc);
        self.descent = @intCast(desc);
        self.ul_thick_px = ulm.thick;
        self.ul_pos_px = ulm.pos;
    }

    /// Dynamically change the raster pixel size of the face, style variants, and fallbacks.
    pub fn setPixelSize(self: *Face, px: u16) Error!void {
        if (px == 0) return error.InvalidSize;
        self.px = px;
        if (c.FT_Set_Pixel_Sizes(self.face, 0, @intCast(px)) != 0) return error.SizeFailed;
        if (self.bold) |f| _ = c.FT_Set_Pixel_Sizes(f, 0, @intCast(px));
        if (self.italic) |f| _ = c.FT_Set_Pixel_Sizes(f, 0, @intCast(px));
        if (self.bold_italic) |f| _ = c.FT_Set_Pixel_Sizes(f, 0, @intCast(px));
        for (self.fallbacks) |fb| {
            if (fb) |f| _ = c.FT_Set_Pixel_Sizes(f, 0, @intCast(px));
        }
        if (self.cjk_face) |f| _ = c.FT_Set_Pixel_Sizes(f, 0, @intCast(px));
        if (self.emoji_face) |f| _ = sizeEmojiFace(f, px);
        try self.updateMetrics();
    }

    fn tryFace(lib: c.FT_Library, px: u16, path: []const u8) ?Face {
        const face = loadRaw(lib, px, path, true) orelse return null;
        errdefer _ = c.FT_Done_Face(face);

        var self = Face{
            .lib = lib,
            .face = face,
            .cell_w = 0,
            .cell_h = 0,
            .ascent = 0,
            .descent = 0,
        };
        self.updateMetrics() catch return null;
        return self;
    }

    pub fn deinit(self: *Face) void {
        if (self.bold) |f| _ = c.FT_Done_Face(f);
        if (self.italic) |f| _ = c.FT_Done_Face(f);
        if (self.bold_italic) |f| _ = c.FT_Done_Face(f);
        for (self.fallbacks) |fb| {
            if (fb) |f| _ = c.FT_Done_Face(f);
        }
        if (self.cjk_face) |f| _ = c.FT_Done_Face(f);
        if (self.emoji_face) |f| _ = c.FT_Done_Face(f);
        _ = c.FT_Done_Face(self.face);
        _ = c.FT_Done_FreeType(self.lib);
    }

    /// Rasterize high-res R8 glyphs ("zinc" + "30") directly into the shared
    /// glyph atlas, then restore the terminal pixel size immediately. Returns
    /// `error.AtlasFull` if the current atlas has no room left.
    pub fn bakeHeroIntoAtlas(self: *Face, atlas: *atlas_mod.Atlas, word_px: u16, num_px: u16) Error!HeroLayout {
        const face = self.ensureBold() orelse self.face;
        c.FT_Set_Transform(face, null, null);
        defer _ = c.FT_Set_Pixel_Sizes(face, 0, @intCast(@max(self.px, 1)));

        var out = HeroLayout{
            .word_px = word_px,
            .num_px = num_px,
        };
        const specs = [_]struct { cp: u21, px: u16 }{
            .{ .cp = 'z', .px = word_px },
            .{ .cp = 'i', .px = word_px },
            .{ .cp = 'n', .px = word_px },
            .{ .cp = 'c', .px = word_px },
            .{ .cp = '3', .px = num_px },
            .{ .cp = '0', .px = num_px },
        };
        var cur_px: u16 = 0;
        for (specs, 0..) |sp, gi| {
            if (cur_px != sp.px) {
                if (c.FT_Set_Pixel_Sizes(face, 0, @intCast(sp.px)) != 0) return error.SizeFailed;
                cur_px = sp.px;
                const asc: i16 = @intCast(@divTrunc(face.*.size.*.metrics.ascender, 64));
                if (gi == 0) out.word_ascent = asc else out.num_ascent = asc;
            }
            const gidx = c.FT_Get_Char_Index(face, @intCast(sp.cp));
            if (gidx == 0) continue;
            if (c.FT_Load_Glyph(face, gidx, c.FT_LOAD_RENDER) != 0) continue;
            const slot = face.*.glyph;
            const bmp = slot.*.bitmap;
            const bw: u16 = @intCast(@min(bmp.width, 200));
            const bh: u16 = @intCast(@min(bmp.rows, 160));
            var ax: u16 = 0;
            var ay: u16 = 0;
            if (bw > 0 and bh > 0) {
                const pos = atlas.pack(bw, bh) orelse return error.AtlasFull;
                ax = pos.x;
                ay = pos.y;
                if (bmp.buffer != null) {
                    const pitch: i32 = bmp.pitch;
                    const src: [*]const u8 = @ptrCast(bmp.buffer);
                    const stride: usize = atlas.size;
                    var ry: u16 = 0;
                    while (ry < bh) : (ry += 1) {
                        const s_off: usize = if (pitch >= 0)
                            @as(usize, ry) * @as(usize, @intCast(pitch))
                        else
                            @as(usize, bh - 1 - ry) * @as(usize, @intCast(-pitch));
                        const d_off: usize = (@as(usize, ay + ry) * stride) + @as(usize, ax);
                        @memcpy(atlas.pixels[d_off .. d_off + bw], src[s_off .. s_off + bw]);
                    }
                }
            }
            out.glyphs[gi] = .{
                .ax = ax,
                .ay = ay,
                .bw = bw,
                .bh = bh,
                .xoff = @intCast(@max(-256, @min(256, slot.*.bitmap_left))),
                .yoff = @intCast(@max(-256, @min(256, slot.*.bitmap_top))),
                .adv = @intCast(@max(0, @min(slot.*.advance.x >> 6, 256))),
            };
        }
        return out;
    }

    /// Unicode Private Use Areas (BMP, Plane 15, Plane 16), where Nerd Font
    /// icons live.
    fn isPrivateUse(cp: u21) bool {
        return (cp >= 0xE000 and cp <= 0xF8FF) or
            (cp >= 0xF0000 and cp <= 0xFFFFD) or
            (cp >= 0x100000 and cp <= 0x10FFFD);
    }

    /// Skip synthetic FreeType emboldening for icon and box-drawing glyphs.
    /// FT_GlyphSlot_Embolden thickens strokes by em/24, which collapses fine
    /// gaps in Nerd Font icons (e.g. U+E62A) into solid blocks and misaligns
    /// box borders. Real bold Nerd Fonts keep un-bolded icon outlines matching
    /// Regular; ordinary text still gets synthetic bold when no bold face exists.
    fn skipSyntheticBold(cp: u21) bool {
        return isPrivateUse(cp) or
            (cp >= 0x2500 and cp <= 0x257F) or
            (cp >= 0x23FB and cp <= 0x23FE) or
            cp == 0x2B58 or
            (cp >= 0x2600 and cp <= 0x27BF);
    }

    /// Glyph classes whose members must share one face. Mixed faces give
    /// adjacent characters different bearings and baseline offsets.
    fn singleFaceGlyph(cp: u21) bool {
        return (cp >= 0x2500 and cp <= 0x257F) or (cp >= 0xE000 and cp <= 0xF8FF);
    }

    /// Bake one codepoint+style into the atlas. Style face first, then
    /// regular, then fallback faces (char index 0 = missing everywhere).
    /// Returns blank metrics instead of .notdef for missing glyphs.
    /// Emoji-range codepoints try the color face first (dedicated store);
    /// any color failure falls through to the monochrome chain below.
    pub fn bake(self: *Face, atlas: *atlas_mod.Atlas, color_atlas: ?*atlas_mod.ColorAtlas, cp: u21, style: Style) Error!atlas_mod.Baked {
        // U+20E3 rides the color lane: Noto Color Emoji carries the
        // enclosing keycap frame, which blits over the digit base that
        // putCodepoint composed it onto (1️⃣). Falls through on miss.
        if (self.emoji_enabled and (utf8_mod.isEmoji(cp) or cp == 0x20E3)) {
            if (self.ensureEmoji()) |ef| {
                if (c.FT_Get_Char_Index(ef, @intCast(cp)) != 0) {
                    if (color_atlas) |ca| {
                        if (self.bakeColor(ca, ef, cp)) |b| return b else |err| {
                            if (err == error.AtlasFull) return err;
                        }
                    }
                }
            }
        }
        var style_face: ?c.FT_Face = null;
        switch (style) {
            .regular => style_face = self.face,
            .bold => style_face = self.ensureBold(),
            .italic => style_face = self.ensureItalic(),
            .bold_italic => style_face = self.ensureBoldItalic(),
        }
        var target: ?c.FT_Face = null;
        var slot_n: u3 = 0;
        if (self.nerd_symbols and singleFaceGlyph(cp)) {
            if (self.ensureFallback(0)) |nerd| {
                if (c.FT_Get_Char_Index(nerd, @intCast(cp)) != 0) {
                    target = nerd;
                    slot_n = 1;
                }
            }
        }
        if (target == null) {
            if (style_face) |f| {
                if (cp == 0 or c.FT_Get_Char_Index(f, @intCast(cp)) != 0) {
                    target = f;
                    slot_n = 0;
                }
            }
        }
        if (target == null and (style_face == null or style_face.? != self.face)) {
            if (cp == 0 or c.FT_Get_Char_Index(self.face, @intCast(cp)) != 0) {
                target = self.face;
                slot_n = 0;
            }
        }
        // CJK fast lane: Han/kana/hangul go straight to the CJK face
        // instead of probing symbol fonts glyph-by-glyph (a 30k-glyph
        // .ttc answers in one charmap lookup). Primary/style already had
        // first refusal above, so this only fires on genuine misses.
        if (target == null and self.cjk_enabled and utf8_mod.isCjk(cp)) {
            if (self.ensureCjk()) |f| {
                if (cp == 0 or c.FT_Get_Char_Index(f, @intCast(cp)) != 0) {
                    target = f;
                    slot_n = 4;
                }
            }
        }
        if (target == null) {
            for (0..3) |slot_idx| {
                if (self.ensureFallback(slot_idx)) |f| {
                    if (cp == 0 or c.FT_Get_Char_Index(f, @intCast(cp)) != 0) {
                        target = f;
                        slot_n = @intCast(slot_idx + 1);
                        break;
                    }
                }
            }
        }
        const t = target orelse {
            return .{
                .x = 0,
                .y = 0,
                .w = 0,
                .h = 0,
                .xoff = 0,
                .yoff = 0,
                .advance = @intCast(@min(self.cell_w, 255)),
                .font_slot = 0,
            };
        };
        // Synthetic styling only when no real style face won.
        const want_bold = style == .bold or style == .bold_italic;
        const want_ital = style == .italic or style == .bold_italic;
        var real_bold = false;
        var real_ital = false;
        if (self.bold) |bf| real_bold = real_bold or t == bf;
        if (self.italic) |iface| real_ital = real_ital or t == iface;
        if (self.bold_italic) |bif| {
            real_bold = real_bold or t == bif;
            real_ital = real_ital or t == bif;
        }
        // Always reset the transform: a stale italic slant would leak into
        // later regular bakes on the same face.
        var matrix: c.FT_Matrix = .{ .xx = 0x10000, .xy = 0, .yx = 0, .yy = 0x10000 };
        if (want_ital and !real_ital) matrix.xy = 14438; // ~0.22 slant
        c.FT_Set_Transform(t, &matrix, null);

        const load_flags: i32 = if (self.subpixel) c.FT_LOAD_TARGET_LCD else 0;
        if (c.FT_Load_Char(t, @intCast(cp), load_flags) != 0) return error.RenderFailed;
        const slot = t.*.glyph;
        if (want_bold and !real_bold and !skipSyntheticBold(cp)) c.FT_GlyphSlot_Embolden(slot);
        const render_mode: c.FT_Render_Mode = if (self.subpixel) c.FT_RENDER_MODE_LCD else c.FT_RENDER_MODE_NORMAL;
        if (c.FT_Render_Glyph(slot, render_mode) != 0) return error.RenderFailed;

        const bmp = slot.*.bitmap;
        const lcd = bmp.pixel_mode == c.FT_PIXEL_MODE_LCD;
        if (bmp.pixel_mode != 2 and bmp.pixel_mode != 1 and !lcd) return error.RenderFailed;
        const w: u16 = @intCast(bmp.width);
        const h: u16 = @intCast(bmp.rows);
        if (w == 0 or h == 0) {
            // Blank glyph (e.g. space): record metrics, pack nothing.
            const adv: i64 = slot.*.advance.x >> 6;
            return .{
                .x = 0,
                .y = 0,
                .w = 0,
                .h = 0,
                .xoff = 0,
                .yoff = 0,
                .advance = @intCast(@max(0, adv)),
                .font_slot = slot_n,
            };
        }
        const pos = atlas.pack(w, h) orelse return error.AtlasFull;
        copyBitmap(atlas, pos.x, pos.y, &bmp);

        const adv: i64 = slot.*.advance.x >> 6;
        const pix_w: u16 = if (lcd) w / 3 else w;
        return .{
            .x = pos.x,
            .y = pos.y,
            .w = @intCast(@min(pix_w, 255)),
            .h = @intCast(@min(h, 255)),
            .xoff = @intCast(@max(-128, @min(127, slot.*.bitmap_left))),
            .yoff = @intCast(@max(-128, @min(127, slot.*.bitmap_top))),
            .advance = @intCast(@max(0, @min(adv, 255))),
            .font_slot = slot_n,
            .lcd = lcd,
        };
    }

    /// Bake one emoji codepoint from the color face into the RGBA store.
    /// CBDT and COLR both decode to BGRA under FT_LOAD_COLOR; the strike
    /// is cubically downscaled into the 2-cell box and centered (bake-time
    /// only, foot parity). AtlasFull propagates (caller wipes both
    /// atlases); anything else falls back to the monochrome chain
    /// (blank, as today).
    fn bakeColor(self: *Face, color_atlas: *atlas_mod.ColorAtlas, face: c.FT_Face, cp: u21) Error!atlas_mod.Baked {
        const idx = c.FT_Get_Char_Index(face, @intCast(cp));
        if (idx == 0) return error.RenderFailed;
        return self.bakeColorGid(color_atlas, face, idx, cp == 0x20E3);
    }

    /// Bake one color glyph by index (keycap ligatures address glyphs
    /// with no codepoint of their own). sample_legend samples the plate
    /// interior for the legend-contrast flag (keycap only).
    fn bakeColorGid(self: *Face, color_atlas: *atlas_mod.ColorAtlas, face: c.FT_Face, idx: u32, sample_legend: bool) Error!atlas_mod.Baked {
        // FT_LOAD_COLOR is bit 20 (NOT 0x20, which is FORCE_AUTOHINT and
        // yields a grayscale conversion instead of BGRA).
        const FT_LOAD_COLOR: i32 = 0x100000;
        if (idx == 0) return error.RenderFailed;
        if (c.FT_Load_Glyph(face, idx, FT_LOAD_COLOR) != 0) return error.RenderFailed;
        const slot = face.*.glyph;
        const bmp = slot.*.bitmap;
        if (bmp.pixel_mode != 7) return error.RenderFailed; // FT_PIXEL_MODE_BGRA
        const sw: u32 = bmp.width;
        const sh: u32 = bmp.rows;
        // Absurd strikes fail safe (blank, as today).
        if (sw == 0 or sh == 0 or sw > 512 or sh > 512) return error.RenderFailed;
        const pitch: isize = bmp.pitch;
        // Fit-inside scale into the 2-cell box.
        const box_w: u32 = @as(u32, self.cell_w) * 2;
        const box_h: u32 = self.cell_h;
        if (box_w == 0 or box_h == 0 or box_w > 512 or box_h > 512) return error.RenderFailed;
        const dw: u32 = @max(1, @min(box_w, sw * box_h / sh));
        const dh: u32 = @max(1, @min(box_h, sh * box_w / sw));
        // Heap temps sized to the strike (OOM maps to blank, as today).
        const gpa = self.gpa orelse return error.RenderFailed;
        const src_tmp = gpa.alloc(u32, @as(usize, sw) * sh) catch return error.RenderFailed;
        defer gpa.free(src_tmp);
        const dst_tmp = gpa.alloc(u32, @as(usize, dw) * dh) catch return error.RenderFailed;
        defer gpa.free(dst_tmp);
        // Repack rows first: pitch may differ from w*4, and a u32 view
        // needs tight, aligned rows.
        var sy: u32 = 0;
        while (sy < sh) : (sy += 1) {
            const off: usize = if (pitch >= 0)
                @as(usize, sy) * @as(usize, @intCast(pitch))
            else
                @as(usize, sh - 1 - sy) * @as(usize, @intCast(-pitch));
            const srow = bmp.buffer[off..][0 .. sw * 4];
            @memcpy(std.mem.sliceAsBytes(src_tmp[sy * sw ..][0..sw]), srow);
        }
        // Mipmap chain needs two working planes of the strike footprint.
        const scratch = gpa.alloc(u32, @as(usize, sw) * sh * 2) catch return error.RenderFailed;
        defer gpa.free(scratch);
        kitty_mod.scaleRgbaMipmap(src_tmp[0 .. sw * sh], sw, sh, dst_tmp[0 .. dw * dh], dw, dh, scratch);
        const pos = color_atlas.pack(@intCast(dw), @intCast(dh)) orelse return error.AtlasFull;
        // Keycap legend contrast (U+20E3 only; other emoji ignore the
        // flag): sample the plate interior (center third, opaque pixels
        // only — transparent areas show terminal bg, where the normal fg
        // already works). A light plate needs a dark digit.
        var dark_legend = false;
        if (sample_legend) {
            var pl_sum: u64 = 0;
            var pl_cnt: u64 = 0;
            var psy: u32 = dh / 3;
            while (psy < dh - dh / 3) : (psy += 1) {
                var psx: u32 = dw / 3;
                while (psx < dw - dw / 3) : (psx += 1) {
                    const p = dst_tmp[psy * dw + psx];
                    if (((p >> 24) & 0xFF) < 128) continue;
                    pl_sum += ((p >> 16) & 0xFF) * 30 + ((p >> 8) & 0xFF) * 59 + (p & 0xFF) * 11;
                    pl_cnt += 1;
                }
            }
            dark_legend = pl_cnt > 0 and pl_sum / pl_cnt > 128 * 100;
        }
        var dy: u32 = 0;
        while (dy < dh) : (dy += 1) {
            const doff = (@as(usize, pos.y) + dy) * atlas_mod.ColorAtlas.SIZE + pos.x;
            @memcpy(color_atlas.pixels[doff..][0..dw], dst_tmp[dy * dw ..][0..dw]);
        }
        // Scaled bitmap_left, then centered in the 2-cell box. yoff is
        // measured from the baseline like coverage glyphs: centering the
        // bitmap in the cell gives ascent - (cell_h - dh) / 2.
        const dwi: i32 = @intCast(dw);
        const dhi: i32 = @intCast(dh);
        const left: i32 = @divTrunc(@as(i32, slot.*.bitmap_left) * dwi, @as(i32, @intCast(sw)));
        const xoff: i32 = left + @divTrunc(@as(i32, self.cell_w) * 2 - dwi, 2);
        const yoff: i32 = self.ascent - @divTrunc(@as(i32, self.cell_h) - dhi, 2);
        return .{
            .x = 0,
            .y = 0,
            .w = @intCast(dw),
            .h = @intCast(dh),
            .xoff = @intCast(@max(-128, @min(127, xoff))),
            .yoff = @intCast(@max(-128, @min(127, yoff))),
            .advance = @as(u8, @intCast(@min(@as(u32, self.cell_w) * 2, 255))),
            .font_slot = 0,
            .color = true,
            .keycap_dark = dark_legend,
            .cx = pos.x,
            .cy = pos.y,
        };
    }
};

fn copyBitmap(atlas: *atlas_mod.Atlas, dx: u16, dy: u16, bmp: anytype) void {
    const w: usize = @intCast(bmp.width);
    const h: usize = @intCast(bmp.rows);
    const pitch: isize = bmp.pitch;
    if (bmp.pixel_mode == 2 or bmp.pixel_mode == c.FT_PIXEL_MODE_LCD) {
        // 8-bit grayscale or LCD triplets; pitch may be negative.
        var row: usize = 0;
        while (row < h) : (row += 1) {
            const off: usize = if (pitch >= 0)
                row * @as(usize, @intCast(pitch))
            else
                (h - 1 - row) * @as(usize, @intCast(-pitch));
            const src_row = bmp.buffer[off..][0..w];
            const dst_off = (@as(usize, dy) + row) * atlas.size + dx;
            @memcpy(atlas.pixels[dst_off..][0..w], src_row[0..w]);
        }
    } else {
        // 1-bit mono: expand to grayscale.
        var row: usize = 0;
        while (row < h) : (row += 1) {
            const off: usize = if (pitch >= 0)
                row * @as(usize, @intCast(pitch))
            else
                (h - 1 - row) * @as(usize, @intCast(-pitch));
            const src_row = bmp.buffer[off..];
            const dst_off = (@as(usize, dy) + row) * atlas.size + dx;
            var col: usize = 0;
            while (col < w) : (col += 1) {
                const byte = src_row[col / 8];
                const bit: u8 = @intCast((byte >> @intCast(7 - (col % 8))) & 1);
                atlas.pixels[dst_off + col] = if (bit == 1) 255 else 0;
            }
        }
    }
}

test "sibling style paths" {
    var buf: [512]u8 = undefined;
    const sub = Face.siblingPath("/f/JetBrainsMonoNerdFontMono-Regular.ttf", "Bold", false, &buf).?;
    try std.testing.expectEqualStrings("/f/JetBrainsMonoNerdFontMono-Bold.ttf", sub);
    const ins = Face.siblingPath("/f/DejaVuSansMono.ttf", "Oblique", true, &buf).?;
    try std.testing.expectEqualStrings("/f/DejaVuSansMono-Oblique.ttf", ins);
    try std.testing.expect(Face.siblingPath("/f/Mono.ttf", "Bold", false, &buf) == null);
    try std.testing.expect(Face.siblingPath("nodot", "Bold", true, &buf) == null);
}

test "underline metrics scale" {
    // 1000upm, ascender 800u = 13px: 100u thick -> 2px, -200u pos -> -3px.
    const m = Face.ulMetrics(100, -200, 13, 800);
    try std.testing.expectEqual(@as(u8, 2), m.thick);
    try std.testing.expectEqual(@as(i8, -3), m.pos);
    const missing = Face.ulMetrics(0, 0, 13, 800);
    try std.testing.expectEqual(@as(u8, 0), missing.thick);
}

test "fontconfig init and match" {
    defer fc.deinit();
    var buf: [1024]u8 = undefined;
    if (fc.match("monospace", null, null, true, &buf)) |m| {
        try std.testing.expect(m.path.len > 0);
    }
}

test "keycap resolves through the color lane" {
    // U+20E3 must bake from the color-emoji face (solid-centered plate),
    // not a 2px mono fallback. Skips where no color-emoji font exists.
    // (tryFace leaves gpa null; bakeColor needs the scratch allocator
    // that init() always provides in production.)
    defer fc.deinit();
    var buf: [1024]u8 = undefined;
    const m = fc.match("monospace", null, null, true, &buf) orelse return;
    var lib: c.FT_Library = undefined;
    if (c.FT_Init_FreeType(&lib) != 0) return;
    defer _ = c.FT_Done_FreeType(lib);
    var face = Face.tryFace(lib, 16, m.path) orelse return;
    defer _ = c.FT_Done_Face(face.face);
    face.gpa = std.testing.allocator;
    face.emoji_enabled = true;
    if (face.ensureEmoji() == null) return;
    if (c.FT_Get_Char_Index(face.emoji_face.?, 0x20E3) == 0) return;
    var atlas = try atlas_mod.Atlas.init(std.testing.allocator, 512);
    defer atlas.deinit(std.testing.allocator);
    var ca = try atlas_mod.ColorAtlas.init(std.testing.allocator);
    defer ca.deinit(std.testing.allocator);
    const b = try face.bake(&atlas, &ca, 0x20E3, .regular);
    try std.testing.expect(b.color);
    try std.testing.expect(b.w > 4);
    // Noto's plate is light blue-gray: legend must go dark.
    try std.testing.expect(b.keycap_dark);
}

test "keycap GSUB ligatures resolve" {
    // [base, U+20E3] single-glyph lookups (Noto's uFE82E family).
    // Skips where no color-emoji font exists.
    try std.testing.expectEqual(@as(?usize, 1), Face.keycapSlot('1'));
    try std.testing.expectEqual(@as(?usize, 10), Face.keycapSlot('#'));
    try std.testing.expectEqual(@as(?usize, 11), Face.keycapSlot('*'));
    try std.testing.expect(Face.keycapSlot('A') == null);
    defer fc.deinit();
    var buf: [1024]u8 = undefined;
    const m = fc.match("monospace", null, null, true, &buf) orelse return;
    var lib: c.FT_Library = undefined;
    if (c.FT_Init_FreeType(&lib) != 0) return;
    defer _ = c.FT_Done_FreeType(lib);
    var face = Face.tryFace(lib, 16, m.path) orelse return;
    defer _ = c.FT_Done_Face(face.face);
    face.gpa = std.testing.allocator;
    face.emoji_enabled = true;
    if (face.ensureEmoji() == null) return;
    if (c.FT_Get_Char_Index(face.emoji_face.?, 0x20E3) == 0) return;
    try std.testing.expect(face.keycapLigature('1') != 0);
    try std.testing.expect(face.keycapLigature('0') != 0);
    try std.testing.expect(face.keycapLigature('#') != 0);
    try std.testing.expect(face.keycapLigature('A') == 0);
    var atlas = try atlas_mod.Atlas.init(std.testing.allocator, 512);
    defer atlas.deinit(std.testing.allocator);
    var ca = try atlas_mod.ColorAtlas.init(std.testing.allocator);
    defer ca.deinit(std.testing.allocator);
    const b = face.bakeKeycap(&ca, '1') orelse return error.Fail;
    try std.testing.expect(b.color);
    try std.testing.expect(b.w > 4);
}

test "fontconfig sort fallbacks" {
    defer fc.deinit();
    var paths: [4][512]u8 = undefined;
    var lens: [4]usize = .{ 0, 0, 0, 0 };
    const n = fc.sortFallbacks("monospace", "", &paths, &lens);
    _ = n;
}

test "fontconfig family listing is sorted and unique" {
    defer fc.deinit();
    var list = fc.FamilyList{};
    defer list.deinit(std.testing.allocator);
    try fc.listFamilies(std.testing.allocator, &list, 128);
    for (list.items.items, 0..) |entry, i| {
        try std.testing.expect(entry.slice().len > 0);
        if (i > 0) {
            try std.testing.expect(!std.ascii.lessThanIgnoreCase(entry.slice(), list.items.items[i - 1].slice()));
        }
    }
}

test "bake produces LCD coverage when subpixel enabled" {
    defer fc.deinit();
    var buf: [1024]u8 = undefined;
    const m = fc.match("monospace", null, null, true, &buf) orelse return;
    var lib: c.FT_Library = undefined;
    if (c.FT_Init_FreeType(&lib) != 0) return;
    defer _ = c.FT_Done_FreeType(lib);
    _ = c.FT_Library_SetLcdFilter(lib, c.FT_LCD_FILTER_DEFAULT);
    var face = Face.tryFace(lib, 16, m.path) orelse return;
    defer _ = c.FT_Done_Face(face.face);
    face.subpixel = true;
    var atlas = try atlas_mod.Atlas.init(std.testing.allocator, 512);
    defer atlas.deinit(std.testing.allocator);
    const b = face.bake(&atlas, null, 'a', .regular) catch return error.Fail;
    try std.testing.expect(b.lcd);
    try std.testing.expect(b.w > 0);
}

test "Face setPixelSize scaling" {
    defer fc.deinit();
    var buf: [1024]u8 = undefined;
    const m = fc.match("monospace", null, null, true, &buf) orelse return;

    var lib: c.FT_Library = undefined;
    if (c.FT_Init_FreeType(&lib) != 0) return;
    defer _ = c.FT_Done_FreeType(lib);

    var face = Face.tryFace(lib, 16, m.path) orelse return;
    defer _ = c.FT_Done_Face(face.face);

    const initial_h = face.cell_h;
    const initial_w = face.cell_w;
    try std.testing.expect(initial_h > 0);
    try std.testing.expect(initial_w > 0);

    // Scale up
    try face.setPixelSize(24);
    try std.testing.expect(face.cell_h > initial_h);
    try std.testing.expect(face.cell_w >= initial_w);

    // Scale down
    try face.setPixelSize(12);
    try std.testing.expect(face.cell_h < initial_h);
}

test "synthetic bold skips Nerd Font icons and box drawing but keeps text" {
    try std.testing.expect(Face.skipSyntheticBold(0xE62A)); // Windows Nerd icon
    try std.testing.expect(Face.skipSyntheticBold(0xF013)); // Font Awesome gear
    try std.testing.expect(Face.skipSyntheticBold(0xF0322)); // Plane 15 Material Design
    try std.testing.expect(Face.skipSyntheticBold(0x100000)); // Plane 16 PUA
    try std.testing.expect(Face.skipSyntheticBold(0x2500)); // Box drawing
    try std.testing.expect(Face.skipSyntheticBold(0x257F));
    try std.testing.expect(Face.skipSyntheticBold(0x23FB)); // IEC power
    try std.testing.expect(Face.skipSyntheticBold(0x2B58));
    try std.testing.expect(Face.skipSyntheticBold(0x2699)); // Gear symbol
    try std.testing.expect(!Face.skipSyntheticBold('A'));
    try std.testing.expect(!Face.skipSyntheticBold('a'));
    try std.testing.expect(!Face.skipSyntheticBold(0x0410)); // Cyrillic
    try std.testing.expect(!Face.skipSyntheticBold(0x4E2D)); // CJK

    // End-to-end FreeType check when a font with U+E62A is installed:
    // force synthetic bold (no real bold face) and verify U+E62A pixels stay
    // identical between regular and bold while 'A' gets emboldened.
    var lib: c.FT_Library = undefined;
    if (c.FT_Init_FreeType(&lib) != 0) return;
    defer _ = c.FT_Done_FreeType(lib);
    var face = blk: {
        for (PRIMARY_NERD_CANDIDATES) |p| {
            if (Face.tryFace(lib, 20, p)) |f| break :blk f;
        }
        return;
    };
    defer _ = c.FT_Done_Face(face.face);
    face.bold_tried = true; // disable sibling Bold lookup -> exercise synthetic path
    if (c.FT_Get_Char_Index(face.face, 0xE62A) == 0) return;

    var atlas = try atlas_mod.Atlas.init(std.testing.allocator, 512);
    defer atlas.deinit(std.testing.allocator);

    const icon_reg = try face.bake(&atlas, null, 0xE62A, .regular);
    const icon_bold = try face.bake(&atlas, null, 0xE62A, .bold);
    try std.testing.expectEqual(icon_reg.w, icon_bold.w);
    try std.testing.expectEqual(icon_reg.h, icon_bold.h);
    for (0..icon_reg.h) |row| {
        const ra = atlas.pixels[@as(usize, icon_reg.y + row) * atlas.size + icon_reg.x ..][0..icon_reg.w];
        const rb = atlas.pixels[@as(usize, icon_bold.y + row) * atlas.size + icon_bold.x ..][0..icon_bold.w];
        try std.testing.expectEqualSlices(u8, ra, rb);
    }

    const txt_reg = try face.bake(&atlas, null, 'A', .regular);
    const txt_bold = try face.bake(&atlas, null, 'A', .bold);
    var sum_reg: u64 = 0;
    for (0..txt_reg.h) |row| {
        for (atlas.pixels[@as(usize, txt_reg.y + row) * atlas.size + txt_reg.x ..][0..txt_reg.w]) |px| sum_reg += px;
    }
    var sum_bold: u64 = 0;
    for (0..txt_bold.h) |row| {
        for (atlas.pixels[@as(usize, txt_bold.y + row) * atlas.size + txt_bold.x ..][0..txt_bold.w]) |px| sum_bold += px;
    }
    try std.testing.expect(sum_bold > sum_reg);
}
