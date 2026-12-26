//! Indium retained overlay engine & APC protocol (`ESC _ I;... ESC \`).
//! Copyright (c) 2026 Mvkweb — part of zinc (MIT).
//!
//! Apps declare retained layers (cards, dropdowns, menus, buttons, charts,
//! sidebars) with pixel dimensions, cell/pixel anchors, clip reveal rects,
//! spring/glide transitions, animated hover pills, and compact draw ops.
//! Zinc rasterizes each layer once into an offscreen premultiplied ARGB
//! bitmap and animates its position, clip, opacity, and pill at compositor
//! vsync (60/120/144Hz) with zero per-frame PTY traffic.

const std = @import("std");
const config_mod = @import("../config.zig");
const motion_mod = @import("../render/motion.zig");
const base64_mod = @import("../util/base64.zig");
const pet_mod = @import("pet.zig");
const globe_mod = @import("globe.zig");

pub const CaptureMode = enum(u8) {
    none = 0,
    pointer = 1,
    modal = 2,
};

pub const ExitKind = enum(u8) {
    none = 0,
    fade = 1,
    slide_up = 2,
    collapse = 3,
};

pub const DitherDir = enum(u8) {
    vertical = 0,
    horizontal = 1,
};

pub const DrawOp = union(enum) {
    /// Rounded rect: (x, y, w, h, radius, fill_rgb, fill_op, border_rgb, border_op, sheen)
    round_rect: struct {
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        radius: u8 = 6,
        fill_rgb: u32 = 0x14161D,
        fill_op: u8 = 255,
        border_rgb: u32 = 0x282B36,
        border_op: u8 = 0,
        sheen: bool = false,
    },
    /// 4x4 Bayer ordered-dither gradient / dotted / hatched rect.
    dither_rect: struct {
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        radius: u8 = 0,
        c0_rgb: u32,
        c0_op: u8 = 255,
        c1_rgb: u32,
        c1_op: u8 = 0,
        dir: DitherDir = .vertical,
        dither: bool = true,
        cell: u8 = 3,
        pattern: u8 = 0,
    },
    /// Annulus arc sector (for donut charts), optionally Bayer-dithered.
    dither_arc: struct {
        cx: i32,
        cy: i32,
        r_inner: f32,
        r_outer: f32,
        a0_deg: f32,
        a1_deg: f32,
        c0_rgb: u32,
        c0_op: u8 = 255,
        c1_rgb: u32,
        c1_op: u8 = 255,
        dither: bool = true,
        cell: u8 = 3,
    },
    /// Soft colored bloom halo inside layer.
    bloom: struct {
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        radius: u8 = 8,
        rgb: u32,
        op: u8 = 90,
        spread: u8 = 8,
    },
    /// Crisp 1px horizontal/vertical line or divider.
    line: struct {
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        rgb: u32,
        op: u8 = 255,
    },
    /// Native FreeType text at pixel (x, y) inside the layer.
    text: struct {
        x: i32,
        y: i32,
        fg_rgb: u32,
        bold: bool = false,
        italic: bool = false,
        dim: bool = false,
        text_off: u32 = 0,
        text_len: u16 = 0,
    },
    /// Set rounded-rect mask + horizontal reveal clip for subsequent ops.
    clip_set: struct {
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        radius: u8 = 0,
        vis_x: i32,
        vis_w: i32,
    },
    /// Clear active clip mask.
    clip_clear: void,
    /// DitherFx motion overlay (`sweep` / `ripple`) snapped to `cell` Bayer grid.
    dither_fx: struct {
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        radius: u8 = 0,
        cell: u8 = 2,
        rgb: u32 = 0xFFFFFF,
        kind: u8 = 0,
        t: f32 = 0.0,
        px: i32 = 0,
        py: i32 = 0,
        strength: f32 = 0.7,
    },
    /// 3D pet mesh viewport (geometry uploaded via `I;p` chunks, pose via
    /// this op and/or `I;P` updates; animated locally at vsync in zinc).
    mesh: struct {
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        yaw_deg: f32 = 180,
        pitch_deg: f32 = 0,
        zoom: f32 = 1,
        accent_rgb: u32 = 0x7E8AFF,
        anim_buf: [24]u8 = @splat(0),
        anim_len: u8 = 0,
    },
    /// 1:1 dither-sdk animated switch row rendered locally at monitor vsync.
    switch_toggle: struct {
        x: i32,
        y: i32,
        w: i32 = 54,
        h: i32 = 30,
        radius: u8 = 10,
        cell: u8 = 2,
        ink_rgb: u32 = 0x828EFF,
        light_rgb: u32 = 0xC6CCFF,
        dark_rgb: u32 = 0x3A4085,
        hovered: bool = false,
        checked: bool = false,
        slot: u8 = 0,
    },
};

pub const LayerSpec = struct {
    id: u16 = 0,
    z: i16 = 10,
    ax: i32 = 0,
    ay: i32 = 0,
    dx: f32 = 0,
    dy: f32 = 0,
    from_dx: ?f32 = null,
    from_dy: ?f32 = null,
    pw: u16 = 0,
    ph: u16 = 0,
    cw: ?i32 = null,
    ch: ?i32 = null,
    from_cw: ?i32 = null,
    from_ch: ?i32 = null,
    op: u8 = 255,
    from_op: ?u8 = null,
    radius: u8 = 10,
    bg_rgb: u32 = 0x0C0D11,
    bg_op: u8 = 248,
    bd_rgb: u32 = 0x262832,
    bd_op: u8 = 255,
    shadow: bool = true,
    sheen: bool = true,
    /// Animated pill highlight inside the layer (e.g. menu hover/active band).
    pill_x: f32 = 0,
    pill_y: f32 = 0,
    pill_w: f32 = 0,
    pill_h: f32 = 0,
    pill_rgb: u32 = 0x242938,
    pill_op: u8 = 0,
    pill_rad: u8 = 6,
    curve: motion_mod.CurveKind = .spring,
    spring: motion_mod.SpringSpec = .{ .stiffness = 420, .damping = 30 },
    dur_ms: f32 = 160,
    delay_ms: f32 = 0,
    capture: CaptureMode = .none,
    tick: bool = false,
    scroll: bool = false,
    look: bool = false,
    fx_dur_ms: ?f32 = null,
    sw_trig: ?u8 = null,
    has_ops: bool = false,
};

/// Per-layer 3D pet state (mesh op), lazily allocated on first pet
/// use so ordinary layers pay one pointer instead of ~420 bytes
/// (measured: Layer was 848B with pet fields inline, roughly half
/// pet state). Generation assignment stays registry-wide
/// (Registry.next_pet_generation); this holds only the assigned
/// generation. Geometry arrives as `I;p` base64 chunks into `blob`,
/// decodes to `model`, and animates locally (`player`) at vsync —
/// zero PTY traffic per frame.
pub const PetState = struct {
    blob: std.ArrayList(u8) = .empty,
    blob_total: usize = 0,
    model: ?pet_mod.Model = null,
    player: pet_mod.Player = .{},
    view: ?PetView = null,
    /// Pending anim request awaiting model install: null = none
    /// requested (install defaults idle/first), non-null = requested
    /// (empty slice = rest pose), freed on consume.
    pending_anim: ?[]u8 = null,
    world: []pet_mod.Mat4 = &.{},
    mvp: []pet_mod.Mat4 = &.{},
    nrm: []pet_mod.Mat4 = &.{},
    depth: []f32 = &.{}, // CPU rasterizer scratch (wayland.zig)
    generation: u64 = 0,
    gpu_dirty: bool = true,
    /// Built-in cursor look-at: steers yaw/pitch toward pointer at vsync.
    look_at_cursor: bool = false,
    look_target_yaw: f32 = 0,
    look_target_pitch: f32 = 0,

    pub fn deinit(self: *PetState, gpa: std.mem.Allocator) void {
        self.blob.deinit(gpa);
        if (self.model) |*m| m.deinit(gpa);
        if (self.pending_anim) |pending| gpa.free(pending);
        if (self.world.len > 0) gpa.free(self.world);
        if (self.mvp.len > 0) gpa.free(self.mvp);
        if (self.nrm.len > 0) gpa.free(self.nrm);
        if (self.depth.len > 0) gpa.free(self.depth);
    }
};

pub const Layer = struct {
    id: u16,
    z: i16 = 10,
    ax: i32 = 0,
    ay: i32 = 0,
    pw: u16 = 0,
    ph: u16 = 0,
    radius: u8 = 10,
    bg_rgb: u32 = 0x0C0D11,
    bg_op: u8 = 248,
    bd_rgb: u32 = 0x262832,
    bd_op: u8 = 255,
    shadow: bool = true,
    sheen: bool = true,
    pill_x: f32 = 0,
    pill_w: f32 = 0,
    pill_rgb: u32 = 0x242938,
    pill_rad: u8 = 6,
    capture: CaptureMode = .none,
    tick: bool = false,
    /// Scrollback-anchored inline layer (e.g. fastfetch-style flakefetch).
    scroll: bool = false,
    scroll_abs_row: usize = 0,
    scroll_alt: bool = false,
    /// Effective screen row and smooth-scroll pixel shift computed per frame.
    eff_ay: i32 = 0,
    eff_fy: i32 = 0,
    /// Intersects viewport (drawn) / within lookahead margin (ticked + GPU active).
    visible: bool = true,
    prewarm: bool = true,
    /// Built-in pet cursor look-at requested on this layer.
    look_at_cursor: bool = false,
    exiting: bool = false,
    unclipped_w: bool = true,
    unclipped_h: bool = true,

    /// Local GPU/vsync-driven animation timers (eliminates 144Hz PTY traffic).
    fx_active: bool = false,
    fx_dur_ms: f32 = 600.0,
    fx_elapsed_ms: f32 = 0.0,
    fx_t: f32 = 0.0,
    sw_active: [4]bool = @splat(false),
    sw_elapsed_ms: [4]f32 = @splat(260.0),

    motion: motion_mod.LayerMotion = .{},
    ops: std.ArrayList(DrawOp) = .empty,
    text_pool: std.ArrayList(u8) = .empty,

    /// Rasterized premultiplied ARGB8888 surface (pw * ph).
    bitmap: []u32 = &.{},
    bitmap_w: u16 = 0,
    bitmap_h: u16 = 0,
    bitmap_dirty: bool = true,

    /// 3D pet (mesh op) state, lazily allocated (see PetState).
    pet: ?*PetState = null,
    /// Self-turning globe (`G` op); its generated rows lead `ops`.
    globe: ?*globe_mod.Globe = null,

    /// Previous frame's drawn screen bounding box (including shadow margin)
    /// for surgical base-grid dirtying.
    last_drawn: bool = false,
    last_x: i32 = 0,
    last_y: i32 = 0,
    last_w: i32 = 0,
    last_h: i32 = 0,

    pub fn deinit(self: *Layer, gpa: std.mem.Allocator) void {
        self.ops.deinit(gpa);
        self.text_pool.deinit(gpa);
        if (self.bitmap.len > 0) gpa.free(self.bitmap);
        if (self.globe) |g| g.destroy(gpa);
        if (self.pet) |p| {
            p.deinit(gpa);
            gpa.destroy(p);
        }
        self.* = undefined;
    }

    pub fn ensureBitmap(self: *Layer, gpa: std.mem.Allocator) !void {
        if (self.pw == 0 or self.ph == 0) return;
        const need: usize = @as(usize, self.pw) * @as(usize, self.ph);
        if (self.bitmap.len == need and self.bitmap_w == self.pw and self.bitmap_h == self.ph) return;
        if (self.bitmap.len > 0) gpa.free(self.bitmap);
        self.bitmap = try gpa.alloc(u32, need);
        @memset(self.bitmap, 0);
        self.bitmap_w = self.pw;
        self.bitmap_h = self.ph;
        self.bitmap_dirty = true;
    }

    pub fn textSlice(self: *const Layer, off: u32, len: u16) []const u8 {
        if (len == 0 or off >= self.text_pool.items.len) return &.{};
        const end = @min(self.text_pool.items.len, @as(usize, off) + len);
        return self.text_pool.items[off..end];
    }
};

