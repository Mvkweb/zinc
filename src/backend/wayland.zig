//! Wayland backend: probe (connect + globals), then surface/toplevel +
//! shm present + event loop (phases Win3+). Hand-rolled xdg tables in
//! wl_proto.zig; core decls via translateC ("c").

const std = @import("std");
const c = @import("c");
const trimMemory = @import("../util/malloc.zig").trimMemory;
const session_mod = @import("../session.zig");

const wl_proto = @import("wl_proto.zig");

pub const BackendError = error{
    NoDisplay,
    NoRegistry,
    RoundtripFailed,
};

/// Painted cursor rect in surface pixels (glide-interpolated + stretch).
const CurRect = struct { x: i32, y: i32, w: i32, h: i32 };
/// Last cell + button mask reported to an app on pointer motion (cell dedup).
const MouseCell = struct { col: u16, row: u16, buttons: u8 };

// inotify mask: in-place writes and editor atomic-rename swaps.
const IN_MODIFY: u32 = 0x00000002;
const IN_CLOSE_WRITE: u32 = 0x00000008;
const IN_MOVED_TO: u32 = 0x00000080;
const IN_CREATE: u32 = 0x00000100;
const IN_DELETE: u32 = 0x00000200;

pub const ShmBuffer = struct {
    w: i32 = 0,
    h: i32 = 0,
    stride: i32 = 0,
    /// XRGB pixels owned by caller (front buffer).
    pixels: []u32 = &.{},
    damage_pending: bool = false,

    pub fn resize(self: *ShmBuffer, gpa: std.mem.Allocator, w: i32, h: i32) !void {
        if (w == self.w and h == self.h) return;
        if (self.pixels.len > 0) gpa.free(self.pixels);
        self.pixels = try gpa.alloc(u32, @as(usize, @intCast(w * h)));
        @memset(self.pixels, 0xFF000000);
        self.w = w;
        self.h = h;
        self.stride = w;
        self.damage_pending = true;
    }

    pub fn deinit(self: *ShmBuffer, gpa: std.mem.Allocator) void {
        if (self.pixels.len > 0) gpa.free(self.pixels);
        self.* = .{};
    }
};

pub const Global = struct {
    name: u32,
    interface: []u8,
    version: u32,
};

const Probe = struct {
    gpa: std.mem.Allocator,
    globals: std.ArrayList(Global),
};

/// Protocol-level object (declared in wayland-client-protocol.h, not core).
/// Opaque here: only its address crosses the FFI boundary.
const WlRegistry = opaque {};

fn onGlobal(data: ?*anyopaque, reg: ?*WlRegistry, name: u32, iface: [*:0]const u8, version: u32) callconv(.c) void {
    _ = reg;
    const st: *Probe = @ptrCast(@alignCast(data));
    const duped = st.gpa.dupe(u8, std.mem.span(iface)) catch return;
    st.globals.append(st.gpa, .{ .name = name, .interface = duped, .version = version }) catch {
        st.gpa.free(duped);
    };
}

fn onGlobalRemove(data: ?*anyopaque, reg: ?*WlRegistry, name: u32) callconv(.c) void {
    _ = data;
    _ = reg;
    _ = name;
}

const RegistryListener = extern struct {
    global: ?*const fn (?*anyopaque, ?*WlRegistry, u32, [*:0]const u8, u32) callconv(.c) void,
    global_remove: ?*const fn (?*anyopaque, ?*WlRegistry, u32) callconv(.c) void,
};

/// Connect, enumerate globals, print them, disconnect. Verifies the
/// compositor handshake + our listener marshaling before building windows.
pub fn probe(gpa: std.mem.Allocator, io: std.Io) !void {
    wl_proto.linkAll();

    const display = c.wl_display_connect(null);
    if (display == null) return error.NoDisplay;
    defer _ = c.wl_display_disconnect(display);

    var state = Probe{ .gpa = gpa, .globals = try std.ArrayList(Global).initCapacity(gpa, 16) };
    defer {
        for (state.globals.items) |g| gpa.free(g.interface);
        state.globals.deinit(gpa);
    }

    // wl_display_get_registry lives in the protocol header (not core),
    // so marshal it explicitly.
    const registry: ?*WlRegistry = @ptrCast(c.wl_proxy_marshal_constructor(
        @ptrCast(display),
        wl_proto.core.DISPLAY_GET_REGISTRY,
        wl_proto.core.registry,
        @as(?*anyopaque, null),
    ));
    if (registry == null) return error.NoRegistry;

    // Stack-local is safe ONLY here: dispatch happens synchronously in the
    // roundtrip below, never after return. Async listeners must live in App.
    var listener = RegistryListener{ .global = onGlobal, .global_remove = onGlobalRemove };
    _ = c.wl_proxy_add_listener(
        @ptrCast(registry),
        @ptrCast(&listener),
        @ptrCast(&state),
    );

    if (c.wl_display_roundtrip(display) < 0) return error.RoundtripFailed;

    var ob: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &ob);
    try w.interface.print("wayland: {d} globals\n", .{state.globals.items.len});
    var have_compositor = false;
    var have_shm = false;
    var have_xdg = false;
    var have_seat = false;
    for (state.globals.items) |g| {
        try w.interface.print("  [{d}] {s} v{d}\n", .{ g.name, g.interface, g.version });
        if (std.mem.eql(u8, g.interface, "wl_compositor")) have_compositor = true;
        if (std.mem.eql(u8, g.interface, "wl_shm")) have_shm = true;
        if (std.mem.eql(u8, g.interface, "xdg_wm_base")) have_xdg = true;
        if (std.mem.eql(u8, g.interface, "wl_seat")) have_seat = true;
    }
    try w.interface.print("wayland: compositor={} shm={} xdg_wm_base={} seat={}\n", .{
        have_compositor, have_shm, have_xdg, have_seat,
    });
    try w.interface.flush();
    if (!have_compositor or !have_shm or !have_xdg) return error.RoundtripFailed;
}

// ---------------------------------------------------------------------------
// App: full terminal window (Win3+). Owns display, surface, shm buffers,
// seat/keyboard, PTY child, and the terminal Context.
// ---------------------------------------------------------------------------

const config_mod = @import("../config.zig");
const config_loader = @import("../config/loader.zig");
const config_writer = @import("../config/writer.zig");
const config_parser = @import("../config/parser.zig");
const cli_mod = @import("../cli.zig");
const context_mod = @import("../context.zig");
const pty_mod = @import("../pty.zig");
const input_kb = @import("../input/keyboard.zig");
const ime_mod = @import("../input/ime.zig");
const selection_mod = @import("../input/selection.zig");
const mouse_mod = @import("../input/mouse.zig");
const hyperlink_mod = @import("../term/hyperlink.zig");
const cell_mod = @import("../term/cell.zig");
const software = @import("../render/software.zig");
const gamma_mod = @import("../render/gamma.zig");
const box_drawing = @import("../render/box_drawing.zig");
const flow_mod = @import("../render/flow.zig");
const scrollbar_mod = @import("../render/scrollbar.zig");
const placeholder_mod = @import("../gfx/placeholder.zig");
const kitty_mod = @import("../gfx/kitty.zig");
const indium_mod = @import("../gfx/indium.zig");
const pet_mod = @import("../gfx/pet.zig");
const pool_mod = @import("../gfx/image_pool.zig");
const search_mod = @import("../term/search.zig");
const filelink_mod = @import("../term/filelink.zig");
const ft_mod = @import("../font/ft.zig");
const atlas_mod = @import("../font/atlas.zig");
const utf8_mod = @import("../util/utf8.zig");
const linux = std.os.linux;

const P = @import("wl_proto.zig");
const wl_egl_mod = @import("wl_egl.zig");
const wl_dmabuf_mod = @import("wl_dmabuf.zig");
const gl_mod = @import("../render/gl.zig");
const menu_mod = @import("../ui/menu.zig");
const surface_mod = @import("../surface.zig");
const tabs_mod = @import("../tabs.zig");
const tabbar_mod = @import("../ui/tabbar.zig");

// xkbcommon, manual externs (no headers needed).
const XkbContext = opaque {};
const XkbKeymap = opaque {};
const XkbState = opaque {};
extern fn xkb_context_new(flags: c_int) ?*XkbContext;
extern fn xkb_context_unref(ctx: ?*XkbContext) void;
extern fn xkb_keymap_new_from_string(ctx: ?*XkbContext, str: [*]const u8, format: c_int, flags: c_int) ?*XkbKeymap;
extern fn xkb_keymap_unref(map: ?*XkbKeymap) void;
extern fn xkb_keymap_key_repeats(map: ?*XkbKeymap, keycode: u32) c_int;
extern fn xkb_state_new(map: ?*XkbKeymap) ?*XkbState;
extern fn xkb_state_unref(state: ?*XkbState) void;
extern fn xkb_state_update_mask(state: ?*XkbState, dep: u32, lat: u32, lock: u32, dep_lo: u32, lat_lo: u32, lock_lo: u32) c_int;
extern fn xkb_state_mod_name_is_active(state: ?*XkbState, name: [*:0]const u8, tp: c_int) c_int;
extern fn tcgetpgrp(fd: c_int) c_int;
extern fn xkb_state_key_get_one_sym(state: ?*XkbState, keycode: u32) u32;
extern fn xkb_state_key_get_utf8(state: ?*XkbState, keycode: u32, buf: [*]u8, size: usize) c_int;
const XkbComposeTable = opaque {};
const XkbComposeState = opaque {};
extern fn xkb_compose_table_new_from_locale(ctx: ?*XkbContext, locale: [*:0]const u8, flags: c_int) ?*XkbComposeTable;
extern fn xkb_compose_table_unref(table: ?*XkbComposeTable) void;
extern fn xkb_compose_state_new(table: ?*XkbComposeTable, flags: c_int) ?*XkbComposeState;
extern fn xkb_compose_state_unref(state: ?*XkbComposeState) void;
extern fn xkb_compose_state_reset(state: ?*XkbComposeState) void;
extern fn xkb_compose_state_feed(state: ?*XkbComposeState, sym: u32) c_int;
extern fn xkb_compose_state_get_status(state: ?*XkbComposeState) c_int;
extern fn xkb_compose_state_get_utf8(state: ?*XkbComposeState, buf: [*]u8, size: usize) c_int;

const XKB_KEYMAP_FORMAT_TEXT_V1: c_int = 1;
const XKB_STATE_MODS_EFFECTIVE: c_int = 8;
const XKB_COMPOSE_FEED_ACCEPTED: c_int = 1;
const XKB_COMPOSE_COMPOSING: c_int = 1;
const XKB_COMPOSE_COMPOSED: c_int = 2;
const XKB_COMPOSE_CANCELLED: c_int = 3;

/// Standalone spelling of a dead key: emitted when a compose sequence is
/// cancelled or no compose table is available, so `^` and `~` stay typeable.
fn deadKeyBase(sym: u32) ?u21 {
    return switch (sym) {
        0xfe50 => 0x60, // grave
        0xfe51 => 0x27, // acute
        0xfe52 => 0x5e, // circumflex
        0xfe53 => 0x7e, // tilde
        0xfe54 => 0xaf, // macron
        0xfe55 => 0x2d8, // breve
        0xfe56 => 0x2d9, // abovedot
        0xfe57 => 0xa8, // diaeresis
        0xfe58 => 0x2da, // abovering
        0xfe59 => 0x2dd, // doubleacute
        0xfe5a => 0x2c7, // caron
        0xfe5b => 0xb8, // cedilla
        0xfe5c => 0x2db, // ogonek
        0xfe60 => 0x327, // belowdot
        0xfe61 => 0x2c6, // hook
        0xfe62 => 0x31b, // horn
        0xfe63 => 0x338, // stroke
        0xfe64 => 0x313, // abovecomma
        0xfe65 => 0x314, // abovereversedcomma
        0xfe66 => 0x2f5, // doublegrave
        0xfe67 => 0x2da, // belowring
        0xfe68 => 0x333, // belowmacron
        0xfe69 => 0x322, // belowcircumflex
        0xfe6a => 0x32e, // belowtilde
        0xfe6b => 0x32d, // belowbreve
        0xfe6c => 0x325, // belowdiaeresis
        0xfe6d => 0x31c, // invertedbreve
        0xfe6e => 0x327, // belowcomma
        0xfe6f => 0xa4, // currency
        else => null,
    };
}

// Relevant keysyms (xkbcommon-keysyms values, stable ABI).
const K = struct {
    const Return: u32 = 0xff0d;
    const KP_Enter: u32 = 0xff8d;
    const Space: u32 = 0x20;
    const Tab: u32 = 0xff09;
    const Escape: u32 = 0xff1b;
    const BackSpace: u32 = 0xff08;
    const Delete: u32 = 0xffff;
    const KP_Delete: u32 = 0xff9f;
    const Home: u32 = 0xff50;
    const KP_Home: u32 = 0xff95;
    const Left: u32 = 0xff51;
    const KP_Left: u32 = 0xff96;
    const Up: u32 = 0xff52;
    const KP_Up: u32 = 0xff97;
    const Right: u32 = 0xff53;
    const KP_Right: u32 = 0xff98;
    const Down: u32 = 0xff54;
    const KP_Down: u32 = 0xff99;
    const Page_Up: u32 = 0xff55;
    const KP_Page_Up: u32 = 0xff9a;
    const Page_Down: u32 = 0xff56;
    const KP_Page_Down: u32 = 0xff9b;
    const End: u32 = 0xff57;
    const KP_End: u32 = 0xff9c;
    const Insert: u32 = 0xff63;
    const KP_Insert: u32 = 0xff9e;
    const ISO_Left_Tab: u32 = 0xfe20;
    const F1: u32 = 0xffbe;
    const Control_L: u32 = 0xffe3;
    const Control_R: u32 = 0xffe4;
    const F12: u32 = 0xffc9;
};

pub const AppError = error{
    NoDisplay,
    NoCompositor,
    NoShm,
    NoWmBase,
    NoSeat,
    NotConfigured,
    ShmFailed,
    PtyFailed,
    FontFailed,
};

/// Foot-style PTY output render coalescer: wait up to `lower_ns` (0.5ms) of
/// quiet after PTY data before presenting so multi-write updates (e.g. `less`
/// echoing/clearing multi-byte key sequences or clear-then-redraw bursts)
/// coalesce into one frame, bounded by `upper_ns` (~8.3ms) when streaming.
const DelayedRender = struct {
    const lower_ns: i64 = 500_000;
    const upper_ns: i64 = 16_666_666 / 2;

    delayed: bool = false,
    upper_deadline_ns: i64 = 0,

    fn onPtyData(self: *DelayedRender, now_ns: i64) ?i64 {
        if (!self.delayed) {
            self.delayed = true;
            self.upper_deadline_ns = now_ns + upper_ns;
        }
        const rem = self.upper_deadline_ns - now_ns;
        if (rem <= 0) {
            self.delayed = false;
            self.upper_deadline_ns = 0;
            return null;
        }
        return @min(lower_ns, rem);
    }

    fn onTimer(self: *DelayedRender) void {
        self.delayed = false;
        self.upper_deadline_ns = 0;
    }

    fn onPresent(self: *DelayedRender) void {
        self.delayed = false;
        self.upper_deadline_ns = 0;
    }
};

const OutputEntry = struct {
    name: u32 = 0,
    proxy: ?*P.Output = null,
    version: u32 = 1,
    scale: i32 = 1,
    on_surface: bool = false,
    enter_seq: u64 = 0,
};

/// Scale tracker mirroring Foot's precedence:
/// wp_fractional_scale_v1 -> wl_surface.preferred_buffer_scale -> most recently
/// entered wl_output -> remembered scale / first output -> 1.0.
const ScaleState = struct {
    compositor_v: u32 = 1,
    has_fractional_proto: bool = false,
    fractional_120: u32 = 0,
    preferred_buffer_scale: i32 = 0,
    last_scale_120: u32 = 120,
    next_enter_seq: u64 = 1,
    outputs: [16]OutputEntry = @splat(.{}),

    fn usingFractional(self: *const ScaleState) bool {
        return self.has_fractional_proto and self.fractional_120 > 0;
    }

    fn effectiveScale120(self: *const ScaleState) u32 {
        if (self.usingFractional()) {
            return @max(@as(u32, 30), self.fractional_120);
        }
        if (self.preferred_buffer_scale > 0) {
            return @as(u32, @intCast(self.preferred_buffer_scale)) * 120;
        }
        var best_seq: u64 = 0;
        var best_scale: i32 = 0;
        for (self.outputs) |o| {
            if (o.name != 0 and o.on_surface and o.enter_seq >= best_seq) {
                best_seq = o.enter_seq;
                best_scale = o.scale;
            }
        }
        if (best_scale > 0) {
            return @as(u32, @intCast(best_scale)) * 120;
        }
        if (self.last_scale_120 != 120) return self.last_scale_120;
        for (self.outputs) |o| {
            if (o.name != 0 and o.scale > 0) {
                return @as(u32, @intCast(o.scale)) * 120;
            }
        }
        return 120;
    }

    fn addOutput(self: *ScaleState, name: u32, proxy: *P.Output, version: u32) bool {
        for (&self.outputs) |*o| {
            if (o.name == 0) {
                o.* = .{ .name = name, .proxy = proxy, .version = version };
                return true;
            }
        }
        return false;
    }

    fn removeOutput(self: *ScaleState, name: u32) ?OutputEntry {
        for (&self.outputs) |*o| {
            if (o.name == name) {
                const copy = o.*;
                o.* = .{};
                return copy;
            }
        }
        return null;
    }

    fn setOutputScale(self: *ScaleState, proxy: ?*P.Output, factor: i32) void {
        const p = proxy orelse return;
        for (&self.outputs) |*o| {
            if (o.proxy == p) {
                o.scale = @max(@as(i32, 1), factor);
                return;
            }
        }
    }

    fn setSurfacePresence(self: *ScaleState, proxy: ?*P.Output, entered: bool) bool {
        const p = proxy orelse return false;
        for (&self.outputs) |*o| {
            if (o.proxy == p) {
                o.on_surface = entered;
                if (entered) {
                    o.enter_seq = self.next_enter_seq;
                    self.next_enter_seq +%= 1;
                }
                return true;
            }
        }
        return false;
    }
};

fn scalePxVal(logical: i32, scale_120: u32) i32 {
    if (logical <= 0) return 0;
    return @intCast(@max(@as(i64, 1), @divFloor(@as(i64, logical) * @as(i64, scale_120) + 60, 120)));
}

fn unscalePxCeilVal(phys: i32, scale_120: u32) i32 {
    if (phys <= 0) return 0;
    const s: i64 = @max(@as(i64, 1), @as(i64, scale_120));
    return @intCast(@max(@as(i64, 1), @divFloor(@as(i64, phys) * 120 + s - 1, s)));
}

fn unscalePxVal(phys: i32, scale_120: u32) i32 {
    if (phys <= 0) return 0;
    const s: i64 = @max(@as(i64, 1), @as(i64, scale_120));
    return @intCast(@divFloor(@as(i64, phys) * 120 + @divFloor(s, 2), s));
}

fn fixedToPxVal(fixed24_8: i32, scale_120: u32) i32 {
    return @intCast(@divFloor(@as(i64, fixed24_8) * @as(i64, scale_120), 256 * 120));
}

pub fn App(comptime cfg: config_mod.Config) type {
    const FindVis = surface_mod.FindVis;
    const Surface = surface_mod.Surface(cfg);
    const CsdHover = enum { none, close, maximize, minimize };
    const CsdIcon = enum { close, maximize, restore, minimize };
    const CloseConfirm = union(enum) { tab: usize, window };
    return struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        /// Active tab's context. The contexts themselves live in `tabs`
        /// surfaces (stable heap addresses); this pointer re-targets on
        /// every tab switch so existing `self.ctx.*` sites stay unchanged.
        ctx: *context_mod.Context(cfg),
        tabs: tabs_mod.Tabs(Surface) = .{},
        /// Tab bar hover state (damage-signature inputs).
        tab_hover: ?usize = null,
        tab_close_hover: ?usize = null,
        tab_plus_hover: bool = false,
        /// Pending close confirmation (running command guard).
        close_confirm: ?CloseConfirm = null,
        close_confirm_hover: enum(u2) { none, cancel, close } = .none,

        ft_face: ft_mod.Face,
        atlas: atlas_mod.Atlas,
        /// Twin RGBA store for color emoji (empty unless cfg.emoji).
        color_atlas: atlas_mod.ColorAtlas = .{},
        glyphs: std.AutoHashMap(u32, atlas_mod.Baked),
        gamma_cache: gamma_mod.Cache = .{},
        /// alpha-blending = linear: route glyph blits through gamma_cache.
        linear_blending: bool = cfg.linear_blending,
        cell_w: i32,
        cell_h: i32,
        ascent: i32,
        font_size_pt: f32 = cfg.font_default_size,

        runtime_cfg: config_loader.RuntimeConfig = .{},
        pad_x: u32 = cfg.pad_x,
        pad_y: u32 = cfg.pad_y,
        alt_pad_x: u32 = cfg.alt_pad_x,
        alt_pad_y: u32 = cfg.alt_pad_y,
        bg_opacity: u8 = cfg.bg_opacity,
        selection_bg: u32 = cfg.selection_bg,
        selection_fg: u32 = cfg.selection_fg,
        link_color: u32 = cfg.link_color,
        cursor_style: config_mod.CursorStyle = cfg.cursor_style,
        cursor_blink: bool = cfg.cursor_blink,
        cursor_thick_px: f32 = cfg.cursor_thick_px,
        selection_single_cell: bool = cfg.selection_single_cell,
        click_to_move: bool = cfg.click_to_move,

        display: ?*c.wl_display = null,
        registry: ?*WlRegistry = null,
        compositor: ?*P.Compositor = null,
        shm: ?*P.Shm = null,
        wm_base: ?*P.WmBase = null,
        surface: ?*P.Surface = null,
        xdg_surface: ?*P.XdgSurface = null,
        toplevel: ?*P.XdgToplevel = null,
        seat: ?*P.Seat = null,
        keyboard: ?*P.Keyboard = null,
        pointer: ?*P.Pointer = null,
        /// Seat capability bits (1=pointer, 2=keyboard, 4=touch). The pointer
        /// is only bound when the compositor advertises it.
        seat_caps: u32 = 0,
        /// Serial of the latest button/key event; clipboard set_selection
        /// requires a serial from user input.
        last_serial: u32 = 0,
        /// Mouse-drag text selection (screen coords). Active only while the
        /// app itself isn't tracking the mouse (mouse_mode == .off).
        sel: selection_mod.Selection = .{},
        sel_drag: bool = false,
        /// Plain press on the shell input line, held until release: a
        /// still press moves the editing cursor, a drag converts to a
        /// text selection anchored at the press cell.
        clickmove_pending: bool = false,
        clickmove_col: u16 = 0,
        clickmove_row: u16 = 0,
        /// In-terminal find (Ctrl+Shift+F bottom bar). Query edits rebuild
        /// matches; the viewport jumps per current match; Esc restores scroll.
        find_active: bool = false,
        find_query: [256]u8 = undefined,
        find_qlen: usize = 0,
        find_matches: std.ArrayList(search_mod.Match) = .empty,
        find_idx: usize = 0,
        find_saved_off: usize = 0,
        find_vis: [64]FindVis = @splat(.{ .m = .{ .row = 0, .col = 0, .erow = 0, .ecol = 0 }, .idx = 0 }),
        find_vis_n: usize = 0,
        /// Keyboard copy mode (Ctrl+Shift+Space): absolute-row copy cursor
        /// over scrollback + grid, v selects, y/Enter yanks via selection.
        copy_active: bool = false,
        copy_arow: usize = 0,
        copy_acol: u16 = 0,
        copy_anchor_arow: usize = 0,
        copy_anchor_acol: u16 = 0,
        copy_selecting: bool = false,
        /// Dirty-row render bookkeeping: last painted overlay bits (any
        /// change forces a full repaint — overlays paint without cell
        /// writes) and last painted cursor rect (motion without writes
        /// would ghost: glide, blink, CUP over clean cells). When it moves,
        /// only the rows it left and entered repaint, never the window;
        /// a hidden cursor repaints nothing.
        last_overlay: u32 = 0,
        last_cur_rect: ?CurRect = null,
        /// CSD header inputs as last painted: the header repaints only on
        /// full frames or when these change (title, hover, maximize, W).
        csd_sig: u64 = 0,
        /// Runtime badge knobs (file config overrides comptime defaults).
        find_numbers: bool = cfg.find_match_numbers,
        find_num_scale: u8 = cfg.find_number_scale,
        /// Flow animation knobs (file config overrides comptime defaults).
        glide: bool = cfg.cursor_glide,
        glide_ms: u16 = cfg.cursor_glide_ms,
        cursor_overshoot: f32 = cfg.cursor_overshoot,
        trail_ms: u16 = cfg.cursor_trail_ms,
        smooth_scroll: bool = cfg.smooth_scroll,
        smooth_scroll_ms: u16 = cfg.smooth_scroll_ms,
        /// Selection-drag edge autoscroll (selection-autoscroll, default on).
        selection_autoscroll: bool = cfg.selection_autoscroll,
        /// Scrollback rows per wheel notch (runtime scroll-step orelse
        /// comptime default; touchpads scale proportionally off it).
        wheel_step: u32 = cfg.scroll_step,
        /// Directory click gestures (runtime dir-cd-mod/dir-open-mod
        /// orelse comptime defaults). Empty set disables the gesture.
        dir_cd_mod: input_kb.Mods = cfg.dir_cd_mod,
        dir_open_mod: input_kb.Mods = cfg.dir_open_mod,
        /// High-res scroll accumulation (120ths remainder) + whether the
        /// compositor speaks value120 (then it owns scrolling, and the
        /// legacy axis path stands down to avoid double steps).
        axis_accum: i32 = 0,
        /// Whole-notch accumulator for app mouse wheel reports. Kept separate
        /// from axis_accum so scroll-step (a scrollback setting) never turns
        /// one physical notch into five app wheel events.
        axis_notch_accum: i32 = 0,
        axis_has_v120: bool = false,
        /// Legacy axis values are held until wl_pointer.frame so a paired
        /// value120 event can replace them instead of emitting a second step.
        /// Compositors without frame events keep the immediate legacy path.
        mouse_axis_pending: i32 = 0,
        pointer_has_frame: bool = false,
        flow: flow_mod.Flow = .{},
        last_click_time: u32 = 0,
        last_click_col: u16 = 0,
        last_click_row: u16 = 0,
        click_count: u8 = 0,
        /// Buttons currently held (bit per evdev button) for app drag-motion.
        mouse_buttons: u8 = 0,
        last_mouse_cell: ?MouseCell = null,
        ptr_inside: bool = false,
        /// Last pointer surface position (wl_fixed 24.8); button events
        /// carry no coordinates, so press handling uses these.
        ptr_sx: i32 = 0,
        ptr_sy: i32 = 0,
        /// Wayland clipboard (copy + paste).
        ddm: ?*P.DataDeviceManager = null,
        data_device: ?*P.DataDevice = null,
        cur_source: ?*P.DataSource = null,
        cur_offer: ?*P.DataOffer = null,
        /// Bytes currently offered to other apps (retained for send events).
        clip_text: ?[]u8 = null,
        /// Best text mime advertised by the current offer.
        offer_mime: [128]u8 = undefined,
        offer_mime_len: usize = 0,
        incoming_offer: ?*P.DataOffer = null,
        incoming_has_uri_list: bool = false,
        incoming_has_text: bool = false,
        incoming_mime: [128]u8 = undefined,
        incoming_mime_len: usize = 0,
        dnd_offer: ?*P.DataOffer = null,
        dnd_serial: u32 = 0,
        dnd_has_uri_list: bool = false,
        dnd_has_text: bool = false,
        /// Wayland primary selection (auto-copy on select, middle-click paste).
        pdm: ?*P.PrimarySelectionDeviceManager = null,
        primary_device: ?*P.PrimarySelectionDevice = null,
        cur_primary_source: ?*P.PrimarySelectionSource = null,
        cur_primary_offer: ?*P.PrimarySelectionOffer = null,
        incoming_primary_offer: ?*P.PrimarySelectionOffer = null,
        primary_text: ?[]u8 = null,
        primary_offer_mime: [128]u8 = undefined,
        primary_offer_mime_len: usize = 0,
        incoming_primary_mime: [128]u8 = undefined,
        incoming_primary_mime_len: usize = 0,
        /// Ctrl+hover hyperlink state (screen coords, span, owned URI).
        hover_col: u16 = 0,
        hover_row: u16 = 0,
        hover_c0: u16 = 0,
        hover_c1: u16 = 0,
        hover_active: bool = false,
        hover_uri: ?[]u8 = null,
        /// True when the hover span is a file path (no URI string).
        hover_is_file: bool = false,
        proc_cwd_buf: [4096]u8 = undefined,
        /// Server-side cursor shapes (wp_cursor_shape_manager_v1).
        cursor_shape_mgr: ?*P.CursorShapeManager = null,
        cursor_shape_dev: ?*P.CursorShapeDevice = null,
        /// Last pointer enter/button serial (for set_shape).
        ptr_serial: u32 = 0,
        /// Current server cursor shape (0 = unset / needs refresh; see P.cursor_shape.SHAPE_*).
        cursor_shape: u32 = 0,
        /// IME (text-input-v3, fcitx5/ibus): manager + input objects,
        /// composition state, last-sent cursor rect (resend on change).
        /// Logic is gated on cfg.ime; the state itself is a fixed 20KB.
        name_ti_manager: u32 = 0,
        ti_manager: ?*anyopaque = null,
        ti: ?*anyopaque = null,
        til: TextInputListener = .{
            .enter = null,
            .leave = null,
            .preedit_string = null,
            .commit_string = null,
            .delete_surrounding_text = null,
            .done = null,
        },
        ime: ime_mod.Ime = .{},
        ime_rect_sent: [4]i32 = .{ std.math.minInt(i32), 0, 0, 0 },
        /// Overlay scrollbar: drag capture, last activity (fade clock),
        /// latched target visibility, displayed opacity, last fade step.
        sb_dragging: bool = false,
        sb_active_ms: i64 = 0,
        sb_show: bool = false,
        sb_alpha: u8 = 0,
        sb_last_ms: i64 = 0,
        /// Pointer over the scrollbar strip (grab cursor while shown).
        sb_hover: bool = false,
        /// Baked keycap ligatures by base (0-9, '#' = 10, '*' = 11).
        /// Null = not yet attempted; a blank (w == 0) entry = tried and
        /// missing, so frames never re-bake a miss (fallback owns it).
        keycap_baked: [12]?atlas_mod.Baked = @splat(null),
        /// Debug knobs, read from the environment ONCE at open (never in
        /// the PTY/render hot path: getenv scans environ per call).
        trace_on: bool = false,
        profile_on: bool = false,

        xkb_ctx: ?*XkbContext = null,
        xkb_map: ?*XkbKeymap = null,
        xkb_state: ?*XkbState = null,
        xkb_compose_table: ?*XkbComposeTable = null,
        xkb_compose: ?*XkbComposeState = null,
        /// Literal bytes of a pending dead key, flushed if composition fails.
        pending_dead: [4]u8 = undefined,
        pending_dead_len: u8 = 0,

        pool_fd: i32 = -1,
        pool_size: usize = 0,
        pool_pixels: []u32 = &.{},
        pool: ?*P.ShmPool = null,
        buffer: ?*P.Buffer = null,
        last_placements_len: usize = 0,
        frame_cb: ?*P.Callback = null,

        /// Listener layouts MUST live in App: libwayland stores the pointer
        /// and dispatches through it long after open() returns. Stack
        /// locals (the usual C pattern) dangle and crash on first event.
        rl: AppRegistryListener = undefined,
        wbl: WmBaseListener = undefined,
        xsl: XdgSurfaceListener = undefined,
        tll: ToplevelListener = undefined,
        surl: SurfaceListener = undefined,
        ol: OutputListener = undefined,
        fscl: FractionalScaleListener = undefined,
        fbl: FrameListener = undefined,
        kbl: KeyboardListener = undefined,
        sll: SeatListener = undefined,
        pbl: PointerListener = undefined,
        ddl: DataDeviceListener = undefined,
        dsl: DataSourceListener = undefined,
        dol: DataOfferListener = undefined,
        pdl: PrimaryDeviceListener = undefined,
        pol: PrimaryOfferListener = undefined,
        psl: PrimarySourceListener = undefined,
        tdl: ToplevelDecorationListener = undefined,
        deco_manager: ?*anyopaque = null,
        toplevel_deco: ?*anyopaque = null,
        deco_pref: config_mod.DecorationMode = .auto,
        csd_mode: bool = false,
        is_maximized: bool = false,
        is_fullscreen: bool = false,
        csd_hover: CsdHover = .none,
        last_title_click_time: u32 = 0,

        width: i32 = 0,
        height: i32 = 0,
        logical_w: i32 = 0,
        logical_h: i32 = 0,
        scale_120: u32 = 120,
        scale_state: ScaleState = .{},
        viewporter: ?*P.Viewporter = null,
        fractional_scale_mgr: ?*P.FractionalScaleManager = null,
        fractional_scale: ?*P.FractionalScale = null,
        main_scaler: P.SurfaceScaler = .{},
        name_viewporter: u32 = 0,
        name_fractional_scale: u32 = 0,
        configured: bool = false,
        /// Latest xdg_surface.configure serial awaiting an atomic commit
        /// with a buffer matching the configured geometry (xdg-shell spec).
        pending_configure_serial: ?u32 = null,
        running: bool = true,
        needs_render: bool = true,
        frame_pending: bool = false,
        sync_frame_deadline_ms: i64 = 0,
        pending_resize: ?struct { w: i32, h: i32 } = null,
        resize_settle_ms: i64 = 0,
        is_resizing: bool = false,
        last_activity_ms: i64 = 0,
        idle_trimmed: bool = false,

        /// Active-tab indium hover (parked per tab via UiState). PTY fds,
        /// pids and output queues live on the surfaces themselves.
        indium_hover_id: ?u16 = null,
        indium_gpu_off: bool = false,
        indium_egl_inproc: bool = false,
        atlas_dirty: bool = true,
        color_atlas_dirty: bool = true,
        atlas_gen: u64 = 0,
        menu: menu_mod.Menu = .{},
        name_subcompositor: u32 = 0,
        subcompositor: ?*P.Subcompositor = null,
        name_dmabuf: u32 = 0,
        want_dmabuf_v: u32 = 0,
        dmabuf_sub: wl_dmabuf_mod.SubsurfaceDmabuf = .{},
        egl_sub: wl_egl_mod.SubsurfaceGl = .{},
        /// Directory inherited from the last active zinc window or set via --cwd.
        startup_cwd: ?[]const u8 = null,
        /// `zinc command [ARGS...]`: argv for the first tab.
        command: []const [:0]const u8 = &.{},
        /// `-H/--hold`: keep the window after the last child exits.
        hold: bool = false,
        /// `-t/--term`: TERM value for spawned children.
        term: ?[]const u8 = null,
        /// `-T/--title`: initial window title.
        title: ?[]const u8 = null,
        /// `-a/--app-id`: Wayland application ID.
        app_id: ?[]const u8 = null,
        /// `-m`/`-F`: startup window state.
        window_mode: cli_mod.WindowMode = .auto,
        /// `-w/--window-size-pixels`: initial size in pixels.
        window_size_pixels: ?cli_mod.PixelSize = null,
        /// `-W/--window-size-chars`: initial size in character cells.
        window_size_chars: ?cli_mod.PixelSize = null,
        shared_cwd: [4096:0]u8 = undefined,
        repeat_rate: i32 = 0,
        repeat_delay: i32 = 0,
        /// Key-repeat timerfd + the pressed key being repeated.
        repeat_fd: i32 = -1,
        /// Coalescing timerfd for delayed PTY renders (foot lower/upper parity).
        render_delay_fd: i32 = -1,
        delayed_render: DelayedRender = .{},
        /// inotify fd watching the config directory for live reload.
        config_fd: i32 = -1,
        repeat_sym: u32 = 0,
        repeat_keycode: u32 = 0,
        repeat_armed: bool = false,

        want_compositor_v: u32 = 0,
        want_shm_v: u32 = 0,
        want_wm_base_v: u32 = 0,
        want_seat_v: u32 = 0,
        want_ddm_v: u32 = 0,
        name_compositor: u32 = 0,
        name_shm: u32 = 0,
        name_wm_base: u32 = 0,
        name_seat: u32 = 0,
        name_ddm: u32 = 0,
        name_pdm: u32 = 0,
        want_pdm_v: u32 = 1,
        name_cursor_shape: u32 = 0,
        name_decoration: u32 = 0,
        want_decoration_v: u32 = 1,

        const Self = @This();

        fn scaleFactor(self: *const Self) f32 {
            return @as(f32, @floatFromInt(self.scale_120)) / 120.0;
        }

        fn intScale(self: *const Self) i32 {
            return @intCast(@max(@as(u32, 1), (self.scale_120 + 60) / 120));
        }

        fn scalePx(self: *const Self, logical: i32) i32 {
            return scalePxVal(logical, self.scale_120);
        }

        fn unscalePx(self: *const Self, phys: i32) i32 {
            return unscalePxVal(phys, self.scale_120);
        }

        fn unscalePxCeil(self: *const Self, phys: i32) i32 {
            return unscalePxCeilVal(phys, self.scale_120);
        }

        fn ptrPxX(self: *const Self, sx: i32) i32 {
            return fixedToPxVal(sx, self.scale_120);
        }

        fn ptrPxY(self: *const Self, sy: i32) i32 {
            return fixedToPxVal(sy, self.scale_120);
        }

        fn scaledFontPx(self: *const Self, pt: f32) u16 {
            return @intFromFloat(@max(4.0, @min(512.0, @round(pt * cfg.font_dpi / 72.0 * self.scaleFactor()))));
        }

        fn csdBtnW(self: *const Self) i32 {
            return self.scalePx(36);
        }

        fn headerHeight(self: *const Self) u32 {
            if (!self.csd_mode or self.is_fullscreen) return 0;
            return @intCast(@max(self.scalePx(30), self.cell_h + self.scalePx(8)));
        }

        fn currentPadX(self: *const Self) u32 {
            const raw: i32 = @intCast(if (self.activeSurface().usesAltPadding()) self.alt_pad_x else self.pad_x);
            return @intCast(self.scalePx(raw));
        }

        fn currentPadY(self: *const Self) u32 {
            const raw: i32 = @intCast(if (self.activeSurface().usesAltPadding()) self.alt_pad_y else self.pad_y);
            return @intCast(self.scalePx(raw));
        }

        fn ptyPixels(self: *const Self, cols: u16, rows: u16) struct { w: u16, h: u16 } {
            const w: u32 = @as(u32, cols) * @as(u32, @intCast(@max(1, self.cell_w)));
            const h: u32 = @as(u32, rows) * @as(u32, @intCast(@max(1, self.cell_h)));
            return .{
                .w = @intCast(@min(w, 32767)),
                .h = @intCast(@min(h, 32767)),
            };
        }

        // -- tabs / chrome geometry ------------------------------------------

        fn activeSurface(self: *const Self) *Surface {
            return self.tabs.activeItem().?;
        }

        fn tabBarMode(self: *const Self) config_mod.TabBarMode {
            return self.runtime_cfg.tab_bar orelse .auto;
        }

        /// The tab strip is drawn (merged into the CSD header row, or as a
        /// standalone row). Hidden in fullscreen and when only one tab
        /// exists under `auto` — Adwaita/Ghostty behavior.
        fn tabBarVisible(self: *const Self) bool {
            if (!cfg.tabs or self.is_fullscreen) return false;
            return switch (self.tabBarMode()) {
                .always => true,
                .never => false,
                .auto => self.tabs.count() >= 2,
            };
        }

        /// Extra row height the tab strip adds below the CSD header. Zero
        /// when merged into the header (csd_mode) or hidden.
        fn tabStripHeight(self: *const Self) u32 {
            if (!self.tabBarVisible() or self.csd_mode) return 0;
            return @intCast(@max(self.scalePx(34), self.cell_h + self.scalePx(14)));
        }

        /// Total top chrome: CSD header + standalone tab strip. All
        /// terminal-area geometry derives from this.
        fn chromeHeight(self: *const Self) u32 {
            return self.headerHeight() + self.tabStripHeight();
        }

        fn tabLayout(self: *const Self) ?tabbar_mod.Layout {
            if (!self.tabBarVisible()) return null;
            const n = self.tabs.count();
            const m = self.scalePx(tabbar_mod.MARGIN);
            if (self.csd_mode) {
                const hh = self.headerHeight();
                if (hh == 0) return null;
                const btn_area = self.csdBtnW() * 3;
                return tabbar_mod.layoutScaled(m, 0, self.width - btn_area - 2 * m, @intCast(hh), n, self.scale_120);
            }
            const sh = self.tabStripHeight();
            if (sh == 0) return null;
            return tabbar_mod.layoutScaled(m, 0, self.width - 2 * m, @intCast(sh), n, self.scale_120);
        }

        /// Cell grid dimensions for a tab given its own alt-screen padding.
        fn gridDimsFor(self: *const Self, s: *const Surface) struct { cols: u16, rows: u16 } {
            const raw_px: i32 = @intCast(if (s.usesAltPadding()) self.alt_pad_x else self.pad_x);
            const raw_py: i32 = @intCast(if (s.usesAltPadding()) self.alt_pad_y else self.pad_y);
            const pad_x: i32 = self.scalePx(raw_px);
            const pad_y: i32 = self.scalePx(raw_py);
            const hh: i32 = @intCast(self.chromeHeight());
            const cols: u16 = @intCast(@max(15, @divFloor(self.width - 2 * pad_x, self.cell_w)));
            const rows: u16 = @intCast(@max(3, @divFloor(self.height - 2 * pad_y - hh, self.cell_h)));
            return .{ .cols = cols, .rows = rows };
        }

        // Allow for a 100 ms resize debounce plus time to repaint the viewport.
        const alt_padding_delay_ms = 250;

        /// How long an app that just opened the alternate screen keeps the
        /// shell's grid size before its padding (and so its size) changes.
        const alt_startup_delay_ms = 150;

        /// ncurses installs its SIGWINCH handler without SA_RESTART, so a
        /// resize right after smcup fails the reads an app does while starting
        /// (shellbeats: `popen("which mpv")` -> EINTR -> "mpv not found").
        fn holdPaddingForStartup(self: *const Self, s: *Surface, now_ms: i64) void {
            if (!s.ctx.alt_active) return;
            if (self.pad_x == self.alt_pad_x and self.pad_y == self.alt_pad_y) return;
            s.normal_padding_until_ms = @max(s.normal_padding_until_ms, now_ms + alt_startup_delay_ms);
        }

        fn resizeTab(self: *Self, s: *Surface, now_ms: i64) void {
            if (now_ms >= s.normal_padding_until_ms) s.normal_padding_until_ms = 0;
            const d = self.gridDimsFor(s);
            if (d.cols == s.ctx.grid.cols and d.rows == s.ctx.grid.rows) return;
            s.ctx.resize(d.cols, d.rows);
            if (s.pty_fd >= 0) {
                // Inline TUIs can borrow the alternate screen until a resize
                // settles. Changing padding on that switch sends SIGWINCH
                // again, restarting the same redraw on every return.
                if (!s.usesAltPadding() and (self.pad_x != self.alt_pad_x or self.pad_y != self.alt_pad_y)) {
                    s.normal_padding_until_ms = now_ms + alt_padding_delay_ms;
                }
                const px = self.ptyPixels(d.cols, d.rows);
                pty_mod.resizePty(s.pty_fd, d.cols, d.rows, px.w, px.h);
            }
            s.ctx.grid.markAllDirty();
        }

        /// Resize every tab to the shared window (each with its own alt
        /// padding). Background TUIs stay correctly sized (Ghostty parity).
        fn resizeAllTabs(self: *Self) void {
            for (self.tabs.items.items) |s| self.resizeTab(s, context_mod.nowMs());
        }

        /// Swap the window-shared interaction state between the App's live
        /// fields and a surface's parking slot (see surface.zig).
        fn swapUi(self: *Self, s: *Surface) void {
            inline for (surface_mod.ui_fields) |name| {
                std.mem.swap(@TypeOf(@field(self, name)), &@field(self, name), &@field(s.ui, name));
            }
        }

        /// Drop the active tab's live interaction state (used when the
        /// active tab is closed — its state dies with it, not parked).
        fn discardActiveUi(self: *Self) void {
            if (self.hover_uri) |u| self.gpa.free(u);
            self.hover_uri = null;
            self.find_matches.deinit(self.gpa);
            const d = surface_mod.UiState{};
            inline for (surface_mod.ui_fields) |name| {
                @field(self, name) = @field(d, name);
            }
        }

        // -- lifecycle ------------------------------------------------------

        pub fn open(gpa: std.mem.Allocator, io: std.Io, opts: *const cli_mod.Options) (AppError || std.mem.Allocator.Error)!*Self {
            comptime cfg.validate();
            P.linkAll();

            // Heap-owned: listener/function/data addresses registered below
            // must stay valid for the App's whole life. A by-value return
            // would move the struct and strand every registration.
            const self = try gpa.create(Self);

            var runtime_cfg = config_loader.loadOrCreate(gpa);
            errdefer runtime_cfg.deinit(gpa);

            const font_size_pt = runtime_cfg.font_size orelse cfg.font_default_size;
            const font_path = runtime_cfg.font_family orelse cfg.font_path;
            const px: u16 = @intFromFloat(@max(4.0, @min(256.0, @round(font_size_pt * cfg.font_dpi / 72.0))));

            // Font first: cell metrics size the default window.
            // Manual unwind until self exists (then errdefer self.deinit()).
            // The first tab's surface owns the context for the app's life.
            const first_surf = try Surface.init(gpa);
            first_surf.ctx.onCwdChange(cwdChanged, null);
            if (runtime_cfg.bg) |color| first_surf.ctx.setBaseBg(color);
            if (runtime_cfg.fg) |color| first_surf.ctx.setBaseFg(color);
            if (runtime_cfg.cursor_color) |color| first_surf.ctx.setBaseCursor(color);
            if (runtime_cfg.cursor_text_color) |color| first_surf.ctx.setBaseCursorText(color);
            for (runtime_cfg.palette, 0..) |entry, i| {
                if (entry) |color| first_surf.ctx.setBasePalette(@intCast(i), color);
            }

            var ft_face = ft_mod.Face.init(gpa, io, px, font_path, cfg.nerd_font_path, cfg.cjk_font_path) catch {
                first_surf.deinit(gpa);
                return error.FontFailed;
            };
            const atlas = atlas_mod.Atlas.init(gpa, cfg.font_atlas_size) catch {
                ft_face.deinit();
                first_surf.deinit(gpa);
                return error.FontFailed;
            };
            // Color emoji twin: allocated only when enabled; empty means
            // the bake color path stays shut (minimal builds pay nothing).
            var color_atlas = atlas_mod.ColorAtlas{};
            if (cfg.emoji) {
                color_atlas = atlas_mod.ColorAtlas.init(gpa) catch atlas_mod.ColorAtlas{};
            }
            ft_face.emoji_enabled = cfg.emoji;
            ft_face.subpixel = wantSubpixel(&runtime_cfg);
            ft_face.nerd_symbols = runtime_cfg.font_nerd_symbols orelse cfg.font_nerd_symbols;
            // ascii_only runes can't store CJK (setRune maps to '?'):
            // skip the ~16MB face entirely on that profile.
            ft_face.cjk_enabled = !cfg.ascii_only;

            self.* = Self{
                .gpa = gpa,
                .io = io,
                .command = opts.command,
                .hold = opts.hold,
                .term = opts.term,
                .title = opts.title,
                .app_id = opts.app_id,
                .window_mode = opts.window_mode,
                .window_size_pixels = opts.window_size_pixels,
                .window_size_chars = opts.window_size_chars,
                .ctx = &first_surf.ctx,
                .ft_face = ft_face,
                .atlas = atlas,
                .color_atlas = color_atlas,
                .trace_on = std.c.getenv("ZINC_TRACE") != null,
                .profile_on = std.c.getenv("ZINC_PROFILE") != null,
                .indium_gpu_off = std.c.getenv("ZINC_INDIUM_CPU") != null,
                .indium_egl_inproc = std.c.getenv("ZINC_INDIUM_EGL") != null,
                .glyphs = std.AutoHashMap(u32, atlas_mod.Baked).init(gpa),
                .cell_w = ft_face.cell_w,
                .cell_h = ft_face.cell_h,
                .ascent = ft_face.ascent,
                .font_size_pt = font_size_pt,
                .runtime_cfg = runtime_cfg,
                .pad_x = runtime_cfg.pad_x orelse cfg.pad_x,
                .pad_y = runtime_cfg.pad_y orelse cfg.pad_y,
                .alt_pad_x = runtime_cfg.alt_pad_x orelse cfg.alt_pad_x,
                .alt_pad_y = runtime_cfg.alt_pad_y orelse cfg.alt_pad_y,
                .bg_opacity = runtime_cfg.bg_opacity orelse cfg.bg_opacity,
                .linear_blending = runtime_cfg.linear_blending orelse cfg.linear_blending,
                .selection_bg = runtime_cfg.selection_bg orelse cfg.selection_bg,
                .selection_fg = runtime_cfg.selection_fg orelse cfg.selection_fg,
                .link_color = runtime_cfg.link_color orelse cfg.link_color,
                .cursor_style = runtime_cfg.cursor_style orelse cfg.cursor_style,
                .cursor_blink = runtime_cfg.cursor_blink orelse cfg.cursor_blink,
                .cursor_thick_px = runtime_cfg.cursor_thick_px orelse cfg.cursor_thick_px,
                .selection_single_cell = runtime_cfg.selection_single_cell orelse cfg.selection_single_cell,
                .click_to_move = runtime_cfg.click_to_move orelse cfg.click_to_move,
                .find_numbers = runtime_cfg.find_match_numbers orelse cfg.find_match_numbers,
                .find_num_scale = runtime_cfg.find_number_scale orelse cfg.find_number_scale,
                .glide = runtime_cfg.cursor_glide orelse cfg.cursor_glide,
                .glide_ms = runtime_cfg.cursor_glide_ms orelse cfg.cursor_glide_ms,
                .cursor_overshoot = runtime_cfg.cursor_overshoot orelse cfg.cursor_overshoot,
                .trail_ms = runtime_cfg.cursor_trail_ms orelse cfg.cursor_trail_ms,
                .smooth_scroll = runtime_cfg.smooth_scroll orelse cfg.smooth_scroll,
                .smooth_scroll_ms = runtime_cfg.smooth_scroll_ms orelse cfg.smooth_scroll_ms,
                .selection_autoscroll = runtime_cfg.selection_autoscroll orelse cfg.selection_autoscroll,
                .wheel_step = runtime_cfg.scroll_step orelse cfg.scroll_step,
                .dir_cd_mod = runtime_cfg.dir_cd_mod orelse cfg.dir_cd_mod,
                .dir_open_mod = runtime_cfg.dir_open_mod orelse cfg.dir_open_mod,
            };
            self.ctx.blink_enabled = self.cursor_blink;
            self.ctx.base_cursor_style = self.cursor_style;
            var init_cols: u16 = @intCast(@max(15, self.runtime_cfg.window_width orelse (cfg.window_width orelse cfg.cols)));
            var init_rows: u16 = @intCast(@max(3, self.runtime_cfg.window_height orelse (cfg.window_height orelse cfg.rows)));
            if (opts.window_size_chars) |cs| {
                init_cols = @max(15, cs.w);
                init_rows = @max(3, cs.h);
            }
            if (init_cols != self.ctx.grid.cols or init_rows != self.ctx.grid.rows) {
                self.ctx.resize(init_cols, init_rows);
            }
            errdefer {
                self.deinit();
                gpa.destroy(self);
            }
            _ = self.tabs.add(gpa, first_surf) catch {
                first_surf.deinit(gpa);
                return error.OutOfMemory;
            };

            self.display = c.wl_display_connect(null);
            if (self.display == null) return error.NoDisplay;
            // NOTE: no errdefer disconnect here — deinit() owns it.
            // A second disconnect on error paths double-frees in libwayland.

            // Roundtrip 1: collect globals.
            const reg: ?*WlRegistry = @ptrCast(c.wl_proxy_marshal_constructor(
                @ptrCast(self.display),
                P.core.DISPLAY_GET_REGISTRY,
                P.core.registry,
                @as(?*anyopaque, null),
            ));
            self.registry = reg;
            self.ol = OutputListener{
                .geometry = appOnOutputGeometry,
                .mode = appOnOutputMode,
                .done = appOnOutputDone,
                .scale = appOnOutputScale,
            };
            self.rl = AppRegistryListener{ .global = appOnGlobal, .global_remove = appOnGlobalRemove };
            _ = c.wl_proxy_add_listener(@ptrCast(reg), @ptrCast(&self.rl), @ptrCast(self));
            if (c.wl_display_roundtrip(self.display) < 0) return error.NotConfigured;
            if (self.name_compositor == 0) return error.NoCompositor;
            if (self.name_shm == 0) return error.NoShm;
            if (self.name_wm_base == 0) return error.NoWmBase;
            self.scale_state.compositor_v = self.want_compositor_v;

            // Bind wanted globals.
            self.compositor = @ptrCast(c.wl_proxy_marshal_constructor(
                @ptrCast(reg),
                P.core.REGISTRY_BIND,
                P.core.compositor,
                self.name_compositor,
                P.core.compositor.*.name,
                self.want_compositor_v,
                @as(?*anyopaque, null),
            ));
            self.shm = @ptrCast(c.wl_proxy_marshal_constructor(
                @ptrCast(reg),
                P.core.REGISTRY_BIND,
                P.core.shm,
                self.name_shm,
                P.core.shm.*.name,
                self.want_shm_v,
                @as(?*anyopaque, null),
            ));
            const wm_base_iface = &P.wm_base.interface;
            const wm_base: ?*P.WmBase = @ptrCast(c.wl_proxy_marshal_constructor(
                @ptrCast(reg),
                P.core.REGISTRY_BIND,
                wm_base_iface,
                self.name_wm_base,
                wm_base_iface.name,
                self.want_wm_base_v,
                @as(?*anyopaque, null),
            ));
            self.wm_base = wm_base;

            self.wbl = WmBaseListener{ .ping = appOnPing };
            _ = c.wl_proxy_add_listener(@ptrCast(wm_base), @ptrCast(&self.wbl), @ptrCast(self));

            // Server cursors (optional; link shape stays untouched when
            // the compositor doesn't advertise the protocol).
            if (std.c.getenv("ZINC_DEBUG") != null) std.debug.print("[zinc] cursor-shape: name={}\n", .{self.name_cursor_shape});
            if (self.name_cursor_shape != 0) {
                const csm_iface = &P.cursor_shape.manager_interface;
                self.cursor_shape_mgr = @ptrCast(c.wl_proxy_marshal_constructor(
                    @ptrCast(reg),
                    P.core.REGISTRY_BIND,
                    csm_iface,
                    self.name_cursor_shape,
                    csm_iface.name,
                    P.cursor_shape.version,
                    @as(?*anyopaque, null),
                ));
            }

            // Surface + xdg role.
            self.surface = @ptrCast(c.wl_proxy_marshal_constructor(
                @ptrCast(self.compositor),
                P.core.COMPOSITOR_CREATE_SURFACE,
                P.core.surface,
                @as(?*anyopaque, null),
            ));
            self.surl = SurfaceListener{
                .enter = appOnSurfaceEnter,
                .leave = appOnSurfaceLeave,
                .preferred_buffer_scale = appOnSurfacePreferredBufferScale,
                .preferred_buffer_transform = appOnSurfacePreferredBufferTransform,
            };
            _ = c.wl_proxy_add_listener(@ptrCast(self.surface), @ptrCast(&self.surl), @ptrCast(self));

            if (self.name_viewporter != 0 and self.name_fractional_scale != 0) {
                const vp_iface = &P.viewporter.manager_interface;
                self.viewporter = @ptrCast(c.wl_proxy_marshal_constructor(
                    @ptrCast(reg),
                    P.core.REGISTRY_BIND,
                    vp_iface,
                    self.name_viewporter,
                    vp_iface.name,
                    P.viewporter.version,
                    @as(?*anyopaque, null),
                ));
                const fs_iface = &P.fractional_scale.manager_interface;
                self.fractional_scale_mgr = @ptrCast(c.wl_proxy_marshal_constructor(
                    @ptrCast(reg),
                    P.core.REGISTRY_BIND,
                    fs_iface,
                    self.name_fractional_scale,
                    fs_iface.name,
                    P.fractional_scale.version,
                    @as(?*anyopaque, null),
                ));
                if (self.viewporter != null and self.fractional_scale_mgr != null and self.surface != null) {
                    self.main_scaler.attach(self.viewporter, self.surface.?);
                    self.fractional_scale = @ptrCast(c.wl_proxy_marshal_constructor(
                        @ptrCast(self.fractional_scale_mgr),
                        P.fractional_scale.MANAGER_GET_FRACTIONAL_SCALE,
                        &P.fractional_scale.scale_interface,
                        @as(?*anyopaque, null),
                        self.surface.?,
                    ));
                    if (self.fractional_scale) |fs| {
                        self.fscl = FractionalScaleListener{
                            .preferred_scale = appOnFractionalPreferredScale,
                        };
                        _ = c.wl_proxy_add_listener(@ptrCast(fs), @ptrCast(&self.fscl), @ptrCast(self));
                        self.scale_state.has_fractional_proto = (self.main_scaler.viewport != null);
                    }
                }
            }
            const xs_iface = &P.xdg_surface.interface;
            const xs: ?*P.XdgSurface = @ptrCast(c.wl_proxy_marshal_constructor(
                @ptrCast(wm_base),
                P.wm_base.GET_XDG_SURFACE,
                xs_iface,
                @as(?*anyopaque, null),
                self.surface,
            ));
            self.xdg_surface = xs;
            self.xsl = XdgSurfaceListener{ .configure = appOnXdgConfigure };
            _ = c.wl_proxy_add_listener(@ptrCast(xs), @ptrCast(&self.xsl), @ptrCast(self));

            const tl_iface = &P.xdg_toplevel.interface;
            const tl: ?*P.XdgToplevel = @ptrCast(c.wl_proxy_marshal_constructor(
                @ptrCast(xs),
                P.xdg_surface.GET_TOPLEVEL,
                tl_iface,
                @as(?*anyopaque, null),
            ));
            self.toplevel = tl;
            self.tll = ToplevelListener{
                .configure = appOnToplevelConfigure,
                .close = appOnToplevelClose,
                .configure_bounds = appOnToplevelBounds,
                .wm_capabilities = appOnWmCapabilities,
            };
            _ = c.wl_proxy_add_listener(@ptrCast(tl), @ptrCast(&self.tll), @ptrCast(self));

            self.deco_pref = self.runtime_cfg.decorations orelse cfg.decorations;
            if (self.deco_pref == .csd) {
                self.csd_mode = true;
            } else if (self.deco_pref == .none or self.deco_pref == .server) {
                self.csd_mode = false;
            } else { // .auto
                self.csd_mode = (self.name_decoration == 0);
            }

            if (self.name_decoration != 0) {
                const dm_iface = &P.decoration.manager_interface;
                self.deco_manager = @ptrCast(c.wl_proxy_marshal_constructor(
                    @ptrCast(reg),
                    P.core.REGISTRY_BIND,
                    dm_iface,
                    self.name_decoration,
                    dm_iface.name,
                    self.want_decoration_v,
                    @as(?*anyopaque, null),
                ));
                if (self.deco_manager != null and tl != null) {
                    self.toplevel_deco = @ptrCast(c.wl_proxy_marshal_constructor(
                        @ptrCast(self.deco_manager),
                        P.decoration.MANAGER_GET_TOPLEVEL_DECORATION,
                        &P.decoration.toplevel_interface,
                        @as(?*anyopaque, @ptrCast(tl)),
                        @as(?*anyopaque, @ptrCast(tl)),
                        @as(?*anyopaque, null),
                    ));
                    if (self.toplevel_deco) |td| {
                        self.tdl = ToplevelDecorationListener{
                            .configure = appOnToplevelDecorationConfigure,
                        };
                        _ = c.wl_proxy_add_listener(@ptrCast(td), @ptrCast(&self.tdl), @ptrCast(self));
                        const mode: u32 = if (self.deco_pref == .csd or self.deco_pref == .none)
                            P.decoration.MODE_CLIENT_SIDE
                        else
                            P.decoration.MODE_SERVER_SIDE;
                        c.wl_proxy_marshal(@ptrCast(td), P.decoration.TOPLEVEL_DECORATION_SET_MODE, mode);
                    }
                }
            }
            if (cfg.indium and self.name_subcompositor != 0) {
                self.subcompositor = @ptrCast(c.wl_proxy_marshal_constructor(
                    @ptrCast(reg),
                    P.core.REGISTRY_BIND,
                    P.core.subcompositor,
                    self.name_subcompositor,
                    P.core.subcompositor.*.name,
                    @as(u32, 1),
                    @as(?*anyopaque, null),
                ));
            }
            if (cfg.indium and !self.indium_gpu_off and !self.indium_egl_inproc and self.name_dmabuf != 0 and self.want_dmabuf_v >= 3) {
                self.dmabuf_sub.initGlobal(@ptrCast(reg), self.name_dmabuf, self.want_dmabuf_v);
            }

            var title_buf: [257:0]u8 = undefined;
            const title_text = self.title orelse "zinc";
            const title_len = @min(title_text.len, title_buf.len - 1);
            @memcpy(title_buf[0..title_len], title_text[0..title_len]);
            title_buf[title_len] = 0;
            var app_id_buf: [257:0]u8 = undefined;
            const app_id_text = self.app_id orelse "io.github.mvkweb.zinc";
            const app_id_len = @min(app_id_text.len, app_id_buf.len - 1);
            @memcpy(app_id_buf[0..app_id_len], app_id_text[0..app_id_len]);
            app_id_buf[app_id_len] = 0;
            c.wl_proxy_marshal(@ptrCast(tl), P.xdg_toplevel.SET_TITLE, @as([*:0]const u8, @ptrCast(&title_buf)));
            c.wl_proxy_marshal(@ptrCast(tl), P.xdg_toplevel.SET_APP_ID, @as([*:0]const u8, @ptrCast(&app_id_buf)));
            switch (self.window_mode) {
                .auto => {},
                .maximized => c.wl_proxy_marshal(@ptrCast(tl), P.xdg_toplevel.SET_MAXIMIZED),
                .fullscreen => c.wl_proxy_marshal(@ptrCast(tl), P.xdg_toplevel.SET_FULLSCREEN, @as(?*anyopaque, null)),
            }
            self.updateMinSize();
            c.wl_proxy_marshal(@ptrCast(self.surface), P.core.SURFACE_COMMIT);

            // Roundtrip until the compositor sends the first configure.
            var spins: u32 = 0;
            while (!self.configured and spins < 100) : (spins += 1) {
                if (c.wl_display_roundtrip(self.display) < 0) return error.NotConfigured;
            }
            if (!self.configured) return error.NotConfigured;

            // Seat + keyboard (optional: headless compositors may lack one).
            if (self.name_seat != 0) {
                self.seat = @ptrCast(c.wl_proxy_marshal_constructor(
                    @ptrCast(reg),
                    P.core.REGISTRY_BIND,
                    P.core.seat,
                    self.name_seat,
                    P.core.seat.*.name,
                    self.want_seat_v,
                    @as(?*anyopaque, null),
                ));
                self.sll = SeatListener{
                    .capabilities = appOnSeatCaps,
                    .name = appOnSeatName,
                };
                _ = c.wl_proxy_add_listener(@ptrCast(self.seat), @ptrCast(&self.sll), @ptrCast(self));
                self.xkb_ctx = xkb_context_new(0);
                self.initCompose();
            }

            // IME (optional): text-input manager + one input object for
            // the seat. Events arrive on the same dispatch path as keys;
            // preedit renders inline, commits go straight to the PTY.
            if (cfg.ime and self.name_ti_manager != 0 and self.seat != null) {
                const tim_iface = &P.text_input.manager_interface;
                self.ti_manager = @ptrCast(c.wl_proxy_marshal_constructor(
                    @ptrCast(reg),
                    P.core.REGISTRY_BIND,
                    tim_iface,
                    self.name_ti_manager,
                    tim_iface.name,
                    P.text_input.version,
                    @as(?*anyopaque, null),
                ));
                const seat = self.seat.?;
                // NOTE: seat passed twice (see DDM comment above): the
                // 'n' (new_id) marker may or may not consume a vararg
                // slot; duplicating is safe under both behaviors.
                self.ti = @ptrCast(c.wl_proxy_marshal_constructor(
                    @ptrCast(self.ti_manager),
                    P.text_input.MANAGER_GET_TEXT_INPUT,
                    &P.text_input.input_interface,
                    @as(?*anyopaque, @ptrCast(seat)),
                    @as(?*anyopaque, @ptrCast(seat)),
                    @as(?*anyopaque, null),
                ));
                self.til = TextInputListener{
                    .enter = appOnTiEnter,
                    .leave = appOnTiLeave,
                    .preedit_string = appOnTiPreedit,
                    .commit_string = appOnTiCommit,
                    .delete_surrounding_text = appOnTiDelete,
                    .done = appOnTiDone,
                };
                _ = c.wl_proxy_add_listener(@ptrCast(self.ti), @ptrCast(&self.til), @ptrCast(self));
            }

            // Clipboard manager (optional: pastes/copies degrade to no-ops).
            // Seat is unwrapped once so a null seat can never reach the
            // get_data_device call below (libwayland aborts on null objects).
            if (cfg.clipboard and self.name_ddm != 0) {
                const seat = self.seat orelse null;
                if (seat == null) {
                    // No seat (yet): clipboard stays unavailable this run.
                } else {
                    self.ddm = @ptrCast(c.wl_proxy_marshal_constructor(
                        @ptrCast(reg),
                        P.core.REGISTRY_BIND,
                        P.core.data_device_manager,
                        self.name_ddm,
                        P.core.data_device_manager.*.name,
                        self.want_ddm_v,
                        @as(?*anyopaque, null),
                    ));
                    // NOTE: seat is passed twice on purpose. libwayland's
                    // vararg reader may or may not consume a slot for the
                    // 'n' (new_id) marker in "no" signatures; duplicating the
                    // seat is correct under both behaviors (extra trailing
                    // args are never read), while passing it once fails if
                    // 'n' consumes. Observed: single-seat form reliably
                    // reports "null value passed for arg 1" on this system.
                    self.data_device = @ptrCast(c.wl_proxy_marshal_constructor(
                        @ptrCast(self.ddm),
                        P.core.DDM_GET_DATA_DEVICE,
                        P.core.data_device,
                        @as(?*anyopaque, @ptrCast(seat)),
                        @as(?*anyopaque, @ptrCast(seat)),
                        @as(?*anyopaque, null),
                    ));
                    self.ddl = DataDeviceListener{
                        .data_offer = appOnDeviceOffer,
                        .enter = appOnDeviceEnter,
                        .leave = appOnDeviceLeave,
                        .motion = appOnDeviceMotion,
                        .drop = appOnDeviceDrop,
                        .selection = appOnDeviceSelection,
                    };
                    _ = c.wl_proxy_add_listener(@ptrCast(self.data_device), @ptrCast(&self.ddl), @ptrCast(self));
                }
            }

            // Primary selection manager (optional: auto-copy on select / middle-click paste).
            if (cfg.clipboard and self.name_pdm != 0) {
                const seat = self.seat orelse null;
                if (seat != null) {
                    const pdm_iface = &P.primary_selection.manager_interface;
                    self.pdm = @ptrCast(c.wl_proxy_marshal_constructor(
                        @ptrCast(reg),
                        P.core.REGISTRY_BIND,
                        pdm_iface,
                        self.name_pdm,
                        pdm_iface.*.name,
                        self.want_pdm_v,
                        @as(?*anyopaque, null),
                    ));
                    const pdev_iface = &P.primary_selection.device_interface;
                    self.primary_device = @ptrCast(c.wl_proxy_marshal_constructor(
                        @ptrCast(self.pdm),
                        P.primary_selection.MANAGER_GET_DEVICE,
                        pdev_iface,
                        @as(?*anyopaque, @ptrCast(seat)),
                        @as(?*anyopaque, @ptrCast(seat)),
                        @as(?*anyopaque, null),
                    ));
                    self.pdl = PrimaryDeviceListener{
                        .data_offer = appOnPrimaryDeviceOffer,
                        .selection = appOnPrimaryDeviceSelection,
                    };
                    _ = c.wl_proxy_add_listener(@ptrCast(self.primary_device), @ptrCast(&self.pdl), @ptrCast(self));
                }
            }

            self.syncScale();
            if (self.pending_resize) |p| {
                self.pending_resize = null;
                self.handleResize(p.w, p.h);
            }
            if (self.resize_settle_ms > 0) {
                self.settleResize();
            }
            // Default pixel size from font metrics until configure says otherwise.
            if (self.width == 0) {
                if (self.window_size_pixels) |ps| {
                    self.logical_w = @intCast(ps.w);
                    self.logical_h = @intCast(ps.h);
                } else {
                    const pad: i32 = @intCast(self.currentPadX());
                    const hh: i32 = @intCast(self.chromeHeight());
                    const want_w = @as(i32, self.ctx.grid.cols) * self.cell_w + 2 * pad;
                    const want_h = @as(i32, self.ctx.grid.rows) * self.cell_h + 2 * @as(i32, @intCast(self.currentPadY())) + hh;
                    self.logical_w = @max(1, self.unscalePxCeil(want_w));
                    self.logical_h = @max(1, self.unscalePxCeil(want_h));
                }
                self.width = self.scalePx(self.logical_w);
                self.height = self.scalePx(self.logical_h);
            }
            self.updateMinSize();
            try self.recreatePool();

            // Kitty cursor-advance math needs real cell pixels (defaults fit
            // headless tests until this runs).
            self.ctx.cell_w_px = @intCast(@max(1, self.cell_w));
            self.ctx.cell_h_px = @intCast(@max(1, self.cell_h));

            // Spawn the shell (or the explicit command for the first tab).
            if (opts.cwd) |sc| {
                if (session_mod.validPath(sc) and session_mod.isDir(sc)) {
                    const n = @min(sc.len, self.shared_cwd.len - 1);
                    @memcpy(self.shared_cwd[0..n], sc[0..n]);
                    self.shared_cwd[n] = 0;
                    self.startup_cwd = self.shared_cwd[0..n :0];
                }
            } else if (self.runtime_cfg.session_inherit_cwd orelse cfg.session_inherit_cwd) {
                self.startup_cwd = session_mod.read(&self.shared_cwd);
            }

            const term_value = self.term orelse cfg.term_env;
            const term = try gpa.dupeSentinel(u8, term_value, 0);
            defer gpa.free(term);
            const pty_px = self.ptyPixels(self.ctx.grid.cols, self.ctx.grid.rows);
            const shell_override: ?[]const u8 = self.runtime_cfg.shell orelse (if (cfg.shell.len > 0) cfg.shell else null);
            const login_sh = self.runtime_cfg.login_shell orelse cfg.login_shell;
            const child = if (opts.command.len > 0)
                pty_mod.spawnCommand(
                    gpa,
                    self.ctx.grid.cols,
                    self.ctx.grid.rows,
                    pty_px.w,
                    pty_px.h,
                    term,
                    opts.command,
                    self.startup_cwd,
                ) catch return error.PtyFailed
            else
                pty_mod.spawnShell(
                    self.ctx.grid.cols,
                    self.ctx.grid.rows,
                    pty_px.w,
                    pty_px.h,
                    term,
                    shell_override,
                    login_sh,
                    self.startup_cwd,
                ) catch return error.PtyFailed;
            first_surf.pty_pid = child.pid;
            first_surf.pty_fd = child.fd;
            publishCwd(self.startup_cwd orelse self.curCwd());
            // Shell query replies (DA/DSR/...) go straight back to the PTY.
            self.ctx.onWrite(ptyWrite, @ptrFromInt(@as(usize, @intCast(child.fd))));
            self.ctx.onClipboardWrite(ptyClipboardWrite, self);

            // Key-repeat timer (soft-fail: no repeat, but a working terminal).
            const tfd = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
            if (linux.errno(tfd) == .SUCCESS) self.repeat_fd = @intCast(tfd);
            // Delayed-render coalesce timer (soft-fail: immediate present fallback).
            const rtfd = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
            if (linux.errno(rtfd) == .SUCCESS) self.render_delay_fd = @intCast(rtfd);
            self.last_activity_ms = context_mod.nowMs();
            trimMemory();
            self.watchConfig();

            return self;
        }

        pub fn deinit(self: *Self) void {
            // Tear down every tab (closes PTYs, SIGHUPs + reaps shells,
            // frees contexts and parked interaction state). self.ctx points
            // into one of these, so nothing below may touch it afterwards.
            for (self.tabs.items.items) |s| s.deinit(self.gpa);
            self.tabs.deinit(self.gpa);
            if (self.repeat_fd >= 0) _ = linux.close(self.repeat_fd);
            self.repeat_fd = -1;
            if (self.render_delay_fd >= 0) _ = linux.close(self.render_delay_fd);
            self.render_delay_fd = -1;
            if (self.config_fd >= 0) _ = linux.close(self.config_fd);
            self.config_fd = -1;
            if (self.buffer) |b| {
                c.wl_proxy_marshal(@ptrCast(b), 0); // wl_buffer.destroy
                c.wl_proxy_destroy(@ptrCast(b));
            }
            if (self.pool) |p| {
                c.wl_proxy_marshal(@ptrCast(p), P.core.POOL_DESTROY);
                c.wl_proxy_destroy(@ptrCast(p));
            }
            if (self.pool_pixels.len > 0) {
                _ = linux.munmap(@ptrCast(self.pool_pixels.ptr), self.pool_size);
            }
            if (self.pool_fd >= 0) _ = linux.close(self.pool_fd);
            if (self.frame_cb) |f| c.wl_proxy_destroy(@ptrCast(f));
            if (self.keyboard) |k| c.wl_proxy_destroy(@ptrCast(k));
            if (self.pointer) |p| c.wl_proxy_destroy(@ptrCast(p));
            if (self.cur_source) |s| {
                c.wl_proxy_marshal(@ptrCast(s), P.core.SOURCE_DESTROY);
                c.wl_proxy_destroy(@ptrCast(s));
            }
            if (self.cur_offer) |o| {
                c.wl_proxy_marshal(@ptrCast(o), P.core.OFFER_DESTROY);
                c.wl_proxy_destroy(@ptrCast(o));
            }
            if (self.dnd_offer) |o| {
                if (o != self.cur_offer) {
                    c.wl_proxy_marshal(@ptrCast(o), P.core.OFFER_DESTROY);
                    c.wl_proxy_destroy(@ptrCast(o));
                }
            }
            if (self.incoming_offer) |o| {
                if (o != self.cur_offer and o != self.dnd_offer) {
                    c.wl_proxy_marshal(@ptrCast(o), P.core.OFFER_DESTROY);
                    c.wl_proxy_destroy(@ptrCast(o));
                }
            }
            if (self.data_device) |d| {
                c.wl_proxy_marshal(@ptrCast(d), P.core.DEVICE_RELEASE);
                c.wl_proxy_destroy(@ptrCast(d));
            }
            if (self.ddm) |m| c.wl_proxy_destroy(@ptrCast(m));
            if (self.cur_primary_source) |s| {
                c.wl_proxy_marshal(@ptrCast(s), P.primary_selection.SOURCE_DESTROY);
                c.wl_proxy_destroy(@ptrCast(s));
            }
            if (self.cur_primary_offer) |o| {
                c.wl_proxy_marshal(@ptrCast(o), P.primary_selection.OFFER_DESTROY);
                c.wl_proxy_destroy(@ptrCast(o));
            }
            if (self.incoming_primary_offer) |o| {
                if (o != self.cur_primary_offer) {
                    c.wl_proxy_marshal(@ptrCast(o), P.primary_selection.OFFER_DESTROY);
                    c.wl_proxy_destroy(@ptrCast(o));
                }
            }
            if (self.primary_device) |d| {
                c.wl_proxy_marshal(@ptrCast(d), P.primary_selection.DEVICE_DESTROY);
                c.wl_proxy_destroy(@ptrCast(d));
            }
            if (self.pdm) |m| {
                c.wl_proxy_marshal(@ptrCast(m), P.primary_selection.MANAGER_DESTROY);
                c.wl_proxy_destroy(@ptrCast(m));
            }
            if (self.primary_text) |t| self.gpa.free(t);
            if (self.cursor_shape_dev) |d| c.wl_proxy_destroy(@ptrCast(d));
            if (self.cursor_shape_mgr) |m| c.wl_proxy_destroy(@ptrCast(m));
            if (cfg.ime) {
                if (self.ti) |t| {
                    c.wl_proxy_marshal(@ptrCast(t), P.text_input.DESTROY);
                    c.wl_proxy_destroy(@ptrCast(t));
                    self.ti = null;
                }
                if (self.ti_manager) |m| c.wl_proxy_destroy(@ptrCast(m));
            }
            if (self.clip_text) |t| self.gpa.free(t);
            if (self.hover_uri) |u| self.gpa.free(u);
            self.find_matches.deinit(self.gpa);
            if (self.seat) |s| c.wl_proxy_destroy(@ptrCast(s));
            if (self.toplevel) |t| c.wl_proxy_destroy(@ptrCast(t));
            if (self.toplevel_deco) |td| {
                c.wl_proxy_marshal(@ptrCast(td), P.decoration.TOPLEVEL_DECORATION_DESTROY);
                c.wl_proxy_destroy(@ptrCast(td));
                self.toplevel_deco = null;
            }
            if (self.deco_manager) |dm| {
                c.wl_proxy_marshal(@ptrCast(dm), P.decoration.MANAGER_DESTROY);
                c.wl_proxy_destroy(@ptrCast(dm));
                self.deco_manager = null;
            }
            if (self.xdg_surface) |x| c.wl_proxy_destroy(@ptrCast(x));
            if (cfg.indium) {
                self.menu.closeMenu(self.gpa);
                self.dmabuf_sub.deinit();
                self.egl_sub.deinit();
            }
            if (self.subcompositor) |sc| {
                c.wl_proxy_marshal(@ptrCast(sc), P.core.SUBCOMPOSITOR_DESTROY);
                c.wl_proxy_destroy(@ptrCast(sc));
            }
            self.main_scaler.deinit();
            if (self.fractional_scale) |fs| {
                c.wl_proxy_marshal(@ptrCast(fs), P.fractional_scale.SCALE_DESTROY);
                c.wl_proxy_destroy(@ptrCast(fs));
            }
            if (self.fractional_scale_mgr) |fsm| {
                c.wl_proxy_marshal(@ptrCast(fsm), P.fractional_scale.MANAGER_DESTROY);
                c.wl_proxy_destroy(@ptrCast(fsm));
            }
            if (self.viewporter) |vp| {
                c.wl_proxy_marshal(@ptrCast(vp), P.viewporter.DESTROY);
                c.wl_proxy_destroy(@ptrCast(vp));
            }
            for (&self.scale_state.outputs) |*o| {
                if (o.proxy) |op| {
                    if (o.version >= 3) c.wl_proxy_marshal(@ptrCast(op), P.core.OUTPUT_RELEASE);
                    c.wl_proxy_destroy(@ptrCast(op));
                    o.* = .{};
                }
            }
            if (self.surface) |s| c.wl_proxy_destroy(@ptrCast(s));
            if (self.wm_base) |w| c.wl_proxy_destroy(@ptrCast(w));
            if (self.xkb_state) |s| xkb_state_unref(s);
            if (self.xkb_compose) |s| xkb_compose_state_unref(s);
            if (self.xkb_compose_table) |t| xkb_compose_table_unref(t);
            if (self.xkb_map) |m| xkb_keymap_unref(m);
            if (self.xkb_ctx) |x| xkb_context_unref(x);
            self.glyphs.deinit();
            self.atlas.deinit(self.gpa);
            self.color_atlas.deinit(self.gpa);
            self.ft_face.deinit();
            self.runtime_cfg.deinit(self.gpa);
            if (self.display) |d| _ = c.wl_display_disconnect(d);
        }

        /// Full teardown for heap-owned Apps (see open()).
        pub fn destroy(self: *Self) void {
            const gpa = self.gpa;
            self.deinit();
            gpa.destroy(self);
        }

        // -- shm ------------------------------------------------------------

        fn recreatePool(self: *Self) (AppError || std.mem.Allocator.Error)!void {
            const size: usize = @intCast(self.width * self.height * 4);
            if (size == self.pool_size and self.buffer != null) return;

            if (self.buffer) |b| {
                c.wl_proxy_marshal(@ptrCast(b), 0);
                c.wl_proxy_destroy(@ptrCast(b));
                self.buffer = null;
            }
            if (self.pool) |p| {
                c.wl_proxy_marshal(@ptrCast(p), P.core.POOL_DESTROY);
                c.wl_proxy_destroy(@ptrCast(p));
                self.pool = null;
            }
            if (self.pool_pixels.len > 0) {
                _ = linux.munmap(@ptrCast(self.pool_pixels.ptr), self.pool_size);
                self.pool_pixels = &.{};
            }
            if (self.pool_fd >= 0) _ = linux.close(self.pool_fd);

            const fd_rc = linux.memfd_create("zinc-shm", 1);
            if (linux.errno(fd_rc) != .SUCCESS) return error.ShmFailed;
            const fd: i32 = @intCast(fd_rc);
            errdefer _ = linux.close(fd);
            if (linux.errno(linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.ShmFailed;
            const map_rc = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
            if (linux.errno(map_rc) != .SUCCESS) return error.ShmFailed;
            const pixels: [*]u32 = @ptrFromInt(map_rc);

            const pool: ?*P.ShmPool = @ptrCast(c.wl_proxy_marshal_constructor(
                @ptrCast(self.shm),
                P.core.SHM_CREATE_POOL,
                P.core.shm_pool,
                @as(?*anyopaque, null),
                fd,
                @as(i32, @intCast(size)),
            ));
            if (pool == null) {
                _ = linux.munmap(@ptrCast(pixels), size);
                return error.ShmFailed;
            }
            const stride = self.width * 4;
            const buf: ?*P.Buffer = @ptrCast(c.wl_proxy_marshal_constructor(
                @ptrCast(pool),
                P.core.POOL_CREATE_BUFFER,
                P.core.buffer,
                @as(?*anyopaque, null),
                @as(i32, 0),
                self.width,
                self.height,
                stride,
                P.core.SHM_FORMAT_ARGB8888,
            ));
            if (buf == null) {
                c.wl_proxy_destroy(@ptrCast(pool));
                _ = linux.munmap(@ptrCast(pixels), size);
                return error.ShmFailed;
            }
            self.pool_fd = fd;
            self.pool_size = size;
            self.pool_pixels = pixels[0 .. size / 4];
            self.pool = pool;
            self.buffer = buf;
            self.ctx.grid.markAllDirty();
            self.needs_render = true;
        }

        // -- render + present (text via atlas; images in phase 4) -----------

        /// Debug: with ZINC_TRACE=1, append raw PTY bytes to
        /// /tmp/zinc-trace.bin for offline escape-stream analysis.
        fn tracePty(self: *const Self, bytes: []const u8) void {
            if (!self.trace_on) return;
            const f = std.c.fopen("/tmp/zinc-trace.bin", "ab") orelse return;
            _ = std.c.fwrite(bytes.ptr, 1, bytes.len, f);
            _ = std.c.fclose(f);
        }

        fn dmgMerge(dst: *software.Damage, src: software.Damage) void {
            if (!src.empty) dst.add(src.x, src.y, src.w, src.h);
        }

        /// Apply alpha: only the default bg gets translucency (foot alpha-mode=matching).
        /// Stored premultiplied (foot/pixman ARGB8888 convention): RGB is
        /// scaled by alpha so the compositor doesn't over-contribute light.
        /// Apps decide their own backgrounds: a transparent TUI theme
        /// leaves cells on the terminal bg (translucent, like foot with
        /// alpha), an opaque theme paints every cell itself. The terminal
        /// never overrides either.
        fn themed(self: *Self, color: u32, is_default_bg: bool) u32 {
            const a: u32 = if (is_default_bg) self.bg_opacity else 0xFF;
            const r = ((color >> 16) & 0xFF) * a / 255;
            const g = ((color >> 8) & 0xFF) * a / 255;
            const b = (color & 0xFF) * a / 255;
            return (a << 24) | (r << 16) | (g << 8) | b;
        }

        /// Cell rune (u8 in ascii mode, u32 otherwise) to codepoint.
        fn cellCp(rune: anytype) u21 {
            const v: u32 = rune;
            if (v > 0x10FFFF or (v >= 0xD800 and v <= 0xDFFF)) return utf8_mod.REPLACEMENT;
            return @intCast(v);
        }

        fn glyphFor(self: *Self, cp: u21, style: ft_mod.Style) ?atlas_mod.Baked {
            const key: u32 = @as(u32, cp) * 4 + @backingInt(style);
            if (self.glyphs.get(key)) |b| return b;
            const ca: ?*atlas_mod.ColorAtlas = if (cfg.emoji) &self.color_atlas else null;
            const baked = self.ft_face.bake(&self.atlas, ca, cp, style) catch |err| blk: {
                if (err != error.AtlasFull) return null;
                // Atlas full: wipe and rebake (all rows already dirty).
                self.atlas.clear();
                self.color_atlas.clear();
                self.glyphs.clearRetainingCapacity();
                self.atlas_gen +%= 1;
                self.ctx.grid.markAllDirty();
                break :blk self.ft_face.bake(&self.atlas, ca, cp, style) catch return null;
            };
            self.glyphs.put(key, baked) catch {};
            self.atlas_dirty = true;
            return baked;
        }

        fn indiumGlyphCb(ptr: ?*anyopaque, cp: u21, style: ft_mod.Style) ?atlas_mod.Baked {
            const self: *Self = @ptrCast(@alignCast(ptr orelse return null));
            return self.glyphFor(cp, style);
        }

        fn cellOffsets(self: *Self) struct { x: i32, y: i32 } {
            const pad_x: i32 = @intCast(self.currentPadX());
            const pad_y: i32 = @intCast(self.currentPadY());
            const hh: i32 = @intCast(self.chromeHeight());
            const cw: i32 = self.cell_w;
            const ch: i32 = self.cell_h;
            const cols: i32 = @as(i32, self.ctx.grid.cols);
            const rows: i32 = @as(i32, self.ctx.grid.rows);
            const rem_x = @max(0, self.width - 2 * pad_x - cols * cw);
            const rem_y = @max(0, self.height - 2 * pad_y - hh - rows * ch);
            return .{
                .x = pad_x + @divFloor(rem_x, 2),
                .y = hh + pad_y + @divFloor(rem_y, 2),
            };
        }

        fn isCellSelected(self: *const Self, col: u16, row: u16, off: usize) bool {
            if (!cfg.selection) return false;
            if (!self.selection_single_cell and self.sel.isSingleCell()) return false;
            // Viewport-locked: callers pass the same offset the cells
            // were painted with (interpolated mid-glide), so highlight
            // and text never detach and snap.
            return self.sel.contains(col, search_mod.absRowAt(&self.ctx.grid, row, off));
        }

        fn resolveFg(self: *const Self, raw: u32) u32 {
            if (cell_mod.isDefaultColor(raw)) return self.ctx.fg;
            if (cell_mod.isIndexedColor(raw)) return self.ctx.palette[cell_mod.colorIndex(raw)];
            return raw & 0xFFFFFF;
        }

        fn resolveBg(self: *const Self, raw: u32) u32 {
            if (cell_mod.isDefaultColor(raw)) return self.ctx.bg;
            if (cell_mod.isIndexedColor(raw)) return self.ctx.palette[cell_mod.colorIndex(raw)];
            return raw & 0xFFFFFF;
        }

        /// M5: blit one unicode-placeholder cell (U+10EEEE) from its pool
        /// image. Source rect = one cell (cw x ch) at the resolved offset.
        /// True when painted (caller skips the glyph path); false falls
        /// through to normal text rendering.
        fn blitPlaceholder(
            self: *Self,
            col: u16,
            row: u16,
            x: u32,
            y: u32,
            W: u32,
            H: u32,
            dmg: *software.Damage,
        ) bool {
            if (!cfg.kitty_gfx) return false;
            const ph = self.ctx.resolvePlaceholder(col, row) orelse return false;
            const img = self.ctx.images.findImage(ph.img_id) orelse return false;
            const cwu: u32 = @intCast(@max(1, self.cell_w));
            const chu: u32 = @intCast(@max(1, self.cell_h));
            const sx: u32 = @as(u32, ph.col) * cwu;
            const sy: u32 = @as(u32, ph.row) * chu;
            if (sx >= img.w or sy >= img.h) return false;
            const w: u32 = @min(cwu, img.w - sx);
            const h: u32 = @min(chu, img.h - sy);
            const src = img.pixels[@as(usize, sy) * @as(usize, img.w) + sx ..];
            const idmg = software.blitRgba(self.pool_pixels, W, H, src, w, h, img.w, @intCast(x), @intCast(y));
            dmgMerge(dmg, idmg);
            return true;
        }

        /// Find: collect matches overlapping the visible viewport (sorted
        /// input, early-out past the bottom). Called once per frame.
        fn collectVisibleFind(self: *Self, v0: usize, v1: usize) void {
            self.find_vis_n = 0;
            if (!cfg.find or !self.find_active) return;
            for (self.find_matches.items, 0..) |m, i| {
                if (m.row > v1) break;
                if (m.erow < v0) continue;
                if (self.find_vis_n >= self.find_vis.len) break;
                self.find_vis[self.find_vis_n] = .{ .m = m, .idx = i };
                self.find_vis_n += 1;
            }
        }

        fn matchCovers(m: search_mod.Match, abs: usize, col: u16) bool {
            if (abs < m.row or abs > m.erow) return false;
            if (m.row == m.erow) return col >= m.col and col <= m.ecol;
            if (abs == m.row) return col >= m.col;
            if (abs == m.erow) return col <= m.ecol;
            return true;
        }

        /// 0 = none, 1 = current match, 2 = other match.
        fn findMatchAt(self: *const Self, abs: usize, col: u16) u8 {
            if (!cfg.find or !self.find_active or self.find_vis_n == 0) return 0;
            var rank: u8 = 0;
            var k: usize = 0;
            while (k < self.find_vis_n) : (k += 1) {
                const m = self.find_vis[k].m;
                if (!matchCovers(m, abs, col)) continue;
                // Matches are non-overlapping, so start coords identify.
                if (self.find_idx < self.find_matches.items.len) {
                    const cur = self.find_matches.items[self.find_idx];
                    if (m.row == cur.row and m.col == cur.col) return 1;
                }
                rank = 2;
            }
            return rank;
        }

        /// Find bar: full-width bottom overlay. Left: prompt + query with
        /// cursor; right: position + hints. Selection colors, themed.
        fn drawFindBar(self: *Self, W: u32, H: u32, px: i32, py: i32, cw: i32, ch: i32, visible_cols: u16, visible_rows: u16, dmg: *software.Damage) void {
            const bar_bg = self.themed(self.selection_bg & 0xFFFFFF, false);
            const bar_fg = 0xFF000000 | (self.selection_fg & 0xFFFFFF);
            const y: u32 = @intCast(py + @as(i32, visible_rows - 1) * ch);
            software.fillRect(self.pool_pixels, W, H, 0, y, W, @intCast(ch), bar_bg, dmg);
            const q = self.find_query[0..self.find_qlen];
            const maxq: usize = if (visible_cols > 40) @min(q.len, @as(usize, visible_cols) - 40) else 0;
            const qshow = q[q.len -| maxq..];
            var left: [300]u8 = undefined;
            const ltext = std.fmt.bufPrint(&left, " Find: {s}_", .{qshow}) catch left[0..0];
            self.drawBarText(ltext, bar_fg, px, y, cw, ch, W, H, dmg);
            if (visible_cols <= 40) return;
            var right: [96]u8 = undefined;
            const n = self.find_matches.items.len;
            const rtext = if (n == 0)
                std.fmt.bufPrint(&right, "0/0  enter:next  esc:done ", .{}) catch right[0..0]
            else
                std.fmt.bufPrint(&right, "{d}/{d}  enter:next  esc:done ", .{ self.find_idx + 1, n }) catch right[0..0];
            const rx: i32 = px + @as(i32, visible_cols) * cw - @as(i32, @intCast(rtext.len)) * cw;
            self.drawBarText(rtext, bar_fg, rx, y, cw, ch, W, H, dmg);
        }

        /// Blit one baked cell glyph: color emoji go through the RGBA
        /// store with their own colors, everything else through coverage
        /// tinted by fg. A set color flag implies a live color atlas entry
        /// (the bake path only returns color with a store to put it in).
        fn blitCellGlyph(self: *Self, g: atlas_mod.Baked, x: u32, y: u32, fg: u32, W: u32, H: u32, dmg: *software.Damage) void {
            self.blitCellGlyphTo(self.pool_pixels, W, H, g, @intCast(x), @intCast(y), fg, dmg);
        }

        fn blitGridGlyph(self: *Self, cp: u21, g: atlas_mod.Baked, x: u32, y: u32, fg: u32, W: u32, H: u32, dmg: *software.Damage) void {
            const glyph = if (cp >= 0x2500 and cp <= 0x257F)
                g.clipRows(self.ascent, self.cell_h) orelse return
            else
                g;
            self.blitCellGlyph(glyph, x, y, fg, W, H, dmg);
        }

        fn blitCellGlyphTo(
            self: *Self,
            dst_pixels: []u32,
            W: u32,
            H: u32,
            g: atlas_mod.Baked,
            x: i32,
            y: i32,
            fg: u32,
            dmg: ?*software.Damage,
        ) void {
            if (g.color) {
                const gdmg = software.blitColorGlyph(
                    dst_pixels,
                    W,
                    H,
                    self.color_atlas.pixels,
                    atlas_mod.ColorAtlas.SIZE,
                    g.cx,
                    g.cy,
                    g.w,
                    g.h,
                    g.xoff,
                    g.yoff,
                    x,
                    y + self.ascent,
                );
                if (dmg) |d| dmgMerge(d, gdmg);
                return;
            }
            const gdmg = if (g.lcd)
                software.blitLcdGlyph(
                    dst_pixels,
                    W,
                    H,
                    self.atlas.pixels,
                    self.atlas.size,
                    g.x,
                    g.y,
                    g.w,
                    g.h,
                    g.xoff,
                    g.yoff,
                    x,
                    y + self.ascent,
                    fg,
                    self.gammaCache(),
                )
            else
                software.blitGlyph(
                    dst_pixels,
                    W,
                    H,
                    self.atlas.pixels,
                    self.atlas.size,
                    g.x,
                    g.y,
                    g.w,
                    g.h,
                    g.xoff,
                    g.yoff,
                    x,
                    y + self.ascent,
                    fg,
                    self.gammaCache(),
                );
            if (dmg) |d| dmgMerge(d, gdmg);
        }

        // -- Indium retained overlay layers ---------------------------------

        const IndiumRect = struct {
            x: i32,
            y: i32,
            w: i32,
            h: i32,
            cw: i32,
            ch: i32,
            op: u8,
            /// Bounding rect including shadow margin (for damage & clearing).
            bx: i32,
            by: i32,
            bw: i32,
            bh: i32,
        };

        fn indiumScreenRect(self: *const Self, l: *const indium_mod.Layer, px: i32, py: i32, cw: i32, ch: i32) IndiumRect {
            _ = self;
            const x: i32 = px + l.ax * cw + @as(i32, @intFromFloat(@round(l.motion.x.value)));
            const y: i32 = py + l.eff_ay * ch + l.eff_fy + @as(i32, @intFromFloat(@round(l.motion.y.value)));
            const clip_w: i32 = @min(@as(i32, l.pw), @max(0, @as(i32, @intFromFloat(@round(l.motion.clip_w.value)))));
            const clip_h: i32 = @min(@as(i32, l.ph), @max(0, @as(i32, @intFromFloat(@round(l.motion.clip_h.value)))));
            const op: u8 = @intFromFloat(std.math.clamp(@round(l.motion.opacity.value), 0.0, 255.0));
            const spad: i32 = if (l.shadow) 9 else 0;
            const sbot: i32 = if (l.shadow) 13 else 0;
            return .{
                .x = x,
                .y = y,
                .w = l.pw,
                .h = l.ph,
                .cw = clip_w,
                .ch = clip_h,
                .op = op,
                .bx = x - spad,
                .by = y - spad,
                .bw = clip_w + spad * 2,
                .bh = clip_h + spad + sbot,
            };
        }

        fn rasterizeIndiumLayer(self: *Self, l: *indium_mod.Layer) void {
            if (l.pw == 0 or l.ph == 0) {
                l.bitmap_dirty = false;
                return;
            }
            l.ensureBitmap(self.gpa) catch return;
            @memset(l.bitmap, 0);
            const W: u32 = l.pw;
            const H: u32 = l.ph;

            if (l.bg_op > 0 or l.bd_op > 0) {
                software.fillRoundedRectPremult(
                    l.bitmap,
                    W,
                    H,
                    0,
                    0,
                    l.pw,
                    l.ph,
                    l.radius,
                    l.bg_rgb,
                    l.bg_op,
                    l.bd_rgb,
                    l.bd_op,
                    l.sheen,
                    null,
                );
            }

            // Animated hover/selection pill sits behind text and ops.
            const pill_op: u8 = @intFromFloat(std.math.clamp(@round(l.motion.pill_op.value), 0.0, 255.0));
            const pill_h: i32 = @intFromFloat(@round(l.motion.pill_h.value));
            const pill_w: i32 = @intFromFloat(@round(l.pill_w));
            if (pill_op > 0 and pill_h > 0 and pill_w > 0) {
                software.fillRoundedRectPremult(
                    l.bitmap,
                    W,
                    H,
                    @intFromFloat(@round(l.pill_x)),
                    @intFromFloat(@round(l.motion.pill_y.value)),
                    pill_w,
                    pill_h,
                    l.pill_rad,
                    l.pill_rgb,
                    pill_op,
                    0,
                    0,
                    false,
                    null,
                );
            }

            var clip: ?software.LayerClip = null;
            for (l.ops.items) |op| {
                switch (op) {
                    .clip_set => |cm| clip = .{
                        .mask_x = cm.x,
                        .mask_y = cm.y,
                        .mask_w = cm.w,
                        .mask_h = cm.h,
                        .mask_r = cm.radius,
                        .vis_x = cm.vis_x,
                        .vis_w = cm.vis_w,
                    },
                    .clip_clear => clip = null,
                    .round_rect => |r| software.fillRoundedRectPremult(
                        l.bitmap,
                        W,
                        H,
                        r.x,
                        r.y,
                        r.w,
                        r.h,
                        r.radius,
                        r.fill_rgb,
                        r.fill_op,
                        r.border_rgb,
                        r.border_op,
                        r.sheen,
                        clip,
                    ),
                    .dither_rect => |d| software.fillDitherRectPremult(
                        l.bitmap,
                        W,
                        H,
                        d.x,
                        d.y,
                        d.w,
                        d.h,
                        d.radius,
                        d.c0_rgb,
                        d.c0_op,
                        d.c1_rgb,
                        d.c1_op,
                        d.dir == .horizontal,
                        d.dither,
                        d.cell,
                        d.pattern,
                        clip,
                    ),
                    .dither_fx => |f| {
                        const eff_t = if (f.t < 0.0) (if (l.fx_active) l.fx_t else 1.0) else f.t;
                        software.drawDitherFxPremult(
                            l.bitmap,
                            W,
                            H,
                            f.x,
                            f.y,
                            f.w,
                            f.h,
                            f.radius,
                            f.cell,
                            f.rgb,
                            f.kind,
                            eff_t,
                            f.px,
                            f.py,
                            f.strength,
                            clip,
                        );
                    },
                    .switch_toggle => |sw| {
                        const el = if (sw.slot < l.sw_elapsed_ms.len and l.sw_active[sw.slot])
                            l.sw_elapsed_ms[sw.slot]
                        else
                            260.0;
                        software.drawSwitchPremult(
                            l.bitmap,
                            W,
                            H,
                            sw.x,
                            sw.y,
                            sw.w,
                            sw.h,
                            sw.radius,
                            sw.cell,
                            sw.ink_rgb,
                            sw.light_rgb,
                            sw.dark_rgb,
                            sw.hovered,
                            sw.checked,
                            el,
                        );
                    },
                    .dither_arc => |a| software.fillDitherArcPremult(
                        l.bitmap,
                        W,
                        H,
                        a.cx,
                        a.cy,
                        a.r_inner,
                        a.r_outer,
                        a.a0_deg,
                        a.a1_deg,
                        a.c0_rgb,
                        a.c0_op,
                        a.c1_rgb,
                        a.c1_op,
                        a.dither,
                        a.cell,
                    ),
                    .bloom => |b| software.drawBloomPremult(
                        l.bitmap,
                        W,
                        H,
                        b.x,
                        b.y,
                        b.w,
                        b.h,
                        b.radius,
                        b.rgb,
                        b.op,
                        b.spread,
                    ),
                    .line => |ln| {
                        if (ln.w > 0 and ln.h > 0 and ln.op > 0) {
                            var x0 = @max(ln.x, 0);
                            var y0 = @max(ln.y, 0);
                            var x1 = @min(ln.x + ln.w, @as(i32, @intCast(W)));
                            var y1 = @min(ln.y + ln.h, @as(i32, @intCast(H)));
                            if (clip) |cm| {
                                x0 = @max(x0, @max(cm.mask_x, cm.vis_x));
                                y0 = @max(y0, cm.mask_y);
                                x1 = @min(x1, @min(cm.mask_x + cm.mask_w, cm.vis_x + cm.vis_w));
                                y1 = @min(y1, cm.mask_y + cm.mask_h);
                            }
                            if (x0 < x1 and y0 < y1) {
                                var yy = y0;
                                while (yy < y1) : (yy += 1) {
                                    const row_off = @as(usize, @intCast(yy)) * W;
                                    var xx = x0;
                                    while (xx < x1) : (xx += 1) {
                                        const cov = software.clipCov(clip, xx, yy);
                                        if (cov <= 0.0) continue;
                                        const a: u8 = @intFromFloat(@round(@as(f32, @floatFromInt(ln.op)) * cov));
                                        if (a == 0) continue;
                                        l.bitmap[row_off + @as(usize, @intCast(xx))] = software.blendPremult(l.bitmap[row_off + @as(usize, @intCast(xx))], software.premult(ln.rgb, a));
                                    }
                                }
                            }
                        }
                    },
                    .mesh => |m| {
                        if (cfg.indium) {
                            if (l.pet) |p| {
                                if (p.model) |*model| {
                                    self.ctx.indium.petEnsureMats(l);
                                    const inside = m.x >= 0 and m.y >= 0 and m.w > 0 and m.h > 0 and
                                        m.x + m.w <= @as(i32, @intCast(W)) and m.y + m.h <= @as(i32, @intCast(H));
                                    if (inside and p.mvp.len == model.bones.len and p.nrm.len == model.bones.len) {
                                        const need = @as(usize, @intCast(m.w)) * @as(usize, @intCast(m.h));
                                        if (p.depth.len < need) {
                                            if (p.depth.len > 0) self.gpa.free(p.depth);
                                            p.depth = self.gpa.alloc(f32, need) catch &.{};
                                        }
                                        if (p.depth.len >= need) {
                                            pet_mod.renderSoftware(model, p.mvp, p.nrm, l.bitmap, W, m.x, m.y, m.w, m.h, p.depth, .{ .accent_rgb = p.player.accent_rgb, .opacity = std.math.clamp(l.motion.opacity.value / 255.0, 0.0, 1.0) });
                                        }
                                    }
                                }
                            }
                        }
                    },
                    .text => |t| {
                        const bytes = l.textSlice(t.text_off, t.text_len);
                        if (bytes.len == 0) continue;
                        const style: ft_mod.Style = if (t.bold and t.italic)
                            .bold_italic
                        else if (t.bold)
                            .bold
                        else if (t.italic)
                            .italic
                        else
                            .regular;
                        var fg: u32 = 0xFF000000 | (t.fg_rgb & 0xFFFFFF);
                        if (t.dim) {
                            const rr = ((fg >> 16) & 0xFF) * 2 / 3;
                            const gg = ((fg >> 8) & 0xFF) * 2 / 3;
                            const bb = (fg & 0xFF) * 2 / 3;
                            fg = 0xFF000000 | (rr << 16) | (gg << 8) | bb;
                        }
                        var cx: i32 = t.x;
                        var idx: usize = 0;
                        while (idx < bytes.len) {
                            const cp = utf8_mod.decode(bytes, &idx);
                            const w_cells: i32 = if (utf8_mod.isWide(cp)) 2 else 1;
                            if (cp != ' ' and cp != 0) {
                                if (self.glyphFor(cp, style)) |g| {
                                    self.blitCellGlyphTo(l.bitmap, W, H, g, cx, t.y, fg, null);
                                }
                            }
                            cx += w_cells * self.cell_w;
                        }
                    },
                }
            }
            l.bitmap_dirty = false;
        }

        fn clearRectArea(self: *Self, rx: i32, ry: i32, rw: i32, rh: i32, W: u32, H: u32, bg_all: u32, dmg: *software.Damage) void {
            if (rw <= 0 or rh <= 0) return;
            const x0 = @max(rx, 0);
            const y0 = @max(ry, 0);
            const x1 = @min(rx + rw, @as(i32, @intCast(W)));
            const y1 = @min(ry + rh, @as(i32, @intCast(H)));
            if (x0 >= x1 or y0 >= y1) return;
            software.fillRect(self.pool_pixels, W, H, @intCast(x0), @intCast(y0), @intCast(x1 - x0), @intCast(y1 - y0), bg_all, dmg);
        }

        fn prepareIndiumDamage(
            self: *Self,
            px: i32,
            py: i32,
            cw: i32,
            ch: i32,
            W: u32,
            H: u32,
            full: bool,
            bg_all: u32,
            row_end: u16,
            visible_cols: u16,
            dmg: *software.Damage,
            redraw: *[64]bool,
        ) void {
            redraw.* = @splat(false);
            if (!cfg.indium) return;
            if (self.indiumGpuActive()) {
                self.ctx.indium.vacated.clearRetainingCapacity();
                self.ctx.indium.dirty = false;
                return;
            }
            if (self.ctx.indium.layers.items.len == 0 and self.ctx.indium.vacated.items.len == 0) {
                self.ctx.indium.dirty = false;
                const as = self.activeSurface();
                if (as.pty_out_q.capacity > 4096 and as.pty_out_off >= as.pty_out_q.items.len) {
                    as.pty_out_q.clearAndFree(self.gpa);
                    as.pty_out_off = 0;
                }
                return;
            }
            for (self.ctx.indium.vacated.items) |v| {
                if (!full) {
                    self.clearRectArea(v.x, v.y, v.w, v.h, W, H, bg_all, dmg);
                    self.markRectRowsDirty(.{ .x = v.x, .y = v.y, .w = v.w, .h = v.h }, py, ch);
                }
                dmg.add(v.x, v.y, v.w, v.h);
            }
            self.ctx.indium.vacated.clearRetainingCapacity();

            // Seed dmg with any terminal grid rows already dirty so layers
            // overlapping those rows are cleared & re-composited together.
            if (!full and cw > 0 and ch > 0 and visible_cols > 0) {
                var r_i: u16 = 0;
                while (r_i < row_end) : (r_i += 1) {
                    if (self.rowDirty(r_i)) {
                        const sy = py + @as(i32, r_i) * ch;
                        dmg.add(px, sy, @as(i32, visible_cols) * cw, ch);
                    }
                }
            }

            const layers = self.ctx.indium.layers.items;
            const n = @min(layers.len, redraw.len);

            for (layers[0..n], 0..) |*l, idx| {
                if (!l.visible) {
                    if (l.last_drawn) {
                        if (!full) {
                            self.clearRectArea(l.last_x, l.last_y, l.last_w, l.last_h, W, H, bg_all, dmg);
                            self.markRectRowsDirty(.{ .x = l.last_x, .y = l.last_y, .w = l.last_w, .h = l.last_h }, py, ch);
                        }
                        l.last_drawn = false;
                    }
                    continue;
                }
                const r = self.indiumScreenRect(l, px, py, cw, ch);
                const pill_moving = l.motion.pill_y.moving or l.motion.pill_h.moving or l.motion.pill_op.moving;
                const changed = full or l.bitmap_dirty or pill_moving or !l.motion.settled() or
                    !l.last_drawn or
                    l.last_x != r.bx or l.last_y != r.by or l.last_w != r.bw or l.last_h != r.bh;
                if (!changed) continue;
                redraw[idx] = true;
                if (!full) {
                    if (l.last_drawn) {
                        self.clearRectArea(l.last_x, l.last_y, l.last_w, l.last_h, W, H, bg_all, dmg);
                        self.markRectRowsDirty(.{ .x = l.last_x, .y = l.last_y, .w = l.last_w, .h = l.last_h }, py, ch);
                    }
                    self.clearRectArea(r.bx, r.by, r.bw, r.bh, W, H, bg_all, dmg);
                    self.markRectRowsDirty(.{ .x = r.bx, .y = r.by, .w = r.bw, .h = r.bh }, py, ch);
                }
                dmg.add(r.bx, r.by, r.bw, r.bh);
            }

            // Fixed-point expansion: include full Pass-1 row span (0..W for any
            // dirty row) AND any stationary layer intersecting dmg, guaranteeing
            // every layer drawn in Pass 3 has its entire rect cleared first.
            if (!full and !dmg.empty) {
                var added = true;
                while (added) {
                    added = false;
                    // Pass 1 will wipe [px .. px + visible_cols*cw] on any dirty row.
                    if (cw > 0 and ch > 0 and visible_cols > 0) {
                        const row_w: i32 = @as(i32, visible_cols) * cw;
                        var r_i: u16 = 0;
                        while (r_i < row_end) : (r_i += 1) {
                            if (self.rowDirty(r_i)) {
                                const sy = py + @as(i32, r_i) * ch;
                                const before_x = dmg.x;
                                const before_y = dmg.y;
                                const before_w = dmg.w;
                                const before_h = dmg.h;
                                dmg.add(px, sy, row_w, ch);
                                if (dmg.x != before_x or dmg.y != before_y or dmg.w != before_w or dmg.h != before_h) {
                                    added = true;
                                }
                            }
                        }
                    }
                    for (layers[0..n], 0..) |*l, idx| {
                        if (redraw[idx]) continue;
                        const r = self.indiumScreenRect(l, px, py, cw, ch);
                        const hit_new = r.op > 0 and r.cw > 0 and r.ch > 0 and
                            (r.bx < dmg.x + dmg.w and r.bx + r.bw > dmg.x and
                                r.by < dmg.y + dmg.h and r.by + r.bh > dmg.y);
                        const hit_old = l.last_drawn and
                            (l.last_x < dmg.x + dmg.w and l.last_x + l.last_w > dmg.x and
                                l.last_y < dmg.y + dmg.h and l.last_y + l.last_h > dmg.y);
                        if (hit_new or hit_old) {
                            redraw[idx] = true;
                            added = true;
                            if (l.last_drawn) {
                                self.clearRectArea(l.last_x, l.last_y, l.last_w, l.last_h, W, H, bg_all, dmg);
                                self.markRectRowsDirty(.{ .x = l.last_x, .y = l.last_y, .w = l.last_w, .h = l.last_h }, py, ch);
                            }
                            self.clearRectArea(r.bx, r.by, r.bw, r.bh, W, H, bg_all, dmg);
                            self.markRectRowsDirty(.{ .x = r.bx, .y = r.by, .w = r.bw, .h = r.bh }, py, ch);
                            dmg.add(r.bx, r.by, r.bw, r.bh);
                        }
                    }
                }
            }
            self.ctx.indium.dirty = false;
        }

        fn renderIndiumLayers(self: *Self, px: i32, py: i32, cw: i32, ch: i32, W: u32, H: u32, full: bool, redraw: *const [64]bool, dmg: *software.Damage) void {
            if (!cfg.indium or self.indiumGpuActive()) return;
            const layers = self.ctx.indium.layers.items;
            if (layers.len == 0) return;

            var order: [64]usize = undefined;
            const n = @min(layers.len, order.len);
            for (0..n) |i| order[i] = i;
            // Insertion sort by z ascending (layers <= 32).
            var i: usize = 1;
            while (i < n) : (i += 1) {
                const key = order[i];
                var j: usize = i;
                while (j > 0 and layers[order[j - 1]].z > layers[key].z) : (j -= 1) {
                    order[j] = order[j - 1];
                }
                order[j] = key;
            }

            for (order[0..n]) |idx| {
                if (!full and !redraw[idx]) continue;
                var l = &layers[idx];
                const pill_moving = l.motion.pill_y.moving or l.motion.pill_h.moving or l.motion.pill_op.moving;
                if (l.bitmap_dirty or pill_moving) {
                    self.rasterizeIndiumLayer(l);
                }
                const r = self.indiumScreenRect(l, px, py, cw, ch);
                l.last_drawn = true;
                l.last_x = r.bx;
                l.last_y = r.by;
                l.last_w = r.bw;
                l.last_h = r.bh;
                if (r.op == 0 or r.cw <= 0 or r.ch <= 0 or l.bitmap.len == 0) continue;

                if (l.shadow) {
                    software.drawDropShadowPremult(self.pool_pixels, W, H, r.x, r.y, r.cw, r.ch, l.radius, r.op, dmg);
                }
                const ldmg = software.blitLayerPremult(
                    self.pool_pixels,
                    W,
                    H,
                    l.bitmap,
                    l.pw,
                    l.ph,
                    r.x,
                    r.y,
                    r.cw,
                    r.ch,
                    r.op,
                );
                dmgMerge(dmg, ldmg);
            }
        }

        const IndiumHit = struct {
            id: u16,
            lx: i32,
            ly: i32,
        };

        fn indiumHitTest(self: *Self, bx: i32, by: i32) ?IndiumHit {
            if (!cfg.indium) return null;
            const layers = self.ctx.indium.layers.items;
            if (layers.len == 0) return null;
            const offsets = self.cellOffsets();
            var best_z: i16 = std.math.minInt(i16);
            var best: ?IndiumHit = null;
            for (layers) |*l| {
                if (l.exiting or !l.visible or l.capture == .none) continue;
                const r = self.indiumScreenRect(l, offsets.x, offsets.y, self.cell_w, self.cell_h);
                if (r.op == 0 or r.cw <= 0 or r.ch <= 0) continue;
                if (bx >= r.x and bx < r.x + r.cw and by >= r.y and by < r.y + r.ch) {
                    if (best == null or l.z >= best_z) {
                        best_z = l.z;
                        best = .{ .id = l.id, .lx = bx - r.x, .ly = by - r.y };
                    }
                }
            }
            return best;
        }

        fn indiumModalId(self: *const Self) ?u16 {
            if (!cfg.indium) return null;
            var best_z: i16 = std.math.minInt(i16);
            var best_id: ?u16 = null;
            for (self.ctx.indium.layers.items) |*l| {
                if (l.exiting or l.capture != .modal) continue;
                if (best_id == null or l.z >= best_z) {
                    best_z = l.z;
                    best_id = l.id;
                }
            }
            return best_id;
        }

        fn indiumModMask(self: *Self) u8 {
            const m = self.currentMods();
            var mask: u8 = 0;
            if (m.shift) mask |= 1;
            if (m.alt) mask |= 2;
            if (m.ctrl) mask |= 4;
            return mask;
        }

        fn indiumGpuActive(self: *const Self) bool {
            if (!cfg.indium) return false;
            return (self.dmabuf_sub.active and self.dmabuf_sub.ready()) or self.egl_sub.active;
        }

        fn indiumOrMenuActive(self: *const Self) bool {
            return cfg.indium and (self.ctx.indium.anyPrewarm() or self.menu.open);
        }

        fn menuCpuActive(self: *const Self) bool {
            return cfg.indium and self.menu.open and !self.dmabuf_sub.active and !self.egl_sub.active;
        }

        fn ensureMenuHero(self: *Self) void {
            if (!cfg.indium or !self.menu.open) return;
            self.menu.ensureHero(
                &self.ft_face,
                &self.atlas,
                &self.color_atlas,
                &self.glyphs,
                &self.ctx.grid,
                &self.atlas_gen,
                &self.atlas_dirty,
            );
            self.menu.ensureEditorIcons(self.gpa, &self.color_atlas, &self.color_atlas_dirty);
        }

        fn appendMenuGpuCb(ptr: ?*anyopaque, gpa: std.mem.Allocator, instances: *std.ArrayList(gl_mod.Instance)) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ptr orelse return));
            try self.menu.appendGpuInstances(gpa, instances, self.width, self.height, self.atlas.size, .{
                .ptr = @ptrCast(self),
                .getGlyph = indiumGlyphCb,
                .cell_w = self.cell_w,
                .ascent = self.ascent,
            });
        }

        fn handleMenuAction(self: *Self, act: menu_mod.MenuAction) void {
            switch (act) {
                .none => {},
                .redraw => {
                    self.needs_render = true;
                    self.refreshCursor();
                },
                .write_config => |cw| {
                    if (std.mem.eql(u8, cw.key, "background")) {
                        self.ctx.setBaseBg(self.menu.snap.bg);
                        self.ctx.grid.markAllDirty();
                    } else if (std.mem.eql(u8, cw.key, "foreground")) {
                        self.ctx.setBaseFg(self.menu.snap.fg);
                        self.ctx.grid.markAllDirty();
                    } else if (std.mem.eql(u8, cw.key, "cursor-color")) {
                        self.ctx.setBaseCursor(self.menu.snap.cursor_color);
                        self.ctx.grid.markAllDirty();
                    } else if (std.mem.eql(u8, cw.key, "cursor-text-color")) {
                        self.ctx.setBaseCursorText(self.menu.snap.cursor_text_color);
                        self.ctx.grid.markAllDirty();
                    } else if (config_parser.paletteKeyIndex(cw.key)) |idx| {
                        // Applied here too: the reload skips unchanged keys, so
                        // re-picking the configured color over an OSC 4 theme
                        // would do nothing.
                        for (self.tabs.items.items) |s| {
                            s.ctx.setBasePalette(idx, self.menu.palette[idx]);
                            s.ctx.grid.markAllDirty();
                        }
                    }
                    config_writer.applyEdits(self.gpa, &.{.{ .key = cw.key, .value = cw.value() }}) catch {};
                    if (self.config_fd < 0) self.reloadConfig();
                    self.needs_render = true;
                    self.refreshCursor();
                },
                .restore_defaults => {
                    config_writer.restoreDefaults() catch {};
                    self.ctx.setTheme(.default);
                    if (self.config_fd < 0) self.reloadConfig();
                    self.needs_render = true;
                    self.refreshCursor();
                },
                .open_config_file => {
                    var dir_buf: [512:0]u8 = undefined;
                    if (config_loader.resolveDir(&dir_buf)) |dir_path| {
                        var file_buf: [512:0]u8 = undefined;
                        if (std.mem.printSentinel(&file_buf, "{s}/config", .{dir_path}, 0) catch null) |cfg_path| {
                            self.menu.closeMenu(self.gpa);
                            self.ctx.grid.markAllDirty();
                            self.needs_render = true;
                            self.refreshCursor();
                            self.openFile(cfg_path, 1, 1);
                            return;
                        }
                    }
                    self.needs_render = true;
                },
                .close => {
                    self.menu.closeMenu(self.gpa);
                    self.ctx.grid.markAllDirty();
                    self.needs_render = true;
                    self.refreshCursor();
                },
                .quit => {
                    self.menu.closeMenu(self.gpa);
                    self.running = false;
                },
            }
        }

        /// Per-tab indium clear tracking. A background tab's overlay reset
        /// drops only its own queue; the active tab additionally clears the
        /// shared hover and stands down the GPU worker.
        fn syncIndiumClearStateFor(self: *Self, s: *Surface) void {
            if (!cfg.indium) return;
            const seq = s.ctx.indium.cleared_seq;
            if (seq == s.last_indium_clear_seq) return;
            s.last_indium_clear_seq = seq;
            if (s.pty_out_q.items.len > 0 or s.pty_out_q.capacity > 4096) {
                s.pty_out_q.clearAndFree(self.gpa);
            }
            s.pty_out_off = 0;
            if (s == self.activeSurface()) {
                if (self.indium_hover_id != null) {
                    self.indium_hover_id = null;
                    self.refreshCursor();
                }
                if (!self.indiumOrMenuActive() and self.dmabuf_sub.active) {
                    self.dmabuf_sub.deactivate(self.display, self.surface);
                    self.ctx.grid.markAllDirty();
                }
            }
        }

        fn queueSurfaceOut(self: *Self, s: *Surface, data: []const u8) void {
            if (s.pty_fd < 0 or data.len == 0) return;
            var slice = data;
            if (s.pty_out_off >= s.pty_out_q.items.len) {
                s.pty_out_q.clearRetainingCapacity();
                s.pty_out_off = 0;
                const rc = linux.write(s.pty_fd, slice.ptr, slice.len);
                const err = linux.errno(rc);
                if (err == .SUCCESS) {
                    if (rc >= slice.len) return;
                    slice = slice[rc..];
                } else if (err != .AGAIN and err != .INTR) {
                    return;
                }
            }
            const remaining = s.pty_out_q.items.len - s.pty_out_off;
            if (remaining + slice.len > 64 * 1024) return;
            s.pty_out_q.appendSlice(self.gpa, slice) catch {};
        }

        fn queuePtyOut(self: *Self, data: []const u8) void {
            self.queueSurfaceOut(self.activeSurface(), data);
        }

        fn flushSurfaceOut(s: *Surface) void {
            if (s.pty_fd < 0) return;
            while (s.pty_out_off < s.pty_out_q.items.len) {
                const rem = s.pty_out_q.items[s.pty_out_off..];
                const rc = linux.write(s.pty_fd, rem.ptr, rem.len);
                const err = linux.errno(rc);
                if (err == .SUCCESS) {
                    if (rc == 0) break;
                    s.pty_out_off += rc;
                } else if (err == .INTR) {
                    continue;
                } else if (err == .AGAIN) {
                    break;
                } else {
                    s.pty_out_q.clearRetainingCapacity();
                    s.pty_out_off = 0;
                    return;
                }
            }
            if (s.pty_out_off >= s.pty_out_q.items.len) {
                s.pty_out_q.clearRetainingCapacity();
                s.pty_out_off = 0;
            }
        }

        fn flushPtyOut(self: *Self) void {
            flushSurfaceOut(self.activeSurface());
        }

        // -- tab lifecycle ----------------------------------------------------

        /// Push the active tab's OSC title to the xdg toplevel.
        fn updateWindowTitle(self: *Self) void {
            if (self.toplevel == null) return;
            var zbuf: [257:0]u8 = undefined;
            const tlen = @min(self.ctx.title_len, 256);
            @memcpy(zbuf[0..tlen], self.ctx.title[0..tlen]);
            zbuf[tlen] = 0;
            c.wl_proxy_marshal(@ptrCast(self.toplevel), P.xdg_toplevel.SET_TITLE, zbuf[0..tlen :0].ptr);
        }

        /// Apply the runtime theme to a fresh context (mirrors open()).
        fn themeCtx(self: *Self, ctx: *context_mod.Context(cfg)) void {
            if (self.runtime_cfg.bg) |color| ctx.setBaseBg(color);
            if (self.runtime_cfg.fg) |color| ctx.setBaseFg(color);
            if (self.runtime_cfg.cursor_color) |color| ctx.setBaseCursor(color);
            if (self.runtime_cfg.cursor_text_color) |color| ctx.setBaseCursorText(color);
            for (self.runtime_cfg.palette, 0..) |entry, i| {
                if (entry) |color| ctx.setBasePalette(@intCast(i), color);
            }
            ctx.blink_enabled = self.cursor_blink;
            ctx.base_cursor_style = self.cursor_style;
            ctx.cell_w_px = @intCast(@max(1, self.cell_w));
            ctx.cell_h_px = @intCast(@max(1, self.cell_h));
        }

        /// Re-target the window to tab `new_idx`. `park_old` saves the
        /// outgoing tab's interaction state (switch); false discards it
        /// (the active tab was closed). Two swaps route the live fields
        /// through the parking slots — see surface.zig.
        fn enterTab(self: *Self, new_idx: usize, park_old: bool) void {
            const win_focused = self.ctx.focused;
            self.mouse_axis_pending = 0;
            if (park_old) {
                const old_s = self.activeSurface();
                const cc = self.ptrCell(self.ptr_sx, self.ptr_sy);
                self.releaseAllMouseButtons(cc.col, cc.row);
                old_s.ctx.cwd_cb = null;
                old_s.ctx.cwd_cb_user = null;
                self.ctx.setFocus(false);
                self.swapUi(old_s);
            } else {
                self.mouse_buttons = 0;
                self.last_mouse_cell = null;
                self.discardActiveUi();
            }
            self.tabs.active = new_idx;
            self.swapUi(self.activeSurface());
            self.ctx = &self.activeSurface().ctx;
            self.ctx.setFocus(win_focused);
            self.postActivate();
        }

        /// Settle window-shared state onto the newly active tab: drop stale
        /// overlays, snap flow (no cross-tab glide), re-target IME/repeat,
        /// re-fit the grid, refresh title/cwd/cursor and force a full frame.
        fn postActivate(self: *Self) void {
            const s = self.activeSurface();
            self.sync_frame_deadline_ms = 0;
            s.activity = false;
            s.ctx.onCwdChange(cwdChanged, null);
            self.clearHover();
            if (cfg.find and self.find_active and (self.ctx.alt_active or self.ctx.mouse_mode != .off)) self.closeFind();
            if (cfg.copy_mode and self.copy_active and self.ctx.alt_active) self.exitCopyMode();
            self.flow = .{};
            self.flow.snapView(@min(self.ctx.grid.view_offset, self.ctx.grid.sb_len));
            self.last_overlay = 0;
            self.last_cur_rect = null;
            self.csd_sig = 0;
            self.repeatDisarm();
            if (cfg.ime) {
                const had_focus = self.ime.focused;
                self.imeDisable();
                if (had_focus) {
                    self.ime.focused = true;
                    self.imeEnable();
                }
            }
            // Re-fit every tab: the active one may have flipped alt-screen
            // (different padding) or missed a resize, and adding/removing a
            // tab can change the chrome height (auto tab bar) for all tabs.
            self.resizeAllTabs();
            self.updateMinSize();
            self.ctx.grid.markAllDirty();
            self.updateWindowTitle();
            publishCwd(self.curCwd());
            self.refreshCursor();
            self.needs_render = true;
        }

        fn activateTab(self: *Self, idx: usize) void {
            if (idx >= self.tabs.count() or idx == self.tabs.active) return;
            self.enterTab(idx, true);
        }

        fn cycleTab(self: *Self, dir: i32) void {
            if (self.tabs.cycleTarget(dir)) |t| self.enterTab(t, true);
        }

        fn gotoTab(self: *Self, one_based: usize) void {
            if (self.tabs.gotoTarget(one_based)) |t| self.activateTab(t);
        }

        fn moveTab(self: *Self, dir: i32) void {
            const n = self.tabs.count();
            if (n < 2) return;
            const from = self.tabs.active;
            const to: usize = @intCast(std.math.clamp(@as(i64, @intCast(from)) + dir, 0, @as(i64, @intCast(n)) - 1));
            if (to == from) return;
            self.tabs.move(self.gpa, from, to);
            self.csd_sig = 0;
            self.needs_render = true;
        }

        /// Spawn a shell in a new tab, inheriting the active tab's cwd
        /// (Ghostty parity) unless tab-inherit-cwd is off.
        fn newTab(self: *Self) void {
            if (!cfg.tabs) return;
            const s = Surface.init(self.gpa) catch return;
            self.themeCtx(&s.ctx);
            s.ctx.cell_w_px = @intCast(@max(1, self.cell_w));
            s.ctx.cell_h_px = @intCast(@max(1, self.cell_h));
            const dims = self.gridDimsFor(s);
            s.ctx.resize(dims.cols, dims.rows);

            var cwd_buf: [4096:0]u8 = undefined;
            var start_cwd: ?[]const u8 = self.startup_cwd;
            if (self.runtime_cfg.tab_inherit_cwd orelse cfg.tab_inherit_cwd) {
                const cur = self.curCwd();
                if (cur.len > 0 and session_mod.validPath(cur) and session_mod.isDir(cur)) {
                    const n = @min(cur.len, cwd_buf.len - 1);
                    @memcpy(cwd_buf[0..n], cur[0..n]);
                    cwd_buf[n] = 0;
                    start_cwd = cwd_buf[0..n :0];
                }
            }

            const term_value = self.term orelse cfg.term_env;
            const term = self.gpa.dupeSentinel(u8, term_value, 0) catch {
                s.deinit(self.gpa);
                return;
            };
            defer self.gpa.free(term);
            const pty_px = self.ptyPixels(s.ctx.grid.cols, s.ctx.grid.rows);
            const shell_override: ?[]const u8 = self.runtime_cfg.shell orelse (if (cfg.shell.len > 0) cfg.shell else null);
            const login_sh = self.runtime_cfg.login_shell orelse cfg.login_shell;
            const child = pty_mod.spawnShell(
                s.ctx.grid.cols,
                s.ctx.grid.rows,
                pty_px.w,
                pty_px.h,
                term,
                shell_override,
                login_sh,
                start_cwd,
            ) catch {
                s.deinit(self.gpa);
                return;
            };
            s.pty_pid = child.pid;
            s.pty_fd = child.fd;
            s.ctx.onWrite(ptyWrite, @ptrFromInt(@as(usize, @intCast(child.fd))));
            s.ctx.onClipboardWrite(ptyClipboardWrite, self);
            const idx = self.tabs.add(self.gpa, s) catch {
                s.deinit(self.gpa);
                return;
            };
            self.enterTab(idx, true);
        }

        /// --hold: the child exited, but the window stays. Close the PTY,
        /// reap the child and leave the tab (and its scrollback) on screen.
        fn detachPty(self: *Self, s: *Surface) void {
            if (s.pty_fd >= 0) {
                // Drain output the child printed before exiting so fast
                // commands (zinc -H -e echo hi) keep their final lines.
                // The master fd is nonblocking; stop at EAGAIN/EOF/EIO.
                var drain_buf: [16384]u8 = undefined;
                var drains: usize = 0;
                while (drains < 64) : (drains += 1) {
                    var rrc = linux.read(s.pty_fd, &drain_buf, drain_buf.len);
                    while (linux.errno(rrc) == .INTR) rrc = linux.read(s.pty_fd, &drain_buf, drain_buf.len);
                    if (linux.errno(rrc) != .SUCCESS or rrc == 0) break;
                    // No short-read break: PTY masters return short chunks
                    // (tty buffer sized) while more output is still queued.
                    s.ctx.parse(drain_buf[0..rrc]);
                }
                _ = linux.close(s.pty_fd);
                s.pty_fd = -1;
            }
            surface_mod.terminateChild(s.pty_pid);
            s.pty_pid = 0;
            s.pty_out_q.clearRetainingCapacity();
            s.pty_out_off = 0;
            s.activity = false;
            s.ctx.endSyncOutput();
            s.ctx.parse("\r\n[process exited]\r\n");
            self.needs_render = true;
        }

        /// Close a tab: reap its shell, free its context, and re-target the
        /// window to a neighbor when the active tab dies. Last tab exits.
        fn closeTab(self: *Self, idx: usize) void {
            if (idx >= self.tabs.count()) return;
            const s = self.tabs.items.items[idx];
            const was_active = idx == self.tabs.active;
            const win_focused = self.ctx.focused;
            _ = self.tabs.remove(idx);
            if (self.close_confirm) |cf| switch (cf) {
                .tab => |cidx| {
                    if (cidx == idx) {
                        self.close_confirm = null;
                        self.close_confirm_hover = .none;
                    } else if (idx < cidx) {
                        self.close_confirm = .{ .tab = cidx - 1 };
                    }
                },
                .window => {},
            };
            if (self.tabs.count() == 0) {
                s.deinit(self.gpa);
                self.running = false;
                return;
            }
            if (was_active) {
                self.discardActiveUi();
                self.swapUi(self.activeSurface());
                self.ctx = &self.activeSurface().ctx;
                self.ctx.setFocus(win_focused);
                self.postActivate();
            } else {
                // Closing a background tab can hide the auto tab bar: re-fit.
                self.resizeAllTabs();
                self.updateMinSize();
                self.csd_sig = 0;
                self.needs_render = true;
            }
            s.deinit(self.gpa);
        }

        fn tabConfirmEnabled(self: *const Self) bool {
            return self.runtime_cfg.tab_close_confirm orelse cfg.tab_close_confirm;
        }

        fn requestCloseTab(self: *Self, idx: usize) void {
            if (idx >= self.tabs.count()) return;
            if (self.tabConfirmEnabled() and self.tabs.items.items[idx].hasRunningCommand()) {
                self.close_confirm = .{ .tab = idx };
                self.close_confirm_hover = .none;
                self.ctx.grid.markAllDirty();
                self.refreshCursor();
                self.needs_render = true;
                return;
            }
            self.closeTab(idx);
        }

        fn requestCloseWindow(self: *Self) void {
            if (self.tabConfirmEnabled()) {
                for (self.tabs.items.items) |s| {
                    if (s.hasRunningCommand()) {
                        self.close_confirm = .{ .window = {} };
                        self.close_confirm_hover = .none;
                        self.ctx.grid.markAllDirty();
                        self.refreshCursor();
                        self.needs_render = true;
                        return;
                    }
                }
            }
            self.running = false;
        }

        fn confirmClose(self: *Self) void {
            const cf = self.close_confirm orelse return;
            self.close_confirm = null;
            self.close_confirm_hover = .none;
            self.ctx.grid.markAllDirty();
            self.refreshCursor();
            switch (cf) {
                .tab => |i| self.closeTab(i),
                .window => self.running = false,
            }
        }

        fn cancelClose(self: *Self) void {
            self.close_confirm = null;
            self.close_confirm_hover = .none;
            self.ctx.grid.markAllDirty();
            self.refreshCursor();
            self.needs_render = true;
        }

        /// Spawn a separate zinc process (new window), reusing the shared
        /// cwd handoff for session-inherit-cwd.
        fn newWindow(self: *Self) void {
            publishCwd(self.curCwd());
            const prog: [*:0]const u8 = "/proc/self/exe";
            const argv: [*:null]const ?[*:0]const u8 = &.{ prog, null };
            pty_mod.spawnArgv(prog, argv);
        }

        fn setTabHover(self: *Self, h: tabbar_mod.Hit) void {
            var nh: ?usize = null;
            var nch: ?usize = null;
            var nph = false;
            switch (h) {
                .tab => |i| nh = i,
                .close => |i| {
                    nh = i;
                    nch = i;
                },
                .plus => nph = true,
                .none => {},
            }
            if (nh != self.tab_hover or nch != self.tab_close_hover or nph != self.tab_plus_hover) {
                self.tab_hover = nh;
                self.tab_close_hover = nch;
                self.tab_plus_hover = nph;
                self.needs_render = true;
            }
        }

        fn clearTabHover(self: *Self) void {
            if (self.tab_hover != null or self.tab_close_hover != null or self.tab_plus_hover) {
                self.tab_hover = null;
                self.tab_close_hover = null;
                self.tab_plus_hover = false;
                self.needs_render = true;
            }
        }

        /// True when a pointer at (px, py) is over the tab strip (merged CSD
        /// row excludes the window-control area on the right).
        fn overTabStrip(self: *const Self, tl: tabbar_mod.Layout, px: i32, py: i32) bool {
            return py >= tl.y0 and py < tl.y0 + tl.h and (!self.csd_mode or px < self.width - self.csdBtnW() * 3);
        }

        fn blitBarCp(self: *Self, cp: u21, fg: u32, x: i32, y: u32, W: u32, H: u32, dmg: *software.Damage) void {
            const g = self.glyphFor(cp, .regular) orelse return;
            const gdmg = if (g.lcd)
                software.blitLcdGlyph(self.pool_pixels, W, H, self.atlas.pixels, self.atlas.size, g.x, g.y, g.w, g.h, g.xoff, g.yoff, x, @as(i32, @intCast(y)) + self.ascent, fg, self.gammaCache())
            else
                software.blitGlyph(self.pool_pixels, W, H, self.atlas.pixels, self.atlas.size, g.x, g.y, g.w, g.h, g.xoff, g.yoff, x, @as(i32, @intCast(y)) + self.ascent, fg, self.gammaCache());
            dmgMerge(dmg, gdmg);
        }

        fn drawBarTextClipped(self: *Self, text: []const u8, fg: u32, x0: i32, y: u32, cw: i32, W: u32, H: u32, max_x: ?i32, dmg: *software.Damage) void {
            var x = x0;
            for (text) |b| {
                if (max_x) |lim| {
                    if (x + cw > lim) break;
                }
                self.blitBarCp(b, fg, x, y, W, H, dmg);
                x += cw;
            }
        }

        fn drawBarText(self: *Self, text: []const u8, fg: u32, x0: i32, y: u32, cw: i32, ch: i32, W: u32, H: u32, dmg: *software.Damage) void {
            _ = ch;
            self.drawBarTextClipped(text, fg, x0, y, cw, W, H, null, dmg);
        }

        /// UTF-8 bar text (tab titles come from OSC 0/2 and may be non-ASCII).
        /// Advances one cell per codepoint, stopping cleanly before `max_x`.
        fn drawBarTextUtf8Clipped(self: *Self, text: []const u8, fg: u32, x0: i32, y: u32, cw: i32, W: u32, H: u32, max_x: ?i32, dmg: *software.Damage) void {
            var x = x0;
            var i: usize = 0;
            while (i < text.len) {
                const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
                    i += 1;
                    continue;
                };
                if (len == 0 or i + len > text.len) break;
                const cp = std.unicode.utf8Decode(text[i..][0..len]) catch {
                    i += len;
                    continue;
                };
                i += len;
                if (cp < 0x20) continue;
                if (max_x) |lim| {
                    if (x + cw > lim) break;
                }
                self.blitBarCp(cp, fg, x, y, W, H, dmg);
                x += cw;
            }
        }

        fn premultArgb(rgb: u32, a: u8) u32 {
            const aa: u32 = a;
            const r = (((rgb >> 16) & 0xFF) * aa + 127) / 255;
            const g = (((rgb >> 8) & 0xFF) * aa + 127) / 255;
            const b = ((rgb & 0xFF) * aa + 127) / 255;
            return (aa << 24) | (r << 16) | (g << 8) | b;
        }

        fn uiTheme(self: *const Self) menu_mod.Theme {
            return menu_mod.Theme.fromTerminal(self.ctx.bg, self.ctx.fg, &self.ctx.palette);
        }

        fn chromeAlpha(self: *const Self, boost: u8) u8 {
            return @intCast(@max(@as(u16, self.bg_opacity), @min(255, @as(u16, self.bg_opacity) + boost)));
        }

        fn dmgMergeBox(dmg: *software.Damage, W: u32, H: u32, rx: i32, ry: i32, rw: i32, rh: i32) void {
            const x0 = @max(rx, 0);
            const y0 = @max(ry, 0);
            const x1 = @min(rx + rw, @as(i32, @intCast(W)));
            const y1 = @min(ry + rh, @as(i32, @intCast(H)));
            if (x0 < x1 and y0 < y1) {
                dmgMerge(dmg, .{
                    .x = @intCast(x0),
                    .y = @intCast(y0),
                    .w = @intCast(x1 - x0),
                    .h = @intCast(y1 - y0),
                });
            }
        }

        fn fillRoundedDmg(
            self: *Self,
            W: u32,
            H: u32,
            rx: i32,
            ry: i32,
            rw: i32,
            rh: i32,
            radius: u8,
            fill_rgb: u32,
            fill_op: u8,
            border_rgb: u32,
            border_op: u8,
            sheen: bool,
            dmg: *software.Damage,
        ) void {
            if (rw <= 0 or rh <= 0 or W == 0 or H == 0) return;
            software.fillRoundedRectPremult(self.pool_pixels, W, H, rx, ry, rw, rh, radius, fill_rgb, fill_op, border_rgb, border_op, sheen, null);
            dmgMergeBox(dmg, W, H, rx, ry, rw, rh);
        }

        fn fillDitherDmg(
            self: *Self,
            W: u32,
            H: u32,
            rx: i32,
            ry: i32,
            rw: i32,
            rh: i32,
            radius: u8,
            c0_rgb: u32,
            c0_op: u8,
            c1_rgb: u32,
            c1_op: u8,
            cell_px: u8,
            clip: ?software.LayerClip,
            dmg: *software.Damage,
        ) void {
            if (rw <= 0 or rh <= 0 or W == 0 or H == 0) return;
            software.fillDitherRectPremult(self.pool_pixels, W, H, rx, ry, rw, rh, radius, c0_rgb, c0_op, c1_rgb, c1_op, false, true, cell_px, 0, clip);
            dmgMergeBox(dmg, W, H, rx, ry, rw, rh);
        }

        /// Tab title for a tab index: OSC title, else "zinc".
        fn tabTitle(self: *const Self, idx: usize) []const u8 {
            const s = self.tabs.items.items[idx];
            return if (s.ctx.title_len > 0) s.ctx.title[0..s.ctx.title_len] else "zinc";
        }

        /// Draw the tab strip (merged into the CSD header row, or standalone),
        /// matching dither-sdk's underline indicator in the live TTY accent.
        fn drawTabBar(self: *Self, W: u32, H: u32, dmg: *software.Damage) void {
            const tl = self.tabLayout() orelse return;
            const sh: u32 = @intCast(tl.h);
            const sc: u32 = @intCast(self.intScale());
            const th = self.uiTheme();
            const strip_a = self.chromeAlpha(20);
            const strip_rgb = menu_mod.Theme.mixRgb(self.ctx.bg & 0xFFFFFF, th.tray_bg, 148);
            if (!self.csd_mode) {
                // Standalone frosted/themed strip + hairline divider (CSD header
                // already paints its own background when merged).
                software.fillRect(self.pool_pixels, W, H, 0, 0, W, sh, premultArgb(strip_rgb, strip_a), dmg);
                if (sh > sc) {
                    software.fillRect(self.pool_pixels, W, H, 0, sh - sc, W, sc, premultArgb(th.divider, @max(strip_a, 210)), dmg);
                }
            }
            const cw = self.cell_w;
            const ch = self.cell_h;
            const btn_rad: u8 = @intCast(std.math.clamp(self.scalePx(5), 3, 10));
            const cell_px: u8 = @intCast(std.math.clamp(self.scalePx(2), 1, 6));
            const max_tabs_x = @min(@as(i32, @intCast(W)), tl.plus.x - tl.gap);
            var i: usize = 0;
            while (i < tl.n) : (i += 1) {
                const r = tl.tabRect(i);
                if (r.x >= max_tabs_x) break;
                const is_active = i == self.tabs.active;
                const is_hover = self.tab_hover == i;
                const rx: i32 = @max(0, r.x);
                const rw: i32 = @max(0, @min(r.w, max_tabs_x - rx));
                if (rw == 0) continue;
                if (is_hover) {
                    // Flat full-slot hover: whole tab column (half the gap on
                    // each side so neighbours meet), top edge down to the divider.
                    const half_gap = @divFloor(tl.gap, 2);
                    const hx0 = @max(0, rx - half_gap);
                    const hx1 = @min(max_tabs_x, rx + rw + half_gap);
                    const hy0 = @max(0, r.y);
                    const hy1 = r.y + r.h - @as(i32, @intCast(sc));
                    if (hx1 > hx0 and hy1 > hy0) {
                        software.fillRectBlend(self.pool_pixels, W, H, hx0, hy0, @intCast(hx1 - hx0), @intCast(hy1 - hy0), th.row_hover, if (is_active) 120 else 175, dmg);
                    }
                }
                // Active tab: Bayer 4x4 underline flare in the TTY accent along
                // the bottom divider (dither-sdk Traffic/Errors/Latency look).
                if (is_active) {
                    const ind_pad = self.scalePx(4);
                    const ind_w = @max(self.scalePx(12), rw - ind_pad * 2);
                    const ind_x = rx + @divFloor(rw - ind_w, 2);
                    const ind_h = @min(tl.h - @as(i32, @intCast(sc)) - 2, @max(@as(i32, cell_px) * 3, self.scalePx(7)));
                    const bot_y = r.y + r.h - @as(i32, @intCast(sc));
                    if (ind_h > 0 and bot_y > ind_h) {
                        self.fillDitherDmg(W, H, ind_x, bot_y - ind_h, ind_w, ind_h, 0, 0, 0, th.accent, 225, cell_px, null, dmg);
                    }
                    if (bot_y >= 0) {
                        software.fillRect(self.pool_pixels, W, H, @intCast(@max(0, ind_x)), @intCast(bot_y), @intCast(@max(1, ind_w)), sc, 0xFF000000 | th.accent_hi, dmg);
                    }
                }
                // Subtle circular accent pip for unseen background output.
                const has_dot = !is_active and self.tabs.items.items[i].activity;
                if (has_dot) {
                    const dot_sz = @max(4, self.scalePx(5));
                    const dot_x = r.x + self.scalePx(8);
                    const dot_y = r.y + @divFloor(r.h - dot_sz, 2);
                    if (dot_x + dot_sz <= max_tabs_x) {
                        self.fillRoundedDmg(W, H, dot_x, dot_y, dot_sz, dot_sz, @intCast(@divFloor(dot_sz, 2)), th.accent_hi, 240, 0, 0, false, dmg);
                    }
                }
                const text_x = tl.textStartX(i, has_dot);
                const text_lim = tl.textMaxX(i);
                // Title (ellipsized cleanly inside `text_x .. text_lim`).
                if (cw > 0 and ch > 0 and text_x < text_lim) {
                    const title = self.tabTitle(i);
                    const maxc = tl.titleCharsFor(cw, has_dot);
                    var count: usize = 0;
                    var j: usize = 0;
                    var prev_j: usize = 0;
                    var truncated = false;
                    while (j < title.len) {
                        const l = std.unicode.utf8ByteSequenceLength(title[j]) catch 1;
                        if (l == 0 or j + l > title.len) break;
                        if (count == maxc) {
                            truncated = true;
                            break;
                        }
                        prev_j = j;
                        count += 1;
                        j += l;
                    }
                    const fg: u32 = 0xFF000000 | (if (is_active) th.accent_hi else if (is_hover) th.title_fg else th.tab_fg);
                    const ty: u32 = @intCast(@max(0, r.y + @divFloor(r.h - ch, 2)));
                    if (!truncated) {
                        self.drawBarTextUtf8Clipped(title[0..j], fg, text_x, ty, cw, W, H, text_lim, dmg);
                    } else if (maxc >= 2) {
                        const shown_end = prev_j;
                        const prefix_cells: i32 = @intCast(count - 1);
                        self.drawBarTextUtf8Clipped(title[0..shown_end], fg, text_x, ty, cw, W, H, text_lim, dmg);
                        self.drawBarTextUtf8Clipped("\u{2026}", fg, text_x + prefix_cells * cw, ty, cw, W, H, text_lim, dmg);
                    } else if (maxc == 1) {
                        self.drawBarTextUtf8Clipped("\u{2026}", fg, text_x, ty, cw, W, H, text_lim, dmg);
                    }
                }
                // Close affordance on active/hovered tabs (wide enough).
                if (tl.hasClose() and (is_active or is_hover)) {
                    const cr = tl.closeRect(i);
                    if (cr.x + cr.w <= max_tabs_x) {
                        const close_hover = self.tab_close_hover == i;
                        if (close_hover) {
                            self.fillRoundedDmg(W, H, cr.x, cr.y, cr.w, cr.h, btn_rad, th.danger, 72, th.danger, 165, false, dmg);
                        }
                        const col: u32 = 0xFF000000 | (if (close_hover) th.title_fg else th.muted_fg);
                        self.drawCsdIcon(.close, cr.x + @divFloor(cr.w, 2), cr.y + @divFloor(cr.h, 2), col, W, H, dmg);
                    }
                }
            }
            // Rounded "+" new-tab button.
            const p = tl.plus;
            if (self.tab_plus_hover) {
                self.fillRoundedDmg(W, H, p.x, p.y, p.w, p.h, btn_rad, th.tile_hover, 220, th.card_border, 170, false, dmg);
            }
            const pc: u32 = 0xFF000000 | (if (self.tab_plus_hover) th.title_fg else th.tab_fg);
            const pcx = p.x + @divFloor(p.w, 2);
            const pcy = p.y + @divFloor(p.h, 2);
            const arm = self.scalePx(5);
            const span: u32 = @intCast(arm * 2 + @as(i32, @intCast(sc)));
            software.fillRect(self.pool_pixels, W, H, @intCast(@max(0, pcx - arm)), @intCast(@max(0, pcy)), span, sc, pc, dmg);
            software.fillRect(self.pool_pixels, W, H, @intCast(@max(0, pcx)), @intCast(@max(0, pcy - arm)), sc, span, pc, dmg);
        }

        /// Close-confirm dialog geometry: HiDPI-scaled centered card with a
        /// dither-sdk style footer (compact `md` buttons, right-aligned).
        fn confirmLayout(self: *const Self) struct { box: tabbar_mod.Rect, yes: tabbar_mod.Rect, no: tabbar_mod.Rect } {
            const cw = self.cell_w;
            const pad = self.scalePx(20);
            const gap = self.scalePx(8);
            const btn_h: i32 = @max(self.scalePx(36), self.cell_h + self.scalePx(14));
            // Equal-width buttons sized for the longer label ("Cancel") + px-4.
            const want_btn_w: i32 = @max(self.scalePx(88), 6 * cw + self.scalePx(32));
            const max_w = @max(self.scalePx(240), self.width - self.scalePx(40));
            const want_w = @max(@max(self.scalePx(380), 37 * cw + pad * 2), want_btn_w * 2 + gap + pad * 2);
            const bw: i32 = @min(want_w, max_w);
            const btn_w: i32 = @max(1, @min(want_btn_w, @divFloor(bw - pad * 2 - gap, 2)));
            const bh: i32 = pad + self.cell_h * 2 + self.scalePx(6) + self.scalePx(20) + btn_h + pad;
            const bx = @divFloor(self.width - bw, 2);
            const by = @divFloor(self.height - bh, 2);
            const btn_y = by + bh - pad - btn_h;
            const yes_x = bx + bw - pad - btn_w;
            return .{
                .box = .{ .x = bx, .y = by, .w = bw, .h = bh },
                .no = .{ .x = yes_x - gap - btn_w, .y = btn_y, .w = btn_w, .h = btn_h },
                .yes = .{ .x = yes_x, .y = btn_y, .w = btn_w, .h = btn_h },
            };
        }

        /// dither-sdk `DitherButton` (gradient fill) in a given ink (the TTY accent):
        /// `filled` = lit bevel (light dithered down from the top, shade
        /// dithered up from the bottom, dark hairline); `outline` = 9% tint,
        /// sparse bottom ramp, 55% hairline. Hover adds the longer highlight
        /// (filled) or denser ramp (outline). One pass into `pool_pixels`.
        fn drawDitherButton(self: *Self, W: u32, H: u32, r: tabbar_mod.Rect, filled: bool, hover: bool, ink: u32, dmg: *software.Damage) void {
            const cell: i32 = std.math.clamp(self.scalePx(2), 1, 8);
            const rows: f32 = @floatFromInt(@max(1, @divFloor(r.h, cell)));
            const cells = struct {
                fn of(n: f32, share: f32) u16 {
                    return @intFromFloat(@max(2.0, @round(n * share)));
                }
            }.of;
            var ramps: [3]software.DitherRamp = undefined;
            var n: usize = 0;
            var spec: software.DitherButton = .{
                .x = r.x,
                .y = r.y,
                .w = r.w,
                .h = r.h,
                .radius = @intCast(std.math.clamp(self.scalePx(9), 3, 24)),
                .cell_px = @intCast(cell),
                .base_rgb = ink,
                .base_op = 255,
                .ramps = &.{},
                .edge_rgb = ink,
                .edge_op = 255,
                .edge_px = @intCast(std.math.clamp(self.scalePx(1), 1, 4)),
            };
            if (filled) {
                const light = software.oklabMix(ink, 0xFFFFFF, 0.42);
                const dark = software.oklabMix(ink, 0x000000, 0.48);
                ramps[n] = .{ .rgb = dark, .top = false, .from = 1, .fade = cells(rows, 0.5) };
                n += 1;
                ramps[n] = .{ .rgb = light, .top = true, .from = 1, .fade = cells(rows, 0.2) };
                n += 1;
                if (hover) {
                    ramps[n] = .{ .rgb = light, .top = true, .from = 1, .fade = cells(rows, 0.72) };
                    n += 1;
                }
                spec.edge_rgb = software.oklabMix(ink, 0x000000, 0.30);
            } else {
                spec.base_op = 23; // color-mix(ink 9%, transparent)
                ramps[n] = .{ .rgb = ink, .top = false, .from = 0.5, .fade = cells(rows, 0.55) };
                n += 1;
                if (hover) {
                    ramps[n] = .{ .rgb = ink, .op = 179, .top = false, .from = 0.75, .to = 0.0625, .fade = cells(rows, 0.9) };
                    n += 1;
                }
                spec.edge_op = 140; // ink 55%
            }
            spec.ramps = ramps[0..n];
            software.drawDitherButtonPremult(self.pool_pixels, W, H, spec);
            dmgMergeBox(dmg, W, H, r.x, r.y, r.w, r.h);
        }

        fn drawCloseConfirm(self: *Self, W: u32, H: u32, dmg: *software.Damage) void {
            if (self.close_confirm == null) return;
            const l = self.confirmLayout();
            const th = self.uiTheme();
            const card_rad: u8 = @intCast(std.math.clamp(self.scalePx(12), 6, 18));
            software.fillRectBlend(self.pool_pixels, W, H, 0, 0, @intCast(W), @intCast(H), th.scrim_bg, 0x82, dmg);
            self.fillRoundedDmg(W, H, l.box.x, l.box.y, l.box.w, l.box.h, card_rad, th.card_bg, 248, th.card_border, 235, true, dmg);

            // Same live TTY accent the Escape/settings UI uses for primary actions.
            const ink = th.accent;
            self.drawDitherButton(W, H, l.no, false, self.close_confirm_hover == .cancel, ink, dmg);
            self.drawDitherButton(W, H, l.yes, true, self.close_confirm_hover == .close, ink, dmg);

            const cw = self.cell_w;
            const ch = self.cell_h;
            if (cw > 0 and ch > 0) {
                const pad = self.scalePx(20);
                const box_lim = l.box.x + l.box.w - pad;
                const msg = switch (self.close_confirm.?) {
                    .tab => "Close this tab? A command is running.",
                    .window => "Close window? A command is running.",
                };
                self.drawBarTextClipped(msg, 0xFF000000 | th.title_fg, l.box.x + pad, @intCast(@max(0, l.box.y + pad)), cw, W, H, box_lim, dmg);
                self.drawBarTextClipped("Enter: close   Esc: cancel", 0xFF000000 | th.muted_fg, l.box.x + pad, @intCast(@max(0, l.box.y + pad + ch + self.scalePx(6))), cw, W, H, box_lim, dmg);
                const Lbl = struct { r: tabbar_mod.Rect, text: []const u8, fg: u32 };
                // Filled label uses the accent's contrast ink (as settings' primary buttons).
                const lbls = [_]Lbl{
                    .{ .r = l.no, .text = "Cancel", .fg = th.title_fg },
                    .{ .r = l.yes, .text = "Close", .fg = th.accent_fg },
                };
                for (lbls) |b| {
                    const tw: i32 = @as(i32, @intCast(b.text.len)) * cw;
                    const tx = b.r.x + @max(self.scalePx(6), @divFloor(b.r.w - tw, 2));
                    const ty = b.r.y + @divFloor(b.r.h - ch, 2);
                    self.drawBarTextClipped(b.text, 0xFF000000 | b.fg, tx, @intCast(@max(0, ty)), cw, W, H, b.r.x + b.r.w - self.scalePx(4), dmg);
                }
            }
        }

        fn drawCsdIcon(self: *Self, icon: CsdIcon, cx: i32, cy: i32, col: u32, W: u32, H: u32, dmg: *software.Damage) void {
            const sc: i32 = self.intScale();
            const scu: u32 = @intCast(sc);
            switch (icon) {
                .close => {
                    var i: i32 = -4 * sc;
                    while (i <= 4 * sc) : (i += 1) {
                        const px1 = cx + i;
                        const py1 = cy + i;
                        const px2 = cx + i;
                        const py2 = cy - i;
                        if (px1 >= 0 and py1 >= 0) software.fillRect(self.pool_pixels, W, H, @intCast(px1), @intCast(py1), scu, scu, col, dmg);
                        if (px2 >= 0 and py2 >= 0) software.fillRect(self.pool_pixels, W, H, @intCast(px2), @intCast(py2), scu, scu, col, dmg);
                    }
                },
                .maximize => {
                    const sx = cx - 5 * sc;
                    const sy = cy - 5 * sc;
                    const len: u32 = 10 * scu;
                    if (sx >= 0 and sy >= 0) {
                        software.fillRect(self.pool_pixels, W, H, @intCast(sx), @intCast(sy), len, scu, col, dmg);
                        software.fillRect(self.pool_pixels, W, H, @intCast(sx), @intCast(sy + 9 * sc), len, scu, col, dmg);
                        software.fillRect(self.pool_pixels, W, H, @intCast(sx), @intCast(sy), scu, len, col, dmg);
                        software.fillRect(self.pool_pixels, W, H, @intCast(sx + 9 * sc), @intCast(sy), scu, len, col, dmg);
                    }
                },
                .restore => {
                    const bx = cx - 3 * sc;
                    const by = cy - 5 * sc;
                    const len: u32 = 8 * scu;
                    if (bx >= 0 and by >= 0) {
                        software.fillRect(self.pool_pixels, W, H, @intCast(bx), @intCast(by), len, scu, col, dmg);
                        software.fillRect(self.pool_pixels, W, H, @intCast(bx + 7 * sc), @intCast(by), scu, len, col, dmg);
                        software.fillRect(self.pool_pixels, W, H, @intCast(bx), @intCast(by), scu, 3 * scu, col, dmg);
                        software.fillRect(self.pool_pixels, W, H, @intCast(bx + 5 * sc), @intCast(by + 7 * sc), 3 * scu, scu, col, dmg);
                    }
                    const fx = cx - 5 * sc;
                    const fy = cy - 3 * sc;
                    if (fx >= 0 and fy >= 0) {
                        software.fillRect(self.pool_pixels, W, H, @intCast(fx), @intCast(fy), len, scu, col, dmg);
                        software.fillRect(self.pool_pixels, W, H, @intCast(fx), @intCast(fy + 7 * sc), len, scu, col, dmg);
                        software.fillRect(self.pool_pixels, W, H, @intCast(fx), @intCast(fy), scu, len, col, dmg);
                        software.fillRect(self.pool_pixels, W, H, @intCast(fx + 7 * sc), @intCast(fy), scu, len, col, dmg);
                    }
                },
                .minimize => {
                    const sx = cx - 5 * sc;
                    const sy = cy;
                    if (sx >= 0 and sy >= 0) {
                        software.fillRect(self.pool_pixels, W, H, @intCast(sx), @intCast(sy), 10 * scu, 2 * scu, col, dmg);
                    }
                },
            }
        }

        fn renderCsd(self: *Self, W: u32, H: u32, dmg: *software.Damage) void {
            const hh = self.headerHeight();
            if (hh == 0 or W == 0 or H == 0) return;
            const sc: u32 = @intCast(self.intScale());
            const th = self.uiTheme();
            const strip_a = self.chromeAlpha(20);
            const strip_rgb = menu_mod.Theme.mixRgb(self.ctx.bg & 0xFFFFFF, th.tray_bg, 148);

            // 1. Header background derived from live TTY palette
            software.fillRect(self.pool_pixels, W, H, 0, 0, W, hh, premultArgb(strip_rgb, strip_a), dmg);

            // 2. Bottom divider
            if (hh > sc) {
                software.fillRect(self.pool_pixels, W, H, 0, hh - sc, W, sc, premultArgb(th.divider, @max(strip_a, 210)), dmg);
            }

            // 3. Window title text (the tab strip replaces it when shown)
            const title_slice: []const u8 = if (self.ctx.title_len > 0)
                self.ctx.title[0..self.ctx.title_len]
            else
                "zinc";

            const cw = self.cell_w;
            const ch = self.cell_h;
            const btn_w: u32 = @intCast(self.csdBtnW());
            if (cw > 0 and ch > 0 and !self.tabBarVisible()) {
                const btn_area: i32 = @intCast(btn_w * 3);
                const avail_w = @as(i32, @intCast(W)) - btn_area - self.scalePx(20);
                const min_tx = self.scalePx(16);
                if (avail_w > 0) {
                    const max_chars: usize = @intCast(@max(0, @divFloor(avail_w, cw)));
                    const show_title = if (title_slice.len > max_chars) title_slice[0..max_chars] else title_slice;
                    const tw = @as(i32, @intCast(show_title.len)) * cw;
                    var tx = @divFloor(@as(i32, @intCast(W)) - tw, 2);
                    if (tx < min_tx) tx = min_tx;
                    if (tx + tw > @as(i32, @intCast(W)) - btn_area) {
                        tx = @max(min_tx, @as(i32, @intCast(W)) - btn_area - tw);
                    }
                    const ty = @max(0, @divFloor(@as(i32, @intCast(hh)) - ch, 2));
                    self.drawBarText(show_title, 0xFF000000 | th.tab_fg, tx, @intCast(ty), cw, ch, W, H, dmg);
                }
            }

            // 4. Window control buttons (Close, Maximize/Restore, Minimize)
            const btn_h: u32 = if (hh > sc) hh - sc else hh;
            const btn_cy: i32 = @as(i32, @intCast(hh / 2));

            // Close button (rightmost: W - 36 .. W)
            if (W >= btn_w) {
                const close_x: u32 = W - btn_w;
                if (self.csd_hover == .close) {
                    software.fillRect(self.pool_pixels, W, H, close_x, 0, btn_w, btn_h, 0xFF000000 | th.danger, dmg);
                }
                const close_col: u32 = 0xFF000000 | (if (self.csd_hover == .close) th.title_fg else th.tab_fg);
                const close_cx: i32 = @as(i32, @intCast(close_x)) + @as(i32, @intCast(btn_w / 2));
                self.drawCsdIcon(.close, close_cx, btn_cy, close_col, W, H, dmg);
            }

            // Maximize button (middle: W - 72 .. W - 36)
            if (W >= btn_w * 2) {
                const max_x: u32 = W - btn_w * 2;
                if (self.csd_hover == .maximize) {
                    software.fillRectBlend(self.pool_pixels, W, H, @intCast(max_x), 0, btn_w, btn_h, th.tile_hover, 0xA0, dmg);
                }
                const max_col: u32 = 0xFF000000 | (if (self.csd_hover == .maximize) th.title_fg else th.tab_fg);
                const max_cx: i32 = @as(i32, @intCast(max_x)) + @as(i32, @intCast(btn_w / 2));
                const max_icon: CsdIcon = if (self.is_maximized) .restore else .maximize;
                self.drawCsdIcon(max_icon, max_cx, btn_cy, max_col, W, H, dmg);
            }

            // Minimize button (left of maximize: W - 108 .. W - 72)
            if (W >= btn_w * 3) {
                const min_x: u32 = W - btn_w * 3;
                if (self.csd_hover == .minimize) {
                    software.fillRectBlend(self.pool_pixels, W, H, @intCast(min_x), 0, btn_w, btn_h, th.tile_hover, 0xA0, dmg);
                }
                const min_col: u32 = 0xFF000000 | (if (self.csd_hover == .minimize) th.title_fg else th.tab_fg);
                const min_cx: i32 = @as(i32, @intCast(min_x)) + @as(i32, @intCast(btn_w / 2));
                self.drawCsdIcon(.minimize, min_cx, btn_cy, min_col, W, H, dmg);
            }
        }

        /// Find number badges: 1-based index as 3x5 micro digits on every
        /// visible match (labels only, toggle with find_match_numbers).
        /// Only on-screen matches are badged, so it stays clean at any
        /// total count; the bar's i/n already covers position.
        fn drawFindNumbers(self: *Self, W: u32, H: u32, px: i32, py: i32, cw: i32, ch: i32, visible_cols: u16, visible_rows: u16, dmg: *software.Damage) void {
            if (!cfg.find or !self.find_numbers or !self.find_active) return;
            if (cw <= 0 or ch <= 0) return;
            const off: usize = @min(self.ctx.grid.view_offset, self.ctx.grid.sb_len);
            const sb: usize = self.ctx.grid.sb_len;
            const base = sb - off; // abs row of visible row 0
            const fg = 0xFF000000 | (self.selection_fg & 0xFFFFFF);
            const pill = self.themed(self.selection_bg & 0xFFFFFF, false);
            const sc: i32 = @max(1, self.find_num_scale) * self.intScale();
            const scu: u8 = @intCast(sc);
            const pad: i32 = sc;
            var k: usize = 0;
            while (k < self.find_vis_n) : (k += 1) {
                const v = self.find_vis[k];
                if (v.m.ecol >= visible_cols) continue;
                if (v.m.erow < base) continue;
                const vis = v.m.erow - base;
                if (vis >= visible_rows) continue;
                const cx: i32 = px + @as(i32, v.m.ecol) * cw;
                const cy: i32 = py + @as(i32, @intCast(vis)) * ch + self.flow.scrollShiftPx(ch);
                // Digit block width, then a padded pill straddling the
                // cell's right edge so the badge sits clearly outside the
                // match text instead of on top of it.
                var nd: usize = 0;
                var tmp: usize = v.idx + 1;
                while (tmp > 0) {
                    nd += 1;
                    tmp /= 10;
                }
                const dw: i32 = @as(i32, @intCast(nd)) * 4 * sc - sc;
                const right = cx + cw + 2;
                const bx = right - dw - pad;
                const by = cy + 1 - pad;
                software.fillRect(self.pool_pixels, W, H, @intCast(@max(0, bx)), @intCast(@max(0, by)), @intCast(dw + pad * 2), @intCast(5 * sc + pad * 2), pill, dmg);
                var num: usize = v.idx + 1;
                var ex = bx + pad + dw;
                const ey = by + pad;
                while (num > 0) {
                    const d: u8 = @intCast(num % 10);
                    ex -= 4 * sc; // 3px digit + 1px gap, scaled
                    const dd = software.drawMicroDigit(self.pool_pixels, W, H, ex, ey, d, fg, scu);
                    dmgMerge(dmg, dd);
                    num /= 10;
                }
            }
        }

        /// Blit one z-tier of kitty placements (0 = below cell bg, i.e.
        /// z < INT32_MIN/2; 1 = below text, z < 0; 2 = above text, z >= 0).
        /// Placements stay sorted by (z_index, img_id) so same-tier overlap
        /// draws the lower id first (spec).
        fn blitImageTier(
            self: *Self,
            tier: u8,
            W: u32,
            H: u32,
            px: i32,
            py: i32,
            cw: i32,
            ch: i32,
            visible_cols: u16,
            visible_rows: u16,
            dmg: *software.Damage,
        ) void {
            if (!cfg.kitty_gfx) return;
            const voff: i32 = @intCast(@min(self.ctx.grid.view_offset, self.ctx.grid.sb_len));
            for (self.ctx.images.placements.items) |pl| {
                const t: u8 = if (pl.z_index < -1073741824) 0 else if (pl.z_index < 0) 1 else 2;
                if (t != tier) continue;
                if (pl.alt_screen != self.ctx.alt_active) continue;
                const img = self.ctx.images.findImage(pl.img_id) orelse continue;
                // M4 scroll clipping: skip source rows scrolled off the top.
                var src: []const u32 = img.pixels;
                var sh: u32 = img.h;
                if (pl.clip_top > 0) {
                    const skip: usize = @min(@as(usize, pl.clip_top), @as(usize, img.h));
                    src = img.pixels[skip * @as(usize, img.w) ..];
                    sh = img.h - @as(u32, @intCast(skip));
                }
                const dr: i32 = if (pl.dest_rows > 0)
                    @as(i32, pl.dest_rows)
                else if (ch > 0)
                    @max(1, @as(i32, @intCast(@divTrunc(img.h + @as(u32, @intCast(ch)) - 1, @as(u32, @intCast(ch))))))
                else
                    1;
                const vr: i32 = @as(i32, pl.row) + voff;
                if (vr + dr <= 0 or vr >= @as(i32, visible_rows)) continue;
                if (pl.col >= visible_cols) continue;
                // Legacy tiled placements or scaled placements (c/r columns/rows specified)
                // crop + scale; everything else blits the full image 1:1.
                if ((pl.src_w > 0 and pl.src_h > 0) or pl.dest_cols > 0 or pl.dest_rows > 0) {
                    self.blitTiledPlacement(&pl, img, W, H, px, py, cw, ch, vr, dmg);
                    continue;
                }
                const dx: i32 = px + @as(i32, pl.col) * cw + pl.x_off;
                const dy: i32 = py + vr * ch + pl.y_off;
                const idmg = software.blitRgba(self.pool_pixels, W, H, src, img.w, sh, img.w, dx, dy);
                dmgMerge(dmg, idmg);
            }
        }

        /// Blit one legacy tiled placement (KgpOld-style a=p): the source
        /// crop (src rect, M4 clip applied from its top, legacy parity)
        /// scales into a dest cell span at the placement cell. Silent
        /// no-op on degenerate geometry or allocation failure — a bad tile
        /// must never kill the frame.
        fn blitTiledPlacement(
            self: *Self,
            pl: *const pool_mod.Placement,
            img: *const pool_mod.Image,
            W: u32,
            H: u32,
            px: i32,
            py: i32,
            cw: i32,
            ch: i32,
            vr: i32,
            dmg: *software.Damage,
        ) void {
            if (cw <= 0 or ch <= 0 or img.w == 0 or img.h == 0) return;
            const iw: usize = img.w;
            const ih: usize = img.h;
            const sx: usize = pl.src_x;
            const sy_in: usize = pl.src_y;
            if (sx >= iw or sy_in >= ih) return;
            const sw: usize = if (pl.src_w > 0) @min(@as(usize, pl.src_w), iw - sx) else iw - sx;
            const sh_full: usize = if (pl.src_h > 0) @min(@as(usize, pl.src_h), ih - sy_in) else ih - sy_in;
            if (sw == 0 or sh_full == 0) return;
            // M4 clip eats source rows from the crop top (legacy parity:
            // remainder stays top-aligned at the placement origin).
            const skip: usize = @min(@as(usize, pl.clip_top), sh_full);
            const sh: usize = sh_full - skip;
            if (sh == 0) return;
            const dc: i32 = if (pl.dest_cols > 0)
                @max(1, @as(i32, pl.dest_cols))
            else if (pl.dest_rows > 0 and ih > 0)
                @max(1, @as(i32, @intCast(@divTrunc(@as(usize, pl.dest_rows) * @as(usize, @intCast(ch)) * iw + (ih * @as(usize, @intCast(cw)) / 2), ih * @as(usize, @intCast(cw))))))
            else
                @max(1, @as(i32, @intCast(@divTrunc(iw + @as(usize, @intCast(cw)) - 1, @as(usize, @intCast(cw))))));
            const dr: i32 = if (pl.dest_rows > 0)
                @max(1, @as(i32, pl.dest_rows))
            else if (pl.dest_cols > 0 and iw > 0)
                @max(1, @as(i32, @intCast(@divTrunc(@as(usize, pl.dest_cols) * @as(usize, @intCast(cw)) * ih + (iw * @as(usize, @intCast(ch)) / 2), iw * @as(usize, @intCast(ch))))))
            else
                @max(1, @as(i32, @intCast(@divTrunc(ih + @as(usize, @intCast(ch)) - 1, @as(usize, @intCast(ch))))));
            const dw: usize = @intCast(dc * cw);
            const dh_full: usize = @intCast(dr * ch);
            if (dw == 0 or dh_full == 0) return;
            // Same scale factor for the clipped remainder as the full crop.
            const skip_dst: usize = skip * dh_full / sh_full;
            if (skip_dst >= dh_full) return;
            const dh: usize = dh_full - skip_dst;
            // Absurd spans (garbage c/r) must not balloon the frame heap.
            if (sw * sh > 16 * 1024 * 1024 or dw * dh > 16 * 1024 * 1024) return;
            const crop = self.gpa.alloc(u32, sw * sh) catch return;
            defer self.gpa.free(crop);
            const sy0: usize = sy_in + skip;
            const sstride: usize = iw;
            const sx0: usize = sx;
            var y: usize = 0;
            while (y < sh) : (y += 1) {
                const srow = img.pixels[(sy0 + y) * sstride + sx0 ..][0..sw];
                @memcpy(crop[y * sw ..][0..sw], srow);
            }
            const out = self.gpa.alloc(u32, dw * dh) catch return;
            defer self.gpa.free(out);
            kitty_mod.scaleRgba(crop, @intCast(sw), @intCast(sh), out, @intCast(dw), @intCast(dh));
            const dx: i32 = px + @as(i32, pl.col) * cw + pl.x_off;
            const dy: i32 = py + vr * ch + pl.y_off;
            const idmg = software.blitRgba(self.pool_pixels, W, H, out, @intCast(dw), @intCast(dh), @intCast(dw), dx, dy);
            dmgMerge(dmg, idmg);
        }

        /// Cursor bounding rect for every shape (block/bar/underline and
        /// the unfocused outline all paint inside it): interpolated glide
        /// position, stretched horizontally toward the target cell.
        fn cursorRect(self: *const Self, px: i32, py: i32, cw: i32, ch: i32, fyshift: i32) CurRect {
            const gp = self.flow.cursorPx();
            const tgtx: i32 = @as(i32, self.ctx.cursor_col) * cw;
            const sdx: i32 = @min(cw, @as(i32, @intFromFloat(@round(@abs(@as(f32, @floatFromInt(tgtx - gp.x)) / 2.0)))));
            const sx0: i32 = if (tgtx < gp.x) -sdx else 0;
            return .{ .x = px + gp.x + sx0, .y = py + gp.y + fyshift, .w = cw + sdx, .h = ch };
        }

        /// Dirty every grid row a painted rect overlaps (clamped).
        fn markRectRowsDirty(self: *Self, r: CurRect, py: i32, ch: i32) void {
            if (ch <= 0 or self.ctx.grid.rows == 0) return;
            const last: i32 = @as(i32, self.ctx.grid.rows) - 1;
            const top = std.math.clamp(@divFloor(r.y - py, ch), 0, last);
            const bot = std.math.clamp(@divFloor(r.y + r.h - 1 - py, ch), 0, last);
            self.ctx.grid.markRowsDirty(@intCast(top), @intCast(bot));
        }

        /// Everything the top chrome (CSD header + tab strip) paints from;
        /// equal sig = same pixels.
        fn csdSig(self: *const Self, W: u32) u64 {
            var h = std.hash.Wyhash.init(W);
            h.update(self.ctx.title[0..self.ctx.title_len]);
            const k = [_]u32{
                @backingInt(self.csd_hover),
                @intFromBool(self.is_maximized),
                self.headerHeight(),
                @intCast(self.cell_w),
                @intCast(self.cell_h),
                self.scale_120,
                self.ctx.bg & 0xFFFFFF,
                self.ctx.fg & 0xFFFFFF,
                self.ctx.palette[0] & 0xFFFFFF,
                self.ctx.palette[1] & 0xFFFFFF,
                self.ctx.palette[3] & 0xFFFFFF,
                self.ctx.palette[8] & 0xFFFFFF,
                self.ctx.palette[11] & 0xFFFFFF,
                self.ctx.palette[15] & 0xFFFFFF,
                self.bg_opacity,
            };
            h.update(std.mem.asBytes(&k));
            if (self.tabBarVisible()) {
                const tn: u32 = @intCast(self.tabs.count());
                const ta: u32 = @intCast(self.tabs.active);
                const th: u32 = if (self.tab_hover) |i| @intCast(i + 1) else 0;
                const tc: u32 = if (self.tab_close_hover) |i| @intCast(i + 1) else 0;
                const tk = [_]u32{ tn, ta, th, tc, @intFromBool(self.tab_plus_hover), self.tabStripHeight() };
                h.update(std.mem.asBytes(&tk));
                for (self.tabs.items.items) |s| {
                    h.update(s.ctx.title[0..s.ctx.title_len]);
                    h.update(&[_]u8{@intFromBool(s.activity)});
                }
            }
            if (self.close_confirm != null) {
                h.update("confirm");
                h.update(&[_]u8{@backingInt(self.close_confirm_hover)});
            }
            return h.final() | 1;
        }

        /// Any dirty cell on a live row (dirty-row render gate).
        fn rowDirty(self: *Self, row: u16) bool {
            for (self.ctx.grid.rowSlice(row)) |*cell| {
                if (cell.dirty) return true;
            }
            return false;
        }

        /// Native keycap ligature (GSUB: base + U+20E3 → one designed
        /// color glyph, the way browsers render 1️⃣). Replaces the whole
        /// cell (base + VS16 + mark are all inside the ligature) when the
        /// emoji face carries the sequence; false = fall back to
        /// plate+legend. One atlas bake per base, cached (misses cache
        /// blank so failures never re-bake per frame).
        fn blitKeycapLigature(
            self: *Self,
            base_cp: u21,
            combining: []const u32,
            x: u32,
            y: u32,
            W: u32,
            H: u32,
            dmg: *software.Damage,
        ) bool {
            if (!cfg.emoji) return false;
            var has_mark = false;
            for (combining) |m| {
                if (cellCp(m) == 0x20E3) {
                    has_mark = true;
                    break;
                }
            }
            if (!has_mark) return false;
            const s = ft_mod.Face.keycapSlot(base_cp) orelse return false;
            if (self.keycap_baked[s] == null) {
                const ca: ?*atlas_mod.ColorAtlas = if (cfg.emoji) &self.color_atlas else null;
                const blank = atlas_mod.Baked{
                    .x = 0,
                    .y = 0,
                    .w = 0,
                    .h = 0,
                    .xoff = 0,
                    .yoff = 0,
                    .advance = 0,
                    .font_slot = 0,
                };
                self.keycap_baked[s] = self.ft_face.bakeKeycap(ca, base_cp) orelse blank;
            }
            const b = self.keycap_baked[s] orelse return false;
            if (!b.color or b.w == 0) return false;
            self.blitCellGlyph(b, x, y, 0xFFFFFFFF, W, H, dmg);
            return true;
        }

        /// Keycap plate (U+20E3): its color bitmap is solid-centered, so
        /// the frame must paint UNDER the digit (browsers do the same) —
        /// unlike normal combining marks, which overlay the base. Returns
        /// the baked legend decision when a plate painted (null = none):
        /// true draws the digit dark, false white, for guaranteed contrast
        /// against the plate fill. A monochrome fallback frame composes
        /// correctly too (hollow: legend color is irrelevant but harmless).
        fn blitKeycapPlate(
            self: *Self,
            combining: []const u32,
            style: ft_mod.Style,
            x: u32,
            y: u32,
            fg: u32,
            W: u32,
            H: u32,
            dmg: *software.Damage,
        ) ?bool {
            for (combining) |m| {
                if (cellCp(m) == 0x20E3) {
                    if (self.glyphFor(0x20E3, style)) |g| {
                        self.blitCellGlyph(g, x, y, fg, W, H, dmg);
                        return g.keycap_dark;
                    }
                    return null;
                }
            }
            return null;
        }

        /// IME preedit overlay: composition preview drawn at the cursor
        /// (theme fg, single underline), clamped to the visible row. Wide
        /// chars advance 2; overflow shifts the start left (foot parity).
        /// Pure overlay: grid cells, scrollback, selection never see it.
        fn renderPreedit(
            self: *Self,
            W: u32,
            H: u32,
            px: i32,
            py: i32,
            cw: i32,
            ch: i32,
            fyshift: i32,
            visible_cols: u16,
            visible_rows: u16,
            dmg: *software.Damage,
        ) void {
            if (!self.ime.focused or self.ime.preedit_len == 0) return;
            // Live view only: in scrollback the cursor row isn't visual.
            const voff: usize = @min(self.ctx.grid.view_offset, self.ctx.grid.sb_len);
            if (voff != 0) return;
            const row = self.ctx.cursor_row;
            if (row >= visible_rows or cw <= 0 or ch <= 0) return;
            const t = self.ime.preeditSlice();
            var cps: [1024]u21 = undefined;
            var n: usize = 0;
            var idx: usize = 0;
            while (idx < t.len and n < cps.len) {
                cps[n] = utf8_mod.decode(t, &idx);
                n += 1;
            }
            var need: usize = 0;
            for (cps[0..n]) |cp| need += ime_mod.cellWidth(cp);
            if (need == 0) return;
            const col: usize = self.ctx.cursor_col;
            const space: usize = if (col < visible_cols) visible_cols - col else 0;
            // Drop leading chars (whole) until the tail fits.
            var si: usize = 0;
            var drop = if (need > space) need - space else 0;
            while (si < n and drop > 0) {
                const w: usize = ime_mod.cellWidth(cps[si]);
                if (w > drop) break;
                drop -= w;
                si += 1;
            }
            var rem: usize = need;
            for (cps[0..si]) |cp| rem -= ime_mod.cellWidth(cp);
            var ccol: usize = if (rem >= space) visible_cols -| rem else col;
            const fg = self.themed(self.ctx.fg, false);
            const uh: u32 = if (self.ft_face.ul_thick_px > 0)
                self.ft_face.ul_thick_px
            else
                @intCast(@max(1, @divFloor(ch, 14)));
            const uoff: i32 = if (self.ft_face.ul_thick_px > 0)
                -@as(i32, self.ft_face.ul_pos_px)
            else
                @max(1, @divFloor(ch, 12));
            const sy: i32 = py + @as(i32, row) * ch + fyshift;
            if (sy < 0 or sy >= @as(i32, @intCast(H))) return;
            const y: u32 = @intCast(sy);
            var i: usize = si;
            while (i < n) : (i += 1) {
                const w: usize = ime_mod.cellWidth(cps[i]);
                if (ccol + w > visible_cols) break;
                const x: u32 = @intCast(px + @as(i32, @intCast(ccol)) * cw);
                if (self.glyphFor(cps[i], .regular)) |g| {
                    self.blitCellGlyph(g, x, y, fg, W, H, dmg);
                }
                const ytop: i32 = @as(i32, @intCast(y));
                const ymax: i32 = ytop + ch - @as(i32, @intCast(uh));
                var yy: i32 = ytop + ch - uoff - @as(i32, @intCast(uh));
                yy = @max(ytop, @min(ymax, yy));
                software.fillRect(self.pool_pixels, W, H, x, @intCast(yy), @intCast(w * @as(usize, @intCast(cw))), uh, fg, dmg);
                ccol += w;
            }
        }

        fn renderCells(self: *Self) software.Damage {
            var dmg = software.Damage{};
            const W: u32 = @intCast(self.width);
            const H: u32 = @intCast(self.height);
            const offsets = self.cellOffsets();
            const px: i32 = offsets.x;
            const py: i32 = offsets.y;
            const cw = self.cell_w;
            const ch = self.cell_h;
            const bg_all = self.themed(self.ctx.bg, true);
            const voff: usize = @min(self.ctx.grid.view_offset, self.ctx.grid.sb_len);
            // Painted viewport: the interpolated offset while gliding
            // (floor of the glide; identical to live at rest). All cell
            // reads below go through it so fast flings stream instead of
            // strobing.
            const eff: usize = self.flow.viewEff(self.ctx.grid.sb_len);
            // Dirty-row gate: repaint everything unless the frame is provably
            // a quiet text update (settled flow, live view, no overlays or
            // images). Anything fancy falls back to today's full repaint,
            // so the fast path cannot stale a pixel it doesn't understand.
            const full =
                self.ctx.grid.dirty_all or
                !self.flow.settled() or
                self.pending_resize != null or
                self.resize_settle_ms > 0 or
                voff != 0 or
                (cfg.find and self.find_active) or
                (cfg.selection and self.sel.active) or
                (cfg.hyperlinks and self.hover_active and self.ctrlHeld()) or
                (cfg.copy_mode and self.copy_active) or
                (self.trail_ms > 0 and self.flow.trail_n > 0) or
                (cfg.ime and self.ime.focused and self.ime.preedit_len > 0) or
                (cfg.scrollbar and (self.sb_show or self.sb_alpha > 0)) or
                self.menuCpuActive() or
                (self.close_confirm != null) or
                (cfg.kitty_gfx and (self.ctx.images.placements.items.len > 0 or self.last_placements_len > 0));
            if (cfg.kitty_gfx) {
                self.last_placements_len = self.ctx.images.placements.items.len;
            }
            if (full) {
                software.fillRect(self.pool_pixels, W, H, 0, 0, W, H, bg_all, &dmg);
            }

            const visible_cols = @min(self.ctx.grid.cols, @as(u16, @intCast(@max(0, @divFloor(self.width - px, cw)))));
            const visible_rows = @min(self.ctx.grid.rows, @as(u16, @intCast(@max(0, @divFloor(self.height - py, ch)))));
            // Flow: pixel shift while the scrollback offset is still gliding
            // to its target (0 at rest). Text passes shift with it; image
            // tiers and bottom overlays stay pinned.
            const fyshift: i32 = self.flow.scrollShiftPx(ch);
            // The travel row always exists (clamped to grid rows): a
            // glide that gains/loses its edge row mid-flight pops a full
            // row at the settle instant. Painting it unconditionally costs
            // one null row at rest and kills the pop everywhere.
            const row_end: u16 = @min(visible_rows +| 1, self.ctx.grid.rows);
            // Find: visible match subset for per-cell highlight checks.
            if (cfg.find and self.find_active and visible_rows > 0) {
                const v0 = search_mod.absRow(&self.ctx.grid, 0);
                const v1 = search_mod.absRow(&self.ctx.grid, visible_rows - 1);
                self.collectVisibleFind(v0, v1);
            } else {
                self.find_vis_n = 0;
            }
            // Cursor rect up front: a moved or hidden cursor dirties the
            // rows it left and entered, so glide/blink frames repaint those
            // rows instead of the window.
            const show_cursor = (!(self.ctx.decscusr_blink orelse self.cursor_blink) or self.ctx.blink_visible) and self.ctx.show_cursor and self.ctx.grid.view_offset == 0 and !self.copy_active;
            const cur_rect: ?CurRect = if (show_cursor and self.ctx.cursor_col < visible_cols and self.ctx.cursor_row < visible_rows)
                self.cursorRect(px, py, cw, ch, fyshift)
            else
                null;
            if (!full and !std.meta.eql(cur_rect, self.last_cur_rect)) {
                if (self.last_cur_rect) |r| self.markRectRowsDirty(r, py, ch);
                if (cur_rect) |r| self.markRectRowsDirty(r, py, ch);
            }
            self.last_cur_rect = cur_rect;
            var indium_redraw: [64]bool = @splat(false);
            if (cfg.indium) self.prepareIndiumDamage(px, py, cw, ch, W, H, full, bg_all, row_end, visible_cols, &dmg, &indium_redraw);
            // Tier 0 images (below cell backgrounds).
            self.blitImageTier(0, W, H, px, py, cw, ch, visible_cols, visible_rows, &dmg);

            // Pass 1: row background bands (default bg base) + non-default
            // cell blocks. Clean rows are skipped entirely on quiet frames.
            var row: u16 = 0;
            while (row < row_end) : (row += 1) {
                if (!full and !self.rowDirty(row)) continue;
                if (!full and cw > 0 and ch > 0 and px >= 0) {
                    const syb: i32 = py + @as(i32, row) * ch + fyshift;
                    if (syb >= 0 and syb < @as(i32, @intCast(H))) {
                        software.fillRect(
                            self.pool_pixels,
                            W,
                            H,
                            @intCast(px),
                            @intCast(syb),
                            @as(u32, visible_cols) * @as(u32, @intCast(cw)),
                            @intCast(ch),
                            bg_all,
                            &dmg,
                        );
                    }
                }
                var col: u16 = 0;
                while (col < visible_cols) : (col += 1) {
                    const cell_ptr = self.ctx.grid.viewCellAt(col, row, eff) orelse continue;
                    const cell = cell_ptr.*;
                    const is_selected = self.isCellSelected(col, row, eff);
                    const find_hit = self.findMatchAt(search_mod.absRow(&self.ctx.grid, row), col);
                    const is_current = find_hit == 1;
                    const is_other = find_hit == 2;
                    const is_reversed = cell.attr.reverse;
                    const is_def_bg = cell_mod.isDefaultColor(cell.bg);

                    // Skip drawing if default background (already filled by bg_all).
                    if (is_def_bg and !is_reversed and !is_selected and !is_current and !is_other) continue;

                    var bg_straight: u32 = undefined;
                    if (is_selected or is_current) {
                        bg_straight = self.selection_bg & 0xFFFFFF;
                    } else if (is_other) {
                        bg_straight = software.blendArgb(0xFF000000 | (self.resolveBg(cell.bg) & 0xFFFFFF), self.selection_bg & 0xFFFFFF, 90) & 0xFFFFFF;
                    } else if (is_reversed) {
                        bg_straight = self.resolveFg(cell.fg) & 0xFFFFFF;
                    } else {
                        bg_straight = self.resolveBg(cell.bg) & 0xFFFFFF;
                    }

                    const bg = self.themed(bg_straight, false);
                    const x: u32 = @intCast(px + @as(i32, col) * cw);
                    // Glide strip: rows fully off-screen are skipped (the
                    // edge row arrives properly with the harden pass).
                    const sy1: i32 = py + @as(i32, row) * ch + fyshift;
                    if (sy1 < 0 or sy1 >= @as(i32, @intCast(H))) continue;
                    const y: u32 = @intCast(sy1);
                    software.fillRect(self.pool_pixels, W, H, x, y, @intCast(cw), @intCast(ch), bg, null);
                }
            }

            // Tier 1 images (below text, above cell backgrounds).
            self.blitImageTier(1, W, H, px, py, cw, ch, visible_cols, visible_rows, &dmg);
            // Pass 2: glyphs, combining marks, underlines. Painted rows are
            // claimed clean up front (anything repainted from here is fresh).
            // Ctrl+hover is hoisted: xkb state can't change mid-frame.
            const link_hover_armed = cfg.hyperlinks and self.hover_active and self.ctrlHeld();
            row = 0;
            while (row < row_end) : (row += 1) {
                if (!full and !self.rowDirty(row)) continue;
                // Fractional glide frames paint an interpolated viewport:
                // claim nothing clean (flags settle exact at rest).
                if (!self.flow.scroll_moving) {
                    for (self.ctx.grid.rowSlice(row)) |*cell| cell.dirty = false;
                }
                // Ctrl+hover hyperlink span on this row (if any).
                const link_hover = link_hover_armed and row == self.hover_row;
                var col: u16 = 0;
                while (col < visible_cols) : (col += 1) {
                    // Wide-char follower column belongs to the previous cell.
                    // Wide-char follower column belongs to the previous cell
                    // (same interpolated viewport as the glyph below).
                    if (col > 0) {
                        if (self.ctx.grid.viewCellAt(col - 1, row, eff)) |prev| {
                            if (utf8_mod.isWide(cellCp(prev.rune))) continue;
                        }
                    }
                    const cell_ptr = self.ctx.grid.viewCellAt(col, row, eff) orelse continue;
                    const cell = cell_ptr.*;
                    // fg stays straight-opaque for the coverage blend. Swap
                    // before converting so reverse video uses bg as fg.
                    var fg_raw: u32 = undefined;
                    if (self.isCellSelected(col, row, eff) or self.findMatchAt(search_mod.absRowAt(&self.ctx.grid, row, eff), col) == 1) {
                        fg_raw = self.selection_fg & 0xFFFFFF;
                    } else if (cell.attr.reverse) {
                        fg_raw = self.resolveBg(cell.bg) & 0xFFFFFF;
                    } else {
                        fg_raw = self.resolveFg(cell.fg) & 0xFFFFFF;
                    }
                    var fg: u32 = 0xFF000000 | (fg_raw & 0xFFFFFF);
                    if (cell.attr.dim) {
                        const r = ((fg >> 16) & 0xFF) * 2 / 3;
                        const g = ((fg >> 8) & 0xFF) * 2 / 3;
                        const b = (fg & 0xFF) * 2 / 3;
                        fg = 0xFF000000 | (r << 16) | (g << 8) | b;
                    }
                    const x: u32 = @intCast(px + @as(i32, col) * cw);
                    const sy2: i32 = py + @as(i32, row) * ch + fyshift;
                    if (sy2 < 0 or sy2 >= @as(i32, @intCast(H))) continue;
                    const y: u32 = @intCast(sy2);

                    if (!cell.attr.invisible) {
                        const cp = cellCp(cell.rune);
                        if (cp != ' ' and cp != 0) {
                            // Kitty unicode placeholder: blit the image
                            // slice; the diacritic combining marks must not
                            // render as glyphs over it.
                            if (cfg.kitty_gfx and cp == placeholder_mod.PLACEHOLDER and
                                self.blitPlaceholder(col, row, x, y, W, H, &dmg))
                            {
                                continue;
                            }
                            var drawn_box = false;
                            // Unicode Block Elements (0x2580..0x259F: █, ▀, ▄, shades, quadrants):
                            // Render procedurally with 100% cell coverage so adjacent cells connect
                            // with zero gaps (fixes OpenCode logo, shade blocks, and progress bars).
                            if (box_drawing.isBlockElement(cp)) {
                                drawn_box = box_drawing.draw(self.pool_pixels, W, H, x, y, cw, ch, cp, fg, &dmg);
                            }
                            if (!drawn_box) {
                                const style: ft_mod.Style = if (cell.attr.bold and cell.attr.italic)
                                    .bold_italic
                                else if (cell.attr.bold)
                                    .bold
                                else if (cell.attr.italic)
                                    .italic
                                else
                                    .regular;
                                // Native ligature first (single designed
                                // glyph); plate+legend fallback below.
                                if (!self.blitKeycapLigature(cellCp(cell.rune), cell.combining[0..cell.combining_count], x, y, W, H, &dmg)) {
                                    // Keycap plate under the digit (solid center);
                                    // the legend takes the baked contrast color.
                                    const plate = self.blitKeycapPlate(cell.combining[0..cell.combining_count], style, x, y, fg, W, H, &dmg);
                                    const base_fg = if (plate) |dark| (if (dark) @as(u32, 0xFF000000) else @as(u32, 0xFFFFFFFF)) else fg;
                                    if (self.glyphFor(cp, style)) |g| {
                                        if ((g.w == 0 or g.h == 0) and box_drawing.isBoxDrawingOrBlock(cp)) {
                                            // Cached tofu-blank must not shadow the
                                            // procedural fallback: borders always draw.
                                            _ = box_drawing.draw(self.pool_pixels, W, H, x, y, cw, ch, cp, base_fg, &dmg);
                                        } else {
                                            self.blitGridGlyph(cp, g, x, y, base_fg, W, H, &dmg);
                                        }
                                    } else if (box_drawing.isBoxDrawingOrBlock(cp)) {
                                        _ = box_drawing.draw(self.pool_pixels, W, H, x, y, cw, ch, cp, base_fg, &dmg);
                                    }
                                    var ci: u8 = 0;
                                    while (ci < cell.combining_count) : (ci += 1) {
                                        const ccp = cellCp(cell.combining[ci]);
                                        if (plate != null and ccp == 0x20E3) continue;
                                        if (self.glyphFor(ccp, style)) |g| {
                                            self.blitCellGlyph(g, x, y, fg, W, H, &dmg);
                                        }
                                    }
                                }
                            }
                        }
                        // Underlines: single/double bars, triangle-wave
                        // curly, dotted and dashed variants.
                        if (cell.ul_style != .none) {
                            const ucol_raw = if (cell_mod.isDefaultColor(cell.ul_color))
                                self.resolveFg(cell.fg)
                            else if (cell_mod.isIndexedColor(cell.ul_color))
                                self.ctx.palette[cell_mod.colorIndex(cell.ul_color)]
                            else
                                cell.ul_color;
                            const ucol = 0xFF000000 | (ucol_raw & 0xFFFFFF);
                            // Foot parity: font underline metrics when present,
                            // estimates otherwise. Clamped inside the cell.
                            const uh: u32 = if (self.ft_face.ul_thick_px > 0)
                                self.ft_face.ul_thick_px
                            else
                                @intCast(@max(1, @divFloor(ch, 14)));
                            const uoff: i32 = if (self.ft_face.ul_thick_px > 0)
                                -@as(i32, self.ft_face.ul_pos_px)
                            else
                                @max(1, @divFloor(ch, 12));
                            const ytop: i32 = @as(i32, @intCast(y));
                            const ymax: i32 = ytop + ch - @as(i32, @intCast(uh));
                            const uy: u32 = @intCast(@max(ytop, @min(ytop + self.ascent + uoff, ymax)));
                            const uy2: u32 = @intCast(@min(@as(i32, @intCast(uy)) + @as(i32, @intCast(uh)) + 1, ymax));
                            const cwu: u32 = @intCast(cw);
                            switch (cell.ul_style) {
                                .single => software.fillRect(self.pool_pixels, W, H, x, uy, cwu, uh, ucol, &dmg),
                                .double => {
                                    software.fillRect(self.pool_pixels, W, H, x, uy, cwu, uh, ucol, &dmg);
                                    software.fillRect(self.pool_pixels, W, H, x, uy2, cwu, uh, ucol, &dmg);
                                },
                                .curly => {
                                    var dx: u32 = 0;
                                    while (dx < cwu) : (dx += 1) {
                                        // Triangle wave, period 4px, amplitude uh.
                                        const yy = uy + ((dx % 4) / 2) * uh;
                                        software.fillRect(self.pool_pixels, W, H, x + dx, yy, 1, 1, ucol, &dmg);
                                    }
                                },
                                .dotted => {
                                    var dx: u32 = 0;
                                    while (dx < cwu) : (dx += 2) {
                                        software.fillRect(self.pool_pixels, W, H, x + dx, uy, 1, uh, ucol, &dmg);
                                    }
                                },
                                .dashed => {
                                    var dx: u32 = 0;
                                    while (dx < cwu) : (dx += 6) {
                                        const len = @min(4, cwu - dx);
                                        software.fillRect(self.pool_pixels, W, H, x + dx, uy, len, uh, ucol, &dmg);
                                    }
                                },
                                .none => {},
                            }
                        }
                        // Ctrl+hover hyperlink underline (Ghostty parity).
                        if (link_hover and col >= self.hover_c0 and col <= self.hover_c1) {
                            const uh: u32 = if (self.ft_face.ul_thick_px > 0)
                                self.ft_face.ul_thick_px
                            else
                                @intCast(@max(1, @divFloor(ch, 14)));
                            const uoff: i32 = if (self.ft_face.ul_thick_px > 0)
                                -@as(i32, self.ft_face.ul_pos_px)
                            else
                                @max(1, @divFloor(ch, 12));
                            const ytop: i32 = @as(i32, @intCast(y));
                            const ymax: i32 = ytop + ch - @as(i32, @intCast(uh));
                            const uy: u32 = @intCast(@max(ytop, @min(ytop + self.ascent + uoff, ymax)));
                            const cwu: u32 = @intCast(cw);
                            software.fillRect(self.pool_pixels, W, H, x, uy, cwu, uh, self.themed(self.link_color, false), &dmg);
                        }
                    }
                }
            }
            // Tier 2 images (above text, below cursor).
            // M2b: placements sit at grid rows and do NOT shift on scroll
            // (M4) — text scrolls under a static image until then.
            self.blitImageTier(2, W, H, px, py, cw, ch, visible_cols, visible_rows, &dmg);
            // Find number badges (above text, below cursor).
            if (cfg.find and self.find_active) {
                self.drawFindNumbers(W, H, px, py, cw, ch, visible_cols, visible_rows, &dmg);
            }
            // Cursor trail: fading departure cells under the live cursor.
            // Drawn first so the gliding cursor paints on top. Shares the
            // cursor's visibility: no ghosts while hidden.
            if (show_cursor and self.trail_ms > 0 and self.flow.trail_n > 0) {
                const tcol = self.themed(self.ctx.cursor_color, false);
                const tt: u32 = @intCast(@max(1, @as(i32, @intFromFloat(@ceil(self.cursor_thick_px * self.scaleFactor())))));
                var ti: usize = 0;
                while (ti < self.flow.trail_n) : (ti += 1) {
                    const te = self.flow.trail[ti];
                    const ta = self.flow.trailAlpha(ti, self.trail_ms);
                    if (ta == 0) continue;
                    if (te.col >= visible_cols or te.row >= visible_rows) continue;
                    const tx: i32 = px + @as(i32, te.col) * cw;
                    const ty: i32 = py + @as(i32, te.row) * ch + fyshift;
                    switch (self.ctx.decscusr_style orelse self.cursor_style) {
                        .block => software.fillRectBlend(self.pool_pixels, W, H, tx, ty, @intCast(cw), @intCast(ch), tcol, ta, &dmg),
                        .bar => software.fillRectBlend(self.pool_pixels, W, H, tx, ty, @intCast(@min(tt, @as(u32, @intCast(cw)))), @intCast(ch), tcol, ta, &dmg),
                        .underline => software.fillRectBlend(self.pool_pixels, W, H, tx, ty + ch - @as(i32, @intCast(tt)), @intCast(cw), tt, tcol, ta, &dmg),
                    }
                }
            }
            // Block cursor; hollow outline when unfocused; hidden on blink
            // phase, DECSET 25 reset, or while scrolled into history.
            if (show_cursor and self.ctx.cursor_col < visible_cols and self.ctx.cursor_row < visible_rows) {
                // Glide: interpolated position, stretched horizontally toward the target
                // while far from rest (clamped to one cell along the axis of travel).
                // Height stays strictly within the cell so vertical travel never stabs into adjacent rows.
                const gp = self.flow.cursorPx();
                const ccx: i32 = px + gp.x;
                const ccy: i32 = py + gp.y + fyshift;
                const cur = self.themed(self.ctx.cursor_color, false);
                const cwu: i32 = cw;
                const chu: i32 = ch;
                const t: i32 = @max(1, @as(i32, @intFromFloat(@ceil(self.cursor_thick_px * self.scaleFactor()))));
                const tgtx: i32 = @as(i32, self.ctx.cursor_col) * cw;
                const tgty: i32 = @as(i32, self.ctx.cursor_row) * ch;
                const sdx: i32 = @min(cw, @as(i32, @intFromFloat(@round(@abs(@as(f32, @floatFromInt(tgtx - gp.x)) / 2.0)))));
                const sx0: i32 = if (tgtx < gp.x) -sdx else 0;
                if (self.ctx.focused) {
                    switch (self.ctx.decscusr_style orelse self.cursor_style) {
                        .block => {
                            software.fillRect(self.pool_pixels, W, H, @intCast(@max(0, ccx + sx0)), @intCast(@max(0, ccy)), @intCast(cwu + sdx), @intCast(chu), cur, &dmg);
                            // Re-draw the character underneath the focused block cursor
                            // in cursor_text_color so the active cell stays readable.
                            if (sdx == 0 and gp.x == tgtx and gp.y == tgty and ccx >= 0 and ccy >= 0) {
                                if (self.ctx.grid.viewCellAt(self.ctx.cursor_col, self.ctx.cursor_row, eff)) |cell| {
                                    const cp = cellCp(cell.rune);
                                    if (!cell.attr.invisible and cp != ' ' and cp != 0 and cp != placeholder_mod.PLACEHOLDER) {
                                        const ctfg = 0xFF000000 | (self.ctx.cursor_text_color & 0xFFFFFF);
                                        const cx: u32 = @intCast(ccx);
                                        const cy: u32 = @intCast(ccy);
                                        const style: ft_mod.Style = if (cell.attr.bold and cell.attr.italic)
                                            .bold_italic
                                        else if (cell.attr.bold)
                                            .bold
                                        else if (cell.attr.italic)
                                            .italic
                                        else
                                            .regular;
                                        if (box_drawing.isBlockElement(cp)) {
                                            _ = box_drawing.draw(self.pool_pixels, W, H, cx, cy, cw, ch, cp, ctfg, &dmg);
                                        } else if (self.glyphFor(cp, style)) |g| {
                                            if ((g.w == 0 or g.h == 0) and box_drawing.isBoxDrawingOrBlock(cp)) {
                                                _ = box_drawing.draw(self.pool_pixels, W, H, cx, cy, cw, ch, cp, ctfg, &dmg);
                                            } else {
                                                self.blitGridGlyph(cp, g, cx, cy, ctfg, W, H, &dmg);
                                            }
                                        } else if (box_drawing.isBoxDrawingOrBlock(cp)) {
                                            _ = box_drawing.draw(self.pool_pixels, W, H, cx, cy, cw, ch, cp, ctfg, &dmg);
                                        }
                                        var ci: u8 = 0;
                                        while (ci < cell.combining_count) : (ci += 1) {
                                            const ccp = cellCp(cell.combining[ci]);
                                            if (self.glyphFor(ccp, style)) |g| {
                                                self.blitCellGlyph(g, cx, cy, ctfg, W, H, &dmg);
                                            }
                                        }
                                    }
                                }
                            }
                        },
                        .bar => software.fillRect(self.pool_pixels, W, H, @intCast(@max(0, ccx + sx0)), @intCast(@max(0, ccy)), @intCast(@min(t, cwu) + sdx), @intCast(chu), cur, &dmg),
                        .underline => software.fillRect(self.pool_pixels, W, H, @intCast(@max(0, ccx + sx0)), @intCast(@max(0, ccy + chu - t)), @intCast(cwu + sdx), @intCast(t), cur, &dmg),
                    }
                } else {
                    const ot: u32 = @intCast(@max(1, @divFloor(cw, 8)));
                    const ox: u32 = @intCast(@max(0, ccx + sx0));
                    const oy: u32 = @intCast(@max(0, ccy));
                    const ow: u32 = @intCast(cwu + sdx);
                    const oh: u32 = @intCast(chu);
                    software.fillRect(self.pool_pixels, W, H, ox, oy, ow, ot, cur, &dmg);
                    software.fillRect(self.pool_pixels, W, H, ox, oy + oh - ot, ow, ot, cur, &dmg);
                    software.fillRect(self.pool_pixels, W, H, ox, oy, ot, oh, cur, &dmg);
                    software.fillRect(self.pool_pixels, W, H, ox + ow - ot, oy, ot, oh, cur, &dmg);
                }
            }
            // IME preedit: inline composition preview at the cursor (theme
            // fg, single underline). Overlay only — never touches the grid.
            if (cfg.ime) self.renderPreedit(W, H, px, py, cw, ch, fyshift, visible_cols, visible_rows, &dmg);
            // Copy cursor: solid block in cursor color + COPY tag. The
            // normal cursor stays hidden while copy mode owns the screen.
            if (cfg.copy_mode and self.copy_active) {
                const coff: usize = @min(eff, self.ctx.grid.sb_len);
                const csb: usize = self.ctx.grid.sb_len;
                if (self.copy_arow >= csb - coff) {
                    const sr = self.copy_arow - (csb - coff);
                    if (sr < visible_rows and self.copy_acol < visible_cols) {
                        const ccx: u32 = @intCast(px + @as(i32, self.copy_acol) * cw);
                        const ccy: u32 = @intCast(@max(@as(i32, 0), py + @as(i32, @intCast(sr)) * ch + fyshift));
                        const cur = self.themed(self.ctx.cursor_color, false);
                        const cwu: u32 = @intCast(cw);
                        const chu: u32 = @intCast(ch);
                        // Occupied cell: hollow outline so the character
                        // stays readable; empty cell: solid block.
                        const occ = if (self.ctx.grid.viewCellAt(self.copy_acol, @intCast(sr), eff)) |cell| blk: {
                            const cp = cellCp(cell.rune);
                            break :blk cp != ' ' and cp != 0;
                        } else false;
                        if (occ) {
                            const ot: u32 = @min(@as(u32, @intCast(@max(1, @divFloor(cw, 8)))), chu);
                            software.fillRect(self.pool_pixels, W, H, ccx, ccy, cwu, ot, cur, &dmg);
                            software.fillRect(self.pool_pixels, W, H, ccx, ccy + chu - ot, cwu, ot, cur, &dmg);
                            software.fillRect(self.pool_pixels, W, H, ccx, ccy, ot, chu, cur, &dmg);
                            software.fillRect(self.pool_pixels, W, H, ccx + cwu - ot, ccy, ot, chu, cur, &dmg);
                        } else {
                            software.fillRect(self.pool_pixels, W, H, ccx, ccy, cwu, chu, cur, &dmg);
                        }
                    }
                }
                const tag_bg = self.themed(self.selection_bg & 0xFFFFFF, false);
                const tag_fg = 0xFF000000 | (self.selection_fg & 0xFFFFFF);
                const tw: u32 = @intCast(6 * cw);
                const tx: u32 = @intCast(px + @as(i32, visible_cols) * cw - @as(i32, 6 * cw));
                software.fillRect(self.pool_pixels, W, H, tx, @intCast(py), tw, @intCast(ch), tag_bg, &dmg);
                self.drawBarText(" COPY ", tag_fg, px + @as(i32, visible_cols) * cw - @as(i32, 6 * cw), @intCast(py), cw, ch, W, H, &dmg);
            }
            // Find bar: bottom-row overlay while find mode is active.
            if (cfg.find and self.find_active and visible_rows > 0) {
                self.drawFindBar(W, H, px, py, cw, ch, visible_cols, visible_rows, &dmg);
            }
            // Overlay scrollbar: thumb only, theme fg, animated opacity.
            // Painted on every frame while latched or fading (cheap rect).
            if (cfg.scrollbar and self.sb_alpha > 0) {
                const bg = self.sbGeom();
                if (bg.visible) {
                    const tcol = self.themed(self.ctx.fg, false);
                    software.fillRectBlend(self.pool_pixels, W, H, bg.x, bg.thumb_y, @intCast(scrollbar_mod.BAR_W), @intCast(bg.thumb_h), tcol, self.sb_alpha, &dmg);
                }
            }
            if (self.csd_mode or self.tabBarVisible() or self.close_confirm != null) {
                const sig = self.csdSig(W);
                if (full or sig != self.csd_sig) {
                    if (self.csd_mode) self.renderCsd(W, H, &dmg);
                    if (self.tabBarVisible()) self.drawTabBar(W, H, &dmg);
                    self.drawCloseConfirm(W, H, &dmg);
                    self.csd_sig = sig;
                }
            }
            if (cfg.indium) {
                self.renderIndiumLayers(px, py, cw, ch, W, H, full, &indium_redraw, &dmg);
                if (self.menuCpuActive()) {
                    self.menu.renderCpu(self.pool_pixels, W, H, &self.atlas, &self.color_atlas, .{
                        .ptr = @ptrCast(self),
                        .getGlyph = indiumGlyphCb,
                        .cell_w = self.cell_w,
                        .ascent = self.ascent,
                    }, &dmg);
                }
            }
            // Full repaint painted everything: clear all flags so later
            // dirty-row frames stay truthful. (Dirty path clears rows as
            // it paints them, above.) Skipped mid-glide: fractional frames
            // paint interpolated rows, so flags settle exact at rest.
            if (full and !self.flow.scroll_moving) self.ctx.grid.markAllClean();
            return dmg;
        }

        var prof_frames: u32 = 0;
        var prof_last_sec: i64 = 0;

        fn handleResize(self: *Self, logical_w: i32, logical_h: i32) void {
            if (logical_w <= 0 or logical_h <= 0) return;
            self.logical_w = logical_w;
            self.logical_h = logical_h;
            const w = self.scalePx(logical_w);
            const h = self.scalePx(logical_h);
            if (w == self.width and h == self.height) return;
            self.width = w;
            self.height = h;
            // Debounce all interactive resizes by 100ms (Foot parity: resize-delay-ms = 100).
            // Compositors like Hyprland and Sway omit XDG_TOPLEVEL_STATE_RESIZING,
            // so we debounce all size changes while the main loop runs.
            // Consecutive configure events while dragging push the deadline forward.
            self.resize_settle_ms = context_mod.nowMs() + 100;
            self.ctx.grid.markAllDirty();
            self.needs_render = true;
        }

        fn settleResize(self: *Self) void {
            self.resize_settle_ms = 0;
            // Re-derive from the latest pixel size: a rapid A->B configure
            // overwrites pending_resize while parked cols still hold A, so
            // settling parked values would reflow + SIGWINCH at a stale
            // intermediate width (the shell repaints against it, then the
            // real size lands mid-repaint and strands erased spans).
            // Every tab shares the window; each reflows with its own alt
            // padding. resizeAllTabs skips tabs whose cell count is unchanged.
            self.resizeAllTabs();
            if (cfg.indium and self.ctx.indium.anyOverlay()) {
                var rbuf: [96]u8 = undefined;
                self.queuePtyOut(indium_mod.formatEventResize(&rbuf, self.width, self.height, self.cell_w, self.cell_h));
            }
            if (cfg.find and self.find_active) self.researchFind();
            self.ctx.grid.markAllDirty();
            self.needs_render = true;
        }

        fn handleAltChange(self: *Self) void {
            if (cfg.selection and self.sel.active) {
                self.sel.clear();
            }
            self.clickmove_pending = false;
            // A screen switch invalidates parked hover state: without this
            // the old link span repaints under Ctrl on the new screen
            // (e.g. open nano via Ctrl+click, spam Ctrl, stale underline).
            self.clearHover();
            // Alt screens have no scrollback: snap any parked glide shut
            // so the TUI lands exact instead of streaming in.
            self.flow.snapView(self.ctx.grid.view_offset);
            // Find matches reference the other screen's rows; close out.
            if (cfg.find and self.find_active) self.closeFind();
            if (cfg.copy_mode and self.copy_active) self.exitCopyMode();
            const s = self.activeSurface();
            const now = context_mod.nowMs();
            self.holdPaddingForStartup(s, now);
            self.resizeTab(s, now);
            self.needs_render = true;
        }

        fn zoomIn(self: *Self) void {
            if (!cfg.font_zoom) return;
            self.setFontSize(self.font_size_pt + 1.0);
        }

        fn zoomOut(self: *Self) void {
            if (!cfg.font_zoom) return;
            self.setFontSize(self.font_size_pt - 1.0);
        }

        fn zoomReset(self: *Self) void {
            if (!cfg.font_zoom) return;
            const default_pt = self.runtime_cfg.font_size orelse cfg.font_default_size;
            self.setFontSize(default_pt);
        }

        /// Start watching the config directory. Soft-fails to no watcher.
        fn watchConfig(self: *Self) void {
            var dir_buf: [512:0]u8 = undefined;
            const dir = config_loader.resolveDir(&dir_buf) orelse return;
            const flags: u32 = @bitCast(linux.O{ .CLOEXEC = true, .NONBLOCK = true });
            const fd = linux.inotify_init1(flags);
            if (linux.errno(fd) != .SUCCESS) return;
            const mask = IN_MODIFY | IN_CLOSE_WRITE | IN_MOVED_TO | IN_CREATE | IN_DELETE;
            const wd = linux.inotify_add_watch(@intCast(fd), dir.ptr, mask);
            if (linux.errno(wd) != .SUCCESS) {
                _ = linux.close(@intCast(fd));
                return;
            }
            self.config_fd = @intCast(fd);
        }

        /// Drain inotify events and re-read the config when `config` itself
        /// changes (ignores transient `config.tmp` / `config.new` events).
        fn drainConfigEvents(self: *Self) void {
            var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
            var should_reload = false;
            while (true) {
                const rc = linux.read(self.config_fd, &buf, buf.len);
                const err = linux.errno(rc);
                if (err != .SUCCESS or rc == 0) break;
                var off: usize = 0;
                while (off + @sizeOf(linux.inotify_event) <= rc) {
                    const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[off]));
                    off += @sizeOf(linux.inotify_event) + ev.len;
                    if (ev.getName()) |name| {
                        if (std.mem.eql(u8, name, "config")) should_reload = true;
                    } else {
                        should_reload = true;
                    }
                }
            }
            if (should_reload) self.reloadConfig();
        }

        fn applyReloadColors(
            ctx: *context_mod.Context(cfg),
            old: *const config_loader.RuntimeConfig,
            next: *const config_loader.RuntimeConfig,
        ) void {
            // Only keys whose config value changed are applied, so live
            // OSC 4/10/11/12 overrides (e.g. dynamic wallpaper themes)
            // survive unrelated edits. A removed key falls back to the
            // built-in default.
            const def = context_mod.Context(cfg).Theme.default;
            var changed = false;
            if (old.bg != next.bg) {
                ctx.setBaseBg(next.bg orelse def.bg);
                changed = true;
            }
            if (old.fg != next.fg) {
                ctx.setBaseFg(next.fg orelse def.fg);
                changed = true;
            }
            if (old.cursor_color != next.cursor_color) {
                ctx.setBaseCursor(next.cursor_color orelse def.cursor);
                changed = true;
            }
            if (old.cursor_text_color != next.cursor_text_color) {
                ctx.setBaseCursorText(next.cursor_text_color orelse def.cursor_text);
                changed = true;
            }
            for (old.palette, next.palette, 0..) |o, n, i| {
                if (o != n) {
                    ctx.setBasePalette(@intCast(i), n orelse def.palette[i]);
                    changed = true;
                }
            }
            if (changed) ctx.grid.markAllDirty();
        }

        /// Re-read the config file and apply settings that need no shell,
        /// font-face or surface recreation. Font size/padding reuse setFontSize.
        fn reloadConfig(self: *Self) void {
            const next = config_loader.loadOrCreate(self.gpa);
            var old = self.runtime_cfg;
            const geo_changed = old.font_size != next.font_size or
                old.pad_x != next.pad_x or old.pad_y != next.pad_y or
                old.alt_pad_x != next.alt_pad_x or old.alt_pad_y != next.alt_pad_y;
            const tab_bar_changed = old.tab_bar != next.tab_bar;
            // Theme edits apply to every tab, not just the active one.
            for (self.tabs.items.items) |s| {
                applyReloadColors(&s.ctx, &old, &next);
            }
            self.runtime_cfg = next;
            old.deinit(self.gpa);
            self.bg_opacity = self.runtime_cfg.bg_opacity orelse cfg.bg_opacity;
            self.selection_bg = self.runtime_cfg.selection_bg orelse cfg.selection_bg;
            self.selection_fg = self.runtime_cfg.selection_fg orelse cfg.selection_fg;
            self.link_color = self.runtime_cfg.link_color orelse cfg.link_color;
            self.cursor_style = self.runtime_cfg.cursor_style orelse cfg.cursor_style;
            self.cursor_blink = self.runtime_cfg.cursor_blink orelse cfg.cursor_blink;
            for (self.tabs.items.items) |s| {
                s.ctx.blink_enabled = self.cursor_blink;
                s.ctx.base_cursor_style = self.cursor_style;
            }
            self.cursor_thick_px = self.runtime_cfg.cursor_thick_px orelse cfg.cursor_thick_px;
            self.selection_single_cell = self.runtime_cfg.selection_single_cell orelse cfg.selection_single_cell;
            self.click_to_move = self.runtime_cfg.click_to_move orelse cfg.click_to_move;
            self.find_numbers = self.runtime_cfg.find_match_numbers orelse cfg.find_match_numbers;
            self.find_num_scale = self.runtime_cfg.find_number_scale orelse cfg.find_number_scale;
            self.glide = self.runtime_cfg.cursor_glide orelse cfg.cursor_glide;
            self.glide_ms = self.runtime_cfg.cursor_glide_ms orelse cfg.cursor_glide_ms;
            self.cursor_overshoot = self.runtime_cfg.cursor_overshoot orelse cfg.cursor_overshoot;
            self.trail_ms = self.runtime_cfg.cursor_trail_ms orelse cfg.cursor_trail_ms;
            self.smooth_scroll = self.runtime_cfg.smooth_scroll orelse cfg.smooth_scroll;
            self.smooth_scroll_ms = self.runtime_cfg.smooth_scroll_ms orelse cfg.smooth_scroll_ms;
            self.selection_autoscroll = self.runtime_cfg.selection_autoscroll orelse cfg.selection_autoscroll;
            self.wheel_step = self.runtime_cfg.scroll_step orelse cfg.scroll_step;
            self.dir_cd_mod = self.runtime_cfg.dir_cd_mod orelse cfg.dir_cd_mod;
            self.dir_open_mod = self.runtime_cfg.dir_open_mod orelse cfg.dir_open_mod;
            self.pad_x = self.runtime_cfg.pad_x orelse cfg.pad_x;
            self.pad_y = self.runtime_cfg.pad_y orelse cfg.pad_y;
            self.alt_pad_x = self.runtime_cfg.alt_pad_x orelse cfg.alt_pad_x;
            self.alt_pad_y = self.runtime_cfg.alt_pad_y orelse cfg.alt_pad_y;
            self.linear_blending = self.runtime_cfg.linear_blending orelse cfg.linear_blending;

            // Subpixel flips with font-subpixel or background-opacity; baked
            // glyphs carry their coverage format, so drop them on a change.
            const subpixel = wantSubpixel(&self.runtime_cfg);
            if (subpixel != self.ft_face.subpixel) {
                self.ft_face.subpixel = subpixel;
                self.atlas.clear();
                self.glyphs.clearRetainingCapacity();
                self.atlas_gen +%= 1;
            }

            const nerd_symbols = self.runtime_cfg.font_nerd_symbols orelse cfg.font_nerd_symbols;
            if (nerd_symbols != self.ft_face.nerd_symbols) {
                self.ft_face.nerd_symbols = nerd_symbols;
                self.atlas.clear();
                self.glyphs.clearRetainingCapacity();
                self.atlas_gen +%= 1;
            }

            if (geo_changed) {
                const pt = self.runtime_cfg.font_size orelse cfg.font_default_size;
                self.setFontSize(pt);
            }
            // Tab bar visibility changes the chrome height: reflow all tabs.
            if (tab_bar_changed) {
                self.resizeAllTabs();
                self.updateMinSize();
                self.csd_sig = 0;
            }
            if (cfg.indium and self.menu.open) {
                self.menu.syncConfig(cfg, &self.runtime_cfg, true);
            }
            self.ctx.grid.markAllDirty();
            self.needs_render = true;
        }

        /// LCD subpixel only on fully opaque windows: on a translucent
        /// surface the compositor blends the RGB split into color fringes.
        fn wantSubpixel(rc: *const config_loader.RuntimeConfig) bool {
            const opacity = rc.bg_opacity orelse cfg.bg_opacity;
            return (rc.font_subpixel orelse cfg.font_subpixel) and opacity == 0xFF;
        }

        fn gammaCache(self: *Self) ?*gamma_mod.Cache {
            return if (self.linear_blending) &self.gamma_cache else null;
        }

        fn updateMinSize(self: *Self) void {
            const tl = self.toplevel orelse return;
            const min_phys_w = @as(i32, 15) * self.cell_w + 2 * @as(i32, @intCast(self.currentPadX()));
            const hh: i32 = @intCast(self.chromeHeight());
            const min_phys_h = @as(i32, 3) * self.cell_h + 2 * @as(i32, @intCast(self.currentPadY())) + hh;
            c.wl_proxy_marshal(@ptrCast(tl), P.xdg_toplevel.SET_MIN_SIZE, self.unscalePxCeil(min_phys_w), self.unscalePxCeil(min_phys_h));
        }

        fn reloadFontMetrics(self: *Self, pt: f32) bool {
            const px = self.scaledFontPx(pt);
            self.ft_face.setPixelSize(px) catch return false;

            self.font_size_pt = pt;
            self.cell_w = self.ft_face.cell_w;
            self.cell_h = self.ft_face.cell_h;
            self.ascent = self.ft_face.ascent;

            self.atlas.clear();
            self.color_atlas.clear();
            self.glyphs.clearRetainingCapacity();
            self.keycap_baked = @splat(null);
            self.atlas_dirty = true;
            self.color_atlas_dirty = true;
            self.atlas_gen +%= 1;
            return true;
        }

        fn recomputeGrid(self: *Self) void {
            if (self.width <= 0 or self.height <= 0) return;
            // Cell metrics are window-shared (one atlas): every tab reflows.
            // Kitty cursor-advance math needs real cell pixels per tab.
            for (self.tabs.items.items) |s| {
                s.ctx.cell_w_px = @intCast(@max(1, self.cell_w));
                s.ctx.cell_h_px = @intCast(@max(1, self.cell_h));
            }
            self.resizeAllTabs();
            self.updateMinSize();
            self.csd_sig = 0;
            self.ctx.grid.markAllDirty();
            self.clearHover();
            self.needs_render = true;
        }

        fn syncScale(self: *Self) void {
            const new_s = self.scale_state.effectiveScale120();
            if (new_s == self.scale_120) return;
            self.scale_state.last_scale_120 = new_s;
            self.scale_120 = new_s;
            _ = self.reloadFontMetrics(self.font_size_pt);
            if (self.logical_w > 0 and self.logical_h > 0) {
                self.width = self.scalePx(self.logical_w);
                self.height = self.scalePx(self.logical_h);
                self.recomputeGrid();
            } else {
                self.updateMinSize();
            }
            self.needs_render = true;
        }

        fn syncSubsurfaceScale(self: *Self, sub_surf: ?*P.Surface, scaler: *P.SurfaceScaler) void {
            const ss = sub_surf orelse return;
            if (self.scale_state.usingFractional()) {
                scaler.attach(self.viewporter, ss);
            }
            scaler.apply(
                ss,
                self.want_compositor_v,
                self.scale_state.usingFractional(),
                self.intScale(),
                self.logical_w,
                self.logical_h,
            );
        }

        fn setFontSize(self: *Self, new_pt: f32) void {
            if (self.width <= 0 or self.height <= 0) return;
            const clamped_pt = @max(cfg.font_min_size, @min(cfg.font_max_size, new_pt));
            if (!self.reloadFontMetrics(clamped_pt)) return;
            self.recomputeGrid();
        }

        fn renderWaitMs(self: *Self) ?i32 {
            if (!self.needs_render or !self.configured or self.delayed_render.delayed) return null;
            if (self.pending_configure_serial != null and !self.is_resizing) return 0;
            if (self.frame_pending) return null;
            if (self.pending_resize != null or (cfg.indium and self.menu.open) or self.ctx.sync_output_deadline_ms == 0) return 0;
            if (self.sync_frame_deadline_ms == 0) self.sync_frame_deadline_ms = self.ctx.sync_output_deadline_ms;
            return @intCast(@max(0, self.sync_frame_deadline_ms - context_mod.nowMs()));
        }

        fn finishSyncOnPresent(self: *Self) void {
            self.sync_frame_deadline_ms = 0;
            if (self.ctx.syncOutputWaitMs() == 0) self.ctx.endSyncOutput();
        }

        fn present(self: *Self) void {
            self.finishSyncOnPresent();
            self.disarmDelayedRender();
            if (self.pending_resize) |p| {
                self.pending_resize = null;
                self.handleResize(p.w, p.h);
            }
            self.recreatePool() catch return;
            // Flow: advance animations to now. An unsettled flow forces
            // full frames (the cursor-only fast path can't cover motion)
            // and re-arms needs_render until everything converges — frames
            // stay paced by compositor frame callbacks, so 144Hz flows at
            // 144Hz and idle stays at zero frames.
            const flow_now = context_mod.nowMs();
            const voff: usize = @min(self.ctx.grid.view_offset, self.ctx.grid.sb_len);
            // Blink only hides the draw; history/copy hiding snaps the
            // physics so no stale glide replays on reappear.
            const view_live = voff == 0 and !self.copy_active;
            const flow_visible = (!(self.ctx.decscusr_blink orelse self.cursor_blink) or self.ctx.blink_visible) and self.ctx.show_cursor and view_live;
            // DECTCEM-hidden cursors snap too: TUIs (btop) hop the hidden
            // cursor across the screen every redraw, and gliding it would
            // spend frames animating nothing anyone can see.
            const flow_snap = !view_live or !self.ctx.show_cursor;
            self.flow.step(flow_now, self.ctx.cursor_col, self.ctx.cursor_row, voff, flow_visible, flow_snap, self.cell_w, self.cell_h, self.glide, self.glide_ms, self.cursor_overshoot, self.trail_ms, self.smooth_scroll, self.smooth_scroll_ms);
            if (cfg.indium) {
                if (self.ctx.indium.query_pending) {
                    self.ctx.indium.query_pending = false;
                    var qbuf: [128]u8 = undefined;
                    self.queuePtyOut(indium_mod.formatQueryReply(&qbuf, self.cell_w, self.cell_h, self.width, self.height, cfg.indium_max_layers));
                }
                const ipx: i32 = @intCast(self.currentPadX());
                const ipy: i32 = @intCast(self.chromeHeight() + self.currentPadY());
                const ieff: usize = self.flow.viewEff(self.ctx.grid.sb_len);
                const ify: i32 = self.flow.scrollShiftPx(self.cell_h);
                self.ctx.indium.updateVisibility(ipy, self.cell_h, ify, self.height, self.ctx.grid.sb_len, ieff, self.ctx.alt_active);
                if (self.ctx.indium.anyLookAtCursor()) {
                    self.ctx.indium.updateLookAt(ipx, ipy, self.cell_w, self.cell_h, self.ptrPxX(self.ptr_sx), self.ptrPxY(self.ptr_sy), self.ptr_inside);
                }
                self.ctx.indium.step(flow_now);
                for (self.ctx.indium.finished_exits.items) |eid| {
                    var ebuf: [64]u8 = undefined;
                    self.queuePtyOut(indium_mod.formatEventDone(&ebuf, eid));
                    if (self.indium_hover_id == eid) self.indium_hover_id = null;
                }
                self.ctx.indium.finished_exits.clearRetainingCapacity();
                if (self.ctx.indium.anyTicking()) {
                    var tbuf: [96]u8 = undefined;
                    self.queuePtyOut(indium_mod.formatEventTick(&tbuf, flow_now, self.width, self.height));
                }
            }
            // Drag-extend rides the INTERPOLATED viewport: extending on
            // the scroll event jumped the highlight ahead of the glide.
            // Whole travelled rows are consumed per frame (the fraction
            // stays), clamped to the painted span — two bool checks when
            // idle, nothing more.
            if (cfg.selection and self.sel_drag and self.sel.active and self.ctx.grid.rows != 0) {
                const sb = self.ctx.grid.sb_len;
                const e = self.flow.viewEff(sb);
                const top: u16 = @intCast(@min(sb - e, 65535));
                const bottom: u16 = @intCast(@min(sb - e + self.ctx.grid.rows - 1, 65535));
                if (self.sel.takeExtendRows(self.flow.shown_off, top, bottom)) {
                    self.refreshWordLineDrag();
                    self.needs_render = true;
                }
            }
            // Overlay-change detection: selection/find/hover/copy/shape
            // toggles alter pixels without cell writes. Any change forces
            // a full repaint (one bitmask compare per frame, covers all
            // present and future overlay sites).
            var ob: u32 = 0;
            if (self.find_active) ob |= 1;
            if (self.sel.active) ob |= 2;
            if (self.copy_active) ob |= 4;
            if (self.hover_active) ob |= 8;
            if (self.ctx.show_cursor) ob |= 16;
            if (self.ctx.focused) ob |= 32;
            if (self.trail_ms > 0 and self.flow.trail_n > 0) ob |= 64;
            if (voff != 0) ob |= 128;
            // Image placements paint over text without cell writes; a
            // removed last image must repaint the text beneath (ghost
            // otherwise). Presence bit transitions force that frame.
            if (cfg.kitty_gfx and self.ctx.images.placements.items.len > 0) ob |= 256;
            const cur_style = self.ctx.decscusr_style orelse self.cursor_style;
            ob |= (@as(u32, @backingInt(cur_style)) + 1) << 8;
            if (self.ctx.decscusr_style != null) ob |= 0x800;
            const cur_blink = self.ctx.decscusr_blink orelse self.cursor_blink;
            if (cur_blink) ob |= 0x1000;
            if (self.ctx.decscusr_blink != null) ob |= 0x2000;
            // Preedit overlay and flow animation transitions: ending preedit
            // or landing a cursor glide / smooth scroll forces a full frame
            // on transition so all intermediate pixels and paddings are wiped clean.
            if (cfg.ime and self.ime.focused and self.ime.preedit_len > 0) ob |= 0x4000;
            if (!self.flow.settled()) ob |= 0x8000;
            if (ob != self.last_overlay) {
                self.ctx.grid.markAllDirty();
                self.last_overlay = ob;
            }
            // IME candidate window tracks the cursor (moves, scrolls,
            // resizes). Sealed only when the rect actually moved.
            if (cfg.ime and self.ime.focused) {
                if (self.imePushRect()) {
                    c.wl_proxy_marshal(@ptrCast(self.ti), P.text_input.COMMIT);
                    self.ime.serial += 1;
                }
            }
            // Overlay scrollbar: visibility target latches per frame;
            // opacity glides toward it (quick in, slow linger out). Any
            // travel forces full frames; landing on zero takes one last
            // full clean so no residue ghosts on a dirty-row frame.
            if (cfg.scrollbar) {
                self.sb_show = self.scrollbarVisible(flow_now);
                const target: u8 = if (self.sb_show) scrollbar_mod.MAX_ALPHA else 0;
                const tau: i64 = if (self.sb_show) scrollbar_mod.FADE_IN_MS else scrollbar_mod.FADE_OUT_MS;
                const stepped = scrollbar_mod.stepAlpha(self.sb_alpha, target, flow_now - self.sb_last_ms, tau);
                if (stepped != self.sb_alpha) {
                    self.sb_alpha = stepped;
                    if (self.sb_alpha == 0) self.ctx.grid.markAllDirty();
                    self.needs_render = true;
                }
                self.sb_last_ms = flow_now;
            }
            const is_prof = self.profile_on;
            const t0: i64 = if (is_prof) context_mod.nowMs() else 0;
            if (cfg.indium and !self.indium_gpu_off) {
                if (self.indium_egl_inproc) {
                    if (self.indiumOrMenuActive() or self.egl_sub.has_drawn) {
                        _ = self.egl_sub.ensureInit(self.gpa, self.display, self.compositor, self.subcompositor, self.surface, self.width, self.height);
                    }
                } else if (self.indiumOrMenuActive()) {
                    _ = self.dmabuf_sub.ensureActive(self.gpa, self.compositor, self.subcompositor, self.surface, self.width, self.height);
                } else if (self.dmabuf_sub.active) {
                    self.dmabuf_sub.deactivate(self.display, self.surface);
                    self.ctx.grid.markAllDirty();
                }
            }
            if (cfg.indium and self.menu.open) {
                self.menu.live_dither = !self.menuCpuActive();
                self.menu.renderer_label = if (self.menuCpuActive()) "CPU SHM" else if (self.egl_sub.active) "EGL Sub" else "GLES 3.0";
                self.menu.cell_w = self.cell_w;
                self.menu.syncTheme(self.ctx.bg, self.ctx.fg, &self.ctx.palette);
                self.ensureMenuHero();
                if (self.indium_gpu_off or !self.dmabuf_sub.active or self.dmabuf_sub.ready()) {
                    self.menu.armClock(flow_now);
                    _ = self.menu.step(flow_now);
                }
            }
            const dmg = self.renderCells();
            // If renderCells() overflowed the atlas and cleared it, re-pack hero
            // glyphs into the fresh atlas before submitting GPU instances.
            if (cfg.indium and self.menu.open) {
                self.ensureMenuHero();
            }
            const t1: i64 = if (is_prof) context_mod.nowMs() else 0;
            if (is_prof) {
                prof_frames += 1;
                const now = context_mod.nowMs();
                if (now - prof_last_sec >= 1000) {
                    std.debug.print("[zinc profile] fps: {}, render: {}ms\n", .{ prof_frames, t1 - t0 });
                    prof_frames = 0;
                    prof_last_sec = now;
                }
            }
            const menu_extra: gl_mod.ExtraDrawCtx = if (cfg.indium and self.menu.open) .{
                .ptr = @ptrCast(self),
                .appendFn = appendMenuGpuCb,
            } else .{};
            const indium_settled = if (cfg.indium) self.ctx.indium.settled() and !self.ctx.indium.anyTicking() and self.menu.settled() else true;
            if (cfg.indium and self.dmabuf_sub.active) {
                const offsets = self.cellOffsets();
                self.syncSubsurfaceScale(self.dmabuf_sub.sub_surface, &self.dmabuf_sub.scaler);
                self.dmabuf_sub.resize(self.width, self.height, self.resize_settle_ms > 0);
                self.dmabuf_sub.render(
                    self.ctx.indium.layers.items,
                    &self.atlas,
                    &self.atlas_dirty,
                    &self.color_atlas,
                    &self.color_atlas_dirty,
                    offsets.x,
                    offsets.y,
                    self.cell_w,
                    self.cell_h,
                    self.width,
                    self.height,
                    .{
                        .ptr = @ptrCast(self),
                        .getGlyph = indiumGlyphCb,
                        .cell_w = self.cell_w,
                        .ascent = self.ascent,
                    },
                    menu_extra,
                );
            } else if (cfg.indium and self.egl_sub.active) {
                const offsets = self.cellOffsets();
                self.syncSubsurfaceScale(self.egl_sub.sub_surface, &self.egl_sub.scaler);
                self.egl_sub.resize(self.width, self.height, self.resize_settle_ms > 0);
                self.egl_sub.render(
                    self.ctx.indium.layers.items,
                    &self.atlas,
                    &self.atlas_dirty,
                    &self.color_atlas,
                    &self.color_atlas_dirty,
                    offsets.x,
                    offsets.y,
                    self.cell_w,
                    self.cell_h,
                    self.width,
                    self.height,
                    .{
                        .ptr = @ptrCast(self),
                        .getGlyph = indiumGlyphCb,
                        .cell_w = self.cell_w,
                        .ascent = self.ascent,
                    },
                    menu_extra,
                );
            }
            // Nothing painted on CPU SHM AND nothing animating on Indium: skip commit.
            const has_pending_cfg = self.pending_configure_serial != null;
            if (dmg.empty and self.resize_settle_ms == 0 and self.flow.settled() and indium_settled and !has_pending_cfg) {
                self.needs_render = false;
                return;
            }
            if (self.surface) |s| {
                self.main_scaler.apply(
                    s,
                    self.want_compositor_v,
                    self.scale_state.usingFractional(),
                    self.intScale(),
                    self.logical_w,
                    self.logical_h,
                );
            }
            if (!dmg.empty or self.resize_settle_ms > 0 or !self.flow.settled() or !self.indiumGpuActive() or has_pending_cfg) {
                c.wl_proxy_marshal(@ptrCast(self.surface), P.core.SURFACE_ATTACH, self.buffer, @as(i32, 0), @as(i32, 0));
                if (dmg.empty or self.resize_settle_ms > 0 or has_pending_cfg) {
                    c.wl_proxy_marshal(@ptrCast(self.surface), P.core.SURFACE_DAMAGE_BUFFER, @as(i32, 0), @as(i32, 0), self.width, self.height);
                } else {
                    c.wl_proxy_marshal(@ptrCast(self.surface), P.core.SURFACE_DAMAGE_BUFFER, dmg.x, dmg.y, dmg.w, dmg.h);
                }
            }
            if (self.pending_configure_serial) |serial| {
                if (self.xdg_surface) |xs| {
                    if (self.logical_w > 0 and self.logical_h > 0) {
                        c.wl_proxy_marshal(@ptrCast(xs), P.xdg_surface.SET_WINDOW_GEOMETRY, @as(i32, 0), @as(i32, 0), self.logical_w, self.logical_h);
                    }
                    c.wl_proxy_marshal(@ptrCast(xs), P.xdg_surface.ACK_CONFIGURE, serial);
                }
                self.pending_configure_serial = null;
            }
            if (self.frame_cb) |old| {
                c.wl_proxy_destroy(@ptrCast(old));
                self.frame_cb = null;
            }
            const cb: ?*P.Callback = @ptrCast(c.wl_proxy_marshal_constructor(
                @ptrCast(self.surface),
                P.core.SURFACE_FRAME,
                P.core.callback,
                @as(?*anyopaque, null),
            ));
            self.frame_cb = cb;
            self.fbl = FrameListener{ .done = appOnFrameDone };
            _ = c.wl_proxy_add_listener(@ptrCast(cb), @ptrCast(&self.fbl), @ptrCast(self));
            c.wl_proxy_marshal(@ptrCast(self.surface), P.core.SURFACE_COMMIT);
            _ = c.wl_display_flush(self.display);
            self.frame_pending = true;
            self.needs_render = !self.flow.settled() or !indium_settled;
        }

        // -- main loop ------------------------------------------------------

        fn markActivity(self: *Self) void {
            self.last_activity_ms = context_mod.nowMs();
            self.idle_trimmed = false;
        }

        pub fn run(self: *Self) void {
            const wl_fd = c.wl_display_get_fd(self.display);
            // 64KB reads: the pipe holds 64KB, so one syscall gulps a full
            // drain and writers do full-size bursts instead of partial-write
            // churn on a perpetually near-full buffer (zt parity).
            var pty_buf: [65536]u8 = undefined;
            // Dynamic poll set: wl + one fd per tab + repeat/config/worker.
            var fds: std.ArrayList(linux.pollfd) = .empty;
            defer fds.deinit(self.gpa);
            while (self.running) {
                while (c.wl_display_prepare_read(self.display) != 0) {
                    if (c.wl_display_dispatch_pending(self.display) < 0) {
                        self.running = false;
                        break;
                    }
                }
                if (!self.running) break;
                if (c.wl_display_flush(self.display) < 0) {
                    const err = c.wl_display_get_error(self.display);
                    if (err != 0 and err != @backingInt(linux.E.AGAIN)) {
                        self.running = false;
                        break;
                    }
                }
                const worker_fd: i32 = if (cfg.indium) self.dmabuf_sub.sockFd() else -1;
                fds.clearRetainingCapacity();
                fds.append(self.gpa, .{ .fd = wl_fd, .events = linux.POLL.IN, .revents = 0 }) catch {
                    self.running = false;
                    break;
                };
                const tab_base = fds.items.len;
                for (self.tabs.items.items) |s| {
                    const ev: i16 = linux.POLL.IN | @as(i16, if (s.pty_out_off < s.pty_out_q.items.len) linux.POLL.OUT else 0);
                    fds.append(self.gpa, .{ .fd = s.pty_fd, .events = ev, .revents = 0 }) catch {
                        self.running = false;
                        break;
                    };
                }
                if (!self.running) break;
                const repeat_idx = fds.items.len;
                fds.append(self.gpa, .{ .fd = self.repeat_fd, .events = linux.POLL.IN, .revents = 0 }) catch {
                    self.running = false;
                    break;
                };
                const config_idx = fds.items.len;
                fds.append(self.gpa, .{ .fd = self.config_fd, .events = linux.POLL.IN, .revents = 0 }) catch {
                    self.running = false;
                    break;
                };
                const worker_idx = fds.items.len;
                fds.append(self.gpa, .{ .fd = worker_fd, .events = linux.POLL.IN, .revents = 0 }) catch {
                    self.running = false;
                    break;
                };
                const render_delay_idx = fds.items.len;
                fds.append(self.gpa, .{ .fd = self.render_delay_fd, .events = linux.POLL.IN, .revents = 0 }) catch {
                    self.running = false;
                    break;
                };
                var poll_timeout: i32 = self.ctx.getTimeoutMs();
                if (self.renderWaitMs()) |wait| {
                    poll_timeout = if (poll_timeout < 0) wait else @min(poll_timeout, wait);
                }
                // A persistent alternate screen gets its own padding even
                // if the child goes idle. Window resizes already refit it.
                const resize_deadline = if (self.resize_settle_ms > 0)
                    self.resize_settle_ms
                else
                    self.activeSurface().altPaddingDeadline();
                if (resize_deadline > 0) {
                    const now = context_mod.nowMs();
                    if (now >= resize_deadline) {
                        poll_timeout = 0;
                    } else {
                        const rem: i32 = @intCast(resize_deadline - now);
                        poll_timeout = if (poll_timeout < 0) rem else @min(poll_timeout, rem);
                    }
                }
                // Scrollbar fade animation: ~30fps frames while the
                // target flips or opacity travels (expiry while idle is
                // covered: the target re-evaluates fresh every loop).
                if (self.sbNeedsFrames(context_mod.nowMs())) {
                    poll_timeout = if (poll_timeout < 0) 33 else @min(poll_timeout, 33);
                }
                // Selection edge autoscroll: wake at 60Hz while a
                // drag is parked in an edge zone, or the scroll
                // stalls once the glide settles between rows. The
                // fine cadence keeps the accelerated rate streaming
                // instead of stepping in bursts.
                if (cfg.selection and self.selEdgeActive()) {
                    poll_timeout = if (poll_timeout < 0) 16 else @min(poll_timeout, 16);
                }
                const prc = linux.poll(fds.items.ptr, fds.items.len, poll_timeout);
                if (linux.errno(prc) == .SUCCESS and (fds.items[0].revents & linux.POLL.IN) != 0) {
                    if (c.wl_display_read_events(self.display) < 0) {
                        self.running = false;
                        break;
                    }
                } else {
                    _ = c.wl_display_cancel_read(self.display);
                }
                if (c.wl_display_dispatch_pending(self.display) < 0) {
                    self.running = false;
                    break;
                }

                if (self.resize_settle_ms > 0 and context_mod.nowMs() >= self.resize_settle_ms) {
                    self.settleResize();
                }

                if (cfg.indium and worker_fd >= 0 and (fds.items[worker_idx].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) != 0) {
                    const out = self.dmabuf_sub.pollWorker(self.display, self.surface);
                    if (out.attached_first) {
                        self.ctx.grid.markAllDirty();
                        self.needs_render = true;
                    }
                    if (out.need_render) self.needs_render = true;
                }

                // Delayed-render timer (upstream render-delay feature): a
                // fired deadline means the coalesced frame is now due. Keyed
                // off its own dynamic poll slot, not a fixed index.
                var render_due = false;
                if (self.render_delay_fd >= 0 and (fds.items[render_delay_idx].revents & linux.POLL.IN) != 0) {
                    var exp: u64 = 0;
                    _ = linux.read(self.render_delay_fd, @ptrCast(&exp), 8);
                    render_due = self.delayed_render.delayed and context_mod.nowNs() >= self.delayed_render.upper_deadline_ns;
                    self.delayed_render.onTimer();
                }

                // Per-tab PTY IO. Every tab parses independently so background
                // history stays live (Ghostty parity); only the active tab
                // drives cursor/selection/alt-screen side effects and frames.
                // HUP/EOF closures are collected and applied after the walk so
                // removing a tab never invalidates the poll-slot mapping.
                var closed: [64]usize = undefined;
                var closed_n: usize = 0;
                var saw_pty_data = false;
                var hit_drain_cap = false;
                const active_prev_sync = self.ctx.sync_output_deadline_ms != 0;
                for (self.tabs.items.items, 0..) |s, i| {
                    const rev = fds.items[tab_base + i].revents;
                    if ((rev & linux.POLL.OUT) != 0) flushSurfaceOut(s);
                    if ((rev & linux.POLL.IN) != 0) {
                        self.markActivity();
                        const is_active = i == self.tabs.active;
                        const drain_t0 = context_mod.nowMs();
                        while (true) {
                            const rrc = linux.read(s.pty_fd, &pty_buf, pty_buf.len);
                            const rerr = linux.errno(rrc);
                            if (rerr == .AGAIN) break;
                            if (rerr != .SUCCESS or rrc == 0) {
                                if (closed_n < closed.len) {
                                    closed[closed_n] = i;
                                    closed_n += 1;
                                }
                                break;
                            }
                            if (is_active) saw_pty_data = true;
                            self.tracePty(pty_buf[0..rrc]);
                            const prev_mouse_mode = s.ctx.mouse_mode;
                            const prev_alt = s.ctx.alt_active;
                            const prev_title_len = s.ctx.title_len;
                            s.ctx.parsePty(pty_buf[0..rrc]);
                            self.syncIndiumClearStateFor(s);
                            if (s.ctx.title_len != prev_title_len) {
                                if (is_active) self.updateWindowTitle();
                                self.needs_render = true; // tab bar label
                            }
                            if (is_active) {
                                if (s.ctx.mouse_mode != prev_mouse_mode) {
                                    if (s.ctx.mouse_mode == .off) {
                                        self.mouse_buttons = 0;
                                        self.last_mouse_cell = null;
                                        self.mouse_axis_pending = 0;
                                    } else {
                                        self.last_mouse_cell = null;
                                        if (cfg.selection and self.sel.active) {
                                            self.sel.clear();
                                        }
                                    }
                                    self.refreshCursor();
                                }
                                if (s.ctx.alt_active != prev_alt) {
                                    self.handleAltChange();
                                }
                                self.needs_render = true;
                            } else if (!s.activity) {
                                s.activity = true;
                                self.needs_render = true; // activity dot
                            }
                            if (context_mod.nowMs() - drain_t0 >= 8) {
                                if (is_active) hit_drain_cap = true;
                                break;
                            }
                        }
                    }
                    var tab_closed = false;
                    // Shell gone with nothing left to read: Linux reports HUP
                    // without IN, so the read path never sees EIO and poll()
                    // would return instantly forever. Close just this tab.
                    if ((rev & linux.POLL.IN) == 0 and (rev & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                        tab_closed = true;
                        if (closed_n < closed.len) {
                            closed[closed_n] = i;
                            closed_n += 1;
                        }
                    }
                    if (!tab_closed and (closed_n == 0 or closed[closed_n - 1] != i)) {
                        // Drain any queued alternate-screen exit before applying padding.
                        const padding_deadline = s.altPaddingDeadline();
                        if (i == self.tabs.active and self.resize_settle_ms == 0 and padding_deadline > 0) {
                            const now = context_mod.nowMs();
                            if (now >= padding_deadline) {
                                self.resizeTab(s, now);
                                s.ctx.grid.markAllDirty();
                                self.needs_render = true;
                            }
                        }
                    }
                }
                // Coalesce the active tab's render bursts (upstream delayed
                // render): arm a short delay while streaming, force a frame
                // when the deadline expired or the drain cap was hit.
                // Synchronized output (mode 2026) already owns frame
                // coalescing: skip delayed_render while active and disarm on
                // exit so the completed frame presents right away.
                if (saw_pty_data and self.render_delay_fd >= 0) {
                    if (render_due or hit_drain_cap or active_prev_sync or self.ctx.sync_output_deadline_ms != 0) {
                        self.disarmDelayedRender();
                    } else if (self.delayed_render.onPtyData(context_mod.nowNs())) |wait_ns| {
                        self.renderDelayArm(wait_ns);
                    } else {
                        self.renderDelayArm(0);
                    }
                }
                if (closed_n > 0) {
                    // --hold keeps the window alive after its only child
                    // exits: drop the PTY but keep the tab and surface.
                    if (self.hold and self.tabs.count() == 1 and closed_n == 1) {
                        self.detachPty(self.activeSurface());
                    } else {
                        var j = closed_n;
                        while (j > 0) {
                            j -= 1;
                            self.closeTab(closed[j]);
                        }
                        if (!self.running) break;
                    }
                }
                if (self.config_fd >= 0 and (fds.items[config_idx].revents & linux.POLL.IN) != 0) {
                    self.drainConfigEvents();
                }
                if (self.repeat_fd >= 0 and (fds.items[repeat_idx].revents & linux.POLL.IN) != 0) {
                    self.markActivity();
                    // Repeat tick: drain the timer and re-emit.
                    var exp: u64 = 0;
                    _ = linux.read(self.repeat_fd, @ptrCast(&exp), 8);
                    if (self.repeat_armed) {
                        self.handleSym(self.repeat_sym, self.repeat_keycode);
                    }
                }
                if (self.ctx.tick()) {
                    self.needs_render = true;
                }
                // Scrollbar fade/show glide needs frames until the target
                // latches and opacity lands (present() does both; the
                // zero landing takes one last full clean).
                if (self.sbNeedsFrames(context_mod.nowMs())) {
                    self.needs_render = true;
                }
                // Edge autoscroll tick: scroll the viewport while a
                // selection drag is parked in the top/bottom edge
                // cell. Runs every iteration (not only mid-drag) so
                // stale timing resets when the drag ends.
                if (cfg.selection and self.selEdgeTick(context_mod.nowMs())) {
                    self.needs_render = true;
                }
                if (self.renderWaitMs() == 0) self.present();

                // Idle settle trimming: if no PTY or input activity for 2000ms, reclaim free arena memory to Linux.
                const now_idle = context_mod.nowMs();
                if (!self.idle_trimmed and (now_idle - self.last_activity_ms >= 2000)) {
                    trimMemory();
                    self.idle_trimmed = true;
                }
            }
        }

        // -- input ----------------------------------------------------------

        fn sendToPty(self: *Self, data: []const u8) void {
            // Typing re-follows live output after scrollback parking:
            // output holds the viewport, keypresses release it — snapped,
            // so the prompt reads NOW instead of swooping in over 110ms.
            if (self.ctx.grid.view_offset != 0) {
                self.ctx.grid.view_offset = 0;
                self.flow.snapView(0);
                self.sel.beginExtend(self.flow.shown_off);
                self.needs_render = true;
            }
            pty_mod.writeAll(self.activeSurface().pty_fd, data);
        }

        /// Write-callback bridge: lets Context.emit answer shell queries.
        fn ptyWrite(user: ?*anyopaque, data: []const u8) void {
            const u = user orelse return;
            const fd: i32 = @intCast(@intFromPtr(u));
            pty_mod.writeAll(fd, data);
        }

        fn ptyClipboardWrite(user: ?*anyopaque, text: []u8) void {
            const self: *Self = @ptrCast(@alignCast(user));
            if (self.last_serial == 0) {
                self.gpa.free(text);
                return;
            }
            self.setClipboardText(text);
        }

        // -- IME (text-input-v3) -------------------------------------------------
        // fcitx5/ibus composition: preedit renders inline (never touches the
        // grid), commits go verbatim to the shell. Foot-measured behavior:
        // enable on ti-enter, serial-checked done batches, candidate rect
        // at the cursor (preedit end while composing).

        /// Surface coords of the candidate anchor: cursor cell, or the
        /// preedit visual end while composing (foot parity).
        fn imeRectNow(self: *const Self) [4]i32 {
            const px: i32 = @intCast(self.currentPadX());
            const py: i32 = @intCast(self.currentPadY());
            const hh: i32 = @intCast(self.chromeHeight());
            var col: i32 = self.ctx.cursor_col;
            if (self.ime.preedit_len > 0) {
                const t = self.ime.preeditSlice();
                var idx: usize = 0;
                while (idx < t.len) {
                    const len = std.unicode.utf8ByteSequenceLength(t[idx]) catch break;
                    if (len == 0 or idx + len > t.len) break;
                    const cp = std.unicode.utf8Decode(t[idx..][0..len]) catch break;
                    col += @as(i32, @intCast(ime_mod.cellWidth(cp)));
                    idx += len;
                }
            }
            col = @min(col, @as(i32, self.ctx.grid.cols));
            return .{
                self.unscalePx(px + col * self.cell_w),
                self.unscalePx(hh + py + @as(i32, self.ctx.cursor_row) * self.cell_h),
                @max(1, self.unscalePx(self.cell_w)),
                @max(1, self.unscalePx(self.cell_h)),
            };
        }

        /// Marshal a cursor rectangle when it moved. No commit here; the
        /// caller seals the batch (enable/done paths commit + bump serial).
        fn imePushRect(self: *Self) bool {
            if (!cfg.ime or self.ti == null) return false;
            const r = self.imeRectNow();
            if (r[0] == self.ime_rect_sent[0] and r[1] == self.ime_rect_sent[1] and
                r[2] == self.ime_rect_sent[2] and r[3] == self.ime_rect_sent[3]) return false;
            c.wl_proxy_marshal(@ptrCast(self.ti), P.text_input.SET_CURSOR_RECTANGLE, r[0], r[1], r[2], r[3]);
            self.ime_rect_sent = r;
            return true;
        }

        /// State commit: surrounding text + rect, sealed. Bumps the serial
        /// that done() must echo (stale batches are dropped whole).
        fn imeSendState(self: *Self) void {
            if (!cfg.ime or self.ti == null or !self.ime.focused) return;
            var buf: [ime_mod.MAX_TEXT]u8 = undefined;
            const s = ime_mod.surroundingText(&self.ctx.grid, self.ctx.cursor_col, self.ctx.cursor_row, &buf);
            var z: [ime_mod.MAX_TEXT + 1]u8 = undefined;
            @memcpy(z[0..s.len], buf[0..s.len]);
            z[s.len] = 0;
            const zs: [*:0]const u8 = @ptrCast(&z);
            c.wl_proxy_marshal(@ptrCast(self.ti), P.text_input.SET_SURROUNDING_TEXT, zs, @as(i32, @intCast(s.cursor)), @as(i32, @intCast(s.cursor)));
            self.ime.setSent(buf[0..s.cursor], buf[s.cursor..s.len]);
            _ = self.imePushRect();
            c.wl_proxy_marshal(@ptrCast(self.ti), P.text_input.COMMIT);
            self.ime.serial += 1;
        }

        /// Protocol state is invalidated by enter/disable: the next batch
        /// must resend surrounding text and the cursor rectangle even when
        /// they compare equal to what was sent before focus was lost.
        fn imeInvalidateSent(self: *Self) void {
            self.ime.forgetSent();
            self.ime_rect_sent = .{ std.math.minInt(i32), 0, 0, 0 };
        }

        /// Change-gated resync used after done(): fcitx5 acks every commit
        /// with a forced done, so resending unchanged state loops forever
        /// (#44). Sends only when surrounding text or the cursor rect
        /// actually moved; the enable path uses imeSendState directly.
        fn imeSyncState(self: *Self) void {
            if (!cfg.ime or self.ti == null or !self.ime.focused) return;
            var buf: [ime_mod.MAX_TEXT]u8 = undefined;
            const s = ime_mod.surroundingText(&self.ctx.grid, self.ctx.cursor_col, self.ctx.cursor_row, &buf);
            const r = self.imeRectNow();
            if (self.ime.sentMatches(buf[0..s.cursor], buf[s.cursor..s.len]) and
                std.mem.eql(i32, &r, &self.ime_rect_sent)) return;
            self.imeSendState();
        }

        fn imeEnable(self: *Self) void {
            if (!cfg.ime or self.ti == null or !self.ime.focused) return;
            self.ime.resetAll();
            self.imeInvalidateSent();
            c.wl_proxy_marshal(@ptrCast(self.ti), P.text_input.ENABLE);
            c.wl_proxy_marshal(@ptrCast(self.ti), P.text_input.SET_CONTENT_TYPE, P.text_input.HINT_NONE, P.text_input.PURPOSE_TERMINAL);
            self.imeSendState();
        }

        fn imeDisable(self: *Self) void {
            if (!cfg.ime or self.ti == null) return;
            self.ime.resetAll();
            self.imeInvalidateSent();
            self.ime.focused = false;
            c.wl_proxy_marshal(@ptrCast(self.ti), P.text_input.DISABLE);
            c.wl_proxy_marshal(@ptrCast(self.ti), P.text_input.COMMIT);
            self.ime.serial += 1;
            self.needs_render = true;
        }

        /// (Re)arm the repeat timer: first fire after value_ms, then every
        /// interval_ms (0 = one-shot). All-zero disarms.
        fn repeatSet(self: *Self, value_ms: i64, interval_ms: i64) void {
            if (self.repeat_fd < 0) return;
            var exp: u64 = 0;
            _ = linux.read(self.repeat_fd, @ptrCast(&exp), 8);
            const spec = linux.itimerspec{
                .it_interval = .{
                    .sec = @intCast(@divFloor(interval_ms, 1000)),
                    .nsec = @intCast(@mod(interval_ms, 1000) * 1_000_000),
                },
                .it_value = .{
                    .sec = @intCast(@divFloor(value_ms, 1000)),
                    .nsec = @intCast(@mod(value_ms, 1000) * 1_000_000),
                },
            };
            _ = linux.timerfd_settime(self.repeat_fd, .{}, &spec, null);
        }

        fn repeatDisarm(self: *Self) void {
            self.repeat_armed = false;
            self.repeatSet(0, 0);
        }

        fn renderDelayArm(self: *Self, ns: i64) void {
            if (self.render_delay_fd < 0) return;
            var exp: u64 = 0;
            _ = linux.read(self.render_delay_fd, @ptrCast(&exp), 8);
            const clamped = @max(@as(i64, 0), ns);
            const spec = linux.itimerspec{
                .it_interval = .{ .sec = 0, .nsec = 0 },
                .it_value = .{
                    .sec = @intCast(@divFloor(clamped, 1_000_000_000)),
                    .nsec = @intCast(@mod(clamped, 1_000_000_000)),
                },
            };
            _ = linux.timerfd_settime(self.render_delay_fd, .{}, &spec, null);
        }

        fn disarmDelayedRender(self: *Self) void {
            self.delayed_render.onPresent();
            self.renderDelayArm(0);
        }

        // -- overlay scrollbar -------------------------------------------------
        // History position + proportion; click jumps, drag scrubs. Pure
        // overlay: never touches grid, selection, or Protocol state.

        /// Current bar geometry (interpolated offset, so the thumb glides
        /// with the content instead of stepping row to row).
        fn sbGeom(self: *Self) scrollbar_mod.Geom {
            const hh: i32 = @intCast(self.chromeHeight());
            var g = scrollbar_mod.layout(
                self.width,
                self.height - hh,
                @intCast(self.currentPadY()),
                self.cell_h,
                self.ctx.grid.rows,
                self.ctx.grid.sb_len,
                self.flow.shown_off,
            );
            g.track_y += hh;
            g.thumb_y += hh;
            return g;
        }

        /// Bar visibility this frame: history + primary screen + local
        /// mouse. Drags and parked views never fade; the live view fades
        /// after scrollbar_fade_ms of calm (0 = always show).
        fn scrollbarVisible(self: *const Self, now_ms: i64) bool {
            if (!cfg.scrollbar) return false;
            if (self.ctx.alt_active or self.ctx.mouse_mode != .off) return false;
            if (self.ctx.grid.sb_len == 0) return false;
            if (self.sb_dragging) return true;
            if (self.ctx.grid.view_offset > 0) return true;
            if (cfg.scrollbar_fade_ms == 0) return true;
            return now_ms - self.sb_active_ms < @as(i64, cfg.scrollbar_fade_ms);
        }

        fn sbBump(self: *Self) void {
            const now = context_mod.nowMs();
            self.sb_active_ms = now;
            self.sb_last_ms = now;
        }

        /// True while the bar needs frames: the visibility target can
        /// flip while idle (fade clock), or opacity is still traveling.
        /// present() latches the target and steps the opacity.
        fn sbNeedsFrames(self: *const Self, now_ms: i64) bool {
            if (!cfg.scrollbar) return false;
            const want = self.scrollbarVisible(now_ms);
            const tgt: u8 = if (want) scrollbar_mod.MAX_ALPHA else 0;
            return want != self.sb_show or self.sb_alpha != tgt;
        }

        // -- selection edge autoscroll ---------------------------------------
        // Holding a selection drag in the top/bottom edge zone (the
        // outer three rows) scrolls the viewport through history
        // (up) or back toward live (down) while the drag continues,
        // so a selection can span more than one screenful. Speed
        // grows with depth into the zone and with hold time. The
        // focus rides the painted viewport via takeExtendRows in
        // present(), which keeps the highlight glued to the
        // smooth-scroll glide.

        /// Fractional pointer row relative to the grid top (cell 0
        /// spans [0, 1); negative is above the grid). Raw pixels, not
        /// the clamped ptrCell row, so pushing past the grid into
        /// the padding speeds the scroll up.
        fn ptrRowF(self: *Self) f32 {
            const offs = self.cellOffsets();
            const py: i32 = self.ptrPxY(self.ptr_sy);
            const ch: f32 = @floatFromInt(@max(self.cell_h, 1));
            return @as(f32, @floatFromInt(py - offs.y)) / ch;
        }

        /// Edge zone under the pointer for the live selection drag,
        /// or null when no drag is parked in a zone the viewport can
        /// serve. The pointer above the grid (negative row, including
        /// the chrome strip) is the top past-grid zone, symmetric with
        /// dragging below the window: during an active drag it belongs
        /// to the selection, not the chrome hover handlers.
        fn selEdgeAt(self: *Self) ?selection_mod.EdgeScroll {
            if (!self.selection_autoscroll) return null;
            if (!self.sel_drag or !self.sel.active or !self.sel.drag_moved) return null;
            if (self.ctx.alt_active or self.ctx.mouse_mode != .off or self.copy_active or self.find_active) return null;
            if (cfg.indium and self.menu.open) return null;
            const rows = self.ctx.grid.rows;
            if (rows == 0 or self.cell_h <= 0) return null;
            return selection_mod.edgeScrollAt(self.ptrRowF(), rows);
        }

        /// True while a selection drag is parked in an edge zone with
        /// scrollable history in that direction: the run loop then
        /// wakes on a short timer and ticks the autoscroll.
        fn selEdgeActive(self: *Self) bool {
            const edge = self.selEdgeAt() orelse return false;
            return if (edge.dir > 0)
                self.ctx.grid.view_offset < self.ctx.grid.sb_len
            else
                self.ctx.grid.view_offset > 0;
        }

        /// Advance edge autoscroll by the elapsed time since the last
        /// tick and scroll the viewport. Returns true when the
        /// viewport moved.
        fn selEdgeTick(self: *Self, now_ms: i64) bool {
            if (!self.sel_drag or !self.sel.active) {
                self.sel.resetEdge();
                return false;
            }
            const edge = self.selEdgeAt() orelse {
                self.sel.resetEdge();
                return false;
            };
            const delta = self.sel.edgeTick(now_ms, edge, self.ctx.grid.view_offset < self.ctx.grid.sb_len, self.ctx.grid.view_offset > 0);
            if (delta == 0) return false;
            self.ctx.grid.scrollView(delta);
            // Head-start the glide by half the stepped rows so the
            // painted viewport starts moving in the next frame
            // instead of waiting out the exponential chase from a
            // standstill. The bound is the settled target, so this
            // can never paint past the live view offset.
            // takeExtendRows in present() consumes the advance.
            const target: f32 = @floatFromInt(self.ctx.grid.view_offset);
            const half: f32 = @as(f32, @floatFromInt(delta)) * 0.5;
            if (delta > 0) {
                self.flow.shown_off = @min(target, self.flow.shown_off + half);
            } else {
                self.flow.shown_off = @max(target, self.flow.shown_off + half);
            }
            self.clearHover(); // content moved under the cursor
            if (cfg.scrollbar) self.sbBump();
            self.needs_render = true;
            return true;
        }

        /// Re-derive a word/line drag from the painted cell under the
        /// pointer after a scroll extension: takeExtendRows shifts
        /// only the focus row, so the span columns (and wrapped-line
        /// boundaries) must come from the new edge row. Cell and
        /// column modes keep their shifted focus, since the pointer
        /// column already is the focus column there.
        fn refreshWordLineDrag(self: *Self) void {
            if (self.sel.mode != .word and self.sel.mode != .line) return;
            const cc = self.ptrCell(self.ptr_sx, self.ptr_sy);
            const sb = self.ctx.grid.sb_len;
            const erow = selection_mod.dragRowAt(cc.row, @min(self.ctx.grid.view_offset, sb), self.flow.viewEff(sb), self.ctx.grid.rows);
            switch (self.sel.mode) {
                .word => self.sel.updateWordDrag(&self.ctx.grid, cc.col, erow),
                .line => self.sel.updateLineDrag(&self.ctx.grid, erow),
                else => {},
            }
        }

        /// Snap the drag focus to the live edge cell on release when
        /// the pointer is still in the edge cell itself: the
        /// smooth-scroll glide may still be travelling toward the
        /// autoscrolled offset, and the released selection must
        /// reach the row under the pointer in the settled view, not
        /// stop at the last painted row. No-op anywhere else in the
        /// wider zone, where the painted focus is already correct.
        fn finishEdgeDrag(self: *Self) void {
            if (self.sel.edge_dir == 0 or self.cell_h <= 0 or self.ctx.grid.rows == 0) return;
            const py: i32 = self.ptrPxY(self.ptr_sy);
            if (py < @as(i32, @intCast(self.chromeHeight()))) return;
            const row_f = self.ptrRowF();
            const edge = selection_mod.edgeScrollAt(row_f, self.ctx.grid.rows) orelse return;
            if (edge.dir != self.sel.edge_dir) return;
            const rows_f: f32 = @floatFromInt(self.ctx.grid.rows);
            if (edge.dir > 0 and row_f >= 1.0) return;
            if (edge.dir < 0 and row_f < rows_f - 1.0) return;
            const cc = self.ptrCell(self.ptr_sx, self.ptr_sy);
            switch (self.sel.mode) {
                .cell, .column => self.sel.update(cc.col, @intCast(selection_mod.Selection.toAbs(&self.ctx.grid, cc.row))),
                .word => self.sel.updateWordDrag(&self.ctx.grid, cc.col, cc.row),
                .line => self.sel.updateLineDrag(&self.ctx.grid, cc.row),
            }
        }

        // -- find (Ctrl+Shift+F bottom bar) -----------------------------------

        fn toggleFind(self: *Self) void {
            if (!cfg.find) return;
            if (cfg.copy_mode and self.copy_active) self.exitCopyMode();
            if (self.find_active) {
                self.closeFind();
                return;
            }
            self.find_active = true;
            self.find_qlen = 0;
            self.find_idx = 0;
            self.find_saved_off = @min(self.ctx.grid.view_offset, self.ctx.grid.sb_len);
            self.find_matches.clearRetainingCapacity();
            self.find_vis_n = 0;
            self.needs_render = true;
        }

        fn closeFind(self: *Self) void {
            if (!self.find_active) return;
            self.find_active = false;
            self.find_matches.clearRetainingCapacity();
            self.find_vis_n = 0;
            const sb = self.ctx.grid.sb_len;
            const want = @min(self.find_saved_off, sb);
            const cur: i64 = @intCast(@min(self.ctx.grid.view_offset, sb));
            self.ctx.grid.scrollView(@as(i32, @intCast(@as(i64, @intCast(want)) - cur)));
            self.needs_render = true;
        }

        /// Rebuild matches for the current query and jump to the first hit.
        /// Matches freeze while PTY output flows (rebuilt on the next find
        /// keypress); absolute rows stay valid as scrollback only appends.
        fn researchFind(self: *Self) void {
            if (!cfg.find or !self.find_active) return;
            self.find_vis_n = 0;
            if (self.find_qlen == 0) {
                self.find_matches.clearRetainingCapacity();
                self.needs_render = true;
                return;
            }
            const fresh = search_mod.findAll(self.gpa, &self.ctx.grid, self.find_query[0..self.find_qlen], cfg.find_max_matches) catch {
                self.needs_render = true;
                return;
            };
            self.find_matches.deinit(self.gpa);
            self.find_matches = fresh;
            if (self.find_idx >= self.find_matches.items.len) self.find_idx = 0;
            self.jumpFind();
        }

        fn jumpFind(self: *Self) void {
            if (self.find_idx >= self.find_matches.items.len) {
                self.needs_render = true;
                return;
            }
            search_mod.ensureVisible(&self.ctx.grid, self.find_matches.items[self.find_idx].row);
            self.needs_render = true;
        }

        fn findStep(self: *Self, dir: i32) void {
            const n = self.find_matches.items.len;
            if (n == 0) return;
            if (dir >= 0) {
                self.find_idx = (self.find_idx + 1) % n;
            } else {
                self.find_idx = (self.find_idx + n - 1) % n;
            }
            self.jumpFind();
        }

        // -- copy mode (Ctrl+Shift+Space, tmux-style) ------------------------

        fn toggleCopyMode(self: *Self) void {
            if (!cfg.copy_mode) return;
            if (self.copy_active) {
                self.exitCopyMode();
                return;
            }
            if (cfg.find and self.find_active) self.closeFind();
            self.copy_active = true;
            self.copy_selecting = false;
            self.sel.clear();
            // Start at the terminal cursor (what you were looking at),
            // mapped to absolute rows.
            const off: usize = @min(self.ctx.grid.view_offset, self.ctx.grid.sb_len);
            self.placeCopyCursor(self.ctx.grid.sb_len - off + self.ctx.cursor_row, self.ctx.cursor_col);
        }

        fn exitCopyMode(self: *Self) void {
            if (!self.copy_active) return;
            self.copy_active = false;
            self.copy_selecting = false;
            self.sel.clear();
            self.needs_render = true;
        }

        fn placeCopyCursor(self: *Self, arow: usize, acol: u16) void {
            const rows = self.ctx.grid.rows;
            const cols = self.ctx.grid.cols;
            const total = self.ctx.grid.sb_len + rows;
            if (total == 0) return;
            self.copy_arow = @min(arow, total - 1);
            self.copy_acol = if (cols == 0) 0 else @min(acol, cols - 1);
            search_mod.ensureVisibleEdge(&self.ctx.grid, self.copy_arow);
            self.syncCopySel();
            self.needs_render = true;
        }

        /// Move the copy cursor by (dr, dc), scrolling the viewport after it.
        fn moveCopyCursor(self: *Self, dr: i64, dc: i32) void {
            const total: i64 = @intCast(self.ctx.grid.sb_len + self.ctx.grid.rows);
            if (total <= 0) return;
            const r: i64 = @intCast(self.copy_arow);
            const nr = @max(0, @min(r + dr, total - 1));
            const cc: i32 = self.copy_acol;
            const maxc: i32 = @as(i32, self.ctx.grid.cols) -| 1;
            const nc = @max(0, @min(cc + dc, maxc));
            self.placeCopyCursor(@intCast(nr), @intCast(nc));
        }

        /// Mirror anchor/cursor into sel for highlight + yank.
        fn syncCopySel(self: *Self) void {
            if (!self.copy_selecting) {
                self.sel.clear();
                return;
            }
            const off: usize = @min(self.ctx.grid.view_offset, self.ctx.grid.sb_len);
            const base: usize = self.ctx.grid.sb_len - off;
            const rows = self.ctx.grid.rows;
            self.sel.anchor_col = self.copy_anchor_acol;
            self.sel.anchor_row = screenRow(self.copy_anchor_arow, base, rows);
            self.sel.focus_col = self.copy_acol;
            self.sel.focus_row = screenRow(self.copy_arow, base, rows);
            self.sel.mode = .cell;
            self.sel.active = true;
        }

        fn screenRow(abs: usize, base: usize, rows: u16) u16 {
            if (abs < base) return 0;
            const s = abs - base;
            if (rows == 0 or s >= rows) return if (rows == 0) 0 else rows - 1;
            return @intCast(s);
        }

        /// Yank the selection. Enter exits afterwards (tmux
        /// copy-selection-and-cancel); y stays in mode (copy-selection),
        /// keeping the highlight so you can keep working.
        fn yankCopy(self: *Self, exit_after: bool) void {
            if (!self.copy_active) return;
            // No (or empty) selection: Alacritty parity is exit-without-yank.
            const empty = !self.copy_selecting or
                (self.copy_anchor_arow == self.copy_arow and self.copy_anchor_acol == self.copy_acol);
            if (!empty) {
                self.syncCopySel();
                self.copySelection();
                self.copyPrimary();
            }
            if (exit_after) {
                self.exitCopyMode();
            } else {
                // Stay in mode at the same cursor, selection dropped.
                self.copy_selecting = false;
                self.syncCopySel();
                self.needs_render = true;
            }
        }

        fn openMenuUi(self: *Self) void {
            if (!cfg.indium) return;
            if (cfg.mouse) {
                const cc = self.ptrCell(self.ptr_sx, self.ptr_sy);
                self.releaseAllMouseButtons(cc.col, cc.row);
                self.mouse_axis_pending = 0;
            }
            self.menu.openMenu(context_mod.nowMs());
            self.menu.cell_w = self.cell_w;
            self.menu.syncTheme(self.ctx.bg, self.ctx.fg, &self.ctx.palette);
            self.menu.syncConfig(cfg, &self.runtime_cfg, false);
            self.menu.renderer_label = if (self.menuCpuActive()) "CPU SHM" else if (self.egl_sub.active) "EGL Sub" else "GLES 3.0";
            const raw_sh = self.runtime_cfg.shell orelse (if (std.c.getenv("SHELL")) |sp| std.mem.span(sp) else "sh");
            self.menu.shell_label = if (std.mem.lastIndexOfScalar(u8, raw_sh, '/')) |si| raw_sh[si + 1 ..] else if (raw_sh.len > 0) raw_sh else "sh";
            self.clearHover();
            self.refreshCursor();
            self.needs_render = true;
        }

        fn initCompose(self: *Self) void {
            if (self.xkb_compose != null or self.xkb_ctx == null) return;
            var locale: [*:0]const u8 = "C.UTF-8";
            for ([_][*:0]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
                if (std.c.getenv(name)) |v| {
                    if (v[0] != 0) {
                        locale = v;
                        break;
                    }
                }
            }
            const table = xkb_compose_table_new_from_locale(self.xkb_ctx, locale, 0) orelse return;
            const state = xkb_compose_state_new(table, 0) orelse {
                xkb_compose_table_unref(table);
                return;
            };
            self.xkb_compose_table = table;
            self.xkb_compose = state;
        }

        fn storeDead(self: *Self, sym: u32) void {
            const cp = deadKeyBase(sym) orelse {
                self.pending_dead_len = 0;
                return;
            };
            var tmp: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &tmp) catch {
                self.pending_dead_len = 0;
                return;
            };
            @memcpy(self.pending_dead[0..n], tmp[0..n]);
            self.pending_dead_len = @intCast(n);
        }

        fn flushPendingDead(self: *Self) void {
            if (self.pending_dead_len == 0) return;
            self.sendToPty(self.pending_dead[0..self.pending_dead_len]);
            self.pending_dead_len = 0;
        }

        /// Feeds a keysym to XKB compose. Returns true when the key produced
        /// composed text or is a pending dead key; false for normal dispatch.
        fn composeSym(self: *Self, sym: u32) bool {
            const st = self.xkb_compose orelse {
                if (deadKeyBase(sym)) |cp| {
                    var tmp: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &tmp) catch return false;
                    self.sendToPty(tmp[0..n]);
                    return true;
                }
                return false;
            };
            if (xkb_compose_state_feed(st, sym) != XKB_COMPOSE_FEED_ACCEPTED) return false;
            const status = xkb_compose_state_get_status(st);
            if (status == XKB_COMPOSE_COMPOSING) {
                self.storeDead(sym);
                return true;
            }
            if (status == XKB_COMPOSE_COMPOSED) {
                var buf: [8]u8 = undefined;
                const n = xkb_compose_state_get_utf8(st, &buf, buf.len);
                if (n > 0) self.sendToPty(buf[0..@intCast(n)]);
                self.pending_dead_len = 0;
                return true;
            }
            if (status == XKB_COMPOSE_CANCELLED) {
                self.flushPendingDead();
                if (xkb_compose_state_feed(st, sym) == XKB_COMPOSE_FEED_ACCEPTED) {
                    const next = xkb_compose_state_get_status(st);
                    if (next == XKB_COMPOSE_COMPOSING) {
                        self.storeDead(sym);
                        return true;
                    }
                    if (next == XKB_COMPOSE_COMPOSED) {
                        var buf: [8]u8 = undefined;
                        const n = xkb_compose_state_get_utf8(st, &buf, buf.len);
                        if (n > 0) self.sendToPty(buf[0..@intCast(n)]);
                        return true;
                    }
                }
            }
            return false;
        }

        fn handleSym(self: *Self, sym: u32, keycode: u32) void {
            if (self.xkb_state == null) return;
            const mods = self.currentMods();

            // Modifier-only press: hover-underline visibility may change.
            if (sym >= 0xFFE1 and sym <= 0xFFEE) {
                if (cfg.hyperlinks and (sym == K.Control_L or sym == K.Control_R)) self.needs_render = true;
                return;
            }

            // Close-confirm dialog owns the keyboard while shown.
            if (self.close_confirm != null) {
                if (sym == K.Return or sym == K.KP_Enter or sym == 'y' or sym == 'Y') {
                    self.confirmClose();
                } else if (sym == K.Escape or sym == 'n' or sym == 'N') {
                    self.cancelClose();
                }
                return;
            }

            // Ctrl+, (and Ctrl+Shift+,) always toggles Settings from any mode/app.
            if (cfg.indium and mods.ctrl and !mods.alt and !mods.super and (sym == ',' or (mods.shift and sym == '<'))) {
                if (self.menu.open) {
                    self.menu.closeMenu(self.gpa);
                    self.ctx.grid.markAllDirty();
                    self.refreshCursor();
                    self.needs_render = true;
                } else {
                    self.openMenuUi();
                }
                return;
            }

            if (cfg.indium and self.menu.open) {
                const act = self.menu.onKey(self.gpa, sym, mods.shift, self.width, self.height);
                switch (act) {
                    .none => {
                        if (self.menu.wantsTextInput() and !mods.ctrl and !mods.alt) {
                            var kbuf: [16]u8 = undefined;
                            const kn = xkb_state_key_get_utf8(self.xkb_state, keycode, &kbuf, kbuf.len);
                            if (kn > 0) {
                                self.handleMenuAction(self.menu.onTextInput(kbuf[0..@intCast(kn)]));
                            }
                        }
                    },
                    else => self.handleMenuAction(act),
                }
                return;
            }

            // Clipboard shortcuts. Must come first: Ctrl+Shift+C/V would
            // otherwise fall through to the dead Ctrl+letter path below.
            // (Repeat is gated at arm time in appOnKey, not here.)
            if (mods.ctrl and mods.shift) {
                if (sym == 'C' or sym == 'c') {
                    self.copySelection();
                    self.copyPrimary();
                    return;
                }
                if (sym == 'V' or sym == 'v') {
                    self.pasteClipboard();
                    return;
                }
            }

            // Tab shortcuts (Ghostty Linux defaults). Navigation chords only
            // intercept with 2+ tabs so single-tab users keep Ctrl+Tab /
            // Ctrl+Page / Alt+digit for their shell and apps.
            if (cfg.tabs) {
                if (mods.ctrl and mods.shift and (sym == 'T' or sym == 't')) {
                    self.newTab();
                    return;
                }
                if (mods.ctrl and mods.shift and (sym == 'W' or sym == 'w')) {
                    self.requestCloseTab(self.tabs.active);
                    return;
                }
                if (mods.ctrl and mods.shift and (sym == 'N' or sym == 'n')) {
                    self.newWindow();
                    return;
                }
                if (self.tabs.count() >= 2) {
                    if (mods.ctrl and (sym == K.Tab or sym == K.ISO_Left_Tab)) {
                        self.cycleTab(if (mods.shift or sym == K.ISO_Left_Tab) -1 else 1);
                        return;
                    }
                    if (mods.ctrl and (sym == K.Page_Down or sym == K.KP_Page_Down)) {
                        if (mods.shift) self.moveTab(1) else self.cycleTab(1);
                        return;
                    }
                    if (mods.ctrl and (sym == K.Page_Up or sym == K.KP_Page_Up)) {
                        if (mods.shift) self.moveTab(-1) else self.cycleTab(-1);
                        return;
                    }
                    if (mods.alt and !mods.ctrl and !mods.shift and sym >= '1' and sym <= '9' and
                        (self.runtime_cfg.tab_alt_digits orelse cfg.tab_alt_digits))
                    {
                        self.gotoTab(sym - '0');
                        return;
                    }
                }
            }

            // Find toggle: Ctrl+Shift+F opens, closes when open.
            if (cfg.find and mods.ctrl and mods.shift and (sym == 'F' or sym == 'f')) {
                self.toggleFind();
                return;
            }
            // Copy mode toggle: Ctrl+Shift+Space (plain Ctrl+Space keeps
            // sending NUL to the PTY).
            if (cfg.copy_mode and mods.ctrl and mods.shift and sym == K.Space) {
                self.toggleCopyMode();
                return;
            }
            // Copy-mode routing: nav/edit/yank consumed; Esc/q exits;
            // anything else exits and falls through to normal dispatch.
            if (cfg.copy_mode and self.copy_active) {
                if (sym == K.Escape or sym == 'q' or sym == 'Q') {
                    // Two-stage exit: first drops the selection and stays,
                    // second leaves copy mode.
                    if (self.copy_selecting) {
                        self.copy_selecting = false;
                        self.syncCopySel();
                        self.needs_render = true;
                    } else {
                        self.exitCopyMode();
                    }
                    return;
                }
                if (sym == K.Return or sym == K.KP_Enter) {
                    self.yankCopy(true);
                    return;
                }
                if (sym == K.Up or sym == K.KP_Up or sym == 'k' or sym == 'K') {
                    self.moveCopyCursor(-1, 0);
                    return;
                }
                if (sym == K.Down or sym == K.KP_Down or sym == 'j' or sym == 'J') {
                    self.moveCopyCursor(1, 0);
                    return;
                }
                if (sym == K.Left or sym == K.KP_Left or sym == 'h' or sym == 'H') {
                    if (mods.ctrl) {
                        const p = search_mod.wordBack(&self.ctx.grid, self.copy_arow, self.copy_acol);
                        self.placeCopyCursor(p.row, p.col);
                    } else {
                        self.moveCopyCursor(0, -1);
                    }
                    return;
                }
                if (sym == K.Right or sym == K.KP_Right or sym == 'l' or sym == 'L') {
                    if (mods.ctrl) {
                        const p = search_mod.wordEnd(&self.ctx.grid, self.copy_arow, self.copy_acol);
                        self.placeCopyCursor(p.row, p.col);
                    } else {
                        self.moveCopyCursor(0, 1);
                    }
                    return;
                }
                if (sym == K.Page_Up or sym == K.KP_Page_Up) {
                    self.moveCopyCursor(-@as(i64, self.ctx.grid.rows), 0);
                    return;
                }
                if (sym == K.Page_Down or sym == K.KP_Page_Down) {
                    self.moveCopyCursor(@as(i64, self.ctx.grid.rows), 0);
                    return;
                }
                if (sym == K.Home or sym == K.KP_Home) {
                    self.copy_acol = 0;
                    self.syncCopySel();
                    self.needs_render = true;
                    return;
                }
                if (sym == K.End or sym == K.KP_End) {
                    self.copy_acol = self.ctx.grid.cols -| 1;
                    self.syncCopySel();
                    self.needs_render = true;
                    return;
                }
                if (sym == 'g') {
                    self.placeCopyCursor(0, 0);
                    return;
                }
                if (sym == 'G') {
                    const total = self.ctx.grid.sb_len + self.ctx.grid.rows;
                    if (total > 0) self.placeCopyCursor(total - 1, 0);
                    return;
                }
                if (sym == 'v' or sym == 'V') {
                    // Vim-like toggle: second v drops back to cursor-only.
                    if (self.copy_selecting) {
                        self.copy_selecting = false;
                        self.syncCopySel();
                    } else {
                        self.copy_selecting = true;
                        self.copy_anchor_arow = self.copy_arow;
                        self.copy_anchor_acol = self.copy_acol;
                        self.syncCopySel();
                    }
                    self.needs_render = true;
                    return;
                }
                if (sym == 'y' or sym == 'Y') {
                    self.yankCopy(false);
                    return;
                }
                if (sym == 'w' or sym == 'W') {
                    const p = search_mod.wordForward(&self.ctx.grid, self.copy_arow, self.copy_acol);
                    self.placeCopyCursor(p.row, p.col);
                    return;
                }
                if (sym == 'e' or sym == 'E') {
                    const p = search_mod.wordEnd(&self.ctx.grid, self.copy_arow, self.copy_acol);
                    self.placeCopyCursor(p.row, p.col);
                    return;
                }
                if (sym == 'b' or sym == 'B') {
                    const p = search_mod.wordBack(&self.ctx.grid, self.copy_arow, self.copy_acol);
                    self.placeCopyCursor(p.row, p.col);
                    return;
                }
                self.exitCopyMode();
            }
            // Find-mode routing: nav/edit keys consumed; anything else
            // exits find mode and falls through to normal dispatch.
            if (cfg.find and self.find_active) {
                if (sym == K.Escape) {
                    self.closeFind();
                    return;
                }
                if (sym == K.Return or sym == K.Tab or sym == K.ISO_Left_Tab) {
                    self.findStep(if (mods.shift or sym == K.ISO_Left_Tab) -1 else 1);
                    return;
                }
                if (sym == K.Up) {
                    self.findStep(-1);
                    return;
                }
                if (sym == K.Down) {
                    self.findStep(1);
                    return;
                }
                if (sym == K.BackSpace) {
                    if (self.find_qlen > 0) {
                        self.find_qlen -= 1;
                        self.researchFind();
                    }
                    return;
                }
                if (sym >= 0x20 and sym <= 0x7E and !mods.ctrl and !mods.alt) {
                    if (self.find_qlen < self.find_query.len) {
                        self.find_query[self.find_qlen] = @intCast(sym);
                        self.find_qlen += 1;
                        self.researchFind();
                    }
                    return;
                }
                self.closeFind();
            }

            if (cfg.indium and sym == K.Escape and !mods.ctrl and !mods.alt and !mods.shift and !mods.super and self.ctx.canOpenMenuOnBareEscape()) {
                self.openMenuUi();
                return;
            }

            // Font zoom shortcuts: Ctrl + '+'/'='/'KP_Add', Ctrl + '-'/'KP_Subtract', Ctrl + '0'/'KP_0'.
            if (cfg.font_zoom and mods.ctrl and !mods.alt) {
                if (sym == '+' or sym == '=' or sym == 0xffab) {
                    self.zoomIn();
                    return;
                }
                if (sym == '-' or sym == 0xffaf) {
                    self.zoomOut();
                    return;
                }
                if (sym == '0' or sym == 0xffb0) {
                    self.zoomReset();
                    return;
                }
            }
            const composed = if (cfg.find and self.find_active) false else if (!mods.ctrl and !mods.alt and !mods.super)
                self.composeSym(sym)
            else blk: {
                self.flushPendingDead();
                break :blk false;
            };
            const key: ?input_kb.Key = switch (sym) {
                K.Return, K.KP_Enter => .enter,
                K.Tab => .tab,
                K.Escape => .escape,
                K.BackSpace => .backspace,
                K.Delete, K.KP_Delete => .delete,
                K.Home, K.KP_Home => .home,
                K.Left, K.KP_Left => .left,
                K.Up, K.KP_Up => .up,
                K.Right, K.KP_Right => .right,
                K.Down, K.KP_Down => .down,
                K.Page_Up, K.KP_Page_Up => .page_up,
                K.Page_Down, K.KP_Page_Down => .page_down,
                K.End, K.KP_End => .end,
                K.Insert, K.KP_Insert => .insert,
                K.ISO_Left_Tab => .backtab,
                K.F1...K.F1 + 11 => @fromBackingInt(@intCast(@backingInt(input_kb.Key.f1) + (sym - K.F1))),
                else => null,
            };
            var out: [32]u8 = undefined;
            if (key) |k| {
                if (composed) return;
                if (cfg.scrollback_cap > 0) {
                    if (input_kb.scrollbackPageDelta(k, mods, self.ctx.alt_active, self.ctx.grid.rows)) |delta| {
                        const before = self.ctx.grid.view_offset;
                        self.ctx.grid.scrollView(delta);
                        if (self.ctx.grid.sb_len > 0 and self.ctx.grid.view_offset == before and delta != 0) {
                            self.flow.bumpOver(if (delta > 0) 1 else -1);
                        }
                        self.clearHover();
                        if (cfg.scrollbar) {
                            self.sbBump();
                        }
                        self.needs_render = true;
                        return;
                    }
                }
                const kitty_disambig = cfg.kitty_keyboard and (self.ctx.kitty_kb & 1) != 0;
                self.sendToPty(input_kb.encode(k, mods, kitty_disambig, self.ctx.decckm, &out));
                return;
            }
            if (composed) return;
            // Ctrl+letter -> control byte (shift folded so Ctrl+Shift+Z
            // works); Ctrl+Space -> NUL. Alt prefixes ESC so the shell
            // sees Meta (word jumps, Alt+letter bindings).
            var buf: [8]u8 = undefined;
            const n = xkb_state_key_get_utf8(self.xkb_state, keycode, &buf, buf.len);
            if (n > 0) {
                const text = buf[0..@intCast(n)];
                if (mods.ctrl and text.len == 1) {
                    var ch = text[0];
                    if (ch < 0x20) {
                        // xkb already folded to a control byte (0x1a for
                        // Ctrl+Z, 0x03 for Ctrl+C, 0x00 for Ctrl+Space):
                        // forward it, ESC-prefixed under Alt.
                        if (mods.alt) self.sendToPty("\x1b");
                        self.sendToPty(&[_]u8{ch});
                    } else {
                        if (ch >= 'A' and ch <= 'Z') ch += 32;
                        if (ch == ' ') {
                            if (mods.alt) self.sendToPty("\x1b");
                            self.sendToPty(&[_]u8{0x00});
                        } else if (ch >= 'a' and ch <= 'z') {
                            const b = ch & 0x1F;
                            if (mods.alt) self.sendToPty("\x1b");
                            self.sendToPty(&[_]u8{b});
                        }
                    }
                } else if (mods.alt) {
                    self.sendToPty("\x1b");
                    self.sendToPty(text);
                } else if (!mods.ctrl) {
                    self.sendToPty(text);
                }
            }
        }

        // -- drag and drop (wl_data_device) ----------------------------------

        fn percentDecode(src: []const u8, dst: []u8) []const u8 {
            var si: usize = 0;
            var di: usize = 0;
            while (si < src.len and di < dst.len) {
                if (src[si] == '%' and si + 2 < src.len) {
                    if (std.fmt.parseInt(u8, src[si + 1 .. si + 3], 16)) |byte| {
                        dst[di] = byte;
                        di += 1;
                        si += 3;
                        continue;
                    } else |_| {}
                }
                dst[di] = src[si];
                di += 1;
                si += 1;
            }
            return dst[0..di];
        }

        fn formatUriList(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
            var out = try std.ArrayList(u8).initCapacity(gpa, raw.len);
            errdefer out.deinit(gpa);

            var dec_buf: [4096]u8 = undefined;
            var lines = std.mem.splitScalar(u8, raw, '\n');
            var first = true;
            while (lines.next()) |line_raw| {
                const line = std.mem.trim(u8, line_raw, " \r\t");
                if (line.len == 0 or line[0] == '#') continue;

                var path = line;
                if (std.mem.startsWith(u8, path, "file://localhost/")) {
                    path = path["file://localhost".len..];
                } else if (std.mem.startsWith(u8, path, "file://")) {
                    path = path["file://".len..];
                }

                const heap_buf = if (path.len > dec_buf.len) gpa.alloc(u8, path.len) catch null else null;
                defer if (heap_buf) |b| gpa.free(b);
                const target_buf = heap_buf orelse &dec_buf;
                const decoded = percentDecode(path, target_buf);

                if (!first) try out.append(gpa, ' ');
                first = false;

                var needs_quote = false;
                for (decoded) |ch| {
                    if (ch == ' ' or ch == '\t' or ch == '$' or ch == '`' or ch == '"' or ch == '\'' or ch == '&' or ch == ';' or ch == '(' or ch == ')') {
                        needs_quote = true;
                        break;
                    }
                }
                if (needs_quote) {
                    try out.append(gpa, '\'');
                    for (decoded) |ch| {
                        if (ch == '\'') {
                            try out.appendSlice(gpa, "'\\''");
                        } else {
                            try out.append(gpa, ch);
                        }
                    }
                    try out.append(gpa, '\'');
                } else {
                    try out.appendSlice(gpa, decoded);
                }
            }
            return out.toOwnedSlice(gpa);
        }

        // -- clipboard (wl_data_device_manager) -------------------------------

        fn mimeRank(mime: []const u8) u8 {
            if (std.mem.eql(u8, mime, "text/plain;charset=utf-8")) return 3;
            if (std.mem.eql(u8, mime, "text/plain")) return 2;
            if (std.mem.eql(u8, mime, "UTF8_STRING") or std.mem.eql(u8, mime, "STRING")) return 1;
            return 0;
        }

        fn appOnDeviceOffer(data: ?*anyopaque, device: ?*P.DataDevice, id: ?*P.DataOffer) callconv(.c) void {
            _ = device;
            const self: *Self = @ptrCast(@alignCast(data));
            const new_offer = id orelse return;

            // If a previous incoming offer was never claimed by selection or enter, destroy it.
            if (self.incoming_offer) |old| {
                if (old != self.cur_offer and old != self.dnd_offer) {
                    c.wl_proxy_marshal(@ptrCast(old), P.core.OFFER_DESTROY);
                    c.wl_proxy_destroy(@ptrCast(old));
                }
            }
            self.incoming_offer = new_offer;
            self.incoming_has_uri_list = false;
            self.incoming_has_text = false;
            self.incoming_mime_len = 0;

            self.dol = DataOfferListener{
                .offer = appOnOfferMime,
                .source_actions = appOnOfferSourceActions,
                .action = appOnOfferAction,
            };
            _ = c.wl_proxy_add_listener(@ptrCast(new_offer), @ptrCast(&self.dol), @ptrCast(self));
        }

        fn appOnDeviceEnter(data: ?*anyopaque, device: ?*P.DataDevice, serial: u32, surface: ?*P.Surface, sx: i32, sy: i32, offer: ?*P.DataOffer) callconv(.c) void {
            _ = device;
            _ = surface;
            _ = sx;
            _ = sy;
            const self: *Self = @ptrCast(@alignCast(data));
            const off = offer orelse return;

            if (self.dnd_offer) |old| {
                if (old != off and old != self.cur_offer and old != self.incoming_offer) {
                    c.wl_proxy_marshal(@ptrCast(old), P.core.OFFER_DESTROY);
                    c.wl_proxy_destroy(@ptrCast(old));
                }
            }

            self.dnd_offer = off;
            self.dnd_serial = serial;
            if (off == self.incoming_offer) {
                self.dnd_has_uri_list = self.incoming_has_uri_list;
                self.dnd_has_text = self.incoming_has_text;
                self.incoming_offer = null;
            }

            const mime: ?[*:0]const u8 = if (self.dnd_has_uri_list)
                "text/uri-list"
            else if (self.dnd_has_text)
                "text/plain;charset=utf-8"
            else
                null;

            if (mime) |m| {
                c.wl_proxy_marshal(@ptrCast(off), P.core.OFFER_ACCEPT, serial, m);
                if (self.want_ddm_v >= 3) {
                    c.wl_proxy_marshal(@ptrCast(off), P.core.OFFER_SET_ACTIONS, P.core.DND_ACTION_COPY, P.core.DND_ACTION_COPY);
                }
            } else {
                c.wl_proxy_marshal(@ptrCast(off), P.core.OFFER_ACCEPT, serial, @as(?*anyopaque, null));
                if (self.want_ddm_v >= 3) {
                    c.wl_proxy_marshal(@ptrCast(off), P.core.OFFER_SET_ACTIONS, P.core.DND_ACTION_NONE, P.core.DND_ACTION_NONE);
                }
            }
            _ = c.wl_display_flush(self.display);
        }

        fn appOnDeviceLeave(data: ?*anyopaque, device: ?*P.DataDevice) callconv(.c) void {
            _ = data;
            _ = device;
            // The cursor left our surface, but the drag session may still re-enter
            // with the same offer. Do NOT destroy the offer here (matches Foot).
        }

        fn appOnDeviceMotion(data: ?*anyopaque, device: ?*P.DataDevice, time: u32, sx: i32, sy: i32) callconv(.c) void {
            _ = device;
            _ = time;
            _ = sx;
            _ = sy;
            const self: *Self = @ptrCast(@alignCast(data));
            const off = self.dnd_offer orelse return;
            if (self.want_ddm_v >= 3) {
                const action = if (self.dnd_has_uri_list or self.dnd_has_text)
                    P.core.DND_ACTION_COPY
                else
                    P.core.DND_ACTION_NONE;
                c.wl_proxy_marshal(@ptrCast(off), P.core.OFFER_SET_ACTIONS, action, action);
                _ = c.wl_display_flush(self.display);
            }
        }

        fn appOnDeviceDrop(data: ?*anyopaque, device: ?*P.DataDevice) callconv(.c) void {
            _ = device;
            const self: *Self = @ptrCast(@alignCast(data));
            const offer = self.dnd_offer orelse return;
            // Drop takes exclusive ownership of the offer; clear it immediately
            // so no concurrent or subsequent callback touches it.
            self.dnd_offer = null;
            if (self.incoming_offer == offer) self.incoming_offer = null;

            const is_uri_list = self.dnd_has_uri_list;
            const is_text = self.dnd_has_text;
            const mime: [*:0]const u8 = if (is_uri_list)
                "text/uri-list"
            else if (is_text)
                "text/plain;charset=utf-8"
            else {
                if (self.want_ddm_v >= 3) {
                    c.wl_proxy_marshal(@ptrCast(offer), P.core.OFFER_FINISH);
                }
                c.wl_proxy_marshal(@ptrCast(offer), P.core.OFFER_DESTROY);
                c.wl_proxy_destroy(@ptrCast(offer));
                _ = c.wl_display_flush(self.display);
                return;
            };

            var fds: [2]i32 = .{ -1, -1 };
            if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) {
                if (self.want_ddm_v >= 3) {
                    c.wl_proxy_marshal(@ptrCast(offer), P.core.OFFER_FINISH);
                }
                c.wl_proxy_marshal(@ptrCast(offer), P.core.OFFER_DESTROY);
                c.wl_proxy_destroy(@ptrCast(offer));
                _ = c.wl_display_flush(self.display);
                return;
            }

            c.wl_proxy_marshal(@ptrCast(offer), P.core.OFFER_RECEIVE, mime, fds[1]);
            _ = linux.close(fds[1]);
            _ = c.wl_display_flush(self.display);

            const cap: usize = 1024 * 1024;
            const buf = self.gpa.alloc(u8, cap) catch {
                _ = linux.close(fds[0]);
                if (self.want_ddm_v >= 3) {
                    c.wl_proxy_marshal(@ptrCast(offer), P.core.OFFER_FINISH);
                }
                c.wl_proxy_marshal(@ptrCast(offer), P.core.OFFER_DESTROY);
                c.wl_proxy_destroy(@ptrCast(offer));
                _ = c.wl_display_flush(self.display);
                return;
            };
            defer self.gpa.free(buf);

            var len: usize = 0;
            const wl_fd = c.wl_display_get_fd(self.display);
            const deadline = context_mod.nowMs() + 5_000;
            while (len < buf.len and context_mod.nowMs() < deadline) {
                while (c.wl_display_prepare_read(self.display) != 0) {
                    if (c.wl_display_dispatch_pending(self.display) < 0) break;
                }
                if (c.wl_display_get_error(self.display) != 0) break;
                _ = c.wl_display_flush(self.display);
                var pfds = [_]linux.pollfd{
                    .{ .fd = fds[0], .events = linux.POLL.IN, .revents = 0 },
                    .{ .fd = wl_fd, .events = linux.POLL.IN, .revents = 0 },
                };
                const pr = linux.poll(&pfds, 2, 250);
                if (linux.errno(pr) == .SUCCESS and (pfds[1].revents & linux.POLL.IN) != 0) {
                    if (c.wl_display_read_events(self.display) < 0) break;
                } else {
                    _ = c.wl_display_cancel_read(self.display);
                }
                if (c.wl_display_dispatch_pending(self.display) < 0) break;
                if ((pfds[0].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) == 0) continue;
                const r = linux.read(fds[0], buf.ptr + len, buf.len - len);
                if (linux.errno(r) != .SUCCESS or r == 0) break;
                len += r;
            }
            _ = linux.close(fds[0]);

            if (self.want_ddm_v >= 3) {
                c.wl_proxy_marshal(@ptrCast(offer), P.core.OFFER_FINISH);
            }
            c.wl_proxy_marshal(@ptrCast(offer), P.core.OFFER_DESTROY);
            c.wl_proxy_destroy(@ptrCast(offer));
            _ = c.wl_display_flush(self.display);

            if (len > 0) {
                const dropped = buf[0..len];
                if (is_uri_list) {
                    if (formatUriList(self.gpa, dropped)) |formatted| {
                        defer self.gpa.free(formatted);
                        if (formatted.len > 0) {
                            if (self.ctx.bracketed_paste) {
                                self.sendToPty("\x1b[200~");
                                self.sendToPty(formatted);
                                self.sendToPty("\x1b[201~");
                            } else {
                                self.sendToPty(formatted);
                            }
                        }
                    } else |_| {}
                } else {
                    if (self.ctx.bracketed_paste) {
                        self.sendToPty("\x1b[200~");
                        self.sendToPty(dropped);
                        self.sendToPty("\x1b[201~");
                    } else {
                        self.sendToPty(dropped);
                    }
                }
            }
        }

        fn appOnDeviceSelection(data: ?*anyopaque, device: ?*P.DataDevice, id: ?*P.DataOffer) callconv(.c) void {
            _ = device;
            const self: *Self = @ptrCast(@alignCast(data));
            if (id == null) {
                if (self.cur_offer) |old| {
                    if (old != self.dnd_offer and old != self.incoming_offer) {
                        c.wl_proxy_marshal(@ptrCast(old), P.core.OFFER_DESTROY);
                        c.wl_proxy_destroy(@ptrCast(old));
                    }
                }
                self.cur_offer = null;
                self.offer_mime_len = 0;
            } else {
                if (self.cur_offer) |old| {
                    if (old != id and old != self.dnd_offer and old != self.incoming_offer) {
                        c.wl_proxy_marshal(@ptrCast(old), P.core.OFFER_DESTROY);
                        c.wl_proxy_destroy(@ptrCast(old));
                    }
                }
                self.cur_offer = id;
                if (id == self.incoming_offer) {
                    self.offer_mime = self.incoming_mime;
                    self.offer_mime_len = self.incoming_mime_len;
                    self.incoming_offer = null;
                }
            }
        }

        fn appOnOfferMime(data: ?*anyopaque, offer: ?*P.DataOffer, mime: [*:0]const u8) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(data));
            if (offer != self.incoming_offer) return;
            const m = std.mem.span(mime);
            if (std.mem.eql(u8, m, "text/uri-list")) {
                self.incoming_has_uri_list = true;
            }
            if (std.mem.startsWith(u8, m, "text/plain") or std.mem.eql(u8, m, "UTF8_STRING")) {
                self.incoming_has_text = true;
            }
            var best: u8 = 0;
            if (self.incoming_mime_len > 0 and self.incoming_mime_len < self.incoming_mime.len) {
                best = mimeRank(self.incoming_mime[0..self.incoming_mime_len]);
            }
            if (mimeRank(m) > best and m.len + 1 <= self.incoming_mime.len) {
                @memcpy(self.incoming_mime[0..m.len], m);
                self.incoming_mime[m.len] = 0; // keep NUL-terminated for receive
                self.incoming_mime_len = m.len;
            }
        }

        fn appOnOfferSourceActions(data: ?*anyopaque, offer: ?*P.DataOffer, actions: u32) callconv(.c) void {
            _ = data;
            _ = offer;
            _ = actions;
        }

        fn appOnOfferAction(data: ?*anyopaque, offer: ?*P.DataOffer, action: u32) callconv(.c) void {
            _ = data;
            _ = offer;
            _ = action;
        }

        fn appOnSourceTarget(data: ?*anyopaque, source: ?*P.DataSource, mime: ?[*:0]const u8) callconv(.c) void {
            _ = data;
            _ = source;
            _ = mime;
        }

        fn appOnSourceSend(data: ?*anyopaque, source: ?*P.DataSource, mime: [*:0]const u8, fd: i32) callconv(.c) void {
            _ = source;
            _ = mime;
            const self: *Self = @ptrCast(@alignCast(data));
            clipDbg("send enter have_text={}\n", .{self.clip_text != null});
            if (self.clip_text) |text| {
                var off: usize = 0;
                while (off < text.len) {
                    const w = linux.write(fd, text.ptr + off, text.len - off);
                    if (linux.errno(w) != .SUCCESS or w == 0) break;
                    off += w;
                }
                clipDbg("send wrote {}/{}\n", .{ off, text.len });
            }
            _ = linux.close(fd);
            clipDbg("send done\n", .{});
        }

        fn appOnSourceCancelled(data: ?*anyopaque, source: ?*P.DataSource) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(data));
            if (self.cur_source == source) self.cur_source = null;
            if (source) |src| {
                c.wl_proxy_marshal(@ptrCast(src), P.core.SOURCE_DESTROY);
                c.wl_proxy_destroy(@ptrCast(src));
            }
            if (self.clip_text) |t| {
                self.gpa.free(t);
                self.clip_text = null;
            }
        }

        fn appOnPrimaryDeviceOffer(data: ?*anyopaque, device: ?*P.PrimarySelectionDevice, id: ?*P.PrimarySelectionOffer) callconv(.c) void {
            _ = device;
            const self: *Self = @ptrCast(@alignCast(data));
            const new_offer = id orelse return;

            if (self.incoming_primary_offer) |old| {
                if (old != self.cur_primary_offer) {
                    c.wl_proxy_marshal(@ptrCast(old), P.primary_selection.OFFER_DESTROY);
                    c.wl_proxy_destroy(@ptrCast(old));
                }
            }
            self.incoming_primary_offer = new_offer;
            self.incoming_primary_mime_len = 0;

            self.pol = PrimaryOfferListener{
                .offer = appOnPrimaryOfferMime,
            };
            _ = c.wl_proxy_add_listener(@ptrCast(new_offer), @ptrCast(&self.pol), @ptrCast(self));
        }

        fn appOnPrimaryOfferMime(data: ?*anyopaque, offer: ?*P.PrimarySelectionOffer, mime: [*:0]const u8) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(data));
            if (offer != self.incoming_primary_offer) return;
            const m = std.mem.span(mime);
            var best: u8 = 0;
            if (self.incoming_primary_mime_len > 0 and self.incoming_primary_mime_len < self.incoming_primary_mime.len) {
                best = mimeRank(self.incoming_primary_mime[0..self.incoming_primary_mime_len]);
            }
            if (mimeRank(m) > best and m.len + 1 <= self.incoming_primary_mime.len) {
                @memcpy(self.incoming_primary_mime[0..m.len], m);
                self.incoming_primary_mime[m.len] = 0;
                self.incoming_primary_mime_len = m.len;
            }
        }

        fn appOnPrimaryDeviceSelection(data: ?*anyopaque, device: ?*P.PrimarySelectionDevice, id: ?*P.PrimarySelectionOffer) callconv(.c) void {
            _ = device;
            const self: *Self = @ptrCast(@alignCast(data));
            if (id == null) {
                if (self.cur_primary_offer) |old| {
                    if (old != self.incoming_primary_offer) {
                        c.wl_proxy_marshal(@ptrCast(old), P.primary_selection.OFFER_DESTROY);
                        c.wl_proxy_destroy(@ptrCast(old));
                    }
                }
                self.cur_primary_offer = null;
                self.primary_offer_mime_len = 0;
            } else {
                if (self.cur_primary_offer) |old| {
                    if (old != id and old != self.incoming_primary_offer) {
                        c.wl_proxy_marshal(@ptrCast(old), P.primary_selection.OFFER_DESTROY);
                        c.wl_proxy_destroy(@ptrCast(old));
                    }
                }
                self.cur_primary_offer = id;
                if (id == self.incoming_primary_offer) {
                    self.primary_offer_mime = self.incoming_primary_mime;
                    self.primary_offer_mime_len = self.incoming_primary_mime_len;
                    self.incoming_primary_offer = null;
                }
            }
        }

        fn appOnPrimarySourceSend(data: ?*anyopaque, source: ?*P.PrimarySelectionSource, mime: [*:0]const u8, fd: i32) callconv(.c) void {
            _ = source;
            _ = mime;
            const self: *Self = @ptrCast(@alignCast(data));
            clipDbg("primary send enter have_text={}\n", .{self.primary_text != null});
            if (self.primary_text) |text| {
                var off: usize = 0;
                while (off < text.len) {
                    const w = linux.write(fd, text.ptr + off, text.len - off);
                    if (linux.errno(w) != .SUCCESS or w == 0) break;
                    off += w;
                }
                clipDbg("primary send wrote {}/{}\n", .{ off, text.len });
            }
            _ = linux.close(fd);
            clipDbg("primary send done\n", .{});
        }

        fn appOnPrimarySourceCancelled(data: ?*anyopaque, source: ?*P.PrimarySelectionSource) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(data));
            if (self.cur_primary_source == source) self.cur_primary_source = null;
            if (source) |src| {
                c.wl_proxy_marshal(@ptrCast(src), P.primary_selection.SOURCE_DESTROY);
                c.wl_proxy_destroy(@ptrCast(src));
            }
            if (self.primary_text) |t| {
                self.gpa.free(t);
                self.primary_text = null;
            }
        }

        fn clipDbg(comptime fmt: []const u8, args: anytype) void {
            if (std.c.getenv("ZINC_DEBUG") == null) return;
            std.debug.print("[zinc clip] " ++ fmt, args);
        }

        fn keyDbg(comptime fmt: []const u8, args: anytype) void {
            if (std.c.getenv("ZINC_DEBUG") == null) return;
            std.debug.print("[zinc key] " ++ fmt, args);
        }

        /// Copy the active selection to the Wayland clipboard (no-op when
        /// nothing is selected or no clipboard manager is present).
        fn copySelection(self: *Self) void {
            if (!cfg.clipboard) return;
            if (!self.sel.active) return;
            if (!self.selection_single_cell and self.sel.isSingleCell()) return;
            const text = (self.sel.extract(self.gpa, &self.ctx.grid) catch return) orelse return;
            self.setClipboardText(text);
        }

        fn setClipboardText(self: *Self, text: []u8) void {
            if (self.data_device == null or self.ddm == null) {
                self.gpa.free(text);
                return;
            }
            if (self.cur_source) |old| {
                c.wl_proxy_marshal(@ptrCast(old), P.core.SOURCE_DESTROY);
                c.wl_proxy_destroy(@ptrCast(old));
                self.cur_source = null;
            }
            if (self.clip_text) |old| {
                self.gpa.free(old);
                self.clip_text = null;
            }
            const src: ?*P.DataSource = @ptrCast(c.wl_proxy_marshal_constructor(
                @ptrCast(self.ddm),
                P.core.DDM_CREATE_DATA_SOURCE,
                P.core.data_source,
                @as(?*anyopaque, null),
            ));
            const source = src orelse {
                self.gpa.free(text);
                return;
            };
            self.dsl = DataSourceListener{
                .target = appOnSourceTarget,
                .send = appOnSourceSend,
                .cancelled = appOnSourceCancelled,
            };
            _ = c.wl_proxy_add_listener(@ptrCast(source), @ptrCast(&self.dsl), @ptrCast(self));
            self.clip_text = text;
            c.wl_proxy_marshal(@ptrCast(source), P.core.SOURCE_OFFER, @as([*:0]const u8, "text/plain;charset=utf-8"));
            c.wl_proxy_marshal(@ptrCast(source), P.core.SOURCE_OFFER, @as([*:0]const u8, "text/plain"));
            c.wl_proxy_marshal(@ptrCast(source), P.core.SOURCE_OFFER, @as([*:0]const u8, "UTF8_STRING"));
            c.wl_proxy_marshal(
                @ptrCast(self.data_device),
                P.core.DEVICE_SET_SELECTION,
                @as(?*anyopaque, @ptrCast(source)),
                self.last_serial,
            );
            self.cur_source = source;
        }

        /// Copy the active selection to the Wayland primary selection (no-op when
        /// nothing is selected or no primary selection manager is present).
        fn copyPrimary(self: *Self) void {
            if (!cfg.clipboard) return;
            if (!self.sel.active) return;
            if (!self.selection_single_cell and self.sel.isSingleCell()) return;
            const text = (self.sel.extract(self.gpa, &self.ctx.grid) catch return) orelse return;
            errdefer self.gpa.free(text);
            if (self.primary_device == null or self.pdm == null) {
                self.gpa.free(text);
                return;
            }
            if (self.cur_primary_source) |old| {
                c.wl_proxy_marshal(@ptrCast(old), P.primary_selection.SOURCE_DESTROY);
                c.wl_proxy_destroy(@ptrCast(old));
                self.cur_primary_source = null;
            }
            if (self.primary_text) |old| {
                self.gpa.free(old);
                self.primary_text = null;
            }
            const src: ?*P.PrimarySelectionSource = @ptrCast(c.wl_proxy_marshal_constructor(
                @ptrCast(self.pdm),
                P.primary_selection.MANAGER_CREATE_SOURCE,
                &P.primary_selection.source_interface,
                @as(?*anyopaque, null),
            ));
            const source = src orelse {
                self.gpa.free(text);
                return;
            };
            self.psl = PrimarySourceListener{
                .send = appOnPrimarySourceSend,
                .cancelled = appOnPrimarySourceCancelled,
            };
            _ = c.wl_proxy_add_listener(@ptrCast(source), @ptrCast(&self.psl), @ptrCast(self));
            self.primary_text = text;
            c.wl_proxy_marshal(@ptrCast(source), P.primary_selection.SOURCE_OFFER, @as([*:0]const u8, "text/plain;charset=utf-8"));
            c.wl_proxy_marshal(@ptrCast(source), P.primary_selection.SOURCE_OFFER, @as([*:0]const u8, "text/plain"));
            c.wl_proxy_marshal(@ptrCast(source), P.primary_selection.SOURCE_OFFER, @as([*:0]const u8, "UTF8_STRING"));
            c.wl_proxy_marshal(
                @ptrCast(self.primary_device),
                P.primary_selection.DEVICE_SET_SELECTION,
                @as(?*anyopaque, @ptrCast(source)),
                self.last_serial,
            );
            self.cur_primary_source = source;
            _ = c.wl_display_flush(self.display);
        }

        fn receiveOfferAndPaste(self: *Self, offer: *anyopaque, opcode: u32, mime: [*:0]const u8) void {
            var fds: [2]i32 = .{ -1, -1 };
            if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return;
            c.wl_proxy_marshal(@ptrCast(offer), opcode, mime, fds[1]);
            _ = linux.close(fds[1]);
            _ = c.wl_display_flush(self.display);
            const cap: usize = 1024 * 1024;
            const buf = self.gpa.alloc(u8, cap) catch {
                _ = linux.close(fds[0]);
                return;
            };
            defer self.gpa.free(buf);
            var len: usize = 0;
            // Pump loop, not a bare blocking read: when the selection is
            // our own, the compositor answers RECEIVE with a `send` event
            // addressed to us, so we must keep reading + dispatching the
            // display connection while waiting — dispatch_pending alone
            // never pulls the reply out of the socket buffer. A
            // wall-clock deadline guarantees a dead source can never hang
            // the UI forever.
            const wl_fd = c.wl_display_get_fd(self.display);
            const deadline = context_mod.nowMs() + 10_000;
            while (len < buf.len and context_mod.nowMs() < deadline) {
                while (c.wl_display_prepare_read(self.display) != 0) {
                    if (c.wl_display_dispatch_pending(self.display) < 0) break;
                }
                if (c.wl_display_get_error(self.display) != 0) break;
                _ = c.wl_display_flush(self.display);
                var pfds = [_]linux.pollfd{
                    .{ .fd = fds[0], .events = linux.POLL.IN, .revents = 0 },
                    .{ .fd = wl_fd, .events = linux.POLL.IN, .revents = 0 },
                };
                const pr = linux.poll(&pfds, 2, 250);
                if (linux.errno(pr) == .SUCCESS and (pfds[1].revents & linux.POLL.IN) != 0) {
                    if (c.wl_display_read_events(self.display) < 0) break;
                } else {
                    _ = c.wl_display_cancel_read(self.display);
                }
                if (c.wl_display_dispatch_pending(self.display) < 0) break;
                if ((pfds[0].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) == 0) continue;
                const r = linux.read(fds[0], buf.ptr + len, buf.len - len);
                if (linux.errno(r) != .SUCCESS or r == 0) break;
                len += r;
            }
            _ = linux.close(fds[0]);
            clipDbg("paste done len={}\n", .{len});
            if (len == 0) return;
            const data = buf[0..len];
            if (self.ctx.bracketed_paste) {
                self.sendToPty("\x1b[200~");
                self.sendToPty(data);
                self.sendToPty("\x1b[201~");
            } else {
                self.sendToPty(data);
            }
            self.needs_render = true;
        }

        /// Paste the Wayland clipboard into the PTY (bracketed when the app
        /// asked for it). Reads are bounded; the compositor closes its end.
        fn pasteClipboard(self: *Self) void {
            if (!cfg.clipboard) return;
            const offer = self.cur_offer orelse return;
            if (self.offer_mime_len == 0 or self.offer_mime_len >= self.offer_mime.len) return;
            const mime: [*:0]const u8 = @ptrCast(self.offer_mime[0..self.offer_mime_len].ptr);
            clipDbg("paste enter own_source={} mime={s}\n", .{ self.cur_source != null, self.offer_mime[0..self.offer_mime_len] });
            self.receiveOfferAndPaste(@ptrCast(offer), P.core.OFFER_RECEIVE, mime);
        }

        /// Paste from Wayland primary selection into the PTY. Falls back to
        /// clipboard if primary selection is empty or unavailable.
        fn pastePrimary(self: *Self) void {
            if (!cfg.clipboard) return;
            const offer = self.cur_primary_offer orelse {
                self.pasteClipboard();
                return;
            };
            if (self.primary_offer_mime_len == 0 or self.primary_offer_mime_len >= self.primary_offer_mime.len) {
                self.pasteClipboard();
                return;
            }
            const mime: [*:0]const u8 = @ptrCast(self.primary_offer_mime[0..self.primary_offer_mime_len].ptr);
            clipDbg("primary paste enter own_source={} mime={s}\n", .{ self.cur_primary_source != null, self.primary_offer_mime[0..self.primary_offer_mime_len] });
            self.receiveOfferAndPaste(@ptrCast(offer), P.primary_selection.OFFER_RECEIVE, mime);
        }

        fn appOnSeatCaps(data: ?*anyopaque, seat: ?*P.Seat, caps: u32) callconv(.c) void {
            _ = seat;
            const self: *Self = @ptrCast(@alignCast(data));
            self.seat_caps = caps;
            // Input objects stop receiving events when their capability is lost.
            if ((caps & 2) == 0) {
                if (self.keyboard) |kb| {
                    if (self.ctx.focused) self.leaveKeyboard() else self.repeatDisarm();
                    if (self.xkb_state) |state| xkb_state_unref(state);
                    if (self.xkb_map) |map| xkb_keymap_unref(map);
                    self.xkb_state = null;
                    self.xkb_map = null;
                    if (self.want_seat_v >= 3) c.wl_proxy_marshal(@ptrCast(kb), P.core.KEYBOARD_RELEASE);
                    c.wl_proxy_destroy(@ptrCast(kb));
                    self.keyboard = null;
                }
            } else if (self.keyboard == null and self.seat != null) {
                self.keyboard = @ptrCast(c.wl_proxy_marshal_constructor(
                    @ptrCast(self.seat),
                    P.core.SEAT_GET_KEYBOARD,
                    P.core.keyboard,
                    @as(?*anyopaque, null),
                ));
                self.kbl = KeyboardListener{
                    .keymap = appOnKeymap,
                    .enter = appOnKbEnter,
                    .leave = appOnKbLeave,
                    .key = appOnKey,
                    .modifiers = appOnModifiers,
                    .repeat_info = appOnRepeatInfo,
                };
                _ = c.wl_proxy_add_listener(@ptrCast(self.keyboard), @ptrCast(&self.kbl), @ptrCast(self));
            }
            if (!cfg.mouse) return;
            if ((caps & 1) == 0) {
                if (self.pointer) |ptr| {
                    self.leavePointer();
                    self.axis_has_v120 = false;
                    self.axis_accum = 0;
                    self.axis_notch_accum = 0;
                    if (self.cursor_shape_dev) |dev| {
                        c.wl_proxy_marshal(@ptrCast(dev), P.cursor_shape.DEVICE_DESTROY);
                        c.wl_proxy_destroy(@ptrCast(dev));
                        self.cursor_shape_dev = null;
                    }
                    if (self.want_seat_v >= 3) c.wl_proxy_marshal(@ptrCast(ptr), P.core.POINTER_RELEASE);
                    c.wl_proxy_destroy(@ptrCast(ptr));
                    self.pointer = null;
                }
            } else if (self.pointer == null and self.seat != null) {
                self.pointer = @ptrCast(c.wl_proxy_marshal_constructor(
                    @ptrCast(self.seat),
                    P.core.SEAT_GET_POINTER,
                    P.core.pointer,
                    @as(?*anyopaque, null),
                ));
                // wl_pointer.frame exists from version 5. Detect it up front
                // so the first scroll notch can be coalesced too, instead of
                // waiting for a frame callback that may arrive after the
                // first axis/value120 pair has already been reported.
                self.pointer_has_frame = c.wl_proxy_get_version(@ptrCast(self.pointer)) >= 5;
                self.pbl = PointerListener{
                    .enter = appOnPointerEnter,
                    .leave = appOnPointerLeave,
                    .motion = appOnPointerMotion,
                    .button = appOnPointerButton,
                    .axis = appOnPointerAxis,
                    .frame = appOnPointerFrame,
                    .axis_source = appOnPointerAxisSource,
                    .axis_stop = appOnPointerAxisStop,
                    .axis_discrete = appOnPointerAxisDiscrete,
                    .axis_value120 = appOnPointerAxisValue120,
                    .axis_relative_direction = appOnPointerAxisRelativeDirection,
                };
                _ = c.wl_proxy_add_listener(@ptrCast(self.pointer), @ptrCast(&self.pbl), @ptrCast(self));
                // Shape device for native cursor shapes (no-op when the
                // compositor lacks cursor-shape-v1).
                if (self.cursor_shape_mgr != null and self.cursor_shape_dev == null) {
                    const csd_iface = &P.cursor_shape.device_interface;
                    self.cursor_shape_dev = @ptrCast(c.wl_proxy_marshal_constructor(
                        @ptrCast(self.cursor_shape_mgr),
                        P.cursor_shape.MANAGER_GET_POINTER,
                        csd_iface,
                        @as(?*anyopaque, @ptrCast(self.pointer)),
                        @as(?*anyopaque, @ptrCast(self.pointer)),
                        @as(?*anyopaque, null),
                    ));
                    if (self.ptr_inside) {
                        self.cursor_shape = 0;
                        self.refreshCursor();
                    }
                }
            }
        }

        fn appOnSeatName(data: ?*anyopaque, seat: ?*P.Seat, name: [*:0]const u8) callconv(.c) void {
            _ = data;
            _ = seat;
            _ = name;
        }

        /// wl_fixed 24.8 surface pixels -> clamped grid cell.
        fn ptrCell(self: *Self, sx: i32, sy: i32) struct { col: u16, row: u16 } {
            const offsets = self.cellOffsets();
            const px: i64 = @as(i64, self.ptrPxX(sx)) - @as(i64, offsets.x);
            const py: i64 = @as(i64, self.ptrPxY(sy)) - @as(i64, offsets.y);
            const cols = self.ctx.grid.cols;
            const rows = self.ctx.grid.rows;
            if (self.cell_w <= 0 or self.cell_h <= 0 or cols == 0 or rows == 0) return .{ .col = 0, .row = 0 };
            const col = std.math.clamp(@divFloor(px, @as(i64, self.cell_w)), 0, @as(i64, cols) - 1);
            const row = std.math.clamp(@divFloor(py, @as(i64, self.cell_h)), 0, @as(i64, rows) - 1);
            return .{ .col = @intCast(col), .row = @intCast(row) };
        }

        fn appOnPointerEnter(data: ?*anyopaque, pointer: ?*P.Pointer, serial: u32, surface: ?*P.Surface, sx: i32, sy: i32) callconv(.c) void {
            _ = pointer;
            const self: *Self = @ptrCast(@alignCast(data));
            self.last_serial = serial;
            self.ptr_serial = serial;
            self.ptr_inside = (surface == self.surface);
            self.ptr_sx = sx;
            self.ptr_sy = sy;
            if (self.ptr_inside) {
                self.cursor_shape = 0;
                _ = self.updateConfirmHover(sx, sy);
                self.refreshCursor();
            }
        }

        /// -- hyperlinks (OSC 8 + implicit URLs, Ghostty parity) ----------
        fn ctrlHeld(self: *Self) bool {
            return self.currentMods().ctrl;
        }

        fn currentMods(self: *Self) input_kb.Mods {
            var mods = input_kb.Mods{};
            if (self.xkb_state == null) return mods;
            if (xkb_state_mod_name_is_active(self.xkb_state, "Control", XKB_STATE_MODS_EFFECTIVE) > 0) mods.ctrl = true;
            if (xkb_state_mod_name_is_active(self.xkb_state, "Shift", XKB_STATE_MODS_EFFECTIVE) > 0) mods.shift = true;
            if (xkb_state_mod_name_is_active(self.xkb_state, "Mod1", XKB_STATE_MODS_EFFECTIVE) > 0) mods.alt = true;
            if (xkb_state_mod_name_is_active(self.xkb_state, "Mod4", XKB_STATE_MODS_EFFECTIVE) > 0) mods.super = true;
            return mods;
        }

        fn clearHover(self: *Self) void {
            if (self.hover_uri) |u| {
                self.gpa.free(u);
                self.hover_uri = null;
            }
            self.hover_is_file = false;
            if (self.hover_active) {
                self.hover_active = false;
                self.needs_render = true;
            }
            self.refreshCursor();
        }

        /// Cell span of the link under (col, row): explicit OSC 8 same-id
        /// run first, implicit URL detection second.
        fn linkSpanAt(self: *Self, col: u16, row: u16) ?hyperlink_mod.Span {
            if (!cfg.hyperlinks) return null;
            if (self.ctx.grid.viewCell(col, row)) |cell| {
                if (cell.has_link and self.ctx.linkUri(cell.link_idx) != null) {
                    const id = cell.link_idx;
                    const cols = self.ctx.grid.cols;
                    var c0 = col;
                    while (c0 > 0) {
                        const p = self.ctx.grid.viewCell(c0 - 1, row) orelse break;
                        if (!p.has_link or p.link_idx != id) break;
                        c0 -= 1;
                    }
                    var c1 = col;
                    while (c1 + 1 < cols) {
                        const n = self.ctx.grid.viewCell(c1 + 1, row) orelse break;
                        if (!n.has_link or n.link_idx != id) break;
                        c1 += 1;
                    }
                    return .{ .c0 = c0, .c1 = c1 };
                }
            }
            return hyperlink_mod.spanAt(&self.ctx.grid, row, col);
        }

        /// Owned URI under (col, row), or null. Caller frees.
        fn linkUriAt(self: *Self, col: u16, row: u16) ?[]u8 {
            if (!cfg.hyperlinks) return null;
            if (self.ctx.grid.viewCell(col, row)) |cell| {
                if (cell.has_link) {
                    if (self.ctx.linkUri(cell.link_idx)) |u| {
                        return self.gpa.dupe(u8, u) catch null;
                    }
                }
            }
            return hyperlink_mod.uriAt(self.gpa, &self.ctx.grid, row, col);
        }

        fn updateHover(self: *Self, col: u16, row: u16) void {
            if (!cfg.hyperlinks or self.ctx.mouse_mode != .off or self.ctx.alt_active or self.sel_drag) {
                self.clearHover();
                return;
            }
            if (self.hover_active and self.hover_row == row and col >= self.hover_c0 and col <= self.hover_c1) return;
            if (self.linkSpanAt(col, row)) |span| {
                if (self.linkUriAt(col, row)) |uri| {
                    if (self.hover_uri) |u| self.gpa.free(u);
                    self.hover_uri = uri;
                    self.hover_col = col;
                    self.hover_row = row;
                    self.hover_c0 = span.c0;
                    self.hover_c1 = span.c1;
                    self.hover_is_file = false;
                    self.hover_active = true;
                    self.needs_render = true;
                    self.refreshCursor();
                    return;
                }
            }
            // File-path fallback: same underline affordance, no URI string.
            // Existence is verified at click time, never on hover.
            if (filelink_mod.spanAt(&self.ctx.grid, row, col)) |fspan| {
                if (self.hover_uri) |u| self.gpa.free(u);
                self.hover_uri = null;
                self.hover_col = col;
                self.hover_row = row;
                self.hover_c0 = fspan.c0;
                self.hover_c1 = fspan.c1;
                self.hover_is_file = true;
                self.hover_active = true;
                self.needs_render = true;
                self.refreshCursor();
                return;
            }
            // Bare-word fallback (plain `ls` names): underline only when
            // the token resolves to something real, otherwise every prose
            // word would light up. One stat per newly hovered token.
            if (filelink_mod.wordSpanAt(&self.ctx.grid, row, col)) |wspan| {
                var abs: [4096]u8 = undefined;
                if (self.resolveFileToken(row, wspan, &abs, self.clickCwdForRow(row))) |_| {
                    if (self.hover_uri) |u| self.gpa.free(u);
                    self.hover_uri = null;
                    self.hover_col = col;
                    self.hover_row = row;
                    self.hover_c0 = wspan.c0;
                    self.hover_c1 = wspan.c1;
                    self.hover_is_file = true;
                    self.hover_active = true;
                    self.needs_render = true;
                    self.refreshCursor();
                    return;
                }
            }
            self.clearHover();
        }

        fn cwdChanged(data: ?*anyopaque, path: []const u8) void {
            _ = data;
            publishCwd(path);
        }

        /// Publish a window's cwd for instances launched afterwards.
        fn publishCwd(path: []const u8) void {
            if (!session_mod.validPath(path) or path.len > 4096) return;
            session_mod.publish(@intCast(linux.getpid()), path);
        }

        /// Live cwd for resolution (OSC 7 buffer, else /proc/<pid>/cwd fallback, else launch PWD).
        fn curCwd(self: *Self) []const u8 {
            if (self.ctx.cwd_len > 0) return self.ctx.cwd_buf[0..self.ctx.cwd_len];
            const surf = self.activeSurface();
            if (surf.pty_pid > 0) {
                const fg = if (surf.pty_fd >= 0) tcgetpgrp(surf.pty_fd) else -1;
                const target_pid: i32 = if (fg > 0) fg else surf.pty_pid;
                var proc_path: [64:0]u8 = undefined;
                if (std.mem.printSentinel(&proc_path, "/proc/{d}/cwd", .{target_pid}, 0) catch null) |p| {
                    const rc = linux.readlink(p.ptr, &self.proc_cwd_buf, self.proc_cwd_buf.len);
                    if (linux.errno(rc) == .SUCCESS and rc > 0 and rc < self.proc_cwd_buf.len) {
                        return self.proc_cwd_buf[0..rc];
                    }
                }
            }
            if (std.c.getenv("PWD")) |p| {
                const s = std.mem.span(p);
                if (s.len > 0) return s;
            }
            return "";
        }

        /// Cwd owning a viewport row: the generation stamped when it was
        /// printed (old scrollback keeps its directory), else live.
        fn clickCwdForRow(self: *Self, vis_row: u16) []const u8 {
            const live = self.curCwd();
            const gen = self.ctx.grid.rowCwdGen(vis_row, @min(self.ctx.grid.view_offset, self.ctx.grid.sb_len));
            if (gen == self.ctx.grid.cwd_cur) return live;
            return self.ctx.grid.cwdPathFor(gen) orelse live;
        }

        /// Open a Ctrl+clicked file token: resolve (absolute, ~/HOME, OSC 7
        /// cwd, launch-time PWD), verify existence, then open. Silent no-op
        /// unless something real exists — syntax alone never launches.
        /// Directories never reach the editor tiers: they go to the file
        /// manager (Shift gesture) or the shell cd tier (Ctrl gesture).
        fn openFileToken(self: *Self, row: u16, span: filelink_mod.Span) void {
            var abs: [4096]u8 = undefined;
            const alen = self.resolveFileToken(row, span, &abs, self.clickCwdForRow(row)) orelse return;
            if (self.isDirectoryAbs(abs[0..alen])) {
                self.openPathUrl(abs[0..alen]);
                return;
            }
            var tbuf: [1024]u8 = undefined;
            const t = filelink_mod.splitLineCol(filelink_mod.spanText(&self.ctx.grid, row, span, &tbuf));
            const ln = if (t.line == 0) 1 else t.line;
            const cn = if (t.col == 0) 1 else t.col;
            self.openFile(abs[0..alen], ln, cn);
        }

        /// Resolve a token span to an absolute path and verify existence.
        /// Returns the byte length on success. `cwd` is the owning
        /// directory (per-row for stale scrollback, live otherwise).
        /// Shared by file open and the directory gestures.
        fn resolveFileToken(self: *Self, row: u16, span: filelink_mod.Span, abs: *[4096]u8, cwd: []const u8) ?usize {
            var tbuf: [1024]u8 = undefined;
            const tok = filelink_mod.spanText(&self.ctx.grid, row, span, &tbuf);
            const t = filelink_mod.splitLineCol(tok);
            if (t.path.len == 0 or t.path.len > 2000) return null;
            var alen: usize = 0;
            if (t.path[0] == '/') {
                alen = t.path.len;
                @memcpy(abs[0..alen], t.path);
            } else if (t.path.len > 1 and t.path[0] == '~' and t.path[1] == '/') {
                const home = std.c.getenv("HOME") orelse return null;
                const hs = std.mem.span(home);
                if (hs.len == 0 or hs.len + t.path.len - 1 >= abs.len) return null;
                @memcpy(abs[0..hs.len], hs);
                @memcpy(abs[hs.len..][0 .. t.path.len - 1], t.path[1..]);
                alen = hs.len + t.path.len - 1;
            } else {
                if (cwd.len == 0 or cwd.len + 1 + t.path.len >= abs.len) return null;
                @memcpy(abs[0..cwd.len], cwd);
                alen = cwd.len;
                if (abs[alen - 1] != '/') {
                    abs[alen] = '/';
                    alen += 1;
                }
                @memcpy(abs[alen..][0..t.path.len], t.path);
                alen += t.path.len;
            }
            abs[alen] = 0;
            const rc = linux.open(abs[0..alen :0].ptr, .{ .ACCMODE = .RDONLY }, 0);
            if (linux.errno(rc) != .SUCCESS) return null;
            _ = linux.close(@intCast(rc));
            return alen;
        }

        /// True when an existing absolute path is a directory (O.DIRECTORY
        /// open succeeds only on directories — no stat plumbing needed).
        fn isDirectoryAbs(self: *Self, path: []const u8) bool {
            _ = self;
            if (path.len == 0 or path.len >= 4096) return false;
            var z: [4096]u8 = undefined;
            @memcpy(z[0..path.len], path);
            z[path.len] = 0;
            const rc = linux.open(z[0..path.len :0].ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
            if (linux.errno(rc) != .SUCCESS) return false;
            _ = linux.close(@intCast(rc));
            return true;
        }

        /// Open an absolute path in the desktop file manager (Tier-3 style
        /// file:// launch, no shell involved). Used for directories.
        fn openPathUrl(self: *Self, path: []const u8) void {
            _ = self;
            if (path.len == 0 or path.len > 2000) return;
            var ob: [2100]u8 = undefined;
            @memcpy(ob[0..7], "file://");
            @memcpy(ob[7..][0..path.len], path);
            pty_mod.openUrl(ob[0 .. 7 + path.len]);
        }

        /// cd the shell into a directory: `cd '<path>'` (plus `&& ls`
        /// unless dir-cd-ls is off) typed into the PTY — primary screen
        /// only, since typing into a fullscreen app would be vandalism
        /// (there it falls back to the file manager). Quoted like the
        /// in-place editor tier. Learns the new cwd for resolving later
        /// relative clicks (the shell only reports it via OSC 7, which
        /// stock fish never emits — without this, clicks work exactly
        /// once and then resolve against the stale directory).
        fn cdToDir(self: *Self, path: []const u8) void {
            if (self.ctx.alt_active) {
                self.openPathUrl(path);
                return;
            }
            const ls = self.runtime_cfg.dir_cd_ls orelse cfg.dir_cd_ls;
            var cmd: [2100]u8 = undefined;
            const line = filelink_mod.buildCdCommand(path, ls, &cmd) orelse return;
            self.sendToPty(line);
            var end = path.len;
            while (end > 1 and path[end - 1] == '/') end -= 1;
            // Learn the new cwd (see noteCwdChange): keeps later relative
            // clicks resolving instead of dying on the stale directory.
            const changed = self.ctx.grid.noteCwdChange(self.ctx.cwd_buf[0..self.ctx.cwd_len], path[0..end]) catch false;
            if (changed) {
                self.ctx.stamped_ok = false;
            }
            const n = @min(end, self.ctx.cwd_buf.len);
            @memcpy(self.ctx.cwd_buf[0..n], path[0..n]);
            self.ctx.cwd_len = n;
            if (changed) publishCwd(path[0..n]);
        }

        /// Open a verified absolute path. Terminal editors (editor-command-
        /// terminal) open in place: the command is typed into the shell.
        /// Otherwise Tier 1: editor-command template (bare program gets the
        /// file appended). Tier 2: $EDITOR with the file appended. Tier 3:
        /// xdg-open desktop default. No shell except the in-place tier, and
        /// there the path is single-quoted (the token charset excludes
        /// quotes, newlines are rejected).
        fn openFile(self: *Self, path: []const u8, line: u32, col: u32) void {
            const term_tpl = if (self.runtime_cfg.editor_command_terminal) |e| e else cfg.editor_command_terminal;
            if (term_tpl.len > 0 and !self.ctx.alt_active) {
                for (path) |b| {
                    if (b == '\n' or b == '\r') return;
                }
                var qfile: [4102]u8 = undefined;
                if (path.len + 3 > qfile.len) return;
                qfile[0] = '\'';
                @memcpy(qfile[1..][0..path.len], path);
                qfile[1 + path.len] = '\'';
                const qf = qfile[0 .. 2 + path.len];
                var cmd: [2048]u8 = undefined;
                const expanded = filelink_mod.expandArg(term_tpl, qf, line, col, &cmd) orelse return;
                var clen = expanded.len;
                if (!filelink_mod.hasFileToken(term_tpl)) {
                    if (clen + 1 + qf.len + 1 > cmd.len) return;
                    cmd[clen] = ' ';
                    @memcpy(cmd[clen + 1 ..][0..qf.len], qf);
                    clen += 1 + qf.len;
                }
                if (clen + 1 > cmd.len) return;
                cmd[clen] = '\n';
                clen += 1;
                self.sendToPty(cmd[0..clen]);
                return;
            }
            const tpl_src = if (self.runtime_cfg.editor_command) |e| e else cfg.editor_command;
            if (tpl_src.len > 0) {
                var parts: [filelink_mod.max_argv][]const u8 = undefined;
                const n = filelink_mod.quoteSplit(tpl_src, &parts);
                if (n == 0) return;
                var backs: [filelink_mod.max_argv][512]u8 = undefined;
                var argv: [filelink_mod.max_argv + 1:null]?[*:0]const u8 = undefined;
                var prog: [*:0]const u8 = undefined;
                var ok = true;
                for (parts[0..n], 0..) |p, i| {
                    const e = filelink_mod.expandArg(p, path, line, col, backs[i][0..511]) orelse {
                        ok = false;
                        break;
                    };
                    backs[i][e.len] = 0;
                    const z = backs[i][0..e.len :0];
                    if (i == 0) prog = z;
                    argv[i] = z;
                }
                if (!ok) return;
                var argc = n;
                if (!filelink_mod.hasFileToken(tpl_src)) {
                    if (argc + 1 >= argv.len or path.len >= backs[argc].len) return;
                    @memcpy(backs[argc][0..path.len], path);
                    backs[argc][path.len] = 0;
                    argv[argc] = backs[argc][0..path.len :0];
                    argc += 1;
                }
                argv[argc] = null;
                pty_mod.spawnArgv(prog, &argv);
                return;
            }
            if (std.c.getenv("EDITOR")) |ed| {
                const ed_s = std.mem.span(ed);
                if (ed_s.len > 0) {
                    var parts: [filelink_mod.max_argv - 1][]const u8 = undefined;
                    const n = filelink_mod.quoteSplit(ed_s, &parts);
                    if (n > 0) {
                        var backs: [filelink_mod.max_argv][512]u8 = undefined;
                        var argv: [filelink_mod.max_argv + 1:null]?[*:0]const u8 = undefined;
                        var prog: [*:0]const u8 = undefined;
                        var ok = true;
                        for (parts[0..n], 0..) |p, i| {
                            if (p.len >= backs[i].len) {
                                ok = false;
                                break;
                            }
                            @memcpy(backs[i][0..p.len], p);
                            backs[i][p.len] = 0;
                            const z = backs[i][0..p.len :0];
                            if (i == 0) prog = z;
                            argv[i] = z;
                        }
                        if (ok and path.len < backs[n].len) {
                            @memcpy(backs[n][0..path.len], path);
                            backs[n][path.len] = 0;
                            argv[n] = backs[n][0..path.len :0];
                            argv[n + 1] = null;
                            pty_mod.spawnArgv(prog, &argv);
                            return;
                        }
                    }
                }
            }
            if (path.len > 2000) return;
            self.openPathUrl(path);
        }

        /// Open an allowlisted URL via xdg-open (no shell involved).
        fn openLink(self: *Self, uri: []const u8) void {
            _ = self;
            if (!hyperlink_mod.schemeAllowed(uri)) return;
            var ob: [2100]u8 = undefined;
            const target = hyperlink_mod.openTarget(uri, &ob) orelse return;
            pty_mod.openUrl(target);
        }

        fn currentShape(self: *Self) u32 {
            if (self.close_confirm != null) {
                const l = self.confirmLayout();
                const px = self.ptrPxX(self.ptr_sx);
                const py = self.ptrPxY(self.ptr_sy);
                if (l.yes.contains(px, py) or l.no.contains(px, py)) return P.cursor_shape.SHAPE_POINTER;
                return P.cursor_shape.SHAPE_DEFAULT;
            }
            if (self.ptrPxY(self.ptr_sy) < @as(i32, @intCast(self.chromeHeight()))) {
                if (self.tab_hover != null or self.tab_plus_hover) return P.cursor_shape.SHAPE_POINTER;
                return P.cursor_shape.SHAPE_DEFAULT;
            }
            const mods = self.currentMods();
            if (cfg.scrollbar and self.sb_dragging) {
                return P.cursor_shape.SHAPE_GRABBING;
            }
            if (cfg.indium and self.menu.open) {
                return if (self.menu.pointerCursorActive()) P.cursor_shape.SHAPE_POINTER else P.cursor_shape.SHAPE_DEFAULT;
            }
            if (cfg.indium and self.indium_hover_id != null) {
                return P.cursor_shape.SHAPE_POINTER;
            }
            if (cfg.hyperlinks and self.hover_active and mods.ctrl) {
                return P.cursor_shape.SHAPE_POINTER;
            }
            if (cfg.scrollbar and self.sb_hover) {
                return P.cursor_shape.SHAPE_GRAB;
            }
            if (cfg.mouse and self.ctx.mouse_mode != .off and !mods.shift) {
                return P.cursor_shape.SHAPE_DEFAULT;
            }
            return P.cursor_shape.SHAPE_TEXT;
        }

        /// Sync the server cursor with current terminal state:
        /// - Grabbing fist while scrubbing the scrollbar
        /// - Pointer hand (SHAPE_POINTER) over a Ctrl-hovered link
        /// - Grab hand over the scrollbar strip
        /// - Standard pointer arrow (SHAPE_DEFAULT) when app captures mouse
        /// - Text beam (SHAPE_TEXT) for normal shell / Shift-bypass selection
        /// No-op without cursor-shape protocol; transition-only so no per-frame traffic.
        fn refreshCursor(self: *Self) void {
            const dev = self.cursor_shape_dev orelse return;
            if (self.ptr_serial == 0 or !self.ptr_inside) return;
            const want_shape = self.currentShape();
            if (want_shape == self.cursor_shape) return;
            c.wl_proxy_marshal(
                @ptrCast(dev),
                P.cursor_shape.DEVICE_SET_SHAPE,
                self.ptr_serial,
                want_shape,
            );
            self.cursor_shape = want_shape;
        }

        /// Encode one mouse event for the app (DECSET 9/1000/1002/1003 +
        /// SGR 1006). `code` is the original button code even on release;
        /// SGR keeps it and X10 rewrites it to Cb=3.
        fn reportMouse(self: *Self, code: u8, pressed: bool, motion: bool, col: u16, row: u16) void {
            const mods = self.currentMods();
            var out: [32]u8 = undefined;
            const seq = mouse_mod.report(code, pressed, motion, mods.shift, mods.alt, mods.ctrl, col, row, self.ctx.mouse_sgr, &out) catch return;
            self.sendToPty(seq);
        }

        /// Click-to-move: repeat plain Left/Right arrows (DECCKM-aware,
        /// like the keyboard path) so the shell line editor walks its
        /// cursor to the clicked cell, clamped by the editor itself.
        fn sendClickMove(self: *Self, delta: i32) void {
            if (delta == 0) return;
            const max_click_move: usize = 512;
            const key: input_kb.Key = if (delta > 0) .right else .left;
            var tmp: [8]u8 = undefined;
            const seq = input_kb.encode(key, .{}, false, self.ctx.decckm, &tmp);
            if (seq.len == 0) return;
            var remaining: usize = @min(@as(usize, @intCast(@abs(delta))), max_click_move);
            var chunk: [384]u8 = undefined;
            var used: usize = 0;
            while (remaining > 0) {
                if (used + seq.len > chunk.len) {
                    self.sendToPty(chunk[0..used]);
                    used = 0;
                }
                @memcpy(chunk[used..][0..seq.len], seq);
                used += seq.len;
                remaining -= 1;
            }
            if (used > 0) self.sendToPty(chunk[0..used]);
        }

        /// Clear held mouse button tracking and emit SGR/normal release reports
        /// for any pressed buttons when active mode supports release reporting.
        fn releaseAllMouseButtons(self: *Self, col: u16, row: u16) void {
            if (self.ctx.mouse_mode != .off and self.mouse_buttons != 0 and mouse_mod.reportsRelease(self.ctx.mouse_mode)) {
                const btns = [_]struct { bit: u8, code: u8 }{
                    .{ .bit = 1, .code = 0 },
                    .{ .bit = 4, .code = 1 },
                    .{ .bit = 2, .code = 2 },
                };
                for (btns) |b| {
                    if (self.mouse_buttons & b.bit != 0) {
                        self.reportMouse(b.code, false, false, col, row);
                    }
                }
            }
            self.mouse_buttons = 0;
            self.last_mouse_cell = null;
        }

        fn appOnPointerLeave(data: ?*anyopaque, pointer: ?*P.Pointer, serial: u32, surface: ?*P.Surface) callconv(.c) void {
            _ = pointer;
            _ = serial;
            _ = surface;
            const self: *Self = @ptrCast(@alignCast(data));
            self.leavePointer();
        }

        fn leavePointer(self: *Self) void {
            self.ptr_inside = false;
            self.cursor_shape = 0;
            self.sb_hover = false;
            self.clearTabHover();
            if (self.close_confirm_hover != .none) {
                self.close_confirm_hover = .none;
                self.needs_render = true;
            }
            if (self.csd_hover != .none) {
                self.csd_hover = .none;
                self.needs_render = true;
            }
            // A release outside the window never arrives: end a drag here
            // rather than strand the capture (re-enter starts clean).
            self.sb_dragging = false;
            self.sel_drag = false;
            self.clickmove_pending = false;
            self.mouse_axis_pending = 0;
            // Mouse-aware apps need button-up on surface leave (except in
            // X10 compatibility mode, which has no release report).
            if (self.mouse_buttons != 0) {
                const cc = self.ptrCell(self.ptr_sx, self.ptr_sy);
                self.releaseAllMouseButtons(cc.col, cc.row);
            } else {
                self.last_mouse_cell = null;
            }
            self.clearHover();
            if (cfg.indium) {
                if (self.indium_hover_id) |hid| {
                    if (self.ctx.indium.layers.items.len > 0) {
                        var ebuf: [64]u8 = undefined;
                        self.queuePtyOut(indium_mod.formatEventPointer(&ebuf, hid, "leave", 0, 0, 0, 0));
                    }
                    self.indium_hover_id = null;
                }
            }
        }

        fn updateConfirmHover(self: *Self, sx: i32, sy: i32) bool {
            if (self.close_confirm == null) return false;
            const px: i32 = self.ptrPxX(sx);
            const py: i32 = self.ptrPxY(sy);
            const l = self.confirmLayout();
            const next_hover: @TypeOf(self.close_confirm_hover) = if (l.yes.contains(px, py))
                .close
            else if (l.no.contains(px, py))
                .cancel
            else
                .none;
            if (next_hover != self.close_confirm_hover) {
                self.close_confirm_hover = next_hover;
                self.needs_render = true;
            }
            self.clearTabHover();
            self.csd_hover = .none;
            self.clearHover();
            self.refreshCursor();
            return true;
        }

        fn appOnPointerMotion(data: ?*anyopaque, pointer: ?*P.Pointer, time: u32, sx: i32, sy: i32) callconv(.c) void {
            _ = pointer;
            _ = time;
            const self: *Self = @ptrCast(@alignCast(data));
            self.markActivity();
            self.ptr_sx = sx;
            self.ptr_sy = sy;

            if (cfg.indium and self.ctx.indium.anyLookAtCursor()) {
                self.needs_render = true;
            }

            if (self.updateConfirmHover(sx, sy)) return;

            // Tab strip hover (merged CSD row or standalone strip).
            {
                const px: i32 = self.ptrPxX(sx);
                const py: i32 = self.ptrPxY(sy);
                if (self.tabLayout()) |tl| {
                    if (self.overTabStrip(tl, px, py)) {
                        self.setTabHover(tl.hit(px, py));
                        self.csd_hover = .none;
                        self.clearHover();
                        self.refreshCursor();
                        return;
                    }
                }
                self.clearTabHover();
            }

            if (self.csd_mode) {
                const py: i32 = self.ptrPxY(sy);
                const hh: i32 = @intCast(self.headerHeight());
                if (py < hh) {
                    const px: i32 = self.ptrPxX(sx);
                    const btn_w: i32 = self.csdBtnW();
                    var new_hover: CsdHover = .none;
                    if (px >= self.width - btn_w) {
                        new_hover = .close;
                    } else if (px >= self.width - btn_w * 2) {
                        new_hover = .maximize;
                    } else if (px >= self.width - btn_w * 3) {
                        new_hover = .minimize;
                    }
                    if (new_hover != self.csd_hover) {
                        self.csd_hover = new_hover;
                        self.needs_render = true;
                    }
                    self.clearHover();
                    self.refreshCursor();
                    return;
                } else if (self.csd_hover != .none) {
                    self.csd_hover = .none;
                    self.needs_render = true;
                }
            }
            const mods = self.currentMods();
            if (cfg.indium and self.menu.open) {
                self.menu.cell_w = self.cell_w;
                const bx: i32 = self.ptrPxX(sx);
                const by: i32 = self.ptrPxY(sy);
                self.handleMenuAction(self.menu.onPointerMove(bx, by, self.width, self.height));
                return;
            }
            if (cfg.indium) {
                if (self.ctx.indium.layers.items.len == 0) {
                    if (self.indium_hover_id != null) {
                        self.indium_hover_id = null;
                        self.refreshCursor();
                    }
                } else {
                    const bx: i32 = self.ptrPxX(sx);
                    const by: i32 = self.ptrPxY(sy);
                    if (self.indiumHitTest(bx, by)) |hit| {
                        self.clearHover();
                        if (self.indium_hover_id != hit.id) {
                            if (self.indium_hover_id) |old_id| {
                                var lbuf: [64]u8 = undefined;
                                self.queuePtyOut(indium_mod.formatEventPointer(&lbuf, old_id, "leave", 0, 0, 0, self.indiumModMask()));
                            }
                            var ebuf: [64]u8 = undefined;
                            self.queuePtyOut(indium_mod.formatEventPointer(&ebuf, hit.id, "enter", hit.lx, hit.ly, self.mouse_buttons, self.indiumModMask()));
                            self.indium_hover_id = hit.id;
                            self.refreshCursor();
                        }
                        var mbuf: [64]u8 = undefined;
                        self.queuePtyOut(indium_mod.formatEventPointer(&mbuf, hit.id, "move", hit.lx, hit.ly, self.mouse_buttons, self.indiumModMask()));
                        return;
                    } else if (self.indium_hover_id) |old_id| {
                        var lbuf: [64]u8 = undefined;
                        self.queuePtyOut(indium_mod.formatEventPointer(&lbuf, old_id, "leave", 0, 0, 0, self.indiumModMask()));
                        self.indium_hover_id = null;
                        self.refreshCursor();
                    }
                    if (self.indiumModalId() != null) return;
                }
            }
            // Scrollbar hover tracks the strip (grab cursor) while the bar
            // is latched or fading; a faded strip keeps the text beam.
            if (cfg.scrollbar) {
                const bx: i32 = self.ptrPxX(sx);
                const by: i32 = self.ptrPxY(sy);
                const over = (self.sb_show or self.sb_alpha > 0) and scrollbar_mod.hitTest(self.sbGeom(), bx, by);
                if (over != self.sb_hover) {
                    self.sb_hover = over;
                    self.refreshCursor();
                }
            }
            // App-owned mouse reports to the PTY; Shift/Alt bypass to local
            // handling (foot parity: select/copy out of mouse apps).
            if (self.ctx.mouse_mode != .off and !mods.shift and !mods.alt) {
                self.clearHover();
                self.refreshCursor();
                const want = switch (self.ctx.mouse_mode) {
                    // X10 compatibility (9) and normal tracking (1000) are
                    // press/release-only; drag/any-event modes report motion.
                    .x10, .normal, .off => false,
                    .button_event => self.mouse_buttons != 0,
                    .any_event => true,
                };
                if (want) {
                    const cc = self.ptrCell(sx, sy);
                    const prev = self.last_mouse_cell;
                    if (prev == null or prev.?.col != cc.col or prev.?.row != cc.row or prev.?.buttons != self.mouse_buttons) {
                        self.last_mouse_cell = .{ .col = cc.col, .row = cc.row, .buttons = self.mouse_buttons };
                        var code: u8 = 3;
                        if (self.mouse_buttons & 1 != 0) {
                            code = 0;
                        } else if (self.mouse_buttons & 4 != 0) {
                            code = 1;
                        } else if (self.mouse_buttons & 2 != 0) {
                            code = 2;
                        }
                        self.reportMouse(code, true, true, cc.col, cc.row);
                    }
                }
                return;
            }
            self.last_mouse_cell = null;
            // A click-to-move press that drags into another cell becomes
            // a plain text selection anchored at the press cell.
            if (self.clickmove_pending) {
                const pc = self.ptrCell(sx, sy);
                if (pc.col != self.clickmove_col or pc.row != self.clickmove_row) {
                    self.clickmove_pending = false;
                    self.sel.begin(self.clickmove_col, @intCast(selection_mod.Selection.toAbs(&self.ctx.grid, self.clickmove_row)));
                    self.sel_drag = true;
                    self.sel.beginExtend(self.flow.shown_off);
                }
            }
            if (self.sel_drag) {
                const cc = self.ptrCell(sx, sy);
                // Ride the painted viewport: during a glide the live
                // offset runs ahead of pixels; unadjusted, the focus lands
                // rows off the text under the pointer and fights the
                // per-frame extension. Identity once settled.
                const sb = self.ctx.grid.sb_len;
                const erow = selection_mod.dragRowAt(cc.row, @min(self.ctx.grid.view_offset, sb), self.flow.viewEff(sb), self.ctx.grid.rows);
                const abs_row: u16 = @intCast(selection_mod.Selection.toAbs(&self.ctx.grid, erow));
                switch (self.sel.mode) {
                    .cell, .column => self.sel.update(cc.col, abs_row),
                    .word => self.sel.updateWordDrag(&self.ctx.grid, cc.col, erow),
                    .line => self.sel.updateLineDrag(&self.ctx.grid, erow),
                }
                self.needs_render = true;
                return;
            }
            // Scrollbar scrub: owns motion while captured (mouse apps
            // already returned above; a mid-drag mode grab strands
            // nothing — the release handler always clears the capture).
            if (cfg.scrollbar and self.sb_dragging and self.ctx.mouse_mode == .off) {
                const by: i32 = self.ptrPxY(sy);
                const bg = self.sbGeom();
                self.ctx.grid.view_offset = scrollbar_mod.offsetAt(bg, self.ctx.grid.sb_len, by);
                self.clearHover();
                self.sbBump();
                self.needs_render = true;
                return;
            }
            const cc = self.ptrCell(sx, sy);
            self.updateHover(cc.col, cc.row);
        }

        fn appOnPointerButton(data: ?*anyopaque, pointer: ?*P.Pointer, serial: u32, time: u32, button: u32, state: u32) callconv(.c) void {
            _ = pointer;
            const self: *Self = @ptrCast(@alignCast(data));
            self.markActivity();
            self.last_serial = serial;
            self.ptr_serial = serial;
            if (!cfg.mouse) return;

            const px: i32 = self.ptrPxX(self.ptr_sx);
            const py: i32 = self.ptrPxY(self.ptr_sy);

            // Close-confirm dialog owns clicks while shown.
            if (self.close_confirm != null) {
                if (button == 0x110 and state == 1) {
                    const l = self.confirmLayout();
                    if (l.yes.contains(px, py)) {
                        self.confirmClose();
                    } else if (l.no.contains(px, py) or !l.box.contains(px, py)) {
                        self.cancelClose();
                    }
                }
                return;
            }

            // Tab strip clicks: activate / close / new. Middle-click closes.
            if (self.tabLayout()) |tl| {
                if (self.overTabStrip(tl, px, py)) {
                    if (state == 1) {
                        switch (tl.hit(px, py)) {
                            .tab => |i| {
                                if (button == 0x110) self.activateTab(i) else if (button == 0x112) self.requestCloseTab(i);
                            },
                            .close => |i| {
                                if (button == 0x110 or button == 0x112) self.requestCloseTab(i);
                            },
                            .plus => {
                                if (button == 0x110) self.newTab();
                            },
                            .none => {},
                        }
                    }
                    return;
                }
            }

            if (self.csd_mode) {
                const hh: i32 = @intCast(self.headerHeight());
                if (py < hh) {
                    if (button == 0x110) { // BTN_LEFT
                        if (state == 1) { // Press
                            const btn_w: i32 = self.csdBtnW();
                            if (px >= self.width - btn_w) {
                                self.requestCloseWindow();
                                return;
                            } else if (px >= self.width - btn_w * 2) {
                                if (self.toplevel) |tl| {
                                    if (self.is_maximized) {
                                        c.wl_proxy_marshal(@ptrCast(tl), P.xdg_toplevel.UNSET_MAXIMIZED);
                                    } else {
                                        c.wl_proxy_marshal(@ptrCast(tl), P.xdg_toplevel.SET_MAXIMIZED);
                                    }
                                }
                                return;
                            } else if (px >= self.width - btn_w * 3) {
                                if (self.toplevel) |tl| {
                                    c.wl_proxy_marshal(@ptrCast(tl), P.xdg_toplevel.SET_MINIMIZED);
                                }
                                return;
                            } else {
                                // Titlebar drag or double-click to toggle maximize
                                if (time -| self.last_title_click_time < 300) {
                                    self.last_title_click_time = 0;
                                    if (self.toplevel) |tl| {
                                        if (self.is_maximized) {
                                            c.wl_proxy_marshal(@ptrCast(tl), P.xdg_toplevel.UNSET_MAXIMIZED);
                                        } else {
                                            c.wl_proxy_marshal(@ptrCast(tl), P.xdg_toplevel.SET_MAXIMIZED);
                                        }
                                    }
                                    return;
                                }
                                self.last_title_click_time = time;
                                if (self.seat != null and self.toplevel != null) {
                                    c.wl_proxy_marshal(
                                        @ptrCast(self.toplevel),
                                        P.xdg_toplevel.MOVE,
                                        @as(?*anyopaque, @ptrCast(self.seat)),
                                        serial,
                                    );
                                }
                                return;
                            }
                        }
                    } else if (button == 0x111 and state == 1) { // BTN_RIGHT
                        if (self.seat != null and self.toplevel != null) {
                            c.wl_proxy_marshal(
                                @ptrCast(self.toplevel),
                                P.xdg_toplevel.SHOW_WINDOW_MENU,
                                @as(?*anyopaque, @ptrCast(self.seat)),
                                serial,
                                @divFloor(self.ptr_sx, 256),
                                @divFloor(self.ptr_sy, 256),
                            );
                        }
                        return;
                    }
                    return;
                }
            }
            const mods = self.currentMods();
            if (cfg.indium and self.menu.open) {
                self.menu.cell_w = self.cell_w;
                if (button == 0x110) {
                    const bx: i32 = self.ptrPxX(self.ptr_sx);
                    const by: i32 = self.ptrPxY(self.ptr_sy);
                    self.handleMenuAction(self.menu.onPointerButton(self.gpa, bx, by, state == 1, self.width, self.height));
                }
                return;
            }
            if (cfg.indium and self.ctx.indium.layers.items.len > 0) {
                const bx: i32 = self.ptrPxX(self.ptr_sx);
                const by: i32 = self.ptrPxY(self.ptr_sy);
                const btn: u8 = switch (button) {
                    0x110 => 1,
                    0x111 => 2,
                    0x112 => 3,
                    else => 0,
                };
                if (btn != 0) {
                    if (self.indiumHitTest(bx, by)) |hit| {
                        var bbuf: [64]u8 = undefined;
                        self.queuePtyOut(indium_mod.formatEventPointer(&bbuf, hit.id, if (state == 1) "down" else "up", hit.lx, hit.ly, btn, self.indiumModMask()));
                        return;
                    }
                    if (state == 1) {
                        if (self.indiumModalId()) |mid| {
                            var dbuf: [64]u8 = undefined;
                            self.queuePtyOut(indium_mod.formatEventDismiss(&dbuf, mid));
                            return;
                        }
                    }
                }
            }
            // Scrollbar drag release lands here even if a mouse app
            // grabbed the screen mid-drag (never strand the capture).
            if (cfg.scrollbar and self.sb_dragging and button == 0x110 and state == 0) {
                self.sb_dragging = false;
                self.refreshCursor();
                self.needs_render = true;
                return;
            }
            // A left release ends any local drag no matter which branch the
            // press took: press/release straddling a mouse-mode or Shift
            // transition otherwise strands sel_drag, and every later wheel
            // then flings the selection to the viewport edge.
            if (button == 0x110 and state == 0) self.sel_drag = false;
            const mouse_btn: ?struct { bit: u8, code: u8 } = switch (button) {
                0x110 => .{ .bit = 1, .code = 0 },
                0x112 => .{ .bit = 4, .code = 1 },
                0x111 => .{ .bit = 2, .code = 2 },
                else => null,
            };
            // Always match a release to an app-owned press even if Shift/Alt
            // changed mid-drag or mouse mode disabled before release.
            if (state == 0) {
                if (mouse_btn) |mb| {
                    if (self.mouse_buttons & mb.bit != 0) {
                        self.mouse_buttons &= ~mb.bit;
                        self.last_mouse_cell = null;
                        if (self.ctx.mouse_mode != .off) {
                            if (mouse_mod.reportsRelease(self.ctx.mouse_mode)) {
                                const cc = self.ptrCell(self.ptr_sx, self.ptr_sy);
                                // Keep the original button code: SGR release must name
                                // the button that went up, or tcell v3 (lazygit)
                                // leaves it marked as held and later motion looks
                                // like a drag/click.
                                self.reportMouse(mb.code, false, false, cc.col, cc.row);
                            }
                            return;
                        }
                    }
                }
            }
            // App-owned mouse reports to the PTY (DECSET 1000/1002/1003);
            // Shift/Alt bypasses to local selection (foot parity).
            if (self.ctx.mouse_mode != .off and !mods.shift and !mods.alt) {
                const mb = mouse_btn orelse return;
                const cc = self.ptrCell(self.ptr_sx, self.ptr_sy);
                if (state == 1) {
                    // Compositors may repeat a press while a button is held;
                    // only the 0 -> 1 transition is a click for the app.
                    if (self.mouse_buttons & mb.bit != 0) return;
                    self.mouse_buttons |= mb.bit;
                    self.last_mouse_cell = null;
                    self.reportMouse(mb.code, true, false, cc.col, cc.row);
                }
                return;
            }
            switch (button) {
                0x110 => { // left: Ctrl+click opens links; else multi-click / drag-select
                    // Overlay scrollbar capture first: the bar owns its
                    // strip (click jumps, drag scrubs; release ends it).
                    // Only while latched or fading: a fully faded bar is
                    // padding, and clicks there must select as usual.
                    if (state == 1 and cfg.scrollbar and (self.sb_show or self.sb_alpha > 0) and self.ctx.mouse_mode == .off and !self.ctx.alt_active) {
                        const bx: i32 = self.ptrPxX(self.ptr_sx);
                        const by: i32 = self.ptrPxY(self.ptr_sy);
                        const bg = self.sbGeom();
                        if (scrollbar_mod.hitTest(bg, bx, by)) {
                            self.sb_dragging = true;
                            self.ctx.grid.view_offset = scrollbar_mod.offsetAt(bg, self.ctx.grid.sb_len, by);
                            self.clearHover();
                            self.sbBump();
                            self.refreshCursor();
                            self.needs_render = true;
                            return;
                        }
                    }
                    if (!cfg.selection) return;
                    if (cfg.copy_mode and self.copy_active and state == 1) self.exitCopyMode();
                    const cc = self.ptrCell(self.ptr_sx, self.ptr_sy);
                    if (state == 1) {
                        // Multi-click detection (double-click word, triple-click line)
                        const DOUBLE_CLICK_TIME_MS: u32 = 400;
                        const is_multi_click = (time >= self.last_click_time) and
                            (time - self.last_click_time <= DOUBLE_CLICK_TIME_MS) and
                            (cc.col == self.last_click_col and cc.row == self.last_click_row);

                        if (is_multi_click) {
                            self.click_count = if (self.click_count >= 3) 1 else self.click_count + 1;
                        } else {
                            self.click_count = 1;
                        }
                        self.last_click_time = time;
                        self.last_click_col = cc.col;
                        self.last_click_row = cc.row;

                        if (mods.ctrl) {
                            if (self.linkUriAt(cc.col, cc.row)) |u| {
                                defer self.gpa.free(u);
                                self.openLink(u);
                                return;
                            }
                        }
                        // Clickable tokens: path spans first, bare words as
                        // fallback (plain `ls` names carry no slash/dot;
                        // existence decides, so prose never triggers).
                        // Directories route by gesture (cd / file manager);
                        // files keep Ctrl+click open; anything else falls
                        // through to selection exactly as before.
                        if (mods.ctrl or mods.shift) {
                            const fspan = filelink_mod.spanAt(&self.ctx.grid, cc.row, cc.col) orelse filelink_mod.wordSpanAt(&self.ctx.grid, cc.row, cc.col);
                            if (fspan) |sp| {
                                var abs: [4096]u8 = undefined;
                                if (self.resolveFileToken(cc.row, sp, &abs, self.clickCwdForRow(cc.row))) |alen| {
                                    if (self.isDirectoryAbs(abs[0..alen])) {
                                        switch (filelink_mod.dirClickAction(mods.ctrl, mods.shift, self.dir_cd_mod.ctrl, self.dir_cd_mod.shift, self.dir_open_mod.ctrl, self.dir_open_mod.shift)) {
                                            .cd => self.cdToDir(abs[0..alen]),
                                            .open => self.openPathUrl(abs[0..alen]),
                                            .none => {},
                                        }
                                        return;
                                    }
                                    if (mods.ctrl) {
                                        self.openFileToken(cc.row, sp);
                                        return;
                                    }
                                }
                            }
                        }

                        // Click-to-move: a plain single press on an OSC 133
                        // shell input line waits for the release. Still
                        // presses move the editing cursor; motion into
                        // another cell converts to drag selection.
                        // Double/triple-clicks keep word/line selection.
                        if (state == 1 and self.click_to_move and self.click_count == 1 and
                            self.ctx.focused and !self.activeSurface().hasRunningCommand() and
                            !mods.ctrl and !mods.alt and !mods.shift and !mods.super and
                            !self.find_active and self.ctx.mouse_mode == .off and
                            !self.ctx.alt_active and self.ctx.grid.view_offset == 0 and
                            self.ime.preedit_len == 0)
                        {
                            if (self.ctx.clickMoveDelta(cc.col, cc.row)) |delta| {
                                if (delta != 0) {
                                    self.clickmove_pending = true;
                                    self.clickmove_col = cc.col;
                                    self.clickmove_row = cc.row;
                                    self.sel.clear();
                                    self.needs_render = true;
                                    return;
                                }
                            }
                        }

                        switch (self.click_count) {
                            2 => {
                                const span = selection_mod.findWordSpan(&self.ctx.grid, cc.col, cc.row);
                                self.sel.beginWord(selection_mod.Selection.spanToAbs(&self.ctx.grid, span));
                            },
                            3 => {
                                const span = selection_mod.findLineSpan(&self.ctx.grid, cc.row);
                                self.sel.beginLine(selection_mod.Selection.spanToAbs(&self.ctx.grid, span));
                            },
                            else => {
                                self.sel.begin(cc.col, @intCast(selection_mod.Selection.toAbs(&self.ctx.grid, cc.row)));
                            },
                        }
                        if (mods.alt) self.sel.makeColumn();
                        self.sel_drag = true;
                        self.sel.beginExtend(self.flow.shown_off);
                        self.needs_render = true;
                    } else {
                        self.sel_drag = false;
                        if (self.clickmove_pending) {
                            self.clickmove_pending = false;
                            if (cc.col == self.clickmove_col and cc.row == self.clickmove_row) {
                                if (!self.activeSurface().hasRunningCommand()) {
                                    if (self.ctx.clickMoveDelta(cc.col, cc.row)) |delta| {
                                        if (delta != 0) self.sendClickMove(delta);
                                    }
                                }
                                self.sel.clear();
                                self.sel.resetEdge();
                            } else if (!self.ctx.alt_active and self.ctx.mouse_mode == .off) {
                                // Release landed in another cell without a
                                // motion conversion: select press..release.
                                self.sel.begin(self.clickmove_col, @intCast(selection_mod.Selection.toAbs(&self.ctx.grid, self.clickmove_row)));
                                self.sel.update(cc.col, @intCast(selection_mod.Selection.toAbs(&self.ctx.grid, cc.row)));
                                if (!self.selection_single_cell and self.sel.isSingleCell()) {
                                    self.sel.clear();
                                } else if (self.sel.active) {
                                    self.copyPrimary();
                                }
                            }
                        } else {
                            self.finishEdgeDrag();
                            self.sel.resetEdge();
                            if ((self.sel.mode == .cell or self.sel.mode == .column) and self.sel.anchor_col == self.sel.focus_col and self.sel.anchor_row == self.sel.focus_row) {
                                self.sel.clear();
                            } else if (self.sel.active) {
                                self.copyPrimary();
                            }
                        }
                        self.needs_render = true;
                    }
                },
                0x112 => { // middle: paste primary (or clipboard fallback)
                    if (state == 1) {
                        self.pastePrimary();
                        self.needs_render = true;
                    }
                },
                else => {},
            }
        }

        fn appOnPointerAxis(data: ?*anyopaque, pointer: ?*P.Pointer, time: u32, axis: u32, value: i32) callconv(.c) void {
            _ = pointer;
            _ = time;
            const self: *Self = @ptrCast(@alignCast(data));
            self.markActivity();
            if (!cfg.mouse) return;
            if (self.close_confirm != null) return;
            if (axis != 0) return; // vertical only
            // Modern compositors pair every scroll with value120 (notches
            // and touchpads alike); once seen, it owns scrolling and this
            // legacy path stands down so notches never step twice.
            if (self.axis_has_v120) return;
            // Wheel over the tab strip cycles tabs.
            if (self.tabLayout()) |tl| {
                const px: i32 = self.ptrPxX(self.ptr_sx);
                const py: i32 = self.ptrPxY(self.ptr_sy);
                if (self.overTabStrip(tl, px, py)) {
                    if (value > 0) self.cycleTab(1) else if (value < 0) self.cycleTab(-1);
                    return;
                }
            }
            const mods = self.currentMods();
            if (cfg.indium and self.menu.open) {
                const bx: i32 = self.ptrPxX(self.ptr_sx);
                const by: i32 = self.ptrPxY(self.ptr_sy);
                const step_px: i32 = self.scalePx(36);
                const delta_px: i32 = if (value > 0) step_px else if (value < 0) -step_px else 0;
                self.handleMenuAction(self.menu.onScroll(delta_px, bx, by, self.width, self.height));
                return;
            }
            if (cfg.indium and self.ctx.indium.layers.items.len > 0) {
                const bx: i32 = self.ptrPxX(self.ptr_sx);
                const by: i32 = self.ptrPxY(self.ptr_sy);
                if (self.indiumHitTest(bx, by)) |hit| {
                    var wbuf: [64]u8 = undefined;
                    const dir: i32 = if (value > 0) 1 else -1;
                    self.queuePtyOut(indium_mod.formatEventWheel(&wbuf, hit.id, hit.lx, hit.ly, dir, self.indiumModMask()));
                    return;
                }
            }
            // Ctrl+Wheel zoom: up (<0) zooms in, down (>0) zooms out.
            if (cfg.font_zoom and mods.ctrl and !mods.alt) {
                if (value < 0) {
                    self.zoomIn();
                } else if (value > 0) {
                    self.zoomOut();
                }
                return;
            }
            if (self.ctx.mouse_mode != .off and !mods.shift and !mods.alt) {
                // Wheel to the app: 64 up, 65 down (press only). Wayland
                // vertical value > 0 scrolls content down. With frame events
                // available, hold until the frame ends: a paired value120
                // event in the same frame will replace this report.
                if (self.pointer_has_frame) {
                    self.mouse_axis_pending += value;
                } else {
                    const cc = self.ptrCell(self.ptr_sx, self.ptr_sy);
                    self.reportMouse(if (value > 0) 65 else 64, true, false, cc.col, cc.row);
                }
                return;
            }
            if (self.ctx.alt_active) return; // app owns the screen
            // Clamped at a limit with history behind it: rubber-band
            // instead of a dead stop (no bounce on a history-less view).
            // scroll-step (runtime orelse default) rows per wheel notch.
            const step: u32 = @max(1, self.wheel_step);
            const before = self.ctx.grid.view_offset;
            const delta: i32 = if (value > 0) -@as(i32, @intCast(step)) else @as(i32, @intCast(step));
            self.ctx.grid.scrollView(delta);
            if (self.ctx.grid.sb_len > 0 and self.ctx.grid.view_offset == before and delta != 0) {
                self.flow.bumpOver(if (delta > 0) 1 else -1);
            }
            self.clearHover(); // content moved under the cursor
            if (cfg.scrollbar) {
                self.sbBump();
            }
            self.needs_render = true;
        }

        fn appOnPointerFrame(data: ?*anyopaque, pointer: ?*P.Pointer) callconv(.c) void {
            _ = pointer;
            const self: *Self = @ptrCast(@alignCast(data));
            self.pointer_has_frame = true;
            // No value120 in this frame: the buffered legacy axis is the
            // only scroll report, so emit it once here.
            const value = self.mouse_axis_pending;
            self.mouse_axis_pending = 0;
            if (!cfg.mouse or self.axis_has_v120 or value == 0) return;
            if (self.close_confirm != null or (cfg.indium and self.menu.open)) return;
            const mods = self.currentMods();
            if (self.ctx.mouse_mode == .off or mods.shift or mods.alt) return;
            const cc = self.ptrCell(self.ptr_sx, self.ptr_sy);
            self.reportMouse(if (value > 0) 65 else 64, true, false, cc.col, cc.row);
        }

        fn appOnPointerAxisSource(data: ?*anyopaque, pointer: ?*P.Pointer, axis_source: u32) callconv(.c) void {
            _ = data;
            _ = pointer;
            _ = axis_source;
        }

        fn appOnPointerAxisStop(data: ?*anyopaque, pointer: ?*P.Pointer, time: u32, axis: u32) callconv(.c) void {
            _ = pointer;
            _ = time;
            const self: *Self = @ptrCast(@alignCast(data));
            if (axis != 0) return; // vertical only
            // Gesture ended (finger lifted): drop the sub-notch remainder
            // so the next gesture starts clean instead of inheriting drift.
            self.axis_accum = 0;
            self.axis_notch_accum = 0;
            self.mouse_axis_pending = 0;
        }

        fn appOnPointerAxisDiscrete(data: ?*anyopaque, pointer: ?*P.Pointer, axis: u32, discrete: i32) callconv(.c) void {
            _ = data;
            _ = pointer;
            _ = axis;
            _ = discrete;
        }

        fn appOnPointerAxisValue120(data: ?*anyopaque, pointer: ?*P.Pointer, axis: u32, value120: i32) callconv(.c) void {
            _ = pointer;
            const self: *Self = @ptrCast(@alignCast(data));
            self.markActivity();
            if (!cfg.mouse) return;
            if (self.close_confirm != null) return;
            if (axis != 0) return; // vertical only
            // First sighting promotes value120 to the single scroll
            // authority (wheel notches arrive as ±120; touchpads stream
            // proportionally; the legacy axis path stands down after this
            // so nothing ever steps twice).
            self.axis_has_v120 = true;
            // A legacy axis event earlier in this frame is superseded.
            self.mouse_axis_pending = 0;
            // Wheel notch over the tab strip cycles tabs (touchpad streams
            // below a full notch are ignored here).
            if (self.tabLayout()) |tl| {
                const px: i32 = self.ptrPxX(self.ptr_sx);
                const py: i32 = self.ptrPxY(self.ptr_sy);
                if (self.overTabStrip(tl, px, py)) {
                    if (value120 >= 120) self.cycleTab(1) else if (value120 <= -120) self.cycleTab(-1);
                    return;
                }
            }
            // Two independent accumulators: whole notches for app mouse
            // reports and zoom, scrollback rows for local scrolling. The
            // latter scales with scroll-step; the former must not, or one
            // wheel notch becomes several click events in a TUI.
            const notches = scrollbar_mod.consume120(&self.axis_notch_accum, value120, 1);
            const step: u32 = @max(1, self.wheel_step);
            const rows = scrollbar_mod.consume120(&self.axis_accum, value120, step);
            const mods = self.currentMods();
            if (cfg.indium and self.menu.open) {
                const bx: i32 = self.ptrPxX(self.ptr_sx);
                const by: i32 = self.ptrPxY(self.ptr_sy);
                const delta_px: i32 = @divTrunc(value120 * self.scalePx(36), 120);
                self.handleMenuAction(self.menu.onScroll(delta_px, bx, by, self.width, self.height));
                return;
            }
            if (cfg.indium and self.ctx.indium.layers.items.len > 0) {
                const bx: i32 = self.ptrPxX(self.ptr_sx);
                const by: i32 = self.ptrPxY(self.ptr_sy);
                if (self.indiumHitTest(bx, by)) |hit| {
                    if (rows != 0) {
                        var wbuf: [64]u8 = undefined;
                        self.queuePtyOut(indium_mod.formatEventWheel(&wbuf, hit.id, hit.lx, hit.ly, rows, self.indiumModMask()));
                    }
                    return;
                }
            }
            // Wayland value120 > 0 scrolls content down (legacy parity).
            const delta: i32 = -rows;
            const delta_notches: i32 = -notches;
            // Ctrl+Wheel zoom: one step per notch-equivalent (up zooms
            // in, legacy parity: value120 < 0 means up, delta > 0).
            if (cfg.font_zoom and mods.ctrl and !mods.alt) {
                if (delta_notches == 0) return;
                if (delta_notches > 0) {
                    self.zoomIn();
                } else {
                    self.zoomOut();
                }
                return;
            }
            if (self.ctx.mouse_mode != .off and !mods.shift and !mods.alt) {
                // Wheel to the app: 64 up, 65 down (press only), once per
                // whole notch regardless of the scrollback scroll-step.
                if (delta_notches == 0) return;
                const cc = self.ptrCell(self.ptr_sx, self.ptr_sy);
                const code: u8 = if (delta_notches < 0) 65 else 64;
                var k: usize = 0;
                const n: usize = @intCast(@min(@abs(delta_notches), 32));
                while (k < n) : (k += 1) self.reportMouse(code, true, false, cc.col, cc.row);
                return;
            }
            if (self.ctx.alt_active) return; // app owns the screen
            if (rows == 0) return; // sub-notch: still accumulating
            const before = self.ctx.grid.view_offset;
            self.ctx.grid.scrollView(delta);
            if (self.ctx.grid.sb_len > 0 and self.ctx.grid.view_offset == before and delta != 0) {
                self.flow.bumpOver(if (delta > 0) 1 else -1);
            }
            self.clearHover(); // content moved under the cursor
            if (cfg.scrollbar) {
                self.sbBump();
            }
            self.needs_render = true;
        }

        fn appOnPointerAxisRelativeDirection(data: ?*anyopaque, pointer: ?*P.Pointer, axis: u32, direction: u32) callconv(.c) void {
            _ = data;
            _ = pointer;
            _ = axis;
            _ = direction;
        }

        // -- protocol event handlers (nested: full access to Self) ---------

        fn bindOutput(self: *Self, reg: *WlRegistry, name: u32, version: u32) void {
            const v: u32 = @min(version, 2);
            const out: ?*P.Output = @ptrCast(c.wl_proxy_marshal_constructor(
                @ptrCast(reg),
                P.core.REGISTRY_BIND,
                P.core.output,
                name,
                P.core.output.*.name,
                v,
                @as(?*anyopaque, null),
            ));
            const op = out orelse return;
            if (!self.scale_state.addOutput(name, op, v)) {
                c.wl_proxy_destroy(@ptrCast(op));
                return;
            }
            _ = c.wl_proxy_add_listener(@ptrCast(op), @ptrCast(&self.ol), @ptrCast(self));
        }

        fn appOnGlobal(data: ?*anyopaque, reg: ?*WlRegistry, name: u32, iface: [*:0]const u8, version: u32) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(data));
            const iname = std.mem.span(iface);
            if (std.mem.eql(u8, iname, "wl_compositor")) {
                self.name_compositor = name;
                self.want_compositor_v = @min(version, 6);
            } else if (std.mem.eql(u8, iname, "wl_shm")) {
                self.name_shm = name;
                self.want_shm_v = version;
            } else if (std.mem.eql(u8, iname, "xdg_wm_base")) {
                self.name_wm_base = name;
                self.want_wm_base_v = @min(version, 7);
            } else if (std.mem.eql(u8, iname, "wl_seat")) {
                self.name_seat = name;
                self.want_seat_v = version;
            } else if (std.mem.eql(u8, iname, "wl_data_device_manager")) {
                self.name_ddm = name;
                self.want_ddm_v = @min(version, 3);
            } else if (std.mem.eql(u8, iname, "zwp_primary_selection_device_manager_v1")) {
                self.name_pdm = name;
                self.want_pdm_v = @min(version, 1);
            } else if (std.mem.eql(u8, iname, "wp_cursor_shape_manager_v1")) {
                self.name_cursor_shape = name;
            } else if (std.mem.eql(u8, iname, "zwp_text_input_manager_v3")) {
                self.name_ti_manager = name;
            } else if (std.mem.eql(u8, iname, "zxdg_decoration_manager_v1")) {
                self.name_decoration = name;
                self.want_decoration_v = @min(version, 1);
            } else if (std.mem.eql(u8, iname, "wl_subcompositor")) {
                self.name_subcompositor = name;
            } else if (std.mem.eql(u8, iname, "zwp_linux_dmabuf_v1")) {
                self.name_dmabuf = name;
                self.want_dmabuf_v = @min(version, 4);
            } else if (std.mem.eql(u8, iname, "wp_viewporter")) {
                self.name_viewporter = name;
            } else if (std.mem.eql(u8, iname, "wp_fractional_scale_manager_v1")) {
                self.name_fractional_scale = name;
            } else if (std.mem.eql(u8, iname, "wl_output")) {
                if (reg) |r| self.bindOutput(r, name, version);
            }
        }

        fn appOnGlobalRemove(data: ?*anyopaque, reg: ?*WlRegistry, name: u32) callconv(.c) void {
            _ = reg;
            const self: *Self = @ptrCast(@alignCast(data));
            if (self.scale_state.removeOutput(name)) |o| {
                if (o.proxy) |op| {
                    if (o.version >= 3) c.wl_proxy_marshal(@ptrCast(op), P.core.OUTPUT_RELEASE);
                    c.wl_proxy_destroy(@ptrCast(op));
                }
                self.syncScale();
            }
        }

        fn appOnSurfaceEnter(data: ?*anyopaque, surf: ?*P.Surface, output: ?*P.Output) callconv(.c) void {
            _ = surf;
            const self: *Self = @ptrCast(@alignCast(data));
            if (self.scale_state.setSurfacePresence(output, true)) {
                self.syncScale();
            }
        }

        fn appOnSurfaceLeave(data: ?*anyopaque, surf: ?*P.Surface, output: ?*P.Output) callconv(.c) void {
            _ = surf;
            const self: *Self = @ptrCast(@alignCast(data));
            if (self.scale_state.setSurfacePresence(output, false)) {
                self.syncScale();
            }
        }

        fn appOnSurfacePreferredBufferScale(data: ?*anyopaque, surf: ?*P.Surface, factor: i32) callconv(.c) void {
            _ = surf;
            const self: *Self = @ptrCast(@alignCast(data));
            if (factor > 0) {
                self.scale_state.preferred_buffer_scale = factor;
                self.syncScale();
            }
        }

        fn appOnSurfacePreferredBufferTransform(data: ?*anyopaque, surf: ?*P.Surface, transform: u32) callconv(.c) void {
            _ = data;
            _ = surf;
            _ = transform;
        }

        fn appOnOutputGeometry(
            data: ?*anyopaque,
            output: ?*P.Output,
            x: i32,
            y: i32,
            phys_w: i32,
            phys_h: i32,
            subpixel: i32,
            make: ?[*:0]const u8,
            model: ?[*:0]const u8,
            transform: i32,
        ) callconv(.c) void {
            _ = data;
            _ = output;
            _ = x;
            _ = y;
            _ = phys_w;
            _ = phys_h;
            _ = subpixel;
            _ = make;
            _ = model;
            _ = transform;
        }

        fn appOnOutputMode(data: ?*anyopaque, output: ?*P.Output, flags: u32, w: i32, h: i32, refresh: i32) callconv(.c) void {
            _ = data;
            _ = output;
            _ = flags;
            _ = w;
            _ = h;
            _ = refresh;
        }

        fn appOnOutputDone(data: ?*anyopaque, output: ?*P.Output) callconv(.c) void {
            _ = output;
            const self: *Self = @ptrCast(@alignCast(data));
            self.syncScale();
        }

        fn appOnOutputScale(data: ?*anyopaque, output: ?*P.Output, factor: i32) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(data));
            self.scale_state.setOutputScale(output, factor);
            self.syncScale();
        }

        fn appOnFractionalPreferredScale(data: ?*anyopaque, fs: ?*P.FractionalScale, scale: u32) callconv(.c) void {
            _ = fs;
            const self: *Self = @ptrCast(@alignCast(data));
            if (scale > 0) {
                self.scale_state.fractional_120 = scale;
                self.syncScale();
            }
        }

        fn appOnPing(data: ?*anyopaque, wm: ?*P.WmBase, serial: u32) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(data));
            c.wl_proxy_marshal(@ptrCast(wm), P.wm_base.PONG, serial);
            _ = c.wl_display_flush(self.display);
        }

        fn appOnXdgConfigure(data: ?*anyopaque, xs: ?*P.XdgSurface, serial: u32) callconv(.c) void {
            _ = xs;
            const self: *Self = @ptrCast(@alignCast(data));
            // Per xdg-shell spec, defer ack_configure and wl_surface.commit
            // until present() attaches a buffer matching the configured size.
            // Committing early with the stale buffer makes KWin anchor snapped
            // and maximized windows using the pre-resize dimensions.
            self.pending_configure_serial = serial;
            self.configured = true;
            self.needs_render = true;
        }

        fn appOnToplevelDecorationConfigure(data: ?*anyopaque, deco: ?*anyopaque, mode: u32) callconv(.c) void {
            _ = deco;
            const self: *Self = @ptrCast(@alignCast(data));
            if (self.deco_pref == .auto) {
                const want_csd = (mode == P.decoration.MODE_CLIENT_SIDE);
                if (self.csd_mode != want_csd) {
                    self.csd_mode = want_csd;
                    self.csd_sig = 0;
                    if (self.configured) {
                        self.recomputeGrid();
                    }
                }
            }
        }

        fn appOnToplevelConfigure(data: ?*anyopaque, tl: ?*P.XdgToplevel, w: i32, h: i32, states: ?*P.Array) callconv(.c) void {
            _ = tl;
            const self: *Self = @ptrCast(@alignCast(data));
            self.markActivity();
            var is_resizing = false;
            var is_maximized = false;
            var is_fullscreen = false;
            if (states) |st| {
                if (st.data) |ptr| {
                    const count = st.size / @sizeOf(u32);
                    const s_slice: [*]const u32 = @ptrCast(@alignCast(ptr));
                    for (s_slice[0..count]) |s| {
                        if (s == 1) { // XDG_TOPLEVEL_STATE_MAXIMIZED
                            is_maximized = true;
                        } else if (s == 2) { // XDG_TOPLEVEL_STATE_FULLSCREEN
                            is_fullscreen = true;
                        } else if (s == 3) { // XDG_TOPLEVEL_STATE_RESIZING
                            is_resizing = true;
                        }
                    }
                }
            }
            if (self.is_maximized != is_maximized or self.is_fullscreen != is_fullscreen) {
                self.is_maximized = is_maximized;
                self.is_fullscreen = is_fullscreen;
                self.needs_render = true;
            }
            const drag_ended = self.is_resizing and !is_resizing;
            self.is_resizing = is_resizing;

            if (w > 0 and h > 0 and (w != self.logical_w or h != self.logical_h)) {
                self.pending_resize = .{ .w = w, .h = h };
                self.needs_render = true;
            } else if (drag_ended) {
                if (self.resize_settle_ms > 0) {
                    self.settleResize();
                } else {
                    self.ctx.grid.markAllDirty();
                    self.needs_render = true;
                }
            }
        }

        fn appOnToplevelClose(data: ?*anyopaque, tl: ?*P.XdgToplevel) callconv(.c) void {
            _ = tl;
            const self: *Self = @ptrCast(@alignCast(data));
            self.requestCloseWindow();
        }

        fn appOnToplevelBounds(data: ?*anyopaque, tl: ?*P.XdgToplevel, w: i32, h: i32) callconv(.c) void {
            _ = tl;
            _ = data;
            _ = w;
            _ = h;
        }

        fn appOnWmCapabilities(data: ?*anyopaque, tl: ?*P.XdgToplevel, caps: ?*P.Array) callconv(.c) void {
            _ = tl;
            _ = data;
            _ = caps;
        }

        fn appOnFrameDone(data: ?*anyopaque, cb: ?*P.Callback, time: u32) callconv(.c) void {
            _ = time;
            const self: *Self = @ptrCast(@alignCast(data));
            if (cb) |f| c.wl_proxy_destroy(@ptrCast(f));
            if (self.frame_cb == cb) self.frame_cb = null;
            self.frame_pending = false;
        }

        fn appOnKeymap(data: ?*anyopaque, kb: ?*P.Keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
            _ = kb;
            const self: *Self = @ptrCast(@alignCast(data));
            defer _ = linux.close(fd);
            if (format != 1 or self.xkb_ctx == null) return; // TEXT_V1 only
            const len: usize = size;
            const rc = linux.mmap(null, len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
            if (linux.errno(rc) != .SUCCESS) return;
            defer _ = linux.munmap(@ptrCast(@as([*]u8, @ptrFromInt(rc))), len);
            const str: [*]const u8 = @ptrFromInt(rc);
            const map = xkb_keymap_new_from_string(self.xkb_ctx, str, XKB_KEYMAP_FORMAT_TEXT_V1, 0);
            if (map == null) return;
            const state = xkb_state_new(map);
            if (state == null) {
                xkb_keymap_unref(map);
                return;
            }
            if (self.xkb_state) |old| xkb_state_unref(old);
            if (self.xkb_map) |old| xkb_keymap_unref(old);
            self.xkb_map = map;
            self.xkb_state = state;
            if (self.xkb_compose) |st| xkb_compose_state_reset(st);
            self.pending_dead_len = 0;
        }

        fn appOnKbEnter(data: ?*anyopaque, kb: ?*P.Keyboard, serial: u32, surface: ?*anyopaque, keys: ?*P.Array) callconv(.c) void {
            _ = kb;
            _ = serial;
            _ = surface;
            _ = keys;
            const self: *Self = @ptrCast(@alignCast(data));
            self.repeatDisarm();
            self.ctx.setFocus(true);
            publishCwd(self.curCwd());
            self.needs_render = true;
        }

        fn appOnKbLeave(data: ?*anyopaque, kb: ?*P.Keyboard, serial: u32, surface: ?*anyopaque) callconv(.c) void {
            _ = kb;
            _ = serial;
            _ = surface;
            const self: *Self = @ptrCast(@alignCast(data));
            self.leaveKeyboard();
        }

        fn leaveKeyboard(self: *Self) void {
            self.repeatDisarm();
            self.ctx.setFocus(false);
            publishCwd(self.curCwd());
            self.flushPendingDead();
            if (self.xkb_compose) |st| xkb_compose_state_reset(st);
            // Safety: some compositors skip ti-leave on focus loss.
            if (cfg.ime) self.imeDisable();
            self.needs_render = true;
        }

        fn appOnTiEnter(data: ?*anyopaque, ti_obj: ?*anyopaque, surface: ?*P.Surface) callconv(.c) void {
            if (!cfg.ime) return;
            const self: *Self = @ptrCast(@alignCast(data));
            if (ti_obj != self.ti) return;
            if (surface == null) return; // seen on Hyprland (foot parity)
            self.ime.focused = true;
            self.imeEnable();
            self.needs_render = true;
        }

        fn appOnTiLeave(data: ?*anyopaque, ti_obj: ?*anyopaque) callconv(.c) void {
            if (!cfg.ime) return;
            const self: *Self = @ptrCast(@alignCast(data));
            if (ti_obj != self.ti) return;
            self.imeDisable();
        }

        fn appOnTiPreedit(data: ?*anyopaque, ti_obj: ?*anyopaque, text: ?[*:0]const u8, begin: i32, end: i32) callconv(.c) void {
            if (!cfg.ime) return;
            const self: *Self = @ptrCast(@alignCast(data));
            if (ti_obj != self.ti) return;
            if (text) |t| self.ime.stagePreedit(std.mem.span(t), begin, end);
        }

        fn appOnTiCommit(data: ?*anyopaque, ti_obj: ?*anyopaque, text: ?[*:0]const u8) callconv(.c) void {
            if (!cfg.ime) return;
            const self: *Self = @ptrCast(@alignCast(data));
            if (ti_obj != self.ti) return;
            if (text) |t| self.ime.stageCommit(std.mem.span(t));
        }

        fn appOnTiDelete(data: ?*anyopaque, ti_obj: ?*anyopaque, before: u32, after: u32) callconv(.c) void {
            if (!cfg.ime) return;
            const self: *Self = @ptrCast(@alignCast(data));
            if (ti_obj != self.ti) return;
            self.ime.pend_del_before = before;
            self.ime.pend_del_after = after;
        }

        fn appOnTiDone(data: ?*anyopaque, ti_obj: ?*anyopaque, serial: u32) callconv(.c) void {
            if (!cfg.ime) return;
            const self: *Self = @ptrCast(@alignCast(data));
            if (ti_obj != self.ti) return;
            const act = self.ime.finish(serial);
            // Commit bytes go verbatim to the shell (it echoes); deletes
            // become keys (backspace before, Delete after) since shell
            // state is the only buffer that matters.
            if (act.commit.len > 0) self.sendToPty(act.commit);
            var k: usize = 0;
            while (k < act.del_before_chars) : (k += 1) self.sendToPty("\x7f");
            k = 0;
            while (k < act.del_after_chars) : (k += 1) self.sendToPty("\x1b[3~");
            if (act.commit.len > 0 or act.del_before_chars > 0 or act.del_after_chars > 0 or act.preedit_changed) {
                self.ctx.grid.markRowsDirty(self.ctx.cursor_row, self.ctx.cursor_row);
                self.needs_render = true;
            }
            // Refresh surrounding context for the IME's next batch, but
            // only when it changed: an unconditional resend loops forever
            // against fcitx5, which acks every commit with a done (#44).
            self.imeSyncState();
        }

        fn appOnKey(data: ?*anyopaque, kb: ?*P.Keyboard, serial: u32, time: u32, key: u32, key_state: u32) callconv(.c) void {
            _ = time;
            const self: *Self = @ptrCast(@alignCast(data));
            self.markActivity();
            self.last_serial = serial;
            if (self.xkb_state == null) return;
            const keycode = key + 8; // evdev offset
            if (key_state == 0) {
                // Release: stop repeating this key.
                if (self.repeat_armed and keycode == self.repeat_keycode) self.repeatDisarm();
                return;
            }
            // Compositor repeats ignored: our timerfd is the single source.
            if (key_state != 1) return;
            const sym = xkb_state_key_get_one_sym(self.xkb_state, keycode);

            // Dismiss active text selection on any typing key except Ctrl+Shift+C (copy).
            const c_held = xkb_state_mod_name_is_active(self.xkb_state, "Control", XKB_STATE_MODS_EFFECTIVE) > 0;
            const s_held = xkb_state_mod_name_is_active(self.xkb_state, "Shift", XKB_STATE_MODS_EFFECTIVE) > 0;
            const is_copy_chord = (c_held and s_held) and (sym == 'C' or sym == 'c');
            if (cfg.selection and self.sel.active and sym < 0xFFE0 and !is_copy_chord) {
                self.sel.clear();
                self.needs_render = true;
            }

            self.handleSym(sym, keycode);
            // Paste can dispatch seat changes while waiting for clipboard data.
            if (self.keyboard != kb or self.xkb_state == null) return;
            // Arm repeat for keys configured to repeat in keymap.
            // Clipboard chords never repeat (would re-fire copy/paste).
            const is_clip_chord = (c_held and s_held) and (sym == 'C' or sym == 'c' or sym == 'V' or sym == 'v');
            // Tab action chords never repeat (would spawn/close tabs or
            // cycle repeatedly while held).
            const a_held = xkb_state_mod_name_is_active(self.xkb_state, "Mod1", XKB_STATE_MODS_EFFECTIVE) > 0;
            const is_tab_chord = cfg.tabs and ((c_held and s_held and (sym == 'T' or sym == 't' or sym == 'W' or sym == 'w' or sym == 'N' or sym == 'n')) or
                (c_held and (sym == K.Tab or sym == K.ISO_Left_Tab or sym == K.Page_Up or sym == K.Page_Down or sym == K.KP_Page_Up or sym == K.KP_Page_Down)) or
                (a_held and sym >= '1' and sym <= '9'));
            const repeats = xkb_keymap_key_repeats(self.xkb_map, keycode) == 1;
            if (repeats and !is_clip_chord and !is_tab_chord and self.repeat_delay > 0 and self.repeat_rate > 0 and self.repeat_fd >= 0) {
                self.repeat_sym = sym;
                self.repeat_keycode = keycode;
                self.repeat_armed = true;
                const interval_ms: i64 = @divTrunc(@as(i64, 1000), self.repeat_rate);
                self.repeatSet(self.repeat_delay, interval_ms);
            } else {
                self.repeatDisarm();
            }
        }

        fn appOnModifiers(data: ?*anyopaque, kb: ?*P.Keyboard, serial: u32, dep: u32, lat: u32, lock: u32, group: u32) callconv(.c) void {
            _ = kb;
            _ = serial;
            const self: *Self = @ptrCast(@alignCast(data));
            if (self.xkb_state == null) return;
            // group is depressed layout; latched/locked layouts track depressed here.
            const had_ctrl = self.ctrlHeld();
            const had_alt = self.currentMods().alt;
            _ = xkb_state_update_mask(self.xkb_state, dep, lat, lock, group, group, group);
            const now_alt = self.currentMods().alt;
            if (cfg.selection and !had_alt and now_alt) {
                if (self.sel.active) {
                    self.sel.makeColumn();
                    self.needs_render = true;
                } else if (self.mouse_buttons & 1 != 0) {
                    const cc = self.ptrCell(self.ptr_sx, self.ptr_sy);
                    const sb = self.ctx.grid.sb_len;
                    const erow = selection_mod.dragRowAt(cc.row, @min(self.ctx.grid.view_offset, sb), self.flow.viewEff(sb), self.ctx.grid.rows);
                    self.sel.beginColumn(cc.col, @intCast(selection_mod.Selection.toAbs(&self.ctx.grid, erow)));
                    self.sel_drag = true;
                    self.sel.beginExtend(self.flow.shown_off);
                    self.needs_render = true;
                }
            }
            // Modifier flip (Ctrl for links, Shift for mouse bypass): link underline
            // visibility and cursor shape may change even with the pointer parked.
            if (cfg.hyperlinks) {
                // Ctrl toggled while parked on a link: the underline row must
                // repaint (a cursor-only frame would leave it stuck either
                // painted or missing until the next pointer motion).
                if (self.hover_active and had_ctrl != self.ctrlHeld()) {
                    self.ctx.grid.markRowsDirty(self.hover_row, self.hover_row);
                }
                self.needs_render = true;
            }
            self.refreshCursor();
        }

        fn appOnRepeatInfo(data: ?*anyopaque, kb: ?*P.Keyboard, rate: i32, delay: i32) callconv(.c) void {
            _ = kb;
            const self: *Self = @ptrCast(@alignCast(data));
            self.repeat_rate = rate;
            self.repeat_delay = delay;
        }
    };
}

// -- listener layouts (extern, C ABI). Handlers live inside App(cfg).
// data always carries *App; see nested fns above.

const AppRegistryListener = extern struct {
    global: ?*const fn (?*anyopaque, ?*WlRegistry, u32, [*:0]const u8, u32) callconv(.c) void,
    global_remove: ?*const fn (?*anyopaque, ?*WlRegistry, u32) callconv(.c) void,
};

const WmBaseListener = extern struct {
    ping: ?*const fn (?*anyopaque, ?*P.WmBase, u32) callconv(.c) void,
};

const XdgSurfaceListener = extern struct {
    configure: ?*const fn (?*anyopaque, ?*P.XdgSurface, u32) callconv(.c) void,
};

const ToplevelListener = extern struct {
    configure: ?*const fn (?*anyopaque, ?*P.XdgToplevel, i32, i32, ?*P.Array) callconv(.c) void,
    close: ?*const fn (?*anyopaque, ?*P.XdgToplevel) callconv(.c) void,
    // v2+ events; must exist so libwayland never indexes past the array.
    configure_bounds: ?*const fn (?*anyopaque, ?*P.XdgToplevel, i32, i32) callconv(.c) void,
    wm_capabilities: ?*const fn (?*anyopaque, ?*P.XdgToplevel, ?*P.Array) callconv(.c) void,
};

const FrameListener = extern struct {
    done: ?*const fn (?*anyopaque, ?*P.Callback, u32) callconv(.c) void,
};

const KeyboardListener = extern struct {
    keymap: ?*const fn (?*anyopaque, ?*P.Keyboard, u32, i32, u32) callconv(.c) void,
    enter: ?*const fn (?*anyopaque, ?*P.Keyboard, u32, ?*anyopaque, ?*P.Array) callconv(.c) void,
    leave: ?*const fn (?*anyopaque, ?*P.Keyboard, u32, ?*anyopaque) callconv(.c) void,
    key: ?*const fn (?*anyopaque, ?*P.Keyboard, u32, u32, u32, u32) callconv(.c) void,
    modifiers: ?*const fn (?*anyopaque, ?*P.Keyboard, u32, u32, u32, u32, u32) callconv(.c) void,
    repeat_info: ?*const fn (?*anyopaque, ?*P.Keyboard, i32, i32) callconv(.c) void,
};

const SeatListener = extern struct {
    capabilities: ?*const fn (?*anyopaque, ?*P.Seat, u32) callconv(.c) void,
    name: ?*const fn (?*anyopaque, ?*P.Seat, [*:0]const u8) callconv(.c) void,
};

/// Full wl_pointer event set (v1 enter/leave/motion/button/axis through v8
/// axis_relative_direction). Slots must exist for the bound version so
/// libwayland never indexes past the array; unused ones stay no-ops.
const PointerListener = extern struct {
    enter: ?*const fn (?*anyopaque, ?*P.Pointer, u32, ?*P.Surface, i32, i32) callconv(.c) void,
    leave: ?*const fn (?*anyopaque, ?*P.Pointer, u32, ?*P.Surface) callconv(.c) void,
    motion: ?*const fn (?*anyopaque, ?*P.Pointer, u32, i32, i32) callconv(.c) void,
    button: ?*const fn (?*anyopaque, ?*P.Pointer, u32, u32, u32, u32) callconv(.c) void,
    axis: ?*const fn (?*anyopaque, ?*P.Pointer, u32, u32, i32) callconv(.c) void,
    frame: ?*const fn (?*anyopaque, ?*P.Pointer) callconv(.c) void,
    axis_source: ?*const fn (?*anyopaque, ?*P.Pointer, u32) callconv(.c) void,
    axis_stop: ?*const fn (?*anyopaque, ?*P.Pointer, u32, u32) callconv(.c) void,
    axis_discrete: ?*const fn (?*anyopaque, ?*P.Pointer, u32, i32) callconv(.c) void,
    axis_value120: ?*const fn (?*anyopaque, ?*P.Pointer, u32, i32) callconv(.c) void,
    axis_relative_direction: ?*const fn (?*anyopaque, ?*P.Pointer, u32, u32) callconv(.c) void,
};

const DataDeviceListener = extern struct {
    data_offer: ?*const fn (?*anyopaque, ?*P.DataDevice, ?*P.DataOffer) callconv(.c) void,
    enter: ?*const fn (?*anyopaque, ?*P.DataDevice, u32, ?*P.Surface, i32, i32, ?*P.DataOffer) callconv(.c) void,
    leave: ?*const fn (?*anyopaque, ?*P.DataDevice) callconv(.c) void,
    motion: ?*const fn (?*anyopaque, ?*P.DataDevice, u32, i32, i32) callconv(.c) void,
    drop: ?*const fn (?*anyopaque, ?*P.DataDevice) callconv(.c) void,
    selection: ?*const fn (?*anyopaque, ?*P.DataDevice, ?*P.DataOffer) callconv(.c) void,
};

const DataOfferListener = extern struct {
    offer: ?*const fn (?*anyopaque, ?*P.DataOffer, [*:0]const u8) callconv(.c) void,
    source_actions: ?*const fn (?*anyopaque, ?*P.DataOffer, u32) callconv(.c) void,
    action: ?*const fn (?*anyopaque, ?*P.DataOffer, u32) callconv(.c) void,
};

const DataSourceListener = extern struct {
    target: ?*const fn (?*anyopaque, ?*P.DataSource, ?[*:0]const u8) callconv(.c) void,
    send: ?*const fn (?*anyopaque, ?*P.DataSource, [*:0]const u8, i32) callconv(.c) void,
    cancelled: ?*const fn (?*anyopaque, ?*P.DataSource) callconv(.c) void,
};

const PrimaryDeviceListener = extern struct {
    data_offer: ?*const fn (?*anyopaque, ?*P.PrimarySelectionDevice, ?*P.PrimarySelectionOffer) callconv(.c) void,
    selection: ?*const fn (?*anyopaque, ?*P.PrimarySelectionDevice, ?*P.PrimarySelectionOffer) callconv(.c) void,
};

const PrimaryOfferListener = extern struct {
    offer: ?*const fn (?*anyopaque, ?*P.PrimarySelectionOffer, [*:0]const u8) callconv(.c) void,
};

const PrimarySourceListener = extern struct {
    send: ?*const fn (?*anyopaque, ?*P.PrimarySelectionSource, [*:0]const u8, i32) callconv(.c) void,
    cancelled: ?*const fn (?*anyopaque, ?*P.PrimarySelectionSource) callconv(.c) void,
};

/// zwp_text_input_v3 event set. Slots match wl_proto.text_input order
/// (enter..done); libwayland indexes by opcode.
const TextInputListener = extern struct {
    enter: ?*const fn (?*anyopaque, ?*anyopaque, ?*P.Surface) callconv(.c) void,
    leave: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) void,
    preedit_string: ?*const fn (?*anyopaque, ?*anyopaque, ?[*:0]const u8, i32, i32) callconv(.c) void,
    commit_string: ?*const fn (?*anyopaque, ?*anyopaque, ?[*:0]const u8) callconv(.c) void,
    delete_surrounding_text: ?*const fn (?*anyopaque, ?*anyopaque, u32, u32) callconv(.c) void,
    done: ?*const fn (?*anyopaque, ?*anyopaque, u32) callconv(.c) void,
};

const ToplevelDecorationListener = extern struct {
    configure: ?*const fn (?*anyopaque, ?*anyopaque, u32) callconv(.c) void,
};

const SurfaceListener = extern struct {
    enter: ?*const fn (?*anyopaque, ?*P.Surface, ?*P.Output) callconv(.c) void,
    leave: ?*const fn (?*anyopaque, ?*P.Surface, ?*P.Output) callconv(.c) void,
    preferred_buffer_scale: ?*const fn (?*anyopaque, ?*P.Surface, i32) callconv(.c) void,
    preferred_buffer_transform: ?*const fn (?*anyopaque, ?*P.Surface, u32) callconv(.c) void,
};

const OutputListener = extern struct {
    geometry: ?*const fn (?*anyopaque, ?*P.Output, i32, i32, i32, i32, i32, ?[*:0]const u8, ?[*:0]const u8, i32) callconv(.c) void,
    mode: ?*const fn (?*anyopaque, ?*P.Output, u32, i32, i32, i32) callconv(.c) void,
    done: ?*const fn (?*anyopaque, ?*P.Output) callconv(.c) void,
    scale: ?*const fn (?*anyopaque, ?*P.Output, i32) callconv(.c) void,
};

const FractionalScaleListener = extern struct {
    preferred_scale: ?*const fn (?*anyopaque, ?*P.FractionalScale, u32) callconv(.c) void,
};
test "shm buffer resize" {
    var b = ShmBuffer{};
    try b.resize(std.testing.allocator, 16, 16);
    defer b.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 256), b.pixels.len);
}

test "opening the alternate screen does not resize the app while it starts" {
    const gpa = std.testing.allocator;
    const s = try surface_mod.Surface(config_mod.full).init(gpa);
    defer s.deinit(gpa);
    var app = App(config_mod.full){
        .gpa = gpa,
        .io = std.testing.io,
        .ctx = &s.ctx,
        .ft_face = undefined,
        .atlas = undefined,
        .glyphs = .init(gpa),
        .width = 1000,
        .height = 700,
        .cell_w = 10,
        .cell_h = 20,
        .ascent = 15,
    };
    _ = try app.tabs.add(gpa, s);
    defer app.tabs.deinit(gpa);

    app.resizeTab(s, 1000);
    const cols = s.ctx.grid.cols;
    const rows = s.ctx.grid.rows;

    // No recent window resize: only the startup hold protects the app.
    s.ctx.parse("\x1b[?1049h");
    app.holdPaddingForStartup(s, 5000);
    app.resizeTab(s, 5000);
    try std.testing.expectEqual(cols, s.ctx.grid.cols);
    try std.testing.expectEqual(rows, s.ctx.grid.rows);

    const deadline = s.altPaddingDeadline();
    try std.testing.expect(deadline > 5000);
    app.resizeTab(s, deadline);
    try std.testing.expectEqual(@as(u16, 100), s.ctx.grid.cols);
    try std.testing.expectEqual(@as(u16, 35), s.ctx.grid.rows);

    // Same padding on both screens: nothing to hold.
    app.alt_pad_x = app.pad_x;
    app.alt_pad_y = app.pad_y;
    app.holdPaddingForStartup(s, 9000);
    try std.testing.expectEqual(@as(i64, 0), s.altPaddingDeadline());
}

test "a temporary alternate screen after SIGWINCH keeps the primary grid size" {
    const gpa = std.testing.allocator;
    const s = try surface_mod.Surface(config_mod.full).init(gpa);
    defer s.deinit(gpa);
    const fd = linux.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return error.SkipZigTest;
    s.pty_fd = @intCast(fd);
    var app = App(config_mod.full){
        .gpa = gpa,
        .io = std.testing.io,
        .ctx = &s.ctx,
        .ft_face = undefined,
        .atlas = undefined,
        .glyphs = .init(gpa),
        .width = 1000,
        .height = 700,
        .cell_w = 10,
        .cell_h = 20,
        .ascent = 15,
    };
    defer app.glyphs.deinit();
    _ = try app.tabs.add(gpa, s);
    defer app.tabs.deinit(gpa);

    app.resizeTab(s, 1000);
    var primary: pty_mod.Winsize = undefined;
    try std.testing.expectEqual(0, linux.ioctl(s.pty_fd, linux.T.IOCGWINSZ, @intFromPtr(&primary)));
    s.ctx.parse("\x1b[?1049h");
    app.resizeTab(s, 1010);
    var current: pty_mod.Winsize = undefined;
    try std.testing.expectEqual(0, linux.ioctl(s.pty_fd, linux.T.IOCGWINSZ, @intFromPtr(&current)));
    try std.testing.expectEqual(primary, current);
    try std.testing.expectEqual(app.pad_x, app.currentPadX());
    try std.testing.expectEqual(app.pad_y, app.currentPadY());
    try std.testing.expect(s.altPaddingDeadline() > 1110);
    s.ctx.parse("\x1b[?1049l");
    app.resizeTab(s, 1110);
    try std.testing.expectEqual(@as(i64, 0), s.altPaddingDeadline());
    try std.testing.expectEqual(primary.ws_col, s.ctx.grid.cols);
    try std.testing.expectEqual(primary.ws_row, s.ctx.grid.rows);

    // A lasting switch still gets edge-to-edge padding once the timer fires.
    s.ctx.parse("\x1b[?1049h");
    app.resizeTab(s, 1120);
    app.resizeTab(s, s.altPaddingDeadline());
    try std.testing.expectEqual(0, linux.ioctl(s.pty_fd, linux.T.IOCGWINSZ, @intFromPtr(&current)));
    try std.testing.expectEqual(@as(u16, 100), current.ws_col);
    try std.testing.expectEqual(@as(u16, 35), current.ws_row);
    try std.testing.expectEqual(app.alt_pad_x, app.currentPadX());
    try std.testing.expectEqual(@as(i64, 0), s.altPaddingDeadline());
}

test "dnd uri-list formatting" {
    const A = App(config_mod.full);
    const gpa = std.testing.allocator;

    // Single simple file
    {
        const formatted = try A.formatUriList(gpa, "file:///home/user/test.txt\r\n");
        defer gpa.free(formatted);
        try std.testing.expectEqualStrings("/home/user/test.txt", formatted);
    }

    // Encoded spaces requiring shell quotes
    {
        const formatted = try A.formatUriList(gpa, "file:///home/user/My%20Documents/test%20file.pdf\n");
        defer gpa.free(formatted);
        try std.testing.expectEqualStrings("'/home/user/My Documents/test file.pdf'", formatted);
    }

    // Multiple files with comments
    {
        const raw =
            \\# Comment line
            \\file:///home/user/first.txt
            \\
            \\file:///home/user/second.txt
        ;
        const formatted = try A.formatUriList(gpa, raw);
        defer gpa.free(formatted);
        try std.testing.expectEqualStrings("/home/user/first.txt /home/user/second.txt", formatted);
    }

    // Path with quotes and spaces
    {
        const formatted = try A.formatUriList(gpa, "file:///home/user/it's%20cool.txt");
        defer gpa.free(formatted);
        try std.testing.expectEqualStrings("'/home/user/it'\\''s cool.txt'", formatted);
    }
}

test "reloadConfig preserves live OSC colors unless config color changed" {
    const A = App(config_mod.full);
    const C = context_mod.Context(config_mod.full);
    var ctx = try C.init(std.testing.allocator);
    defer ctx.deinit();
    // App-set colors (OSC 4/10/11/12).
    ctx.parse("\x1b]10;#ede0e0\x07\x1b]11;#201012\x07\x1b]12;#ff8899\x07");
    ctx.parse("\x1b]4;2;#123456;3;#123456;100;#123456\x07");

    const old = config_loader.RuntimeConfig{ .bg = 0x0B0F11, .fg = 0xDCDCCC, .cursor_color = 0xDCDCCC, .font_subpixel = true };
    const unchanged = config_loader.RuntimeConfig{ .bg = 0x0B0F11, .fg = 0xDCDCCC, .cursor_color = 0xDCDCCC, .font_subpixel = false };
    A.applyReloadColors(&ctx, &old, &unchanged);
    try std.testing.expectEqual(@as(u32, 0x201012), ctx.bg);
    try std.testing.expectEqual(@as(u32, 0xEDE0E0), ctx.fg);
    try std.testing.expectEqual(@as(u32, 0xFF8899), ctx.cursor_color);
    try std.testing.expectEqual(@as(u32, 0x123456), ctx.palette[3]);

    var edited = unchanged;
    edited.bg = 0x1A1B26;
    edited.palette[3] = 0xF9E2AF;
    edited.palette[100] = 0x0A0B0C;
    A.applyReloadColors(&ctx, &unchanged, &edited);
    try std.testing.expectEqual(@as(u32, 0x1A1B26), ctx.bg);
    try std.testing.expectEqual(@as(u32, 0xEDE0E0), ctx.fg);
    try std.testing.expectEqual(@as(u32, 0xF9E2AF), ctx.palette[3]);
    try std.testing.expectEqual(@as(u32, 0x0A0B0C), ctx.palette[100]);
    try std.testing.expectEqual(@as(u32, 0x123456), ctx.palette[2]);
    // Config edits also become what OSC 104 / 111 reset to.
    ctx.parse("\x1b]104\x07\x1b]111\x07");
    try std.testing.expectEqual(@as(u32, 0xF9E2AF), ctx.palette[3]);
    try std.testing.expectEqual(C.Theme.default.palette[2], ctx.palette[2]);
    try std.testing.expectEqual(@as(u32, 0x1A1B26), ctx.bg);

    // Removing a key falls back to the built-in default.
    A.applyReloadColors(&ctx, &edited, &unchanged);
    try std.testing.expectEqual(C.Theme.default.palette[3], ctx.palette[3]);
    try std.testing.expectEqual(C.Theme.default.palette[100], ctx.palette[100]);
}

test "synchronized output bounds the wait for a frame" {
    const gpa = std.testing.allocator;
    const s = try surface_mod.Surface(config_mod.full).init(gpa);
    defer s.deinit(gpa);
    var app = App(config_mod.full){
        .gpa = gpa,
        .io = std.testing.io,
        .ctx = &s.ctx,
        .ft_face = undefined,
        .atlas = undefined,
        .glyphs = .init(gpa),
        .cell_w = 10,
        .cell_h = 20,
        .ascent = 15,
        .configured = true,
        .needs_render = true,
    };
    defer app.glyphs.deinit();
    s.ctx.parsePty("\x1b[?2026h");
    const wait = app.renderWaitMs().?;
    try std.testing.expect(wait > 0 and wait <= 250);
    s.ctx.parsePty("\x1b[?2026l");
    try std.testing.expectEqual(@as(?i32, 0), app.renderWaitMs());
    app.sync_frame_deadline_ms = context_mod.nowMs() - 1;
    s.ctx.parsePty("\x1b[?2026h");
    try std.testing.expect(s.ctx.syncOutputWaitMs() > 0);
    try std.testing.expectEqual(@as(?i32, 0), app.renderWaitMs());
    app.sync_frame_deadline_ms = 0;
    app.pending_resize = .{ .w = 800, .h = 600 };
    try std.testing.expectEqual(@as(?i32, 0), app.renderWaitMs());
    app.pending_resize = null;
    app.frame_pending = true;
    try std.testing.expectEqual(@as(?i32, null), app.renderWaitMs());
    app.pending_configure_serial = 42;
    try std.testing.expectEqual(@as(?i32, 0), app.renderWaitMs());
    app.is_resizing = true;
    try std.testing.expectEqual(@as(?i32, null), app.renderWaitMs());

    // Forced present (configure, resize, or open menu) must not clear an
    // active mode 2026 block; only an expired deadline clears it.
    app.frame_pending = false;
    app.is_resizing = false;
    app.pending_configure_serial = null;
    app.menu.open = true;
    try std.testing.expectEqual(@as(?i32, 0), app.renderWaitMs());
    app.finishSyncOnPresent();
    try std.testing.expect(s.ctx.syncOutputWaitMs() > 0);
    app.menu.open = false;
    try std.testing.expect(app.renderWaitMs().? > 0);

    // Once the mode 2026 timeout actually expires, present clears it.
    s.ctx.sync_output_deadline_ms = context_mod.nowMs() - 1;
    app.sync_frame_deadline_ms = s.ctx.sync_output_deadline_ms;
    try std.testing.expectEqual(@as(?i32, 0), app.renderWaitMs());
    app.finishSyncOnPresent();
    try std.testing.expectEqual(@as(i64, 0), s.ctx.sync_output_deadline_ms);
}

test "delayed render coalesces burst within upper bound" {
    var dr = DelayedRender{};
    try std.testing.expect(!dr.delayed);

    const t0: i64 = 1_000_000_000;
    try std.testing.expectEqual(@as(?i64, DelayedRender.lower_ns), dr.onPtyData(t0));
    try std.testing.expect(dr.delayed);

    // Burst chunks keep pushing the lower quiet window within the upper cap.
    try std.testing.expectEqual(@as(?i64, DelayedRender.lower_ns), dr.onPtyData(t0 + 200_000));
    try std.testing.expect(dr.delayed);

    // Near the upper deadline, the wait clamps to the remaining budget.
    try std.testing.expectEqual(@as(?i64, 100_000), dr.onPtyData(t0 + DelayedRender.upper_ns - 100_000));
    try std.testing.expect(dr.delayed);

    // Reaching or passing the upper deadline flushes immediately.
    try std.testing.expectEqual(@as(?i64, null), dr.onPtyData(t0 + DelayedRender.upper_ns));
    try std.testing.expect(!dr.delayed);

    // Quiet timer expiration also clears delay and starts a fresh window next burst.
    try std.testing.expectEqual(@as(?i64, DelayedRender.lower_ns), dr.onPtyData(t0 + 20_000_000));
    dr.onTimer();
    try std.testing.expect(!dr.delayed);
}

test "output scale precedence and logical/physical conversion" {
    var st = ScaleState{};
    try std.testing.expectEqual(@as(u32, 120), st.effectiveScale120());

    // Output fallback before map uses the first known output's scale.
    const out1: *P.Output = @ptrFromInt(0x1000);
    const out2: *P.Output = @ptrFromInt(0x2000);
    try std.testing.expect(st.addOutput(1, out1, 2));
    try std.testing.expect(st.addOutput(2, out2, 2));
    st.setOutputScale(out1, 2);
    st.setOutputScale(out2, 1);
    try std.testing.expectEqual(@as(u32, 240), st.effectiveScale120());

    // Entering a 1x output overrides, entering a 2x output switches to 2x,
    // leaving 2x reverts to the remaining 1x output.
    try std.testing.expect(st.setSurfacePresence(out2, true));
    try std.testing.expectEqual(@as(u32, 120), st.effectiveScale120());
    try std.testing.expect(st.setSurfacePresence(out1, true));
    try std.testing.expectEqual(@as(u32, 240), st.effectiveScale120());
    try std.testing.expect(st.setSurfacePresence(out1, false));
    try std.testing.expectEqual(@as(u32, 120), st.effectiveScale120());

    // wl_surface.preferred_buffer_scale takes precedence over wl_output.
    st.preferred_buffer_scale = 2;
    try std.testing.expectEqual(@as(u32, 240), st.effectiveScale120());

    // wp_fractional_scale_v1 takes precedence over preferred_buffer_scale.
    st.has_fractional_proto = true;
    st.fractional_120 = 180; // 1.5x
    try std.testing.expectEqual(@as(u32, 180), st.effectiveScale120());

    // Logical <-> physical pixel helpers.
    try std.testing.expectEqual(@as(i32, 3840), scalePxVal(1920, 240));
    try std.testing.expectEqual(@as(i32, 2160), scalePxVal(1080, 240));
    try std.testing.expectEqual(@as(i32, 1500), scalePxVal(1000, 180));
    try std.testing.expectEqual(@as(i32, 1920), unscalePxCeilVal(3840, 240));
    try std.testing.expectEqual(@as(i32, 100), fixedToPxVal(50 * 256, 240));
}

test "focused block cursor renders cell glyph in cursor_text_color" {
    const gpa = std.testing.allocator;
    const s = try surface_mod.Surface(config_mod.full).init(gpa);
    defer s.deinit(gpa);
    const face = ft_mod.Face.init(gpa, std.testing.io, 18, "", "", "") catch return error.SkipZigTest;
    const atlas = try atlas_mod.Atlas.init(gpa, 256);

    const cw: i32 = @max(1, face.cell_w);
    const ch: i32 = @max(1, face.cell_h);
    const W: usize = @intCast(cw * 10);
    const H: usize = @intCast(ch * 3);
    const pixels = try gpa.alloc(u32, W * H);
    defer gpa.free(pixels);
    @memset(pixels, 0);

    s.ctx.resize(10, 3);
    s.ctx.focused = true;
    s.ctx.setBaseBg(0x0B0F11);
    s.ctx.setBaseFg(0xDCDCCC);
    s.ctx.setBaseCursor(0xDCDCCC);
    s.ctx.setBaseCursorText(0x112233);
    s.ctx.parse("eee\x1b[D"); // cursor on 3rd 'e' at col 2, row 0

    var app = App(config_mod.full){
        .gpa = gpa,
        .io = std.testing.io,
        .ctx = &s.ctx,
        .ft_face = face,
        .atlas = atlas,
        .glyphs = .init(gpa),
        .pool_pixels = pixels,
        .width = @intCast(W),
        .height = @intCast(H),
        .pad_x = 0,
        .pad_y = 0,
        .cell_w = cw,
        .cell_h = ch,
        .ascent = face.ascent,
        .cursor_style = .block,
        .cursor_blink = false,
        .glide = false,
        .bg_opacity = 0xFF,
    };
    defer app.ft_face.deinit();
    defer app.atlas.deinit(gpa);
    defer app.glyphs.deinit();
    _ = try app.tabs.add(gpa, s);
    defer app.tabs.deinit(gpa);

    app.flow.step(0, s.ctx.cursor_col, s.ctx.cursor_row, 0, true, true, cw, ch, false, 0, 0, 0, false, 0);
    _ = app.renderCells();

    // Inspect pixels inside cursor cell (col 2, row 0).
    const x0: usize = @intCast(2 * cw);
    const x1: usize = @intCast(3 * cw);
    const y1: usize = @intCast(ch);
    var fill_px: usize = 0;
    var text_px: usize = 0;
    for (0..y1) |yy| {
        for (x0..x1) |xx| {
            const p = pixels[yy * W + xx] & 0xFFFFFF;
            if (p == 0xDCDCCC) {
                fill_px += 1;
            } else {
                const r = (p >> 16) & 0xFF;
                const g = (p >> 8) & 0xFF;
                const b = p & 0xFF;
                // Glyph pixels blended toward cursor_text_color (0x112233) are much darker than 0xDCDCCC.
                if (r < 0x80 and g < 0x80 and b < 0x90) text_px += 1;
            }
        }
    }
    try std.testing.expect(fill_px > 0);
    try std.testing.expect(text_px > 0);
}

test "xdg_surface configure defers ack serial and coalesces until present" {
    const gpa = std.testing.allocator;
    const s = try surface_mod.Surface(config_mod.full).init(gpa);
    defer s.deinit(gpa);
    var app = App(config_mod.full){
        .gpa = gpa,
        .io = std.testing.io,
        .ctx = &s.ctx,
        .ft_face = undefined,
        .atlas = undefined,
        .glyphs = .init(gpa),
        .logical_w = 800,
        .logical_h = 500,
        .width = 800,
        .height = 500,
        .cell_w = 10,
        .cell_h = 20,
        .ascent = 15,
    };
    defer app.glyphs.deinit();
    _ = try app.tabs.add(gpa, s);
    defer app.tabs.deinit(gpa);

    // Rapid configure sequence (e.g. KWin snap): appOnXdgConfigure must not
    // touch Wayland proxies (surface/xdg_surface are null here) and must
    // coalesce to the latest serial while preserving pending_resize.
    App(config_mod.full).appOnToplevelConfigure(@ptrCast(&app), null, 960, 1040, null);
    App(config_mod.full).appOnXdgConfigure(@ptrCast(&app), null, 41);
    try std.testing.expect(app.configured);
    try std.testing.expect(app.needs_render);
    try std.testing.expectEqual(@as(?u32, 41), app.pending_configure_serial);
    try std.testing.expectEqual(@as(i32, 960), app.pending_resize.?.w);
    try std.testing.expectEqual(@as(i32, 1040), app.pending_resize.?.h);

    App(config_mod.full).appOnToplevelConfigure(@ptrCast(&app), null, 1920, 1040, null);
    App(config_mod.full).appOnXdgConfigure(@ptrCast(&app), null, 42);
    try std.testing.expectEqual(@as(?u32, 42), app.pending_configure_serial);
    try std.testing.expectEqual(@as(i32, 1920), app.pending_resize.?.w);
    try std.testing.expectEqual(@as(i32, 1040), app.pending_resize.?.h);
}