pub const PetView = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
};

pub const PendingDamage = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
};

pub const CommandKind = enum {
    unknown,
    query,
    set,
    delete,
    clear,
};

/// Resolved GPU pet placement for one frame: the topmost eligible
/// pet layer, its full mesh viewport, the independent scissor clip
/// rect, and layer opacity. Borrowed result — no allocation, no
/// model copy. Limitation (retained): GPU paths draw only the
/// topmost pet as a dedicated pass after 2D; arbitrary interleaved
/// z-order would need offscreen compositing.
pub const PetPlacement = struct {
    layer: *const Layer,
    view_x: i32,
    view_y: i32,
    view_w: i32,
    view_h: i32,
    clip_x: i32,
    clip_y: i32,
    clip_w: i32,
    clip_h: i32,
    opacity: f32,
    gpu_eligible: bool,
};

/// Shared topmost-pet selection + placement for both GPU backends
/// (EGL drawPetLayers and the dmabuf producer): one eligibility
/// decision (<= 4 materials, <= 256 bones, matrices sized), full
/// viewport plus scissor clip, layer opacity. Null when no pet is
/// visible (no pet layer, invalid view, or empty clip).
pub fn petPlacement(layers: []const Layer, px: i32, py: i32, cw: i32, ch: i32, win_w: i32, win_h: i32) ?PetPlacement {
    var best: ?*const Layer = null;
    for (layers) |*l| {
        if (!l.visible) continue;
        const p = l.pet orelse continue;
        if (p.model == null or p.view == null) continue;
        if (best == null or l.z >= best.?.z) best = l;
    }
    const l = best orelse return null;
    const p = l.pet.?;
    const model = &(p.model.?);
    const view = p.view.?;
    if (view.w <= 0 or view.h <= 0) return null;

    const layer_x = px + l.ax * cw + @as(i32, @intFromFloat(@round(l.motion.x.value)));
    const layer_y = py + l.eff_ay * ch + l.eff_fy + @as(i32, @intFromFloat(@round(l.motion.y.value)));
    const rx = layer_x + view.x;
    const ry = layer_y + view.y;
    const clip_w = @min(@as(i32, @intFromFloat(@round(l.motion.clip_w.value))), @as(i32, l.pw));
    const clip_h = @min(@as(i32, @intFromFloat(@round(l.motion.clip_h.value))), @as(i32, l.ph));
    var vx0 = @max(rx, layer_x);
    var vy0 = @max(ry, layer_y);
    var vx1 = @min(rx + view.w, @min(layer_x + clip_w, layer_x + @as(i32, l.pw)));
    var vy1 = @min(ry + view.h, @min(layer_y + clip_h, layer_y + @as(i32, l.ph)));
    vx0 = @max(vx0, 0);
    vy0 = @max(vy0, 0);
    vx1 = @min(vx1, win_w);
    vy1 = @min(vy1, win_h);
    if (vx1 <= vx0 or vy1 <= vy0) return null;

    return .{
        .layer = l,
        .view_x = rx,
        .view_y = ry,
        .view_w = view.w,
        .view_h = view.h,
        .clip_x = vx0,
        .clip_y = vy0,
        .clip_w = vx1 - vx0,
        .clip_h = vy1 - vy0,
        .opacity = std.math.clamp(l.motion.opacity.value / 255.0, 0.0, 1.0),
        .gpu_eligible = model.materials.len <= 4 and model.bones.len <= 256 and p.mvp.len == model.bones.len and p.nrm.len == model.bones.len,
    };
}

pub fn Registry(comptime cfg: config_mod.Config) type {
    return struct {
        gpa: std.mem.Allocator,
        layers: std.ArrayList(Layer) = .empty,
        /// Screen rects vacated by deleted layers so the next render cleans them.
        vacated: std.ArrayList(PendingDamage) = .empty,
        /// Layer IDs whose exit animation finished and should emit `done`.
        finished_exits: std.ArrayList(u16) = .empty,
        query_pending: bool = false,
        dirty: bool = false,
        cleared_seq: u64 = 0,
        /// Registry-wide pet model generation: assigned on every
        /// successful pet install, never reused. 0 = no model.
        /// Single identity shared by EGL and DMA-BUF GPU paths.
        next_pet_generation: u64 = 1,
        last_step_ms: i64 = 0,
        last_ch: i32 = 20,

        const Self = @This();

        pub fn init(gpa: std.mem.Allocator) Self {
            return .{ .gpa = gpa };
        }

        pub fn deinit(self: *Self) void {
            for (self.layers.items) |*l| l.deinit(self.gpa);
            self.layers.deinit(self.gpa);
            self.vacated.deinit(self.gpa);
            self.finished_exits.deinit(self.gpa);
        }

        pub fn clear(self: *Self) void {
            for (self.layers.items) |*l| {
                if (l.last_drawn) {
                    self.vacated.append(self.gpa, .{
                        .x = l.last_x,
                        .y = l.last_y,
                        .w = l.last_w,
                        .h = l.last_h,
                    }) catch {};
                }
                l.deinit(self.gpa);
            }
            self.layers.clearAndFree(self.gpa);
            self.finished_exits.clearAndFree(self.gpa);
            self.cleared_seq +%= 1;
            self.dirty = true;
        }

        pub fn settled(self: *const Self) bool {
            if (self.vacated.items.len > 0 or self.dirty) return false;
            for (self.layers.items) |*l| {
                if (!l.prewarm and !l.exiting) continue;
                if (l.bitmap_dirty or l.exiting or !l.motion.settled() or l.fx_active) return false;
                for (l.sw_active) |act| if (act) return false;
                if (l.globe) |g| if (g.moving()) return false;
                if (l.pet) |p| {
                    if (p.look_at_cursor) {
                        if (@abs(p.player.look_yaw_deg - p.look_target_yaw) > 0.05 or
                            @abs(p.player.look_pitch_deg - p.look_target_pitch) > 0.05)
                            return false;
                    }
                    if (p.model) |*m| {
                        if (p.player.active(m)) return false;
                    }
                }
            }
            return true;
        }

        pub fn anyTicking(self: *const Self) bool {
            for (self.layers.items) |*l| {
                if (l.tick and !l.exiting and l.prewarm) return true;
            }
            return false;
        }

        /// True when any layer is visible or within the pre-warm lookahead
        /// margin (drives GPU worker activation: off-screen scroll layers
        /// park the GPU worker at 0% CPU/GPU).
        pub fn anyPrewarm(self: *const Self) bool {
            for (self.layers.items) |*l| {
                if (l.prewarm or l.exiting) return true;
            }
            return false;
        }

        /// True when any non-scrollback overlay layer is present (blocks
        /// bare-Escape Settings menu; passive inline scroll layers do not).
        pub fn anyOverlay(self: *const Self) bool {
            for (self.layers.items) |*l| {
                if (!l.scroll) return true;
            }
            return false;
        }

        pub fn anyLookAtCursor(self: *const Self) bool {
            for (self.layers.items) |*l| {
                if (!l.visible) continue;
                if (l.pet) |p| {
                    if (p.look_at_cursor) return true;
                }
            }
            return false;
        }

        /// Recompute effective screen Y, visibility, and 2-row lookahead
        /// pre-warm state for every layer. Zero allocations.
        pub fn updateVisibility(
            self: *Self,
            py: i32,
            ch: i32,
            fyshift: i32,
            win_h: i32,
            sb_len: usize,
            view_off: usize,
            alt_active: bool,
        ) void {
            if (ch > 0) self.last_ch = ch;
            const view_top: usize = sb_len -| view_off;
            const margin: i32 = @max(1, ch) * 2;
            for (self.layers.items) |*l| {
                if (!l.scroll) {
                    l.eff_ay = l.ay;
                    l.eff_fy = 0;
                    l.visible = true;
                    l.prewarm = true;
                    continue;
                }
                const rel_row: i64 = @as(i64, @intCast(l.scroll_abs_row)) - @as(i64, @intCast(view_top));
                const eff_ay: i32 = @intCast(std.math.clamp(rel_row, -1_000_000, 1_000_000));
                l.eff_ay = eff_ay;
                l.eff_fy = fyshift;
                if (l.scroll_alt != alt_active) {
                    l.visible = false;
                    l.prewarm = false;
                    continue;
                }
                const y: i32 = py + eff_ay * ch + fyshift + @as(i32, @intFromFloat(@round(l.motion.y.value)));
                const y1: i32 = y + @as(i32, l.ph);
                const was_prewarm = l.prewarm;
                l.visible = (y1 > 0 and y < win_h);
                l.prewarm = (y1 > -margin and y < win_h + margin);
                if (!was_prewarm and l.prewarm) {
                    l.bitmap_dirty = true;
                    if (l.pet) |p| p.gpu_dirty = true;
                    self.dirty = true;
                }
            }
        }

        /// Update pet look-at yaw/pitch targets from the Wayland pointer
        /// position (device pixels). Never modifies zoom or view size.
        pub fn updateLookAt(
            self: *Self,
            px: i32,
            py: i32,
            cw: i32,
            ch: i32,
            ptr_x: i32,
            ptr_y: i32,
            ptr_inside: bool,
        ) void {
            for (self.layers.items) |*l| {
                const p = l.pet orelse continue;
                if (!p.look_at_cursor) continue;
                if (!l.visible or !ptr_inside) {
                    p.look_target_yaw = 0;
                    p.look_target_pitch = 0;
                    continue;
                }
                const v = p.view orelse continue;
                const lx: i32 = px + l.ax * cw + @as(i32, @intFromFloat(@round(l.motion.x.value)));
                const ly: i32 = py + l.eff_ay * ch + l.eff_fy + @as(i32, @intFromFloat(@round(l.motion.y.value)));
                const cx: f32 = @floatFromInt(lx + v.x + @divTrunc(v.w, 2));
                const cy: f32 = @floatFromInt(ly + v.y + @divTrunc(v.h, 2));
                const span_x: f32 = @floatFromInt(@max(v.w, 180));
                const span_y: f32 = @floatFromInt(@max(v.h, 180));
                const nx = std.math.clamp((@as(f32, @floatFromInt(ptr_x)) - cx) / span_x, -1.0, 1.0);
                const ny = std.math.clamp((@as(f32, @floatFromInt(ptr_y)) - cy) / span_y, -1.0, 1.0);
                p.look_target_yaw = nx * 32.0;
                p.look_target_pitch = -ny * 20.0;
            }
        }

        fn removeLayerAt(self: *Self, idx: usize) void {
            var l = &self.layers.items[idx];
            if (l.last_drawn) {
                self.vacated.append(self.gpa, .{
                    .x = l.last_x,
                    .y = l.last_y,
                    .w = l.last_w,
                    .h = l.last_h,
                }) catch {};
            }
            l.deinit(self.gpa);
            _ = self.layers.orderedRemove(idx);
            self.dirty = true;
        }

        fn scrollRowSpan(self: *const Self, l: *const Layer) usize {
            const ch: u32 = @intCast(@max(1, self.last_ch));
            const dy: i32 = @intFromFloat(@round(l.motion.y.target));
            const bottom_px = dy + @as(i32, l.ph);
            if (bottom_px <= 0) return 1;
            const bottom_u: u32 = @intCast(bottom_px);
            return @max(1, (bottom_u + ch - 1) / ch);
        }

        /// Called when scrollback ring wraps and drops `n` oldest rows: shift
        /// scroll-anchored layers and reap any that rolled completely off.
        pub fn onScrollbackDrop(self: *Self, n: usize) void {
            if (n == 0 or self.layers.items.len == 0) return;
            var removed = false;
            var i: usize = 0;
            while (i < self.layers.items.len) {
                var l = &self.layers.items[i];
                if (!l.scroll) {
                    i += 1;
                    continue;
                }
                if (l.scroll_abs_row < n) {
                    self.removeLayerAt(i);
                    removed = true;
                    continue;
                }
                l.scroll_abs_row -= n;
                i += 1;
            }
            if (removed and self.layers.items.len == 0) self.cleared_seq +%= 1;
        }

        /// CSI 2J / 3J: drop scroll-anchored layers on the active screen whose
        /// text was erased. Keeps scrollback-only layers on 2J, drops all active-
        /// screen scroll layers on 3J when scrollback is cleared, and leaves
        /// non-scroll TUI overlays alone.
        pub fn onEraseDisplay(self: *Self, sb_len: usize, alt_active: bool, clear_scrollback: bool) void {
            if (self.layers.items.len == 0) return;
            var removed = false;
            var i: usize = 0;
            while (i < self.layers.items.len) {
                const l = &self.layers.items[i];
                if (!l.scroll or l.scroll_alt != alt_active) {
                    i += 1;
                    continue;
                }
                const overlaps_screen = l.scroll_abs_row + self.scrollRowSpan(l) > sb_len;
                if (clear_scrollback or overlaps_screen) {
                    self.removeLayerAt(i);
                    removed = true;
                    continue;
                }
                i += 1;
            }
            if (removed) self.cleared_seq +%= 1;
        }

        /// CSI 0J: erase from (row, col) to end of screen. From (0, 0) this
        /// erases the entire visible screen; from a lower row (e.g. a shell
        /// redrawing below its prompt) it only drops scroll layers anchored at
        /// or below `row`, so prompt edits never clip a card above.
        pub fn onEraseFromRow(self: *Self, sb_len: usize, alt_active: bool, row: u16, col: u16) void {
            if (self.layers.items.len == 0) return;
            if (row == 0 and col == 0) {
                self.onEraseDisplay(sb_len, alt_active, false);
                return;
            }
            const start_abs = sb_len + @as(usize, row);
            var removed = false;
            var i: usize = 0;
            while (i < self.layers.items.len) {
                const l = &self.layers.items[i];
                if (l.scroll and l.scroll_alt == alt_active and l.scroll_abs_row >= start_abs) {
                    self.removeLayerAt(i);
                    removed = true;
                    continue;
                }
                i += 1;
            }
            if (removed) self.cleared_seq +%= 1;
        }

        /// CSI 1J: erase from start of screen through `row`.
        pub fn onEraseToRow(self: *Self, sb_len: usize, alt_active: bool, row: u16, screen_rows: u16) void {
            if (self.layers.items.len == 0) return;
            if (@as(usize, row) + 1 >= @as(usize, screen_rows)) {
                self.onEraseDisplay(sb_len, alt_active, false);
                return;
            }
            const end_abs = sb_len + @as(usize, row) + 1;
            var removed = false;
            var i: usize = 0;
            while (i < self.layers.items.len) {
                const l = &self.layers.items[i];
                if (l.scroll and l.scroll_alt == alt_active and
                    l.scroll_abs_row >= sb_len and
                    l.scroll_abs_row + self.scrollRowSpan(l) <= end_abs)
                {
                    self.removeLayerAt(i);
                    removed = true;
                    continue;
                }
                i += 1;
            }
            if (removed) self.cleared_seq +%= 1;
        }

        /// Leaving alt-screen drops alt overlays and alt scroll layers, while
        /// preserving primary-screen scroll layers so inline cards survive
        /// running a TUI like nvim or less.
        pub fn clearAlt(self: *Self) void {
            var removed = false;
            var i: usize = 0;
            while (i < self.layers.items.len) {
                const l = &self.layers.items[i];
                if (!l.scroll or l.scroll_alt) {
                    self.removeLayerAt(i);
                    removed = true;
                    continue;
                }
                i += 1;
            }
            self.finished_exits.clearRetainingCapacity();
            if (removed) self.cleared_seq +%= 1;
        }

        pub fn findLayer(self: *Self, id: u16) ?*Layer {
            for (self.layers.items) |*l| {
                if (l.id == id) return l;
            }
            return null;
        }

        /// Get or lazily create the layer's pet state. Null on OOM
        /// (pet ops are best-effort visuals; callers skip).
        fn ensurePet(self: *Self, l: *Layer) ?*PetState {
            if (l.pet) |p| return p;
            const p = self.gpa.create(PetState) catch return null;
            p.* = .{};
            l.pet = p;
            return p;
        }

        pub fn petSetAnim(self: *Self, l: *Layer, name: []const u8) void {
            const p = self.ensurePet(l) orelse return;
            if (p.model) |*model| {
                if (name.len == 0) {
                    // Mesh-op rest request (pose ops never call with ""):
                    // seat the rest pose immediately, no crossfade.
                    p.player.selectInitialAnim(model, null);
                    if (p.pending_anim) |pending| {
                        self.gpa.free(pending);
                        p.pending_anim = null;
                    }
                    return;
                }
                if (model.findAnim(name) != null) {
                    if (p.pending_anim) |pending| {
                        self.gpa.free(pending);
                        p.pending_anim = null;
                    }
                    _ = p.player.setAnimName(model, name);
                    return;
                }
            }
            const dup = self.gpa.dupe(u8, name) catch return;
            if (p.pending_anim) |pending| self.gpa.free(pending);
            p.pending_anim = dup;
        }

        /// Refresh world/MVP/normal matrices from the current player pose.
        pub fn petEnsureMats(self: *Self, l: *Layer) void {
            _ = self;
            const p = l.pet orelse return;
            const model = &(p.model orelse return);
            if (p.world.len != model.bones.len) return;
            const aspect: f32 = if (p.view) |v| blk: {
                if (v.h <= 0) break :blk 1.0;
                break :blk @as(f32, @floatFromInt(v.w)) / @as(f32, @floatFromInt(v.h));
            } else 1.0;
            p.player.computeMats(model, aspect, p.world, p.mvp, p.nrm);
        }

        fn petFinishUpload(self: *Self, l: *Layer) void {
            const p = self.ensurePet(l) orelse return;
            var model = pet_mod.decodeBlob(self.gpa, p.blob.items[0..p.blob_total]) catch {
                p.blob.clearRetainingCapacity();
                p.blob_total = 0;
                return;
            };
            if (p.model) |*old| old.deinit(self.gpa);
            // Per-anim envelopes for clip-free framing are derived locally
            // from the geometry/anims (not carried on the wire), so the
            // blob format stays v1.
            model.computeFitBounds(self.gpa);
            p.model = model;
            p.blob.clearRetainingCapacity();
            p.blob_total = 0;

            if (p.world.len > 0) self.gpa.free(p.world);
            if (p.mvp.len > 0) self.gpa.free(p.mvp);
            if (p.nrm.len > 0) self.gpa.free(p.nrm);
            p.world = self.gpa.alloc(pet_mod.Mat4, model.bones.len) catch &.{};
            p.mvp = self.gpa.alloc(pet_mod.Mat4, model.bones.len) catch &.{};
            p.nrm = self.gpa.alloc(pet_mod.Mat4, model.bones.len) catch &.{};

            const keep = p.player;
            p.player = .{
                .yaw_deg = keep.yaw_deg,
                .pitch_deg = keep.pitch_deg,
                .spin = keep.spin,
                .spin_speed_deg = keep.spin_speed_deg,
                .zoom = keep.zoom,
                .accent_rgb = keep.accent_rgb,
            };
            if (p.pending_anim) |pending| {
                defer {
                    self.gpa.free(pending);
                    p.pending_anim = null;
                }
                if (pending.len == 0) {
                    // Explicit rest request from the mesh op.
                    p.player.selectInitialAnim(&model, null);
                } else if (model.findAnim(pending)) |ai| {
                    p.player.selectInitialAnim(&model, ai);
                } else if (model.findAnim("idle")) |ai| {
                    p.player.selectInitialAnim(&model, ai);
                } else {
                    p.player.selectInitialAnim(&model, if (model.anims.len > 0) 0 else null);
                }
            } else if (model.findAnim("idle")) |ai| {
                p.player.selectInitialAnim(&model, ai);
            } else {
                p.player.selectInitialAnim(&model, if (model.anims.len > 0) 0 else null);
            }
            p.generation = self.next_pet_generation;
            self.next_pet_generation += 1;
            p.gpu_dirty = true;
            l.bitmap_dirty = true;
            self.dirty = true;
            self.petEnsureMats(l);
        }

        /// Step all layer animations to `now_ms`. Any layer finishing its
        /// exit animation is queued in `finished_exits` and removed.
        pub fn step(self: *Self, now_ms: i64) void {
            const dt_ms: f32 = if (self.last_step_ms > 0 and now_ms > self.last_step_ms)
                @floatFromInt(@min(32, now_ms - self.last_step_ms))
            else
                8.0;
            self.last_step_ms = now_ms;

            var i: usize = 0;
            while (i < self.layers.items.len) {
                var l = &self.layers.items[i];
                if (!l.prewarm and !l.exiting) {
                    i += 1;
                    continue;
                }
                l.motion.step(now_ms);
                if (l.fx_active) {
                    l.fx_elapsed_ms += dt_ms;
                    const dur = @max(1.0, l.fx_dur_ms);
                    l.fx_t = std.math.clamp(l.fx_elapsed_ms / dur, 0.0, 1.0);
                    l.bitmap_dirty = true;
                    if (l.fx_elapsed_ms >= dur) {
                        l.fx_active = false;
                        l.fx_t = 1.0;
                    }
                }
                for (&l.sw_active, 0..) |*act, si| {
                    if (!act.*) continue;
                    l.sw_elapsed_ms[si] = @min(260.0, l.sw_elapsed_ms[si] + dt_ms);
                    l.bitmap_dirty = true;
                    if (l.sw_elapsed_ms[si] >= 260.0) {
                        act.* = false;
                    }
                }
                if (l.globe) |g| if (g.step(dt_ms)) {
                    g.draw(self.gpa, &l.ops) catch {};
                    l.bitmap_dirty = true;
                };
                if (l.pet) |p| {
                    var look_moved = false;
                    if (p.look_at_cursor) {
                        const dyaw = p.look_target_yaw - p.player.look_yaw_deg;
                        const dpitch = p.look_target_pitch - p.player.look_pitch_deg;
                        if (@abs(dyaw) > 0.05 or @abs(dpitch) > 0.05) {
                            const alpha = 1.0 - @exp(-dt_ms * 0.014);
                            p.player.look_yaw_deg += dyaw * alpha;
                            p.player.look_pitch_deg += dpitch * alpha;
                            look_moved = true;
                        } else if (p.player.look_yaw_deg != p.look_target_yaw or p.player.look_pitch_deg != p.look_target_pitch) {
                            p.player.look_yaw_deg = p.look_target_yaw;
                            p.player.look_pitch_deg = p.look_target_pitch;
                            look_moved = true;
                        }
                    }
                    if (p.model) |*model| {
                        const anim_active = p.player.active(model);
                        if (anim_active) p.player.step(model, dt_ms / 1000.0);
                        if (anim_active or look_moved) {
                            self.petEnsureMats(l);
                            l.bitmap_dirty = true;
                            p.gpu_dirty = true;
                        }
                    }
                }
                if (l.exiting and l.motion.settled()) {
                    if (l.last_drawn) {
                        self.vacated.append(self.gpa, .{
                            .x = l.last_x,
                            .y = l.last_y,
                            .w = l.last_w,
                            .h = l.last_h,
                        }) catch {};
                    }
                    self.finished_exits.append(self.gpa, l.id) catch {};
                    l.deinit(self.gpa);
                    _ = self.layers.orderedRemove(i);
                    self.dirty = true;
                    continue;
                }
                i += 1;
            }
        }

        /// Handle an APC payload starting with `'I'` (after stripping `'I'`).
        /// Returns true if state changed and needs rendering / reply.
        pub fn dispatch(self: *Self, payload: []const u8) bool {
            return self.dispatchAt(payload, 0, false);
        }

        pub fn dispatchAt(self: *Self, payload: []const u8, sb_len: usize, alt_active: bool) bool {
            if (payload.len < 2 or payload[0] != 'I') return false;
            if (payload.len > cfg.indium_max_payload) return false;

            const rest = if (payload[1] == ';') payload[2..] else payload[1..];
            if (rest.len == 0) return false;

            // Split header vs ops section (`;` followed by `ops=` or trailing `;`?
            // Format: `<cmd>;k=v;k=v|op1|op2...` — notice `|` never appears in k=v headers!)
            const pipe_idx = std.mem.findScalar(u8, rest, '|');
            const header = if (pipe_idx) |p| rest[0..p] else rest;
            const ops_raw = if (pipe_idx) |p| rest[p + 1 ..] else &.{};

            var tok_it = std.mem.tokenizeScalar(u8, header, ';');
            const cmd_tok = tok_it.next() orelse return false;

            if (std.mem.eql(u8, cmd_tok, "q")) {
                self.query_pending = true;
                return true;
            }
            if (std.mem.eql(u8, cmd_tok, "c")) {
                self.clear();
                return true;
            }
            if (std.mem.eql(u8, cmd_tok, "d")) {
                var id: u16 = 0;
                var has_id = false;
                var exit_kind: ExitKind = .fade;
                var dur_ms: f32 = 130;
                while (tok_it.next()) |kv| {
                    const eq = std.mem.findScalar(u8, kv, '=') orelse continue;
                    const k = kv[0..eq];
                    const v = kv[eq + 1 ..];
                    if (std.mem.eql(u8, k, "id")) {
                        id = std.fmt.parseInt(u16, v, 10) catch continue;
                        has_id = true;
                    } else if (std.mem.eql(u8, k, "exit")) {
                        if (std.mem.eql(u8, v, "none")) {
                            exit_kind = .none;
                        } else if (std.mem.eql(u8, v, "slide_up")) {
                            exit_kind = .slide_up;
                        } else if (std.mem.eql(u8, v, "collapse")) {
                            exit_kind = .collapse;
                        } else {
                            exit_kind = .fade;
                        }
                    } else if (std.mem.eql(u8, k, "dur")) {
                        dur_ms = std.fmt.parseFloat(f32, v) catch dur_ms;
                    }
                }
                if (has_id) self.deleteLayer(id, exit_kind, dur_ms);
                return true;
            }
            if (std.mem.eql(u8, cmd_tok, "p")) {
                // Pet blob chunk: p;id=N;of=N;tot=N;data=<base64>
                var id: u16 = 0;
                var has_id = false;
                var of: usize = 0;
                var tot: usize = 0;
                var data_b64: []const u8 = &.{};
                while (tok_it.next()) |kv| {
                    const eq = std.mem.findScalar(u8, kv, '=') orelse continue;
                    const k = kv[0..eq];
                    const v = kv[eq + 1 ..];
                    if (std.mem.eql(u8, k, "id")) {
                        id = std.fmt.parseInt(u16, v, 10) catch continue;
                        has_id = true;
                    } else if (std.mem.eql(u8, k, "of")) {
                        of = std.fmt.parseInt(usize, v, 10) catch of;
                    } else if (std.mem.eql(u8, k, "tot")) {
                        tot = std.fmt.parseInt(usize, v, 10) catch tot;
                    } else if (std.mem.eql(u8, k, "data")) {
                        data_b64 = v;
                    }
                }
                if (!has_id or tot == 0 or tot > 8 * 1024 * 1024 or data_b64.len == 0) return false;
                const l = self.findLayer(id) orelse return false;
                const p = self.ensurePet(l) orelse return false;
                const max_dec = base64_mod.decodedLen(data_b64.len);
                if (max_dec == 0 or max_dec > 256 * 1024) return false;
                const scratch = self.gpa.alloc(u8, max_dec) catch return false;
                defer self.gpa.free(scratch);
                const n = base64_mod.decode(scratch, data_b64) catch return false;
                if (of + n > tot) return false;
                const need = of + n;
                if (p.blob.items.len < need) {
                    const old_len = p.blob.items.len;
                    p.blob.resize(self.gpa, need) catch return false;
                    @memset(p.blob.items[old_len..need], 0);
                }
                @memcpy(p.blob.items[of..need], scratch[0..n]);
                p.blob_total = tot;
                if (need >= tot and p.blob.items.len >= tot) {
                    self.petFinishUpload(l);
                }
                return true;
            }
            if (std.mem.eql(u8, cmd_tok, "P")) {
                // Pet pose: P;id=N;anim=name;yaw=F;pitch=F;zoom=F;accent=hex;spin=0|1
                var id: u16 = 0;
                var has_id = false;
                var anim_name: []const u8 = &.{};
                var yaw: ?f32 = null;
                var pitch: ?f32 = null;
                var zoom: ?f32 = null;
                var accent: ?u32 = null;
                var spin: ?bool = null;
                while (tok_it.next()) |kv| {
                    const eq = std.mem.findScalar(u8, kv, '=') orelse continue;
                    const k = kv[0..eq];
                    const v = kv[eq + 1 ..];
                    if (std.mem.eql(u8, k, "id")) {
                        id = std.fmt.parseInt(u16, v, 10) catch continue;
                        has_id = true;
                    } else if (std.mem.eql(u8, k, "anim")) {
                        anim_name = v;
                    } else if (std.mem.eql(u8, k, "yaw")) {
                        yaw = std.fmt.parseFloat(f32, v) catch null;
                    } else if (std.mem.eql(u8, k, "pitch")) {
                        pitch = std.fmt.parseFloat(f32, v) catch null;
                    } else if (std.mem.eql(u8, k, "zoom")) {
                        zoom = std.fmt.parseFloat(f32, v) catch null;
                    } else if (std.mem.eql(u8, k, "accent")) {
                        accent = std.fmt.parseInt(u32, v, 16) catch null;
                    } else if (std.mem.eql(u8, k, "spin")) {
                        spin = !std.mem.eql(u8, v, "0");
                    }
                }
                if (!has_id) return false;
                const l = self.findLayer(id) orelse return false;
                const p = self.ensurePet(l) orelse return false;
                if (yaw) |v| p.player.yaw_deg = v;
                if (pitch) |v| p.player.pitch_deg = std.math.clamp(v, -85, 85);
                if (zoom) |v| p.player.zoom = std.math.clamp(v, 0.1, 8);
                if (accent) |v| p.player.accent_rgb = v & 0xFFFFFF;
                if (spin) |v| p.player.spin = v;
                if (anim_name.len > 0) self.petSetAnim(l, anim_name);
                self.petEnsureMats(l);
                l.bitmap_dirty = true;
                p.gpu_dirty = true;
                self.dirty = true;
                return true;
            }
            if (std.mem.eql(u8, cmd_tok, "s")) {
                var spec = LayerSpec{};
                var has_id = false;
                var has_bg = false;
                var has_bd = false;
                var has_pill = false;
                var has_dx = false;
                var has_dy = false;
                var has_op = false;
                var has_cw = false;
                var has_ch = false;

                while (tok_it.next()) |kv| {
                    const eq = std.mem.findScalar(u8, kv, '=') orelse continue;
                    const k = kv[0..eq];
                    const v = kv[eq + 1 ..];
                    if (std.mem.eql(u8, k, "id")) {
                        spec.id = std.fmt.parseInt(u16, v, 10) catch continue;
                        has_id = true;
                    } else if (std.mem.eql(u8, k, "z")) {
                        spec.z = std.fmt.parseInt(i16, v, 10) catch spec.z;
                    } else if (std.mem.eql(u8, k, "ax")) {
                        spec.ax = std.fmt.parseInt(i32, v, 10) catch spec.ax;
                    } else if (std.mem.eql(u8, k, "ay")) {
                        spec.ay = std.fmt.parseInt(i32, v, 10) catch spec.ay;
                    } else if (std.mem.eql(u8, k, "dx")) {
                        spec.dx = std.fmt.parseFloat(f32, v) catch spec.dx;
                        has_dx = true;
                    } else if (std.mem.eql(u8, k, "dy")) {
                        spec.dy = std.fmt.parseFloat(f32, v) catch spec.dy;
                        has_dy = true;
                    } else if (std.mem.eql(u8, k, "from_dx")) {
                        spec.from_dx = std.fmt.parseFloat(f32, v) catch null;
                    } else if (std.mem.eql(u8, k, "from_dy")) {
                        spec.from_dy = std.fmt.parseFloat(f32, v) catch null;
                    } else if (std.mem.eql(u8, k, "pw")) {
                        spec.pw = @min(2048, std.fmt.parseInt(u16, v, 10) catch spec.pw);
                    } else if (std.mem.eql(u8, k, "ph")) {
                        spec.ph = @min(2048, std.fmt.parseInt(u16, v, 10) catch spec.ph);
                    } else if (std.mem.eql(u8, k, "cw")) {
                        spec.cw = std.fmt.parseInt(i32, v, 10) catch null;
                        has_cw = true;
                    } else if (std.mem.eql(u8, k, "ch")) {
                        spec.ch = std.fmt.parseInt(i32, v, 10) catch null;
                        has_ch = true;
                    } else if (std.mem.eql(u8, k, "from_cw")) {
                        spec.from_cw = std.fmt.parseInt(i32, v, 10) catch null;
                    } else if (std.mem.eql(u8, k, "from_ch")) {
                        spec.from_ch = std.fmt.parseInt(i32, v, 10) catch null;
                    } else if (std.mem.eql(u8, k, "op")) {
                        spec.op = std.fmt.parseInt(u8, v, 10) catch spec.op;
                        has_op = true;
                    } else if (std.mem.eql(u8, k, "from_op")) {
                        spec.from_op = std.fmt.parseInt(u8, v, 10) catch null;
                    } else if (std.mem.eql(u8, k, "rad")) {
                        spec.radius = std.fmt.parseInt(u8, v, 10) catch spec.radius;
                    } else if (std.mem.eql(u8, k, "bg")) {
                        spec.bg_rgb = std.fmt.parseInt(u32, v, 16) catch spec.bg_rgb;
                        has_bg = true;
                    } else if (std.mem.eql(u8, k, "bg_op")) {
                        spec.bg_op = std.fmt.parseInt(u8, v, 10) catch spec.bg_op;
                    } else if (std.mem.eql(u8, k, "bd")) {
                        spec.bd_rgb = std.fmt.parseInt(u32, v, 16) catch spec.bd_rgb;
                        has_bd = true;
                    } else if (std.mem.eql(u8, k, "bd_op")) {
                        spec.bd_op = std.fmt.parseInt(u8, v, 10) catch spec.bd_op;
                    } else if (std.mem.eql(u8, k, "sh")) {
                        spec.shadow = !std.mem.eql(u8, v, "0");
                    } else if (std.mem.eql(u8, k, "sheen")) {
                        spec.sheen = !std.mem.eql(u8, v, "0");
                    } else if (std.mem.eql(u8, k, "px")) {
                        spec.pill_x = std.fmt.parseFloat(f32, v) catch spec.pill_x;
                        has_pill = true;
                    } else if (std.mem.eql(u8, k, "py")) {
                        spec.pill_y = std.fmt.parseFloat(f32, v) catch spec.pill_y;
                        has_pill = true;
                    } else if (std.mem.eql(u8, k, "pw_pill")) {
                        spec.pill_w = std.fmt.parseFloat(f32, v) catch spec.pill_w;
                        has_pill = true;
                    } else if (std.mem.eql(u8, k, "ph_pill")) {
                        spec.pill_h = std.fmt.parseFloat(f32, v) catch spec.pill_h;
                        has_pill = true;
                    } else if (std.mem.eql(u8, k, "pc")) {
                        spec.pill_rgb = std.fmt.parseInt(u32, v, 16) catch spec.pill_rgb;
                        has_pill = true;
                    } else if (std.mem.eql(u8, k, "pop")) {
                        spec.pill_op = std.fmt.parseInt(u8, v, 10) catch spec.pill_op;
                        has_pill = true;
                    } else if (std.mem.eql(u8, k, "prad")) {
                        spec.pill_rad = std.fmt.parseInt(u8, v, 10) catch spec.pill_rad;
                    } else if (std.mem.eql(u8, k, "curve")) {
                        if (std.mem.eql(u8, v, "snap")) {
                            spec.curve = .snap;
                        } else if (std.mem.eql(u8, v, "glide")) {
                            spec.curve = .glide;
                        } else if (std.mem.eql(u8, v, "linear")) {
                            spec.curve = .linear;
                        } else {
                            spec.curve = .spring;
                        }
                    } else if (std.mem.eql(u8, k, "sp")) {
                        if (std.mem.findScalar(u8, v, ',')) |cidx| {
                            spec.spring.stiffness = std.fmt.parseFloat(f32, v[0..cidx]) catch spec.spring.stiffness;
                            spec.spring.damping = std.fmt.parseFloat(f32, v[cidx + 1 ..]) catch spec.spring.damping;
                        }
                    } else if (std.mem.eql(u8, k, "dur")) {
                        spec.dur_ms = std.fmt.parseFloat(f32, v) catch spec.dur_ms;
                    } else if (std.mem.eql(u8, k, "delay")) {
                        spec.delay_ms = std.fmt.parseFloat(f32, v) catch spec.delay_ms;
                    } else if (std.mem.eql(u8, k, "cap")) {
                        if (std.mem.eql(u8, v, "p")) {
                            spec.capture = .pointer;
                        } else if (std.mem.eql(u8, v, "m")) {
                            spec.capture = .modal;
                        } else {
                            spec.capture = .none;
                        }
                    } else if (std.mem.eql(u8, k, "tick")) {
                        spec.tick = !std.mem.eql(u8, v, "0");
                    } else if (std.mem.eql(u8, k, "scroll")) {
                        spec.scroll = !std.mem.eql(u8, v, "0");
                    } else if (std.mem.eql(u8, k, "look")) {
                        spec.look = !std.mem.eql(u8, v, "0");
                    } else if (std.mem.eql(u8, k, "fx")) {
                        spec.fx_dur_ms = std.fmt.parseFloat(f32, v) catch null;
                    } else if (std.mem.eql(u8, k, "sw")) {
                        spec.sw_trig = std.fmt.parseInt(u8, v, 10) catch null;
                    }
                }
                if (!has_id) return false;
                spec.has_ops = pipe_idx != null;
                self.upsertLayer(
                    spec,
                    ops_raw,
                    .{
                        .bg = has_bg,
                        .bd = has_bd,
                        .pill = has_pill,
                        .dx = has_dx,
                        .dy = has_dy,
                        .op = has_op,
                        .cw = has_cw,
                        .ch = has_ch,
                    },
                    sb_len,
                    alt_active,
                );
                return true;
            }
            return false;
        }

        const SetFlags = struct {
            bg: bool,
            bd: bool,
            pill: bool,
            dx: bool,
            dy: bool,
            op: bool,
            cw: bool,
            ch: bool,
        };

        fn deleteLayer(self: *Self, id: u16, exit_kind: ExitKind, dur_ms: f32) void {
            for (self.layers.items, 0..) |*l, idx| {
                if (l.id != id) continue;
                if (exit_kind == .none) {
                    if (l.last_drawn) {
                        self.vacated.append(self.gpa, .{
                            .x = l.last_x,
                            .y = l.last_y,
                            .w = l.last_w,
                            .h = l.last_h,
                        }) catch {};
                    }
                    self.finished_exits.append(self.gpa, id) catch {};
                    l.deinit(self.gpa);
                    _ = self.layers.orderedRemove(idx);
                    self.dirty = true;
                    return;
                }
                l.exiting = true;
                l.tick = false;
                l.capture = .none;
                l.motion.opacity.retarget(0, .glide, .{}, dur_ms, 0);
                switch (exit_kind) {
                    .slide_up => {
                        l.motion.y.retarget(l.motion.y.target - 10, .glide, .{}, dur_ms, 0);
                        l.motion.clip_h.retarget(0, .glide, .{}, dur_ms, 0);
                    },
                    .collapse => {
                        l.motion.clip_h.retarget(0, .glide, .{}, dur_ms, 0);
                    },
                    .fade, .none => {},
                }
                self.dirty = true;
                return;
            }
        }

        fn upsertLayer(self: *Self, spec: LayerSpec, ops_raw: []const u8, flags: SetFlags, sb_len: usize, alt_active: bool) void {
            const existing = self.findLayer(spec.id);
            const is_new = existing == null;
            var l: *Layer = if (existing) |el| el else blk: {
                if (self.layers.items.len >= cfg.indium_max_layers) return;
                self.layers.append(self.gpa, .{ .id = spec.id }) catch return;
                break :blk &self.layers.items[self.layers.items.len - 1];
            };

            l.exiting = false;
            if (is_new) {
                l.z = spec.z;
                l.ax = spec.ax;
                l.ay = spec.ay;
                l.eff_ay = spec.ay;
                l.scroll = spec.scroll;
                l.scroll_alt = alt_active;
                l.scroll_abs_row = if (spec.scroll) sb_len + @as(usize, @intCast(@max(0, spec.ay))) else 0;
                l.look_at_cursor = spec.look;
                l.pw = spec.pw;
                l.ph = spec.ph;
                l.radius = spec.radius;
                l.bg_rgb = spec.bg_rgb;
                l.bg_op = spec.bg_op;
                l.bd_rgb = spec.bd_rgb;
                l.bd_op = spec.bd_op;
                l.shadow = spec.shadow;
                l.sheen = spec.sheen;
                l.capture = spec.capture;
                l.tick = spec.tick;
                l.pill_x = spec.pill_x;
                l.pill_w = spec.pill_w;
                l.pill_rgb = spec.pill_rgb;
                l.pill_rad = spec.pill_rad;
                l.motion.x.setImmediate(spec.from_dx orelse spec.dx);
                l.motion.y.setImmediate(spec.from_dy orelse spec.dy);
                const full_w: f32 = @floatFromInt(spec.pw);
                const full_h: f32 = @floatFromInt(spec.ph);
                l.unclipped_w = spec.cw == null or spec.cw.? < 0;
                l.unclipped_h = spec.ch == null or spec.ch.? < 0;
                const tgt_cw: f32 = if (spec.cw) |v| (if (v < 0) full_w else @as(f32, @floatFromInt(v))) else full_w;
                const tgt_ch: f32 = if (spec.ch) |v| (if (v < 0) full_h else @as(f32, @floatFromInt(v))) else full_h;
                l.motion.clip_w.setImmediate(if (spec.from_cw) |v| @as(f32, @floatFromInt(v)) else tgt_cw);
                l.motion.clip_h.setImmediate(if (spec.from_ch) |v| @as(f32, @floatFromInt(v)) else tgt_ch);
                l.motion.opacity.setImmediate(@floatFromInt(spec.from_op orelse spec.op));
                l.motion.pill_y.setImmediate(spec.pill_y);
                l.motion.pill_h.setImmediate(spec.pill_h);
                l.motion.pill_op.setImmediate(@floatFromInt(spec.pill_op));

                if (spec.from_dx != null) l.motion.x.retarget(spec.dx, spec.curve, spec.spring, spec.dur_ms, spec.delay_ms);
                if (spec.from_dy != null) l.motion.y.retarget(spec.dy, spec.curve, spec.spring, spec.dur_ms, spec.delay_ms);
                if (spec.from_cw != null) l.motion.clip_w.retarget(tgt_cw, spec.curve, spec.spring, spec.dur_ms, spec.delay_ms);
                if (spec.from_ch != null) l.motion.clip_h.retarget(tgt_ch, spec.curve, spec.spring, spec.dur_ms, spec.delay_ms);
                if (spec.from_op != null) l.motion.opacity.retarget(@floatFromInt(spec.op), .glide, .{}, spec.dur_ms, spec.delay_ms);
            } else {
                const size_changed = (spec.pw > 0 and spec.pw != l.pw) or (spec.ph > 0 and spec.ph != l.ph);
                const chrome_changed = (flags.bg and (spec.bg_rgb != l.bg_rgb or spec.bg_op != l.bg_op)) or
                    (flags.bd and (spec.bd_rgb != l.bd_rgb or spec.bd_op != l.bd_op));

                l.z = spec.z;
                l.ax = spec.ax;
                l.ay = spec.ay;
                if (spec.pw > 0) l.pw = spec.pw;
                if (spec.ph > 0) l.ph = spec.ph;
                if (flags.bg) {
                    l.bg_rgb = spec.bg_rgb;
                    l.bg_op = spec.bg_op;
                }
                if (flags.bd) {
                    l.bd_rgb = spec.bd_rgb;
                    l.bd_op = spec.bd_op;
                }
                l.capture = spec.capture;
                l.tick = spec.tick;
                if (size_changed or chrome_changed) l.bitmap_dirty = true;

                if (flags.dx) l.motion.x.retarget(spec.dx, spec.curve, spec.spring, spec.dur_ms, spec.delay_ms);
                if (flags.dy) l.motion.y.retarget(spec.dy, spec.curve, spec.spring, spec.dur_ms, spec.delay_ms);
                if (flags.cw) {
                    l.unclipped_w = spec.cw.? < 0;
                    const tgt_cw: f32 = if (spec.cw.? < 0) @as(f32, @floatFromInt(l.pw)) else @as(f32, @floatFromInt(spec.cw.?));
                    l.motion.clip_w.retarget(tgt_cw, spec.curve, spec.spring, spec.dur_ms, spec.delay_ms);
                } else if (size_changed and l.unclipped_w) {
                    l.motion.clip_w.setImmediate(@floatFromInt(l.pw));
                }
                if (flags.ch) {
                    l.unclipped_h = spec.ch.? < 0;
                    const tgt_ch: f32 = if (spec.ch.? < 0) @as(f32, @floatFromInt(l.ph)) else @as(f32, @floatFromInt(spec.ch.?));
                    l.motion.clip_h.retarget(tgt_ch, spec.curve, spec.spring, spec.dur_ms, spec.delay_ms);
                } else if (size_changed and l.unclipped_h) {
                    l.motion.clip_h.setImmediate(@floatFromInt(l.ph));
                }
                if (flags.op) l.motion.opacity.retarget(@floatFromInt(spec.op), .glide, .{}, spec.dur_ms, spec.delay_ms);
                if (flags.pill) {
                    l.pill_x = spec.pill_x;
                    l.pill_w = spec.pill_w;
                    l.pill_rgb = spec.pill_rgb;
                    l.pill_rad = spec.pill_rad;
                    l.motion.pill_y.retarget(spec.pill_y, spec.curve, spec.spring, spec.dur_ms, 0);
                    l.motion.pill_h.retarget(spec.pill_h, spec.curve, spec.spring, spec.dur_ms, 0);
                    l.motion.pill_op.retarget(@floatFromInt(spec.pill_op), .glide, .{}, 110, 0);
                }
            }

            if (spec.fx_dur_ms) |fd| {
                if (fd > 0) {
                    l.fx_active = true;
                    l.fx_dur_ms = fd;
                    l.fx_elapsed_ms = 0.0;
                    l.fx_t = 0.0;
                    l.bitmap_dirty = true;
                }
            }
            if (spec.sw_trig) |sw_idx| {
                if (sw_idx < l.sw_active.len) {
                    l.sw_active[sw_idx] = true;
                    l.sw_elapsed_ms[sw_idx] = 0.0;
                    l.bitmap_dirty = true;
                }
            }

            if (spec.has_ops) {
                self.parseOps(l, ops_raw);
                l.bitmap_dirty = true;
                for (l.ops.items) |op| {
                    if (op == .mesh) {
                        const m = op.mesh;
                        if (self.ensurePet(l)) |p| {
                            p.view = .{ .x = m.x, .y = m.y, .w = m.w, .h = m.h };
                            p.look_at_cursor = l.look_at_cursor;
                            p.player.yaw_deg = m.yaw_deg;
                            p.player.pitch_deg = std.math.clamp(m.pitch_deg, -85, 85);
                            p.player.zoom = std.math.clamp(m.zoom, 0.1, 8);
                            p.player.accent_rgb = m.accent_rgb & 0xFFFFFF;
                        }
                        // Mesh ops always carry anim intent: "" = rest.
                        self.petSetAnim(l, m.anim_buf[0..m.anim_len]);
                        self.petEnsureMats(l);
                        if (l.pet) |p| p.gpu_dirty = true;
                    }
                }
            }
            self.dirty = true;
        }

        fn parseOps(self: *Self, l: *Layer, ops_raw: []const u8) void {
            l.ops.clearRetainingCapacity();
            l.text_pool.clearRetainingCapacity();
            if (l.globe) |g| g.destroy(self.gpa);
            l.globe = null;
            if (ops_raw.len == 0) return;

            var it = std.mem.tokenizeScalar(u8, ops_raw, '|');
            while (it.next()) |op_str| {
                if (l.ops.items.len >= cfg.indium_max_ops) break;
                if (op_str.len == 1 and op_str[0] == 'k') {
                    l.ops.append(self.gpa, .{ .clip_clear = {} }) catch {};
                    continue;
                }
                if (op_str.len < 2 or op_str[1] != ',') continue;
                switch (op_str[0]) {
                    'R' => if (parseRoundRect(op_str[2..])) |op| l.ops.append(self.gpa, op) catch {},
                    'D' => if (parseDitherRect(op_str[2..])) |op| l.ops.append(self.gpa, op) catch {},
                    'A' => if (parseDitherArc(op_str[2..])) |op| l.ops.append(self.gpa, op) catch {},
                    'B' => if (parseBloom(op_str[2..])) |op| l.ops.append(self.gpa, op) catch {},
                    'L' => if (parseLine(op_str[2..])) |op| l.ops.append(self.gpa, op) catch {},
                    'T' => self.parseTextOp(l, op_str[2..]),
                    'K' => if (parseClipSet(op_str[2..])) |op| l.ops.append(self.gpa, op) catch {},
                    'F' => if (parseDitherFx(op_str[2..])) |op| l.ops.append(self.gpa, op) catch {},
                    'M' => if (parseMeshOp(op_str[2..])) |op| l.ops.append(self.gpa, op) catch {},
                    'G' => self.parseGlobeOp(l, op_str[2..]),
                    'W' => if (parseSwitchToggle(op_str[2..])) |op| l.ops.append(self.gpa, op) catch {},
                    else => {},
                }
            }
            if (l.globe) |g| g.draw(self.gpa, &l.ops) catch {};
        }

        /// One globe per layer. It replaces the ops before it, so apps can
        /// lead with a still one for a Zinc that doesn't know `G`.
        fn parseGlobeOp(self: *Self, l: *Layer, rest: []const u8) void {
            if (l.globe != null) return;
            const spec = globe_mod.Spec.parse(rest) orelse return;
            l.globe = globe_mod.Globe.create(self.gpa, spec) catch return;
            l.ops.clearRetainingCapacity();
        }

        fn parseTextOp(self: *Self, l: *Layer, rest: []const u8) void {
            // T,x,y,fg_hex,flags,b64_utf8
            var it = std.mem.splitScalar(u8, rest, ',');
            const xs = it.next() orelse return;
            const ys = it.next() orelse return;
            const fgs = it.next() orelse return;
            const fls = it.next() orelse return;
            const b64 = it.next() orelse return;

            const x = std.fmt.parseInt(i32, xs, 10) catch return;
            const y = std.fmt.parseInt(i32, ys, 10) catch return;
            const fg = std.fmt.parseInt(u32, fgs, 16) catch return;
            const fl = std.fmt.parseInt(u8, fls, 10) catch 0;

            const max_dec = base64_mod.decodedLen(b64.len);
            if (max_dec == 0 or max_dec > 4096) return;
            const off: u32 = @intCast(l.text_pool.items.len);
            l.text_pool.ensureTotalCapacity(self.gpa, off + max_dec) catch return;
            const start = l.text_pool.items.len;
            l.text_pool.items.len += max_dec;
            const dec_len = base64_mod.decode(l.text_pool.items[start..], b64) catch {
                l.text_pool.items.len = start;
                return;
            };
            l.text_pool.items.len = start + dec_len;

            l.ops.append(self.gpa, .{ .text = .{
                .x = x,
                .y = y,
                .fg_rgb = fg,
                .bold = (fl & 1) != 0,
                .italic = (fl & 2) != 0,
                .dim = (fl & 4) != 0,
                .text_off = off,
                .text_len = @intCast(@min(dec_len, std.math.maxInt(u16))),
            } }) catch {};
        }
    };
}

fn parseRoundRect(rest: []const u8) ?DrawOp {
    // R,x,y,w,h,rad,fill_hex,fill_op,bd_hex,bd_op,sheen
    var it = std.mem.splitScalar(u8, rest, ',');
    const x = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const y = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const w = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const h = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const rad = std.fmt.parseInt(u8, it.next() orelse "6", 10) catch 6;
    const frgb = std.fmt.parseInt(u32, it.next() orelse "14161D", 16) catch 0x14161D;
    const fop = std.fmt.parseInt(u8, it.next() orelse "255", 10) catch 255;
    const brgb = std.fmt.parseInt(u32, it.next() orelse "282B36", 16) catch 0x282B36;
    const bop = std.fmt.parseInt(u8, it.next() orelse "0", 10) catch 0;
    const sh = std.fmt.parseInt(u8, it.next() orelse "0", 10) catch 0;
    return .{ .round_rect = .{
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .radius = rad,
        .fill_rgb = frgb,
        .fill_op = fop,
        .border_rgb = brgb,
        .border_op = bop,
        .sheen = sh != 0,
    } };
}

fn parseDitherRect(rest: []const u8) ?DrawOp {
    // D,x,y,w,h,rad,c0_hex,c0_op,c1_hex,c1_op,dir(v|h),dither(0|1)[,cell,pattern]
    var it = std.mem.splitScalar(u8, rest, ',');
    const x = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const y = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const w = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const h = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const rad = std.fmt.parseInt(u8, it.next() orelse "0", 10) catch 0;
    const c0 = std.fmt.parseInt(u32, it.next() orelse "6E86FF", 16) catch 0x6E86FF;
    const c0_op = std.fmt.parseInt(u8, it.next() orelse "255", 10) catch 255;
    const c1 = std.fmt.parseInt(u32, it.next() orelse "161922", 16) catch 0x161922;
    const c1_op = std.fmt.parseInt(u8, it.next() orelse "40", 10) catch 40;
    const dir_s = it.next() orelse "v";
    const dith_s = it.next() orelse "1";
    const cell = std.fmt.parseInt(u8, it.next() orelse "3", 10) catch 3;
    const pat = std.fmt.parseInt(u8, it.next() orelse "0", 10) catch 0;
    return .{ .dither_rect = .{
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .radius = rad,
        .c0_rgb = c0,
        .c0_op = c0_op,
        .c1_rgb = c1,
        .c1_op = c1_op,
        .dir = if (std.mem.eql(u8, dir_s, "h")) .horizontal else .vertical,
        .dither = !std.mem.eql(u8, dith_s, "0"),
        .cell = @max(1, @min(8, cell)),
        .pattern = pat,
    } };
}

fn parseDitherArc(rest: []const u8) ?DrawOp {
    // A,cx,cy,r0,r1,a0,a1,c0_hex,c0_op,c1_hex,c1_op,dither[,cell]
    var it = std.mem.splitScalar(u8, rest, ',');
    const cx = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const cy = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const r0 = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
    const r1 = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
    const a0 = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
    const a1 = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
    const c0 = std.fmt.parseInt(u32, it.next() orelse "38BDF8", 16) catch 0x38BDF8;
    const c0_op = std.fmt.parseInt(u8, it.next() orelse "255", 10) catch 255;
    const c1 = std.fmt.parseInt(u32, it.next() orelse "0F172A", 16) catch 0x0F172A;
    const c1_op = std.fmt.parseInt(u8, it.next() orelse "90", 10) catch 90;
    const dith_s = it.next() orelse "1";
    const cell = std.fmt.parseInt(u8, it.next() orelse "3", 10) catch 3;
    return .{ .dither_arc = .{
        .cx = cx,
        .cy = cy,
        .r_inner = r0,
        .r_outer = r1,
        .a0_deg = a0,
        .a1_deg = a1,
        .c0_rgb = c0,
        .c0_op = c0_op,
        .c1_rgb = c1,
        .c1_op = c1_op,
        .dither = !std.mem.eql(u8, dith_s, "0"),
        .cell = @max(1, @min(8, cell)),
    } };
}

fn parseBloom(rest: []const u8) ?DrawOp {
    // B,x,y,w,h,rad,rgb,op,spread
    var it = std.mem.splitScalar(u8, rest, ',');
    const x = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const y = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const w = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const h = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const rad = std.fmt.parseInt(u8, it.next() orelse "8", 10) catch 8;
    const rgb = std.fmt.parseInt(u32, it.next() orelse "6E8BFF", 16) catch 0x6E8BFF;
    const op = std.fmt.parseInt(u8, it.next() orelse "90", 10) catch 90;
    const spread = std.fmt.parseInt(u8, it.next() orelse "8", 10) catch 8;
    return .{ .bloom = .{
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .radius = rad,
        .rgb = rgb,
        .op = op,
        .spread = spread,
    } };
}

fn parseLine(rest: []const u8) ?DrawOp {
    // L,x,y,w,h,rgb,op
    var it = std.mem.splitScalar(u8, rest, ',');
    const x = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const y = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const w = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const h = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const rgb = std.fmt.parseInt(u32, it.next() orelse "262832", 16) catch 0x262832;
    const op = std.fmt.parseInt(u8, it.next() orelse "255", 10) catch 255;
    return .{ .line = .{ .x = x, .y = y, .w = w, .h = h, .rgb = rgb, .op = op } };
}

fn parseClipSet(rest: []const u8) ?DrawOp {
    // K,x,y,w,h,r,vx,vw
    var it = std.mem.splitScalar(u8, rest, ',');
    const x = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const y = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const w = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const h = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const rad = std.fmt.parseInt(u8, it.next() orelse "0", 10) catch 0;
    const vx = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const vw = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    return .{ .clip_set = .{ .x = x, .y = y, .w = w, .h = h, .radius = rad, .vis_x = vx, .vis_w = vw } };
}

fn parseDitherFx(rest: []const u8) ?DrawOp {
    // F,x,y,w,h,r,cell,rgb,kind,t,px,py,strength
    var it = std.mem.splitScalar(u8, rest, ',');
    const x = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const y = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const w = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const h = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const rad = std.fmt.parseInt(u8, it.next() orelse "0", 10) catch 0;
    const cell = std.fmt.parseInt(u8, it.next() orelse "2", 10) catch 2;
    const rgb = std.fmt.parseInt(u32, it.next() orelse "FFFFFF", 16) catch 0xFFFFFF;
    const kind = std.fmt.parseInt(u8, it.next() orelse "0", 10) catch 0;
    const t = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
    const px = std.fmt.parseInt(i32, it.next() orelse "0", 10) catch 0;
    const py = std.fmt.parseInt(i32, it.next() orelse "0", 10) catch 0;
    const str = std.fmt.parseFloat(f32, it.next() orelse "0.7") catch 0.7;
    return .{ .dither_fx = .{
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .radius = rad,
        .cell = @max(1, @min(8, cell)),
        .rgb = rgb,
        .kind = kind,
        .t = t,
        .px = px,
        .py = py,
        .strength = str,
    } };
}

fn parseMeshOp(rest: []const u8) ?DrawOp {
    // M,x,y,w,h,yaw,pitch,zoom,accent_hex,anim
    var it = std.mem.splitScalar(u8, rest, ',');
    const x = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const y = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const w = std.fmt.parseInt(i32, it.next() orelse "0", 10) catch 0;
    const h = std.fmt.parseInt(i32, it.next() orelse "0", 10) catch 0;
    const yaw = std.fmt.parseFloat(f32, it.next() orelse "180") catch 180;
    const pitch = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0;
    const zoom = std.fmt.parseFloat(f32, it.next() orelse "1") catch 1;
    const accent = std.fmt.parseInt(u32, it.next() orelse "7e8aff", 16) catch 0x7E8AFF;
    const anim = it.next() orelse "";
    var buf: [24]u8 = @splat(0);
    const n = @min(anim.len, buf.len);
    @memcpy(buf[0..n], anim[0..n]);
    return .{ .mesh = .{
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .yaw_deg = yaw,
        .pitch_deg = pitch,
        .zoom = zoom,
        .accent_rgb = accent,
        .anim_buf = buf,
        .anim_len = @intCast(n),
    } };
}

fn parseSwitchToggle(rest: []const u8) ?DrawOp {
    // W,x,y,w,h,r,cell,ink_hex,light_hex,dark_hex,hovered,checked,slot
    var it = std.mem.splitScalar(u8, rest, ',');
    const x = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const y = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    const w = std.fmt.parseInt(i32, it.next() orelse "54", 10) catch 54;
    const h = std.fmt.parseInt(i32, it.next() orelse "30", 10) catch 30;
    const rad = std.fmt.parseInt(u8, it.next() orelse "10", 10) catch 10;
    const cell = std.fmt.parseInt(u8, it.next() orelse "2", 10) catch 2;
    const ink = std.fmt.parseInt(u32, it.next() orelse "828EFF", 16) catch 0x828EFF;
    const light = std.fmt.parseInt(u32, it.next() orelse "C6CCFF", 16) catch 0xC6CCFF;
    const dark = std.fmt.parseInt(u32, it.next() orelse "3A4085", 16) catch 0x3A4085;
    const hov = std.fmt.parseInt(u8, it.next() orelse "0", 10) catch 0;
    const chk = std.fmt.parseInt(u8, it.next() orelse "0", 10) catch 0;
    const slot = std.fmt.parseInt(u8, it.next() orelse "0", 10) catch 0;
    return .{ .switch_toggle = .{
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .radius = rad,
        .cell = @max(1, @min(8, cell)),
        .ink_rgb = ink,
        .light_rgb = light,
        .dark_rgb = dark,
        .hovered = hov != 0,
        .checked = chk != 0,
        .slot = @min(3, slot),
    } };
}

pub fn formatQueryReply(buf: []u8, cw: i32, ch: i32, win_w: i32, win_h: i32, max_layers: u16) []const u8 {
    return std.mem.print(
        buf,
        "\x1b_I;ok;ver=1;cw={d};ch={d};w={d};h={d};max={d}\x1b\\",
        .{ cw, ch, win_w, win_h, max_layers },
    ) catch &.{};
}

pub fn formatEventDone(buf: []u8, id: u16) []const u8 {
    return std.mem.print(buf, "\x1b_I;e;id={d};t=done\x1b\\", .{id}) catch &.{};
}

pub fn formatEventDismiss(buf: []u8, id: u16) []const u8 {
    return std.mem.print(buf, "\x1b_I;e;id={d};t=dismiss\x1b\\", .{id}) catch &.{};
}

pub fn formatEventPointer(buf: []u8, id: u16, kind: []const u8, lx: i32, ly: i32, btn: u8, mods: u8) []const u8 {
    return std.mem.print(
        buf,
        "\x1b_I;e;id={d};t={s};x={d};y={d};b={d};m={d}\x1b\\",
        .{ id, kind, lx, ly, btn, mods },
    ) catch &.{};
}

pub fn formatEventWheel(buf: []u8, id: u16, lx: i32, ly: i32, delta: i32, mods: u8) []const u8 {
    return std.mem.print(
        buf,
        "\x1b_I;e;id={d};t=wheel;x={d};y={d};d={d};m={d}\x1b\\",
        .{ id, lx, ly, delta, mods },
    ) catch &.{};
}

pub fn formatEventTick(buf: []u8, now_ms: i64, win_w: i32, win_h: i32) []const u8 {
    return std.mem.print(
        buf,
        "\x1b_I;e;t=tick;ms={d};w={d};h={d}\x1b\\",
        .{ now_ms, win_w, win_h },
    ) catch &.{};
}

pub fn formatEventResize(buf: []u8, win_w: i32, win_h: i32, cw: i32, ch: i32) []const u8 {
    return std.mem.print(
        buf,
        "\x1b_I;e;t=resize;w={d};h={d};cw={d};ch={d}\x1b\\",
        .{ win_w, win_h, cw, ch },
    ) catch &.{};
}

test "indium protocol parses query, set with ops, and delete lifecycle" {
    var reg = Registry(.{}).init(std.testing.allocator);
    defer reg.deinit();

    try std.testing.expect(reg.dispatch("I;q"));
    try std.testing.expect(reg.query_pending);

    // Set layer 1 with initial clip_h=0 -> target 160 and 2 ops (rect + text "Hi").
    try std.testing.expect(reg.dispatch("I;s;id=1;pw=200;ph=160;from_ch=0;ch=160;dy=10;from_dy=0;curve=spring|R,4,4,192,32,6,1a1d28,255,30364a,255,1|T,12,12,DCDCCC,1,SGk="));
    const l = reg.findLayer(1).?;
    try std.testing.expectEqual(@as(u16, 200), l.pw);
    try std.testing.expectEqual(@as(u16, 160), l.ph);
    try std.testing.expectEqual(@as(usize, 2), l.ops.items.len);
    try std.testing.expectEqualStrings("Hi", l.textSlice(l.ops.items[1].text.text_off, l.ops.items[1].text.text_len));
    try std.testing.expect(!reg.settled());

    // Delete with slide_up exit keeps layer alive until settled.
    try std.testing.expect(reg.dispatch("I;d;id=1;exit=slide_up;dur=80"));
    try std.testing.expect(reg.findLayer(1).?.exiting);

    var ms: i64 = 1000;
    var n: usize = 0;
    while (reg.findLayer(1) != null and n < 200) : (n += 1) {
        ms += 8;
        reg.step(ms);
    }
    try std.testing.expect(reg.findLayer(1) == null);
    try std.testing.expectEqual(@as(usize, 1), reg.finished_exits.items.len);
    try std.testing.expectEqual(@as(u16, 1), reg.finished_exits.items[0]);
}

test "ordinary layers stay small: pet state is lazy" {
    // PetState is ~392B; embedding it would nearly double Layer.
    // Guard the lazy design: ordinary layers pay one pointer.
    try std.testing.expect(@sizeOf(Layer) < 512);
    try std.testing.expect(@sizeOf(PetState) > @sizeOf(Layer) / 2);
}

test "scrollback-anchored layer pauses off-screen, pre-warms at margin, and reaps on drop" {
    var reg = Registry(.{}).init(std.testing.allocator);
    defer reg.deinit();

    // Anchor at sb_len=10, ay=2 -> scroll_abs_row=12, height=100px (5 rows at ch=20).
    try std.testing.expect(reg.dispatchAt("I;s;id=7;ax=0;ay=2;pw=300;ph=100;scroll=1;look=1|M,0,0,100,100,180,0,1,dcdccc,idle", 10, false));
    try std.testing.expect(!reg.anyOverlay());
    try std.testing.expect(reg.anyLookAtCursor());

    // Initially visible on screen (view_top=10, eff_ay=2, y=40..140 inside win_h=400).
    reg.updateVisibility(0, 20, 0, 400, 10, 0, false);
    const l = reg.findLayer(7).?;
    try std.testing.expectEqual(@as(usize, 12), l.scroll_abs_row);
    try std.testing.expectEqual(@as(i32, 2), l.eff_ay);
    try std.testing.expect(l.visible);
    try std.testing.expect(l.prewarm);
    try std.testing.expect(reg.anyPrewarm());

    // Look-at steers toward pointer on the right without mutating zoom.
    reg.updateLookAt(0, 0, 10, 20, 400, 90, true);
    const p = l.pet.?;
    try std.testing.expect(p.look_target_yaw > 10.0);
    try std.testing.expectEqual(@as(f32, 1.0), p.player.zoom);
    reg.step(1000);
    reg.step(1016);
    try std.testing.expect(p.player.look_yaw_deg > 0.0);

    // Scroll 12 rows past the layer: view_top=22 -> eff_ay=-10, y=-200, y1=-100 < -40 margin.
    reg.updateVisibility(0, 20, 0, 400, 22, 0, false);
    try std.testing.expect(!l.visible);
    try std.testing.expect(!l.prewarm);
    try std.testing.expect(!reg.anyPrewarm());

    // Scroll back within 2-row lookahead margin (view_top=18 -> eff_ay=-6, y=-120, y1=-20 > -40).
    reg.updateVisibility(0, 20, 0, 400, 18, 0, false);
    try std.testing.expect(!l.visible);
    try std.testing.expect(l.prewarm);
    try std.testing.expect(reg.anyPrewarm());

    // Entering alt-screen hides primary-screen scroll layers completely.
    reg.updateVisibility(0, 20, 0, 400, 10, 0, true);
    try std.testing.expect(!l.visible);
    try std.testing.expect(!l.prewarm);

    // Scrollback wrap eviction reaps the layer once its anchor row drops.
    reg.onScrollbackDrop(10);
    try std.testing.expectEqual(@as(usize, 2), reg.findLayer(7).?.scroll_abs_row);
    reg.onScrollbackDrop(3);
    try std.testing.expect(reg.findLayer(7) == null);
}

test "globe op replaces its fallback, turns, and stops off-screen" {
    const config: config_mod.Config = .{};
    const gpa = std.testing.allocator;
    var reg = Registry(config).init(gpa);
    defer reg.deinit();
    try std.testing.expect(reg.dispatch("I;s;id=5;pw=200;ph=200|L,1,1,1,1,ffffff,255|G,0,0,2,30,0,18,6,0,0,ffffff,255,ffffff,158,ffffff,178|L,9,9,1,1,ffffff,255"));
    const l = reg.findLayer(5).?;
    try std.testing.expectEqual(l.globe.?.op_count + 1, l.ops.items.len);
    try std.testing.expectEqual(@as(i32, 9), l.ops.items[l.ops.items.len - 1].line.x);
    try std.testing.expect(!reg.settled());
    const spin = l.globe.?.spec.spin_deg;
    reg.step(1000);
    reg.step(1050);
    try std.testing.expect(l.globe.?.spec.spin_deg != spin);
    l.prewarm = false;
    const parked = l.globe.?.spec.spin_deg;
    reg.step(1100);
    try std.testing.expectEqual(parked, l.globe.?.spec.spin_deg);
    // New ops without a globe drop it.
    _ = reg.dispatch("I;s;id=5|L,1,1,1,1,ffffff,255");
    try std.testing.expect(reg.findLayer(5).?.globe == null);
}

test "eraseDisplay drops visible scroll layers, preserves scrollback on 2J, and wipes all on 3J" {
    var reg = Registry(.{}).init(std.testing.allocator);
    defer reg.deinit();
    reg.last_ch = 20;

    // Layer 1: completely in scrollback (rows 0..5, sb_len=20).
    try std.testing.expect(reg.dispatchAt("I;s;id=1;ay=0;pw=100;ph=100;scroll=1", 0, false));
    // Layer 2: straddles scrollback and live screen (rows 17..22, sb_len=20).
    try std.testing.expect(reg.dispatchAt("I;s;id=2;ay=0;pw=100;ph=100;scroll=1", 17, false));
    // Layer 3: on the live screen (rows 22..27, sb_len=20).
    try std.testing.expect(reg.dispatchAt("I;s;id=3;ay=2;pw=100;ph=100;scroll=1", 20, false));
    // Layer 4: non-scroll overlay (must survive 2J/3J).
    try std.testing.expect(reg.dispatchAt("I;s;id=4;ay=0;pw=100;ph=100", 20, false));

    const seq0 = reg.cleared_seq;
    // CSI 0J from a prompt below layer 3 leaves layer 3 alone.
    reg.onEraseFromRow(20, false, 8, 0);
    try std.testing.expect(reg.findLayer(3) != null);
    try std.testing.expectEqual(seq0, reg.cleared_seq);

    // CSI 2J clears layers 2 and 3 (overlapping live screen), keeps 1 (scrollback) and 4 (overlay).
    reg.onEraseDisplay(20, false, false);
    try std.testing.expect(reg.findLayer(1) != null);
    try std.testing.expect(reg.findLayer(2) == null);
    try std.testing.expect(reg.findLayer(3) == null);
    try std.testing.expect(reg.findLayer(4) != null);
    try std.testing.expect(reg.cleared_seq != seq0);

    // CSI 3J (with scrollback clear) removes layer 1 too, keeps overlay 4.
    const seq1 = reg.cleared_seq;
    reg.onEraseDisplay(20, false, true);
    try std.testing.expect(reg.findLayer(1) == null);
    try std.testing.expect(reg.findLayer(4) != null);
    try std.testing.expect(reg.cleared_seq != seq1);

    // CSI 0J from (0, 0) acts like CSI 2J for visible scroll layers.
    try std.testing.expect(reg.dispatchAt("I;s;id=5;ay=0;pw=100;ph=100;scroll=1", 10, false));
    reg.onEraseFromRow(10, false, 0, 0);
    try std.testing.expect(reg.findLayer(5) == null);

    // clearAlt preserves primary scroll layers while removing alt layers and overlays.
    try std.testing.expect(reg.dispatchAt("I;s;id=6;ay=0;pw=100;ph=100;scroll=1", 10, false));
    try std.testing.expect(reg.dispatchAt("I;s;id=7;ay=0;pw=100;ph=100;scroll=1", 0, true));
    reg.clearAlt();
    try std.testing.expect(reg.findLayer(6) != null);
    try std.testing.expect(reg.findLayer(7) == null);
    try std.testing.expect(reg.findLayer(4) == null);
    try std.testing.expect(!reg.anyOverlay());
}
