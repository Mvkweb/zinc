//! Indium 3D pet engine: Blockbench pet model, animation evaluator,
//! binary blob codec, orthographic framing, and a software triangle
//! rasterizer (CPU fallback + headless captures).
//!
//! Copyright (c) 2026 Mvkweb — part of zinc (MIT).
//!
//! Model space matches the converted `pet.json` bundles produced by
//! `bbmodel_to_pet.py`: bone-local vertices, bone pivots relative to their
//! parent, ZYX Euler rotations in degrees, UVs already flipped to GL
//! convention (v=1 is the top of the image). Framing follows PetRig.qml:
//! normalize to 24 units tall, ground at Y=0, Blockbench front faces -Z so
//! yaw=180 faces a +Z camera.
//!
//! Blob format v1 (little-endian, streamed by cursor reads/writes):
//!   magic "ZPK1", u32 version=1, u32 counts x6 (bones, parts, verts,
//!   indices, materials, anims), bounds_min[3]f32, bounds_max[3]f32,
//!   height f32, id[32]u8, name[32]u8,
//!   bones   { parent i32, name[32]u8, rest_pos[3]f32, rest_rot[3]f32 }*n
//!   parts   { bone, material, vert_start, vert_count, idx_start,
//!             idx_count : u32 }*n
//!   verts   { pos[3], norm[3], uv[2] : f32 }*n
//!   indices u32*n
//!   materials { png_len u32, unlit u8, pad[3] }*n then png bytes*each
//!   anims   { name[32]u8, length f32, loop u8, pad[3], num_tracks u32,
//!             tracks { bone u32, chan_mask u8, pad[3],
//!               channels[m]: num_keys u32,
//!                 keys { t f32, interp u8, pad[3], v[3]f32 } } }*n
//! Untrusted (arrives over PTY APC): every count/range is validated
//! against hard caps and the remaining byte length before allocation.

const std = @import("std");
const png_mod = @import("../util/png.zig");

pub const Vec3 = [3]f32;
pub const Mat4 = [16]f32; // column-major

pub const Bone = struct {
    name: []const u8,
    parent: i32 = -1,
    rest_pos: Vec3 = .{ 0, 0, 0 },
    rest_rot: Vec3 = .{ 0, 0, 0 }, // degrees, ZYX
};

pub const Vert = struct {
    pos: Vec3,
    norm: Vec3,
    uv: [2]f32,
};

pub const Part = struct {
    bone: u32,
    material: u32,
    vert_start: u32,
    vert_count: u32,
    idx_start: u32,
    idx_count: u32,
};

pub const Material = struct {
    png: []u8 = &.{},
    unlit: bool = false,

    // Decoded RGBA, image-top row first.
    rgba: []u8 = &.{},
    tex_w: u32 = 0,
    tex_h: u32 = 0,

    pub fn deinit(
        self: *Material,
        gpa: std.mem.Allocator,
    ) void {
        gpa.free(self.png);
        gpa.free(self.rgba);

        self.* = .{};
    }
};

pub const Interp = enum(u8) { linear = 0, catmullrom = 1, step = 2 };

pub const Key = struct {
    t: f32,
    interp: Interp = .linear,
    v: Vec3,
};

pub const Channel = struct {
    keys: []Key,
};

pub const Track = struct {
    bone: u32 = 0,

    position: ?Channel = null,
    rotation: ?Channel = null,
    scale: ?Channel = null,

    pub fn deinit(
        self: *Track,
        gpa: std.mem.Allocator,
    ) void {
        if (self.position) |channel| {
            gpa.free(channel.keys);
        }

        if (self.rotation) |channel| {
            gpa.free(channel.keys);
        }

        if (self.scale) |channel| {
            gpa.free(channel.keys);
        }

        self.* = .{};
    }
};

pub const Anim = struct {
    name: []const u8 = "",

    length: f32 = 1,
    loop: bool = true,

    /// Derived locally by computeFitBounds.
    /// Not serialized in ZPK1.
    fit_min: Vec3 = .{ -8, 0, -8 },
    fit_max: Vec3 = .{ 8, 24, 8 },

    tracks: []Track = &.{},
    /// Prepared bone -> track index (see Model.prepareTrackIndex);
    /// empty on borrowed fixtures, where lookup falls back to linear.
    track_by_bone: []u16 = &.{},

    pub fn deinit(
        self: *Anim,
        gpa: std.mem.Allocator,
    ) void {
        for (self.tracks) |*track| {
            track.deinit(gpa);
        }

        gpa.free(self.track_by_bone);
        gpa.free(self.tracks);
        gpa.free(self.name);

        self.* = .{};
    }
};

pub const Model = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    bounds_min: Vec3 = .{ -8, 0, -8 },
    bounds_max: Vec3 = .{ 8, 24, 8 },
    height: f32 = 24,
    bones: []Bone = &.{},
    parts: []Part = &.{},
    verts: []Vert = &.{},
    indices: []u32 = &.{},
    materials: []Material = &.{},
    anims: []Anim = &.{},

    pub fn deinit(
        self: *Model,
        gpa: std.mem.Allocator,
    ) void {
        for (self.bones) |bone| {
            gpa.free(bone.name);
        }

        gpa.free(self.bones);

        gpa.free(self.parts);
        gpa.free(self.verts);
        gpa.free(self.indices);

        for (self.materials) |*material| {
            material.deinit(gpa);
        }

        gpa.free(self.materials);

        for (self.anims) |*anim| {
            anim.deinit(gpa);
        }

        gpa.free(self.anims);

        gpa.free(self.id);
        gpa.free(self.name);

        self.* = .{};
    }

    /// Decode every material PNG into RGBA bytes (empty png -> 1x1 white).
    pub fn ensureDecoded(self: *Model, gpa: std.mem.Allocator) !void {
        for (self.materials) |*m| {
            if (m.tex_w > 0 and m.rgba.len > 0) continue;
            if (m.png.len == 0) {
                m.rgba = try gpa.dupe(u8, &.{ 0xFF, 0xFF, 0xFF, 0xFF });
                m.tex_w = 1;
                m.tex_h = 1;
                continue;
            }
            const dec = png_mod.decodeRgba(gpa, m.png, 1 << 20) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return error.InvalidTexture;
            };
            defer gpa.free(dec.pixels);
            const n: usize = @intCast(@as(u64, dec.w) * dec.h);
            m.rgba = try gpa.alloc(u8, n * 4);
            for (dec.pixels, 0..) |px, i| {
                m.rgba[i * 4 + 0] = @intCast((px >> 16) & 0xFF);
                m.rgba[i * 4 + 1] = @intCast((px >> 8) & 0xFF);
                m.rgba[i * 4 + 2] = @intCast(px & 0xFF);
                m.rgba[i * 4 + 3] = @intCast((px >> 24) & 0xFF);
            }
            m.tex_w = dec.w;
            m.tex_h = dec.h;
        }
    }

    pub fn findAnim(self: *const Model, name: []const u8) ?u32 {
        for (self.anims, 0..) |a, i| {
            if (std.mem.eql(u8, a.name, name)) return @intCast(i);
        }
        return null;
    }

    /// Fill each animation's `fit_min`/`fit_max` envelope by sampling it
    /// and unioning the posed vertices (starting from the rest bounds).
    /// Rest bounds alone under-size animation extremes (idle hat swing,
    /// walk stride), which clipped against the mesh viewport in the live
    /// Indium path. `frameMatrices` fits the active anim's envelope.
    ///
    /// Sampling is approximate: uniform samples plus authored keyframe
    /// times. Padding reduces framing changes but does not guarantee
    /// containment between samples (fast excursions and interpolation
    /// overshoot can exceed the sampled envelope).
    pub fn computeFitBounds(
        self: *Model,
        gpa: std.mem.Allocator,
    ) void {
        self.tryComputeFitBounds(gpa) catch return;
    }

    pub fn tryComputeFitBounds(
        self: *Model,
        gpa: std.mem.Allocator,
    ) std.mem.Allocator.Error!void {
        if (self.bones.len == 0 or
            self.parts.len == 0 or
            self.anims.len == 0)
        {
            return;
        }

        const world = try gpa.alloc(
            Mat4,
            self.bones.len,
        );
        defer gpa.free(world);

        for (self.anims, 0..) |*anim, ai| {
            var mn = self.bounds_min;
            var mx = self.bounds_max;

            const len: f32 = if (anim.length > 0)
                anim.length
            else
                1.0;

            const steps_f = std.math.clamp(
                @ceil(len * 24.0),
                @as(f32, 8),
                @as(f32, 96),
            );

            const steps: u32 = @intFromFloat(steps_f);

            var si: u32 = 0;

            while (si <= steps) : (si += 1) {
                const t =
                    len *
                    @as(f32, @floatFromInt(si)) /
                    @as(f32, @floatFromInt(steps));

                evalWorld(
                    self,
                    @intCast(ai),
                    t,
                    null,
                    0,
                    1,
                    world,
                );

                unionPosed(
                    self,
                    world,
                    &mn,
                    &mx,
                );
            }

            // Authored keyframe times: uniform sampling alone can
            // miss a short excursion between samples. Budget-capped
            // so pathological keyframe counts stay bounded.
            var key_samples: usize = 0;
            keys_loop: for (anim.tracks) |track| {
                const channels = [_]?Channel{ track.position, track.rotation, track.scale };
                for (channels) |maybe_ch| {
                    const ch = maybe_ch orelse continue;
                    for (ch.keys) |key| {
                        if (key_samples >= 8192) break :keys_loop;
                        const t = std.math.clamp(key.t, 0, len);
                        evalWorld(self, @intCast(ai), t, null, 0, 1, world);
                        unionPosed(self, world, &mn, &mx);
                        key_samples += 1;
                    }
                }
            }

            anim.fit_min = mn;
            anim.fit_max = mx;
        }
    }

    /// Build per-animation bone->track index tables (u16 track
    /// indices, maxInt(u16) = no track; first track for a bone wins,
    /// matching linear-search semantics). Derived data only — never
    /// serialized. Safe to call repeatedly (old tables freed).
    pub fn prepareTrackIndex(self: *Model, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
        for (self.anims) |*anim| {
            const table = try gpa.alloc(u16, self.bones.len);
            errdefer gpa.free(table);
            @memset(table, std.math.maxInt(u16));
            for (anim.tracks, 0..) |*track, ti| {
                const bone: usize = track.bone;
                if (bone < table.len and table[bone] == std.math.maxInt(u16)) {
                    table[bone] = @intCast(ti);
                }
            }
            if (anim.track_by_bone.len > 0) gpa.free(anim.track_by_bone);
            anim.track_by_bone = table;
        }
    }

    /// Derive rest bounds + height from the actual bone hierarchy:
    /// evaluate the rest pose and union every part's world-space
    /// vertices. Raw cube/bone-local bounds ignore parent transforms,
    /// pivots, and rotations. Falls back to existing bounds/height
    /// when no geometry contributes. Fallible (scratch alloc).
    pub fn computeRestBounds(
        self: *Model,
        gpa: std.mem.Allocator,
    ) std.mem.Allocator.Error!void {
        if (self.bones.len == 0 or self.parts.len == 0 or self.verts.len == 0) return;
        const world = try gpa.alloc(Mat4, self.bones.len);
        defer gpa.free(world);
        evalWorld(self, null, 0, null, 0, 1, world);
        var mn: Vec3 = .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) };
        var mx: Vec3 = .{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
        unionPosed(self, world, &mn, &mx);
        if (!std.math.isFinite(mn[0]) or !std.math.isFinite(mx[0])) return;
        self.bounds_min = mn;
        self.bounds_max = mx;
        const h = mx[1] - mn[1];
        self.height = if (std.math.isFinite(h) and h >= 1.0) h else 24;
    }
};

/// Union the posed vertex positions of every part into `mn`/`mx`.
fn unionPosed(model: *const Model, world: []const Mat4, mn: *Vec3, mx: *Vec3) void {
    for (model.parts) |part| {
        const bone: usize = part.bone;
        if (bone >= world.len) continue;
        const start: usize = part.vert_start;
        if (start >= model.verts.len) continue;
        const end = @min(model.verts.len, start + @as(usize, part.vert_count));
        for (model.verts[start..end]) |v| {
            const p = transformPoint(world[bone], v.pos);
            for (0..3) |i| {
                if (p[i] < mn[i]) mn[i] = p[i];
                if (p[i] > mx[i]) mx[i] = p[i];
            }
        }
    }
}

// ---------------------------------------------------------------- matrices

pub fn matIdentity() Mat4 {
    return .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
}

/// a * b (b applied first), column-major.
pub fn matMul(a: Mat4, b: Mat4) Mat4 {
    var out: Mat4 = undefined;
    for (0..4) |c| {
        for (0..4) |r| {
            var s: f32 = 0;
            for (0..4) |k| s += a[k * 4 + r] * b[c * 4 + k];
            out[c * 4 + r] = s;
        }
    }
    return out;
}

pub fn matTranslation(x: f32, y: f32, z: f32) Mat4 {
    var m = matIdentity();
    m[12] = x;
    m[13] = y;
    m[14] = z;
    return m;
}

pub fn matScale(s: f32) Mat4 {
    var m = matIdentity();
    m[0] = s;
    m[5] = s;
    m[10] = s;
    return m;
}

/// Rotation Rz(rz) * Ry(ry) * Rx(rx) from degrees — matches Blockbench
/// Euler ZYX and BoneNode.qml's quaternion composition.
pub fn eulerZYXdeg(rx_deg: f32, ry_deg: f32, rz_deg: f32) Mat4 {
    const d = std.math.pi / 180.0;
    const cx = @cos(rx_deg * d);
    const sx = @sin(rx_deg * d);
    const cy = @cos(ry_deg * d);
    const sy = @sin(ry_deg * d);
    const cz = @cos(rz_deg * d);
    const sz = @sin(rz_deg * d);
    // Row-major R = Rz*Ry*Rx, stored column-major (m[c*4+r] = R[r][c]).
    return .{
        cz * cy,                sz * cy,                -sy,     0,
        cz * sy * sx - sz * cx, sz * sy * sx + cz * cx, cy * sx, 0,
        cz * sy * cx + sz * sx, sz * sy * cx - cz * sx, cy * cx, 0,
        0,                      0,                      0,       1,
    };
}

pub fn transformPoint(m: Mat4, v: Vec3) Vec3 {
    const x = m[0] * v[0] + m[4] * v[1] + m[8] * v[2] + m[12];
    const y = m[1] * v[0] + m[5] * v[1] + m[9] * v[2] + m[13];
    const z = m[2] * v[0] + m[6] * v[1] + m[10] * v[2] + m[14];
    const w = m[3] * v[0] + m[7] * v[1] + m[11] * v[2] + m[15];
    if (w != 0 and w != 1) return .{ x / w, y / w, z / w };
    return .{ x, y, z };
}

pub fn transformDir(m: Mat4, v: Vec3) Vec3 {
    return .{
        m[0] * v[0] + m[4] * v[1] + m[8] * v[2],
        m[1] * v[0] + m[5] * v[1] + m[9] * v[2],
        m[2] * v[0] + m[6] * v[1] + m[10] * v[2],
    };
}

fn orthoProj(half_w: f32, half_h: f32, half_d: f32) Mat4 {
    var m = matIdentity();
    m[0] = 1.0 / half_w;
    m[5] = 1.0 / half_h;
    // View +Z (toward camera) -> smaller NDC z (nearer). Depth range
    // follows the projected bounds (see frameWithBounds), never zoom:
    // zooming must not clip geometry in Z.
    m[10] = -1.0 / @max(half_d, 0.001);
    return m;
}

/// Projected half-extents of an axis-aligned box under rotation `rot`:
/// `|R| * half` (componentwise abs). Single source of truth for XY
/// fit and Z depth — follows whatever rotation eulerZYXdeg builds.
fn projectedHalfExtents(rot: Mat4, half: Vec3) Vec3 {
    return .{
        @abs(rot[0]) * half[0] + @abs(rot[4]) * half[1] + @abs(rot[8]) * half[2],
        @abs(rot[1]) * half[0] + @abs(rot[5]) * half[1] + @abs(rot[9]) * half[2],
        @abs(rot[2]) * half[0] + @abs(rot[6]) * half[1] + @abs(rot[10]) * half[2],
    };
}

/// Normal matrix for `m`: upper 3x3 = inverse-transpose of m's linear
/// part (cofactor matrix / determinant), translation zeroed. Correct
/// for rotations (reduces to the rotation itself), uniform and
/// nonuniform scale, and reflection (det sign included). Consumers
/// normalize the result, so magnitude is irrelevant. Singular or
/// near-singular input (|det| < 1e-12, e.g. authored zero scale)
/// falls back to identity — always finite, never NaN/Inf.
fn normalMatrix(m: Mat4) Mat4 {
    // m[r][c] lives at m[c*4+r] (column-major). Cofactors C[r][c]:
    const c00 = m[5] * m[10] - m[9] * m[6];
    const c01 = -(m[1] * m[10] - m[9] * m[2]);
    const c02 = m[1] * m[6] - m[5] * m[2];
    const c10 = -(m[4] * m[10] - m[8] * m[6]);
    const c11 = m[0] * m[10] - m[8] * m[2];
    const c12 = -(m[0] * m[6] - m[4] * m[2]);
    const c20 = m[4] * m[9] - m[8] * m[5];
    const c21 = -(m[0] * m[9] - m[8] * m[1]);
    const c22 = m[0] * m[5] - m[4] * m[1];
    const det = m[0] * c00 + m[4] * c01 + m[8] * c02;
    var out = matIdentity();
    if (@abs(det) < 1e-12) return out;
    const inv = 1.0 / det;
    // out[c*4+r] = C[r][c] * inv (inverse-transpose = cofactor/det).
    out[0] = c00 * inv;
    out[1] = c10 * inv;
    out[2] = c20 * inv;
    out[4] = c01 * inv;
    out[5] = c11 * inv;
    out[6] = c21 * inv;
    out[8] = c02 * inv;
    out[9] = c12 * inv;
    out[10] = c22 * inv;
    return out;
}

// ------------------------------------------------------------ anim sampling

fn catmullRom(p0: f32, p1: f32, p2: f32, p3: f32, t: f32) f32 {
    const t2 = t * t;
    const t3 = t2 * t;
    return 0.5 * ((2 * p1) + (-p0 + p2) * t + (2 * p0 - 5 * p1 + 4 * p2 - p3) * t2 + (-p0 + 3 * p1 - 3 * p2 + p3) * t3);
}

/// Port of AnimEval.js sampleChannel: linear / catmullrom / step.
pub fn sampleChannel(keys: []const Key, time: f32) ?Vec3 {
    const n = keys.len;
    if (n == 0) return null;
    if (n == 1 or time <= keys[0].t) return keys[0].v;
    if (time >= keys[n - 1].t) return keys[n - 1].v;

    var lo: usize = 0;
    var hi: usize = n - 1;
    while (lo + 1 < hi) {
        const mid = (lo + hi) >> 1;
        if (keys[mid].t <= time) lo = mid else hi = mid;
    }
    const k1 = keys[lo];
    const k2 = keys[lo + 1];
    if (k1.interp == .step) return k1.v;

    const span = k2.t - k1.t;
    const u = if (span > 1e-6) (time - k1.t) / span else 0;

    if (k1.interp == .catmullrom or k2.interp == .catmullrom) {
        const k0 = keys[@max(0, lo -| 1)];
        const k3 = keys[@min(n - 1, lo + 2)];
        return .{
            catmullRom(k0.v[0], k1.v[0], k2.v[0], k3.v[0], u),
            catmullRom(k0.v[1], k1.v[1], k2.v[1], k3.v[1], u),
            catmullRom(k0.v[2], k1.v[2], k2.v[2], k3.v[2], u),
        };
    }
    return .{
        k1.v[0] + (k2.v[0] - k1.v[0]) * u,
        k1.v[1] + (k2.v[1] - k1.v[1]) * u,
        k1.v[2] + (k2.v[2] - k1.v[2]) * u,
    };
}

fn wrapTime(anim: Anim, t: f32) f32 {
    if (anim.length <= 0) return 0;
    if (anim.loop) {
        var r = @mod(t, anim.length);
        if (r < 0) r += anim.length;
        return r;
    }
    return @min(t, anim.length);
}

fn lerp3(a: Vec3, b: Vec3, t: f32) Vec3 {
    return .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t };
}

fn blendAngles(a: Vec3, b: Vec3, t: f32) Vec3 {
    var out: Vec3 = undefined;
    for (0..3) |i| {
        const d = b[i] - a[i];
        out[i] = a[i] + (d - @round(d / 360.0) * 360.0) * t;
    }
    return out;
}

fn trackFor(anim: *const Anim, bone: usize) ?*const Track {
    if (anim.track_by_bone.len > bone) {
        const idx = anim.track_by_bone[bone];
        if (idx == std.math.maxInt(u16)) return null;
        return &anim.tracks[idx];
    }
    // No prepared index (borrowed fixtures): linear search.
    for (anim.tracks) |*tr| {
        if (tr.bone == bone) return tr;
    }
    return null;
}

/// Evaluate bone world matrices. `world_out` length must be >= bones.len.
/// Parents must precede children (loaders emit DFS pre-order).
pub fn evalWorld(
    model: *const Model,
    anim_idx: ?u32,
    time: f32,
    prev_anim: ?u32,
    prev_time: f32,
    blend: f32,
    world_out: []Mat4,
) void {
    const cur = if (anim_idx) |ai| if (ai < model.anims.len) model.anims[ai] else null else null;
    const prev = if (prev_anim) |ai| if (ai < model.anims.len) model.anims[ai] else null else null;
    const do_blend = prev != null and blend < 1.0;
    const ct = if (cur) |a| wrapTime(a, time) else 0;
    const pt = if (prev) |a| wrapTime(a, prev_time) else 0;

    for (model.bones, 0..) |bone, bi| {
        var dpos: Vec3 = .{ 0, 0, 0 };
        var drot: Vec3 = .{ 0, 0, 0 };
        var dscl: Vec3 = .{ 1, 1, 1 };

        if (cur) |a| {
            if (trackFor(&a, @intCast(bi))) |tr| {
                if (tr.position) |ch| dpos = sampleChannel(ch.keys, ct) orelse dpos;
                if (tr.rotation) |ch| drot = sampleChannel(ch.keys, ct) orelse drot;
                if (tr.scale) |ch| dscl = sampleChannel(ch.keys, ct) orelse dscl;
            }
        }
        if (do_blend) {
            var ppos: Vec3 = .{ 0, 0, 0 };
            var prot: Vec3 = .{ 0, 0, 0 };
            var pscl: Vec3 = .{ 1, 1, 1 };
            if (trackFor(&prev.?, @intCast(bi))) |tr| {
                if (tr.position) |ch| ppos = sampleChannel(ch.keys, pt) orelse ppos;
                if (tr.rotation) |ch| prot = sampleChannel(ch.keys, pt) orelse prot;
                if (tr.scale) |ch| pscl = sampleChannel(ch.keys, pt) orelse pscl;
            }
            dpos = lerp3(ppos, dpos, blend);
            drot = blendAngles(prot, drot, blend);
            dscl = lerp3(pscl, dscl, blend);
        }

        var local = matMul(
            matTranslation(bone.rest_pos[0] + dpos[0], bone.rest_pos[1] + dpos[1], bone.rest_pos[2] + dpos[2]),
            eulerZYXdeg(bone.rest_rot[0] + drot[0], bone.rest_rot[1] + drot[1], bone.rest_rot[2] + drot[2]),
        );
        local = matMul(local, .{ dscl[0], 0, 0, 0, 0, dscl[1], 0, 0, 0, 0, dscl[2], 0, 0, 0, 0, 1 });

        world_out[bi] = if (bone.parent >= 0 and @as(usize, @intCast(bone.parent)) < bi)
            matMul(world_out[@intCast(bone.parent)], local)
        else
            local;
    }
}

// ------------------------------------------------------------------- Player

fn channelHasKeys(channel: ?Channel) bool {
    const ch = channel orelse return false;
    return ch.keys.len != 0;
}

fn animHasKeys(anim: *const Anim) bool {
    for (anim.tracks) |track| {
        if (channelHasKeys(track.position) or
            channelHasKeys(track.rotation) or
            channelHasKeys(track.scale))
        {
            return true;
        }
    }
    return false;
}

fn animNeedsTick(anim: *const Anim, time: f32) bool {
    if (!std.math.isFinite(anim.length) or anim.length <= 0) return false;
    if (!animHasKeys(anim)) return false;
    return anim.loop or time < anim.length;
}

const Envelope = struct { min: Vec3, max: Vec3 };

pub const Player = struct {
    anim: u32 = 0,
    prev_anim: ?u32 = null,
    time: f32 = 0,
    prev_time: f32 = 0,
    blend: f32 = 1,
    finished: bool = false, // non-looping anim reached its end
    yaw_deg: f32 = 180,
    pitch_deg: f32 = 0,
    spin: bool = false,
    spin_speed_deg: f32 = 24,
    zoom: f32 = 1,
    accent_rgb: u32 = 0x7E8AFF,
    // Stabilized world-space framing envelope: expands instantly to
    // fit the target, contracts gradually, so crossfades don't pop
    // when the outgoing anim's envelope drops out at blend end.
    frame_min: Vec3 = .{ 0, 0, 0 },
    frame_max: Vec3 = .{ 0, 0, 0 },
    frame_init: bool = false,

    pub fn setAnim(self: *Player, model: *const Model, idx: u32) void {
        if (idx >= model.anims.len or idx == self.anim) return;
        self.prev_anim = self.anim;
        self.prev_time = self.time;
        self.anim = idx;
        self.time = 0;
        self.blend = 0;
        self.finished = false;
    }

    pub fn setAnimName(self: *Player, model: *const Model, name: []const u8) bool {
        const idx = model.findAnim(name) orelse return false;
        self.setAnim(model, idx);
        return true;
    }

    /// Initial selection for a fresh player (screenshot setup, newly
    /// installed model): sets the clip without crossfading from
    /// whatever clip happened to be current. `idx == null` (or out of
    /// range, or a model with no anims) selects the rest pose, stored
    /// as the out-of-range sentinel `anims.len`. View fields
    /// (yaw/pitch/zoom/spin/accent) are preserved.
    pub fn selectInitialAnim(self: *Player, model: *const Model, idx: ?u32) void {
        self.anim = if (idx) |i| if (i < model.anims.len) i else @intCast(model.anims.len) else @intCast(model.anims.len);
        self.prev_anim = null;
        self.time = 0;
        self.prev_time = 0;
        self.blend = 1;
        self.finished = false;
        self.frame_init = false;
    }

    fn targetEnvelope(self: *const Player, model: *const Model) Envelope {
        var env = Envelope{ .min = model.bounds_min, .max = model.bounds_max };
        if (self.anim < model.anims.len) {
            env.min = model.anims[self.anim].fit_min;
            env.max = model.anims[self.anim].fit_max;
        }
        // While crossfading, keep the outgoing anim's envelope too so
        // the blended pose can't clip mid-transition.
        if (self.blend < 1.0) {
            if (self.prev_anim) |pa| {
                if (pa < model.anims.len) {
                    for (0..3) |i| {
                        env.min[i] = @min(env.min[i], model.anims[pa].fit_min[i]);
                        env.max[i] = @max(env.max[i], model.anims[pa].fit_max[i]);
                    }
                }
            }
        }
        return env;
    }

    fn updateFraming(self: *Player, model: *const Model, dt: f32) void {
        const target = self.targetEnvelope(model);
        if (!self.frame_init) {
            self.frame_min = target.min;
            self.frame_max = target.max;
            self.frame_init = true;
            return;
        }
        // Expand instantly so nothing clips; contract gradually.
        for (0..3) |i| {
            self.frame_min[i] = @min(self.frame_min[i], target.min[i]);
            self.frame_max[i] = @max(self.frame_max[i], target.max[i]);
        }
        const k: f32 = 1.0 - @exp(-5.0 * dt);
        var settled = true;
        for (0..3) |i| {
            self.frame_min[i] += (target.min[i] - self.frame_min[i]) * k;
            self.frame_max[i] += (target.max[i] - self.frame_max[i]) * k;
            if (@abs(self.frame_min[i] - target.min[i]) > 0.01 or
                @abs(self.frame_max[i] - target.max[i]) > 0.01)
            {
                settled = false;
            }
        }
        if (settled) {
            self.frame_min = target.min;
            self.frame_max = target.max;
        }
    }

    pub fn step(self: *Player, model: *const Model, dt: f32) void {
        if (dt <= 0) return;
        if (self.spin) self.yaw_deg = @mod(self.yaw_deg + self.spin_speed_deg * dt + 360.0, 360.0);
        if (self.blend < 1.0) {
            self.blend = @min(1.0, self.blend + dt * 6.0); // ~165ms crossfade (PetRig)
            if (self.prev_anim) |pa| {
                if (pa < model.anims.len) self.prev_time = wrapTime(model.anims[pa], self.prev_time + dt);
            }
        }
        if (self.anim < model.anims.len) {
            const a = model.anims[self.anim];
            self.time += dt;
            if (a.loop) {
                self.time = wrapTime(a, self.time);
            } else if (self.time >= a.length) {
                self.time = a.length;
                self.finished = true;
            }
        } else {
            self.time += dt;
        }
        self.updateFraming(model, dt);
    }

    /// True while this player still needs a new frame (playing loop
    /// with keys, crossfading, or spinning). Spin and crossfade take
    /// priority: a static model still rotates when spin is on, and a
    /// blend toward rest/empty still runs to completion. Rest pose,
    /// empty clips, and finished one-shots settle.
    pub fn active(self: *const Player, model: *const Model) bool {
        if (self.spin) return true;
        if (self.blend < 1.0) return true;
        if (self.frame_init) {
            const target = self.targetEnvelope(model);
            for (0..3) |i| {
                if (@abs(self.frame_min[i] - target.min[i]) > 0.01 or
                    @abs(self.frame_max[i] - target.max[i]) > 0.01)
                {
                    return true;
                }
            }
        }
        if (self.anim >= model.anims.len) return false;
        return animNeedsTick(&model.anims[self.anim], self.time);
    }

    pub fn computeMats(
        self: *Player,
        model: *const Model,
        aspect: f32,
        world_out: []Mat4,
        mvp_out: []Mat4,
        nrm_out: []Mat4,
    ) void {
        evalWorld(model, self.anim, self.time, self.prev_anim, self.prev_time, self.blend, world_out);
        const env = if (self.frame_init)
            Envelope{ .min = self.frame_min, .max = self.frame_max }
        else
            self.targetEnvelope(model);
        frameWithBounds(model, world_out, env.min, env.max, self.yaw_deg, self.pitch_deg, aspect, self.zoom, mvp_out, nrm_out);
    }
};

/// Build per-bone MVP + normal matrices using the active animation's
/// fit envelope (`null` = rest bounds).
pub fn frameMatrices(
    model: *const Model,
    world: []const Mat4,
    anim_idx: ?u32,
    yaw_deg: f32,
    pitch_deg: f32,
    aspect: f32,
    zoom: f32,
    mvp_out: []Mat4,
    nrm_out: []Mat4,
) void {
    var bmin = model.bounds_min;
    var bmax = model.bounds_max;
    if (anim_idx) |ai| {
        if (ai < model.anims.len) {
            bmin = model.anims[ai].fit_min;
            bmax = model.anims[ai].fit_max;
        }
    }
    frameWithBounds(model, world, bmin, bmax, yaw_deg, pitch_deg, aspect, zoom, mvp_out, nrm_out);
}

/// Fit the (envelope) box `bmin..bmax` into orthographic NDC. The box is
/// centered on X/Z and its lowest point sits at world Y=0 (ground), then
/// orbited about its center. Yaw/pitch projected extents of the rotated
/// box are exact, so the pet never clips at any orbit angle.
fn frameWithBounds(
    model: *const Model,
    world: []const Mat4,
    bmin: Vec3,
    bmax: Vec3,
    yaw_deg: f32,
    pitch_deg: f32,
    aspect: f32,
    zoom: f32,
    mvp_out: []Mat4,
    nrm_out: []Mat4,
) void {
    const s: f32 = if (model.height > 1) 24.0 / model.height else 1.0;
    const cx = (bmin[0] + bmax[0]) * 0.5;
    const cz = (bmin[2] + bmax[2]) * 0.5;
    const pre = matMul(
        matTranslation(-cx * s, -bmin[1] * s, -cz * s),
        matScale(s),
    );
    // Envelope halves in the pre-transformed frame (centered in X/Z,
    // Y spans [0, 2*half_y]).
    const half_x = (bmax[0] - bmin[0]) * 0.5 * s;
    const half_y = (bmax[1] - bmin[1]) * 0.5 * s;
    const half_z = (bmax[2] - bmin[2]) * 0.5 * s;
    const cy = half_y;
    // Projected extents come from the actual rotation matrix. The
    // envelope is centered at the view origin on every axis (X/Z by
    // `pre`, Y by the -cy offset in rot_about), so the projected
    // depth extent directly gives the orthographic half-depth.
    const rot = eulerZYXdeg(pitch_deg, yaw_deg, 0);
    const projected = projectedHalfExtents(rot, .{ half_x, half_y, half_z });
    const w_view = projected[0];
    const h_view = projected[1];
    // 8% slack for between-sample animation excursions and keyframe
    // overshoot; the envelope already covers the sampled extremes.
    // Padding reduces framing changes but does not guarantee
    // containment between samples.
    const fit_h = @max(h_view, w_view / @max(aspect, 0.05)) * 1.08;
    const hh: f32 = fit_h / @max(zoom, 0.05);
    const hw: f32 = hh * @max(aspect, 0.05);
    const half_d = @max(@as(f32, 0.01), projected[2] * 1.08 + 0.01);
    const rot_about = matMul(rot, matTranslation(0, -cy, 0));
    const vp = matMul(orthoProj(hw, hh, half_d), matMul(rot_about, pre));

    const n = @min(model.bones.len, @min(world.len, @min(mvp_out.len, nrm_out.len)));
    for (0..n) |i| {
        mvp_out[i] = matMul(vp, world[i]);
        nrm_out[i] = normalMatrix(matMul(rot_about, world[i]));
    }
}

// -------------------------------------------------------- software renderer

pub const RenderOpts = struct {
    accent_rgb: u32 = 0x828EFF,
    /// Layer opacity 0..1, applied to effective alpha AFTER the
    /// texel-alpha cutout (mirrors the GLES u_opacity uniform).
    opacity: f32 = 1.0,
};

const LIGHT_DIR: Vec3 = normalize3(.{ -0.42, 0.72, 0.66 });

fn normalize3(v: Vec3) Vec3 {
    const len = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (len < 1e-6) return .{ 0, 0, 1 };
    return .{ v[0] / len, v[1] / len, v[2] / len };
}

/// Lighting mirrors the GLES pet shader (rim exponent approximated):
/// soft Lambert over the texture + cool Fresnel accent rim.
/// `n_view` must already be front-facing (z >= 0 after flip).
pub fn shadeTexel(tex_r: f32, tex_g: f32, tex_b: f32, n_view: Vec3, unlit: bool, accent_rgb: u32) [3]f32 {
    const ndl = @max(n_view[0] * LIGHT_DIR[0] + n_view[1] * LIGHT_DIR[1] + n_view[2] * LIGHT_DIR[2], 0);
    const diff: f32 = if (unlit) 1.0 else 0.70 + 0.30 * ndl;
    const fr = 1.0 - @abs(n_view[2]);
    // fr^2.2 approximated (hot per-pixel path; GPU shader keeps exact pow).
    const rim = fr * fr * (0.45 + 0.55 * fr) * 0.42;
    const ar: f32 = @floatFromInt((accent_rgb >> 16) & 0xFF);
    const ag: f32 = @floatFromInt((accent_rgb >> 8) & 0xFF);
    const ab: f32 = @floatFromInt(accent_rgb & 0xFF);
    return .{
        tex_r * diff + (ar / 255.0) * rim * (1.0 - tex_r),
        tex_g * diff + (ag / 255.0) * rim * (1.0 - tex_g),
        tex_b * diff + (ab / 255.0) * rim * (1.0 - tex_b),
    };
}

fn sampleTexel(mat: *const Material, u: f32, v: f32) ?[4]u8 {
    if (mat.tex_w == 0 or mat.tex_h == 0 or mat.rgba.len == 0) return null;
    const w: i32 = @intCast(mat.tex_w);
    const h: i32 = @intCast(mat.tex_h);
    const tx = @min(w - 1, @max(0, @as(i32, @intFromFloat(@floor(u * @as(f32, @floatFromInt(w)))))));
    const rb = @min(h - 1, @max(0, @as(i32, @intFromFloat(@floor(v * @as(f32, @floatFromInt(h)))))));
    const ty = h - 1 - rb; // rows stored top-first; v=1 is image top
    const off: usize = (@as(usize, @intCast(ty)) * @as(usize, @intCast(w)) + @as(usize, @intCast(tx))) * 4;
    if (off + 4 > mat.rgba.len) return null;
    return mat.rgba[off..][0..4].*;
}

/// Rasterize all pet parts into a premultiplied ARGB buffer (layer bitmap
/// layout) inside rect (rx, ry, rw, rh). `depth` is caller scratch of at
/// least rw*rh floats. Double-sided, depth-tested, nearest texels,
/// alpha cutout at 0.5 — the same look contract as the GLES path.
/// The rect must lie fully inside dst (callers guarantee this).
pub fn renderSoftware(
    model: *const Model,
    bone_mvp: []const Mat4,
    bone_nrm: []const Mat4,
    dst: []u32,
    stride: u32,
    rx: i32,
    ry: i32,
    rw: i32,
    rh: i32,
    depth: []f32,
    opts: RenderOpts,
) void {
    if (rw <= 0 or rh <= 0 or depth.len < @as(usize, @intCast(rw)) * @as(usize, @intCast(rh))) return;
    const rw_u: usize = @intCast(rw);
    const rh_u: usize = @intCast(rh);
    @memset(depth[0 .. rw_u * rh_u], std.math.inf(f32));
    const opacity_clamped = std.math.clamp(opts.opacity, 0.0, 1.0);

    const rwf: f32 = @floatFromInt(rw);
    const rhf: f32 = @floatFromInt(rh);

    for (model.parts) |part| {
        if (part.bone >= bone_mvp.len or part.bone >= bone_nrm.len) continue;
        if (part.material >= model.materials.len) continue;
        const mat = &model.materials[part.material];
        if (mat.rgba.len == 0) continue;
        const mvp = bone_mvp[part.bone];
        const nrm = bone_nrm[part.bone];
        if (part.idx_start + part.idx_count > model.indices.len) continue;

        var ii: u32 = 0;
        while (ii + 2 < part.idx_count) : (ii += 3) {
            const ia = model.indices[part.idx_start + ii];
            const ib = model.indices[part.idx_start + ii + 1];
            const ic = model.indices[part.idx_start + ii + 2];
            if (ia >= model.verts.len or ib >= model.verts.len or ic >= model.verts.len) continue;
            const vs = [3]Vert{ model.verts[ia], model.verts[ib], model.verts[ic] };

            var sx: [3]f32 = undefined;
            var sy: [3]f32 = undefined;
            var sz: [3]f32 = undefined;
            var sn: [3]Vec3 = undefined;
            var clipped = false;
            for (vs, 0..) |v, vi| {
                const c = transformPoint(mvp, v.pos);
                sx[vi] = @as(f32, @floatFromInt(rx)) + (c[0] * 0.5 + 0.5) * rwf;
                sy[vi] = @as(f32, @floatFromInt(ry)) + (0.5 - c[1] * 0.5) * rhf;
                sz[vi] = c[2];
                sn[vi] = transformDir(nrm, v.norm);
            }
            // Cheap frustum reject: all three outside one edge.
            if ((sx[0] < @as(f32, @floatFromInt(rx)) - rwf and sx[1] < @as(f32, @floatFromInt(rx)) - rwf and sx[2] < @as(f32, @floatFromInt(rx)) - rwf) or
                (sx[0] > @as(f32, @floatFromInt(rx + rw)) + rwf and sx[1] > @as(f32, @floatFromInt(rx + rw)) + rwf and sx[2] > @as(f32, @floatFromInt(rx + rw)) + rwf) or
                (sy[0] < @as(f32, @floatFromInt(ry)) - rhf and sy[1] < @as(f32, @floatFromInt(ry)) - rhf and sy[2] < @as(f32, @floatFromInt(ry)) - rhf) or
                (sy[0] > @as(f32, @floatFromInt(ry + rh)) + rhf and sy[1] > @as(f32, @floatFromInt(ry + rh)) + rhf and sy[2] > @as(f32, @floatFromInt(ry + rh)) + rhf))
            {
                clipped = true;
            }
            if (clipped) continue;

            const area2 = (sx[1] - sx[0]) * (sy[2] - sy[0]) - (sy[1] - sy[0]) * (sx[2] - sx[0]);
            if (@abs(area2) < 1e-6) continue;
            const inv_area = 1.0 / area2;

            // Flat-normal fast path: identical vertex normals (the
            // common Blockbench cube case) normalize/flip once per
            // triangle instead of interpolating per pixel.
            const flat_n: ?Vec3 = blk: {
                if (sn[0][0] != sn[1][0] or sn[0][0] != sn[2][0] or
                    sn[0][1] != sn[1][1] or sn[0][1] != sn[2][1] or
                    sn[0][2] != sn[1][2] or sn[0][2] != sn[2][2])
                {
                    break :blk null;
                }
                var n = normalize3(sn[0]);
                if (n[2] < 0) n = .{ -n[0], -n[1], -n[2] };
                break :blk n;
            };

            // sx/sy are absolute; the scan loop below is rect-local.
            const min_x = @max(0, @as(i32, @intFromFloat(@floor(@min(sx[0], @min(sx[1], sx[2]))))) - rx);
            const max_x = @min(rw - 1, @as(i32, @intFromFloat(@ceil(@max(sx[0], @max(sx[1], sx[2]))))) - rx);
            const min_y = @max(0, @as(i32, @intFromFloat(@floor(@min(sy[0], @min(sy[1], sy[2]))))) - ry);
            const max_y = @min(rh - 1, @as(i32, @intFromFloat(@ceil(@max(sy[0], @max(sy[1], sy[2]))))) - ry);
            if (max_x < min_x or max_y < min_y) continue;

            var py: i32 = min_y;
            while (py <= max_y) : (py += 1) {
                var px: i32 = min_x;
                while (px <= max_x) : (px += 1) {
                    const fx = @as(f32, @floatFromInt(rx + px)) + 0.5;
                    const fy = @as(f32, @floatFromInt(ry + py)) + 0.5;
                    const w0 = ((sx[1] - fx) * (sy[2] - fy) - (sy[1] - fy) * (sx[2] - fx)) * inv_area;
                    const w1 = ((sx[2] - fx) * (sy[0] - fy) - (sy[2] - fy) * (sx[0] - fx)) * inv_area;
                    const w2 = 1.0 - w0 - w1;
                    if (w0 < 0 or w1 < 0 or w2 < 0) continue;

                    const di: usize = @as(usize, @intCast(py)) * rw_u + @as(usize, @intCast(px));
                    const z = w0 * sz[0] + w1 * sz[1] + w2 * sz[2];
                    if (!(z < depth[di])) continue;

                    const u = w0 * vs[0].uv[0] + w1 * vs[1].uv[0] + w2 * vs[2].uv[0];
                    const v = w0 * vs[0].uv[1] + w1 * vs[1].uv[1] + w2 * vs[2].uv[1];
                    const texel = sampleTexel(mat, u, v) orelse continue;
                    if (texel[3] < 128) continue; // alpha cutout 0.5

                    depth[di] = z;
                    const nrm_v: Vec3 = if (flat_n) |fn_n| fn_n else blk: {
                        var n: Vec3 = .{
                            w0 * sn[0][0] + w1 * sn[1][0] + w2 * sn[2][0],
                            w0 * sn[0][1] + w1 * sn[1][1] + w2 * sn[2][1],
                            w0 * sn[0][2] + w1 * sn[1][2] + w2 * sn[2][2],
                        };
                        n = normalize3(n);
                        if (n[2] < 0) n = .{ -n[0], -n[1], -n[2] };
                        break :blk n;
                    };

                    const tr: f32 = @as(f32, @floatFromInt(texel[0])) / 255.0;
                    const tg: f32 = @as(f32, @floatFromInt(texel[1])) / 255.0;
                    const tb: f32 = @as(f32, @floatFromInt(texel[2])) / 255.0;
                    const col = shadeTexel(tr, tg, tb, nrm_v, mat.unlit, opts.accent_rgb);
                    const sa: f32 = (@as(f32, @floatFromInt(texel[3])) / 255.0) * opacity_clamped;

                    const dst_idx: usize = @as(usize, @intCast(ry + py)) * stride + @as(usize, @intCast(rx + px));
                    if (dst_idx >= dst.len) continue;
                    // Opaque fast path: fully opaque fragments skip the
                    // destination read + blend (identical math at sa==1).
                    if (texel[3] == 255 and opacity_clamped == 1.0) {
                        dst[dst_idx] = 0xFF000000 |
                            (@as(u32, @intCast(@max(0, @min(255, @as(i32, @intFromFloat(@round(col[0] * 255.0))))))) << 16) |
                            (@as(u32, @intCast(@max(0, @min(255, @as(i32, @intFromFloat(@round(col[1] * 255.0))))))) << 8) |
                            @as(u32, @intCast(@max(0, @min(255, @as(i32, @intFromFloat(@round(col[2] * 255.0)))))));
                        continue;
                    }
                    const dpx = dst[dst_idx];
                    const da: f32 = @as(f32, @floatFromInt((dpx >> 24) & 0xFF)) / 255.0;
                    const inv_sa = 1.0 - sa;
                    const out_r = @min(255, @as(i32, @intFromFloat(@round((col[0] * sa + (@as(f32, @floatFromInt((dpx >> 16) & 0xFF)) / 255.0) * inv_sa) * 255.0))));
                    const out_g = @min(255, @as(i32, @intFromFloat(@round((col[1] * sa + (@as(f32, @floatFromInt((dpx >> 8) & 0xFF)) / 255.0) * inv_sa) * 255.0))));
                    const out_b = @min(255, @as(i32, @intFromFloat(@round((col[2] * sa + (@as(f32, @floatFromInt(dpx & 0xFF)) / 255.0) * inv_sa) * 255.0))));
                    const out_a = @min(255, @as(i32, @intFromFloat(@round((sa + da * inv_sa) * 255.0))));
                    dst[dst_idx] = (@as(u32, @intCast(@max(0, out_a))) << 24) | (@as(u32, @intCast(@max(0, out_r))) << 16) | (@as(u32, @intCast(@max(0, out_g))) << 8) | @as(u32, @intCast(@max(0, out_b)));
                }
            }
        }
    }
}

// ---------------------------------------------------------------- blob codec

pub const BlobError = error{ InvalidBlob, OutOfMemory, InvalidTexture };

const MAX_BONES = 256;
const MAX_PARTS = 4096;
const MAX_VERTS = 200_000;
const MAX_INDICES = 600_000;
const MAX_MATERIALS = 16;
const MAX_ANIMS = 64;
const MAX_TRACKS = 1024;
const MAX_KEYS = 8192;
const MAX_PNG = 8 * 1024 * 1024;

fn putBytes(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, bytes: []const u8) !void {
    try buf.appendSlice(gpa, bytes);
}

fn putU32(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, v: u32) !void {
    var tmp: [4]u8 = undefined;
    std.mem.writeInt(u32, &tmp, v, .little);
    try buf.appendSlice(gpa, &tmp);
}

fn putI32(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, v: i32) !void {
    var tmp: [4]u8 = undefined;
    std.mem.writeInt(i32, &tmp, v, .little);
    try buf.appendSlice(gpa, &tmp);
}

fn putF32(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, v: f32) !void {
    var tmp: [4]u8 = undefined;
    std.mem.writeInt(u32, &tmp, @bitCast(v), .little);
    try buf.appendSlice(gpa, &tmp);
}

fn putU8(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, v: u8) !void {
    try buf.append(gpa, v);
}

fn putPad(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, n: usize) !void {
    try buf.appendSlice(gpa, &@as([8]u8, @splat(0)));
    // appendSlice above added 8; trim to n by rebuilding tail (n <= 3 here)
    buf.items.len -= (8 - n);
}

fn putName32(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, name: []const u8) !void {
    var tmp: [32]u8 = @splat(0);
    @memcpy(tmp[0..@min(31, name.len)], name[0..@min(31, name.len)]);
    try buf.appendSlice(gpa, &tmp);
}

pub fn encodeBlob(gpa: std.mem.Allocator, model: *const Model) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    try putBytes(&buf, gpa, "ZPK1");
    try putU32(&buf, gpa, 1);
    try putU32(&buf, gpa, @intCast(model.bones.len));
    try putU32(&buf, gpa, @intCast(model.parts.len));
    try putU32(&buf, gpa, @intCast(model.verts.len));
    try putU32(&buf, gpa, @intCast(model.indices.len));
    try putU32(&buf, gpa, @intCast(model.materials.len));
    try putU32(&buf, gpa, @intCast(model.anims.len));
    for (model.bounds_min) |v| try putF32(&buf, gpa, v);
    for (model.bounds_max) |v| try putF32(&buf, gpa, v);
    try putF32(&buf, gpa, model.height);
    try putName32(&buf, gpa, model.id);
    try putName32(&buf, gpa, model.name);

    for (model.bones) |b| {
        try putI32(&buf, gpa, b.parent);
        try putName32(&buf, gpa, b.name);
        for (b.rest_pos) |v| try putF32(&buf, gpa, v);
        for (b.rest_rot) |v| try putF32(&buf, gpa, v);
    }
    for (model.parts) |p| {
        try putU32(&buf, gpa, p.bone);
        try putU32(&buf, gpa, p.material);
        try putU32(&buf, gpa, p.vert_start);
        try putU32(&buf, gpa, p.vert_count);
        try putU32(&buf, gpa, p.idx_start);
        try putU32(&buf, gpa, p.idx_count);
    }
    for (model.verts) |v| {
        for (v.pos) |x| try putF32(&buf, gpa, x);
        for (v.norm) |x| try putF32(&buf, gpa, x);
        for (v.uv) |x| try putF32(&buf, gpa, x);
    }
    for (model.indices) |ix| try putU32(&buf, gpa, ix);

    for (model.materials) |m| {
        try putU32(&buf, gpa, @intCast(m.png.len));
        try putU8(&buf, gpa, @intFromBool(m.unlit));
        try putPad(&buf, gpa, 3);
    }
    for (model.materials) |m| try putBytes(&buf, gpa, m.png);

    for (model.anims) |a| {
        try putName32(&buf, gpa, a.name);
        try putF32(&buf, gpa, a.length);
        try putU8(&buf, gpa, @intFromBool(a.loop));
        try putPad(&buf, gpa, 3);
        try putU32(&buf, gpa, @intCast(a.tracks.len));
        for (a.tracks) |tr| {
            try putU32(&buf, gpa, tr.bone);
            var mask: u8 = 0;
            if (tr.position != null) mask |= 1;
            if (tr.rotation != null) mask |= 2;
            if (tr.scale != null) mask |= 4;
            try putU8(&buf, gpa, mask);
            try putPad(&buf, gpa, 3);
            const chans = [3]?Channel{ tr.position, tr.rotation, tr.scale };
            for (chans) |ch| {
                if (ch) |c| {
                    try putU32(&buf, gpa, @intCast(c.keys.len));
                    for (c.keys) |k| {
                        try putF32(&buf, gpa, k.t);
                        try putU8(&buf, gpa, @backingInt(k.interp));
                        try putPad(&buf, gpa, 3);
                        for (k.v) |x| try putF32(&buf, gpa, x);
                    }
                }
            }
        }
    }
    return buf.toOwnedSlice(gpa);
}

const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn need(self: *Reader, n: usize) BlobError!void {
        if (self.pos + n > self.data.len or self.pos + n < self.pos) return error.InvalidBlob;
    }

    fn u8v(self: *Reader) BlobError!u8 {
        try self.need(1);
        defer self.pos += 1;
        return self.data[self.pos];
    }

    fn u32v(self: *Reader) BlobError!u32 {
        try self.need(4);
        defer self.pos += 4;
        return std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
    }

    fn i32v(self: *Reader) BlobError!i32 {
        return @bitCast(try self.u32v());
    }

    fn f32v(self: *Reader) BlobError!f32 {
        return @bitCast(try self.u32v());
    }

    fn skip(self: *Reader, n: usize) BlobError!void {
        try self.need(n);
        self.pos += n;
    }

    fn name32(self: *Reader, gpa: std.mem.Allocator) BlobError![]u8 {
        try self.need(32);
        const raw = self.data[self.pos..][0..32];
        self.pos += 32;
        const len = std.mem.findScalar(u8, raw, 0) orelse 31;
        return gpa.dupe(u8, raw[0..len]) catch return error.OutOfMemory;
    }

    fn bytes(self: *Reader, gpa: std.mem.Allocator, n: usize) BlobError![]u8 {
        try self.need(n);
        defer self.pos += n;
        return gpa.dupe(u8, self.data[self.pos..][0..n]) catch return error.OutOfMemory;
    }

    fn channel(
        self: *Reader,
        gpa: std.mem.Allocator,
    ) BlobError!Channel {
        const count = try checkCount(
            try self.u32v(),
            MAX_KEYS,
        );

        const keys = try gpa.alloc(Key, count);
        errdefer gpa.free(keys);

        for (keys) |*key| {
            key.t = try self.f32v();

            const interpolation = try self.u8v();

            if (interpolation > 2) {
                return error.InvalidBlob;
            }

            key.interp = @fromBackingInt(interpolation);

            try self.skip(3);

            for (&key.v) |*component| {
                component.* = try self.f32v();
            }
        }

        return .{ .keys = keys };
    }
};

fn checkCount(v: u32, max: u32) BlobError!usize {
    if (v > max) return error.InvalidBlob;
    return @intCast(v);
}

pub fn decodeBlob(
    gpa: std.mem.Allocator,
    blob: []const u8,
) BlobError!Model {
    var r = Reader{
        .data = blob,
    };

    try r.need(4);

    if (!std.mem.eql(u8, blob[0..4], "ZPK1")) {
        return error.InvalidBlob;
    }

    r.pos = 4;

    if (try r.u32v() != 1) {
        return error.InvalidBlob;
    }

    const num_bones = try checkCount(
        try r.u32v(),
        MAX_BONES,
    );

    const num_parts = try checkCount(
        try r.u32v(),
        MAX_PARTS,
    );

    const num_verts = try checkCount(
        try r.u32v(),
        MAX_VERTS,
    );

    const num_indices = try checkCount(
        try r.u32v(),
        MAX_INDICES,
    );

    const num_mats = try checkCount(
        try r.u32v(),
        MAX_MATERIALS,
    );

    const num_anims = try checkCount(
        try r.u32v(),
        MAX_ANIMS,
    );

    var model = Model{};
    errdefer model.deinit(gpa);

    for (&model.bounds_min) |*v| {
        v.* = try r.f32v();
    }

    for (&model.bounds_max) |*v| {
        v.* = try r.f32v();
    }

    model.height = try r.f32v();

    model.id = try r.name32(gpa);
    model.name = try r.name32(gpa);

    // Bones contain owned names. Initialize the entire allocation
    // before any further fallible operation.
    model.bones = try gpa.alloc(Bone, num_bones);

    for (model.bones) |*bone| {
        bone.* = .{ .name = "" };
    }

    for (model.bones, 0..) |*bone, i| {
        const parent = try r.i32v();

        if (parent < -1 or
            parent >= @as(i32, @intCast(i)))
        {
            return error.InvalidBlob;
        }

        bone.parent = parent;
        bone.name = try r.name32(gpa);

        for (&bone.rest_pos) |*v| {
            v.* = try r.f32v();
        }

        for (&bone.rest_rot) |*v| {
            v.* = try r.f32v();
        }
    }

    // Parts own no nested allocations.
    model.parts = try gpa.alloc(Part, num_parts);

    for (model.parts) |*part| {
        part.bone = try r.u32v();
        part.material = try r.u32v();

        part.vert_start = try r.u32v();
        part.vert_count = try r.u32v();

        part.idx_start = try r.u32v();
        part.idx_count = try r.u32v();

        if (part.bone >= num_bones or
            part.material >= num_mats)
        {
            return error.InvalidBlob;
        }

        if (@as(u64, part.vert_start) +
            part.vert_count > num_verts)
        {
            return error.InvalidBlob;
        }

        if (@as(u64, part.idx_start) +
            part.idx_count > num_indices)
        {
            return error.InvalidBlob;
        }
    }

    // Vertices own no nested allocations.
    model.verts = try gpa.alloc(Vert, num_verts);

    for (model.verts) |*vert| {
        for (&vert.pos) |*component| {
            component.* = try r.f32v();
        }

        for (&vert.norm) |*component| {
            component.* = try r.f32v();
        }

        for (&vert.uv) |*component| {
            component.* = try r.f32v();
        }
    }

    model.indices = try gpa.alloc(u32, num_indices);

    for (model.indices) |*index| {
        index.* = try r.u32v();

        if (index.* >= num_verts) {
            return error.InvalidBlob;
        }
    }

    // Materials own PNG and decoded RGBA allocations.
    model.materials = try gpa.alloc(
        Material,
        num_mats,
    );

    for (model.materials) |*material| {
        material.* = .{};
    }

    var png_lens: [MAX_MATERIALS]usize = @splat(0);

    // ZPK1 stores all material headers first.
    for (model.materials, 0..) |*material, i| {
        png_lens[i] = try checkCount(
            try r.u32v(),
            MAX_PNG,
        );

        material.unlit = (try r.u8v()) != 0;

        try r.skip(3);
    }

    // The PNG payloads follow the complete material header table.
    for (model.materials, 0..) |*material, i| {
        material.png = try r.bytes(
            gpa,
            png_lens[i],
        );
    }

    // Animations own their names and track allocations.
    model.anims = try gpa.alloc(Anim, num_anims);

    for (model.anims) |*anim| {
        anim.* = .{};
    }

    for (model.anims) |*anim| {
        anim.name = try r.name32(gpa);
        anim.length = try r.f32v();
        anim.loop = (try r.u8v()) != 0;

        try r.skip(3);

        const num_tracks = try checkCount(
            try r.u32v(),
            MAX_TRACKS,
        );

        anim.tracks = try gpa.alloc(
            Track,
            num_tracks,
        );

        // Tracks own their individual channel allocations.
        for (anim.tracks) |*track| {
            track.* = .{};
        }

        for (anim.tracks) |*track| {
            track.bone = try r.u32v();

            if (track.bone >= num_bones) {
                return error.InvalidBlob;
            }

            const mask = try r.u8v();

            try r.skip(3);

            if (mask & 1 != 0) {
                track.position = try r.channel(gpa);
            }

            if (mask & 2 != 0) {
                track.rotation = try r.channel(gpa);
            }

            if (mask & 4 != 0) {
                track.scale = try r.channel(gpa);
            }
        }
    }

    try model.prepareTrackIndex(gpa);
    try model.ensureDecoded(gpa);

    return model;
}

// --------------------------------------------------------------------- tests

fn approx(a: f32, b: f32) bool {
    return @abs(a - b) < 1e-4;
}

test "euler ZYX matches Blockbench convention" {
    const ident = eulerZYXdeg(0, 0, 0);
    const ip = transformPoint(ident, .{ 1, 2, 3 });
    try std.testing.expect(ip[0] == 1);
    // Ry(90): +X -> -Z, +Z -> +X
    const ry = eulerZYXdeg(0, 90, 0);
    const px = transformPoint(ry, .{ 1, 0, 0 });
    try std.testing.expect(approx(px[0], 0) and approx(px[2], -1));
    const pz = transformPoint(ry, .{ 0, 0, 1 });
    try std.testing.expect(approx(pz[0], 1) and approx(pz[2], 0));
    // Rz(90)*Ry(0)*Rx(0): +X -> +Y
    const rz = eulerZYXdeg(0, 0, 90);
    const qx = transformPoint(rz, .{ 1, 0, 0 });
    try std.testing.expect(approx(qx[0], 0) and approx(qx[1], 1));
}

test "sampleChannel linear, step, catmullrom, bounds" {
    const lin = [_]Key{
        .{ .t = 0, .v = .{ 0, 0, 0 } },
        .{ .t = 2, .v = .{ 4, 6, 8 } },
    };
    const lin_mid = sampleChannel(&lin, 1).?;
    const lin_lo = sampleChannel(&lin, -5).?;
    const lin_hi = sampleChannel(&lin, 99).?;
    try std.testing.expectEqual(@as(f32, 2), lin_mid[0]);
    try std.testing.expectEqual(@as(f32, 0), lin_lo[0]);
    try std.testing.expectEqual(@as(f32, 8), lin_hi[2]);

    const step = [_]Key{
        .{ .t = 0, .interp = .step, .v = .{ 1, 0, 0 } },
        .{ .t = 1, .v = .{ 9, 0, 0 } },
    };
    const step_v = sampleChannel(&step, 0.9).?;
    try std.testing.expectEqual(@as(f32, 1), step_v[0]);

    const cr = [_]Key{
        .{ .t = 0, .interp = .catmullrom, .v = .{ 0, 0, 0 } },
        .{ .t = 1, .interp = .catmullrom, .v = .{ 1, 0, 0 } },
        .{ .t = 2, .interp = .catmullrom, .v = .{ 1, 0, 0 } },
        .{ .t = 3, .v = .{ 2, 0, 0 } },
    };
    // Midpoint of flat segment stays ~1, ends exact.
    const cr_mid = sampleChannel(&cr, 1.5).?;
    const cr_lo = sampleChannel(&cr, 0).?;
    const cr_hi = sampleChannel(&cr, 3).?;
    try std.testing.expect(approx(cr_mid[0], 1.0));
    try std.testing.expect(approx(cr_lo[0], 0));
    try std.testing.expect(approx(cr_hi[0], 2));
}

fn testModel(gpa: std.mem.Allocator) !Model {
    // One bone, one quad facing -Z (Blockbench front), red 1x1 texture.
    const bones = try gpa.alloc(Bone, 1);
    bones[0] = .{ .name = try gpa.dupe(u8, "root"), .parent = -1 };
    const verts = try gpa.alloc(Vert, 4);
    verts[0] = .{ .pos = .{ -4, 0, 0 }, .norm = .{ 0, 0, -1 }, .uv = .{ 0, 1 } };
    verts[1] = .{ .pos = .{ 4, 0, 0 }, .norm = .{ 0, 0, -1 }, .uv = .{ 1, 1 } };
    verts[2] = .{ .pos = .{ 4, 8, 0 }, .norm = .{ 0, 0, -1 }, .uv = .{ 1, 0 } };
    verts[3] = .{ .pos = .{ -4, 8, 0 }, .norm = .{ 0, 0, -1 }, .uv = .{ 0, 0 } };
    const indices = try gpa.alloc(u32, 6);
    @memcpy(indices, &[_]u32{ 0, 1, 2, 0, 2, 3 });
    const parts = try gpa.alloc(Part, 1);
    parts[0] = .{ .bone = 0, .material = 0, .vert_start = 0, .vert_count = 4, .idx_start = 0, .idx_count = 6 };
    const mats = try gpa.alloc(Material, 1);
    // 1x1 red PNG (same hand-built bytes as png.zig test).
    const png_bytes = [_]u8{
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x10, 0x49, 0x44, 0x41,
        0x54, 0x78, 0x01, 0x01, 0x05, 0x00, 0xFA, 0xFF,
        0x00, 0xFF, 0x00, 0x00, 0xFF, 0x05, 0x00, 0x01,
        0xFF, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x49, 0x45, 0x4E, 0x44, 0x00, 0x00, 0x00,
        0x00,
    };
    mats[0] = .{ .png = try gpa.dupe(u8, &png_bytes) };
    const anims = try gpa.alloc(Anim, 1);
    anims[0] = .{ .name = try gpa.dupe(u8, "idle"), .length = 2, .loop = true, .tracks = &.{} };
    var m: Model = .{
        .id = try gpa.dupe(u8, "test"),
        .name = try gpa.dupe(u8, "Test"),
        .bounds_min = .{ -4, 0, 0 },
        .bounds_max = .{ 4, 8, 0 },
        .height = 8,
        .bones = bones,
        .parts = parts,
        .verts = verts,
        .indices = indices,
        .materials = mats,
        .anims = anims,
    };
    m.computeFitBounds(gpa);
    return m;
}

test "blob roundtrip preserves model" {
    const gpa = std.testing.allocator;
    var model = try testModel(gpa);
    defer model.deinit(gpa);

    const blob = try encodeBlob(gpa, &model);
    defer gpa.free(blob);
    var back = try decodeBlob(gpa, blob);
    defer back.deinit(gpa);

    try std.testing.expectEqualStrings("test", back.id);
    try std.testing.expectEqual(@as(usize, 1), back.bones.len);
    try std.testing.expectEqualStrings("root", back.bones[0].name);
    try std.testing.expectEqual(@as(usize, 4), back.verts.len);
    try std.testing.expect(approx(back.verts[1].pos[0], 4));
    try std.testing.expectEqual(@as(u32, 1), back.materials[0].tex_w);
    try std.testing.expectEqual(@as(u8, 255), back.materials[0].rgba[0]);
    try std.testing.expectEqual(@as(u8, 0), back.materials[0].rgba[1]);
    try std.testing.expect(back.findAnim("idle") != null);
}

test "decodeBlob rejects junk and truncation" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidBlob, decodeBlob(gpa, "hello world"));
    try std.testing.expectError(error.InvalidBlob, decodeBlob(gpa, "ZPK1"));
}

test "evalWorld composes parent hierarchy" {
    const gpa = std.testing.allocator;
    var model = try testModel(gpa);
    defer model.deinit(gpa);
    // Add a child bone hanging off root at +Y 2.
    const bones2 = try gpa.alloc(Bone, 2);
    bones2[0] = model.bones[0];
    bones2[1] = .{ .name = try gpa.dupe(u8, "child"), .parent = 0, .rest_pos = .{ 0, 2, 0 } };
    gpa.free(model.bones);
    model.bones = bones2;
    defer {
        // child name freed by deinit via bones slice; avoid double-free of root name (moved).
    }
    var world: [2]Mat4 = undefined;
    evalWorld(&model, null, 0, null, 0, 1, &world);
    const p = transformPoint(world[1], .{ 0, 0, 0 });
    try std.testing.expect(approx(p[1], 2));
}

test "software render draws textured quad facing camera" {
    const gpa = std.testing.allocator;
    var model = try testModel(gpa);
    defer model.deinit(gpa);
    try model.ensureDecoded(gpa);

    var world: [1]Mat4 = undefined;
    var mvp: [1]Mat4 = undefined;
    var nrm: [1]Mat4 = undefined;
    var player = Player{};
    player.computeMats(&model, 1.0, &world, &mvp, &nrm);

    const W = 48;
    const H = 48;
    const dst = try gpa.alloc(u32, W * H);
    defer gpa.free(dst);
    @memset(dst, 0);
    const depth = try gpa.alloc(f32, 32 * 32);
    defer gpa.free(depth);
    // Offset rect: bbox/depth must stay rect-local (regression test).
    renderSoftware(&model, &mvp, &nrm, dst, W, 8, 6, 32, 32, depth, .{});

    const center = dst[(6 + 16) * W + (8 + 16)];
    try std.testing.expectEqual(@as(u32, 0xFF), (center >> 24) & 0xFF);
    try std.testing.expect(((center >> 16) & 0xFF) > 150); // red * lighting
    try std.testing.expect(((center >> 8) & 0xFF) < 90); // little green bleed (rim only)
    // Corner stays transparent.
    try std.testing.expectEqual(@as(u32, 0), dst[0]);
}

test "frameMatrices places stacked bones in ortho NDC" {
    const gpa = std.testing.allocator;
    var model = try testModel(gpa);
    defer model.deinit(gpa);
    // Add a second bone stacked +8 above root with a quad at its origin.
    const bones2 = try gpa.alloc(Bone, 2);
    bones2[0] = model.bones[0];
    bones2[1] = .{ .name = try gpa.dupe(u8, "top"), .parent = 0, .rest_pos = .{ 0, 8, 0 } };
    gpa.free(model.bones);
    model.bones = bones2;
    model.height = 16;
    model.bounds_min = .{ -4, 0, 0 };
    model.bounds_max = .{ 4, 16, 0 };
    const parts2 = try gpa.alloc(Part, 2);
    parts2[0] = model.parts[0];
    parts2[1] = .{ .bone = 1, .material = 0, .vert_start = 0, .vert_count = 4, .idx_start = 0, .idx_count = 6 };
    gpa.free(model.parts);
    model.parts = parts2;

    var world: [2]Mat4 = undefined;
    var mvp: [2]Mat4 = undefined;
    var nrm: [2]Mat4 = undefined;
    evalWorld(&model, null, 0, null, 0, 1, &world);
    frameMatrices(&model, &world, null, 180, 0, 1.0, 1.0, &mvp, &nrm);

    // s = 24/16 = 1.5; half_y = 12, fit_h = 12 * 1.08 = 12.96.
    // bone0 quad y 0..8 -> scaled 0..12 -> centered -12..0 -> NDC -12/12.96..0
    const lo = transformPoint(mvp[0], .{ 0, 0, 0 });
    const hi = transformPoint(mvp[0], .{ 0, 8, 0 });
    try std.testing.expect(approx(lo[1], -12.0 / 12.96));
    try std.testing.expect(approx(hi[1], 0.0));
    // bone1 quad y 8..16 -> scaled/centered 0..12 -> NDC 0..12/12.96
    const lo1 = transformPoint(mvp[1], .{ 0, 0, 0 });
    const hi1 = transformPoint(mvp[1], .{ 0, 8, 0 });
    try std.testing.expect(approx(lo1[1], 0.0));
    try std.testing.expect(approx(hi1[1], 12.0 / 12.96));
}

test "computeFitBounds covers animated extremes so framing never clips" {
    const gpa = std.testing.allocator;
    var model = try testModel(gpa);
    defer model.deinit(gpa);
    // Add a hat bone pivoting at y=8 with a quad reaching far above it.
    const bones2 = try gpa.alloc(Bone, 2);
    bones2[0] = model.bones[0];
    bones2[1] = .{ .name = try gpa.dupe(u8, "hat"), .parent = 0, .rest_pos = .{ 0, 8, 0 } };
    gpa.free(model.bones);
    model.bones = bones2;
    model.height = 16;
    model.bounds_min = .{ -4, 0, 0 };
    model.bounds_max = .{ 4, 16, 0 };
    const verts = try gpa.alloc(Vert, 8);
    @memcpy(verts[0..4], model.verts[0..4]);
    verts[4] = .{ .pos = .{ -2, 8, 0 }, .norm = .{ 0, 0, -1 }, .uv = .{ 0, 1 } };
    verts[5] = .{ .pos = .{ 2, 8, 0 }, .norm = .{ 0, 0, -1 }, .uv = .{ 1, 1 } };
    verts[6] = .{ .pos = .{ 2, 14, 0 }, .norm = .{ 0, 0, -1 }, .uv = .{ 1, 0 } };
    verts[7] = .{ .pos = .{ -2, 14, 0 }, .norm = .{ 0, 0, -1 }, .uv = .{ 0, 0 } };
    gpa.free(model.verts);
    model.verts = verts;
    const indices = try gpa.alloc(u32, 12);
    @memcpy(indices[0..6], model.indices[0..6]);
    @memcpy(indices[6..12], &[_]u32{ 4, 5, 6, 4, 6, 7 });
    gpa.free(model.indices);
    model.indices = indices;
    const parts2 = try gpa.alloc(Part, 2);
    parts2[0] = .{ .bone = 0, .material = 0, .vert_start = 0, .vert_count = 4, .idx_start = 0, .idx_count = 6 };
    parts2[1] = .{ .bone = 1, .material = 0, .vert_start = 4, .vert_count = 4, .idx_start = 6, .idx_count = 6 };
    gpa.free(model.parts);
    model.parts = parts2;

    // Idle-style swing: hat bone rotates ±60° about Z, far past rest bounds.
    const keys = try gpa.alloc(Key, 3);
    keys[0] = .{ .t = 0, .v = .{ 0, 0, 0 } };
    keys[1] = .{ .t = 0.5, .v = .{ 0, 0, 60 } };
    keys[2] = .{ .t = 1.0, .v = .{ 0, 0, 0 } };
    const tracks = try gpa.alloc(Track, 1);
    tracks[0] = .{ .bone = 1, .rotation = .{ .keys = keys } };
    const anims = try gpa.alloc(Anim, 1);
    anims[0] = .{ .name = try gpa.dupe(u8, "swing"), .length = 1, .loop = true, .tracks = tracks };
    gpa.free(model.anims[0].name);
    gpa.free(model.anims);
    model.anims = anims;

    model.computeFitBounds(gpa);
    // The swing pushes the hat outside the rest bounds, into the anim envelope.
    try std.testing.expect(model.anims[0].fit_min[0] < -4.0 or model.anims[0].fit_max[0] > 4.0);

    var world: [2]Mat4 = undefined;
    var mvp: [2]Mat4 = undefined;
    var nrm: [2]Mat4 = undefined;
    for ([_]f32{ 0, 90, 180, 270 }) |yaw| {
        for ([_]f32{ -30, 0, 30 }) |pitch| {
            for ([_]f32{ 0.6, 1.0, 1.6 }) |aspect| {
                var t: f32 = 0;
                while (t <= 1.0) : (t += 0.1) {
                    evalWorld(&model, 0, t, null, 0, 1, &world);
                    frameMatrices(&model, &world, 0, yaw, pitch, aspect, 1.0, &mvp, &nrm);
                    for (model.parts) |part| {
                        const start: usize = part.vert_start;
                        const end = start + @as(usize, part.vert_count);
                        for (model.verts[start..end]) |v| {
                            const p = transformPoint(mvp[part.bone], v.pos);
                            try std.testing.expect(p[0] >= -1.0 and p[0] <= 1.0);
                            try std.testing.expect(p[1] >= -1.0 and p[1] <= 1.0);
                        }
                    }
                }
            }
        }
    }
}

test "player anim switching and loop wrap" {
    const gpa = std.testing.allocator;
    var model = try testModel(gpa);
    defer model.deinit(gpa);
    var p = Player{};
    try std.testing.expect(p.setAnimName(&model, "idle"));
    try std.testing.expect(!p.setAnimName(&model, "nope"));
    p.step(&model, 3.0); // length 2, loops -> wraps to 1
    try std.testing.expect(approx(p.time, 1.0));
    // Looping clip without any keyed channels settles (Phase 2):
    // only spin/crossfade keep a static frame loop alive.
    try std.testing.expect(!p.active(&model));
    p.spin = true;
    try std.testing.expect(p.active(&model));
}

test "pet nested owned types deinitialize to empty values" {
    const gpa = std.testing.allocator;

    var material = Material{
        .png = try gpa.dupe(
            u8,
            &.{ 1, 2, 3, 4 },
        ),
    };

    material.rgba = try gpa.dupe(
        u8,
        &.{ 255, 255, 255, 255 },
    );

    material.tex_w = 1;
    material.tex_h = 1;

    material.deinit(gpa);

    try std.testing.expectEqual(
        @as(usize, 0),
        material.png.len,
    );

    try std.testing.expectEqual(
        @as(usize, 0),
        material.rgba.len,
    );

    var track = Track{
        .bone = 3,
    };

    track.position = .{
        .keys = try gpa.alloc(Key, 2),
    };

    track.rotation = .{
        .keys = try gpa.alloc(Key, 3),
    };

    track.scale = .{
        .keys = try gpa.alloc(Key, 1),
    };

    track.deinit(gpa);

    try std.testing.expect(track.position == null);
    try std.testing.expect(track.rotation == null);
    try std.testing.expect(track.scale == null);

    var anim = Anim{
        .name = try gpa.dupe(u8, "idle"),
    };

    anim.tracks = try gpa.alloc(Track, 2);

    for (anim.tracks) |*item| {
        item.* = .{};
    }

    anim.tracks[0].rotation = .{
        .keys = try gpa.alloc(Key, 2),
    };

    anim.tracks[1].scale = .{
        .keys = try gpa.alloc(Key, 1),
    };

    anim.deinit(gpa);

    try std.testing.expectEqual(
        @as(usize, 0),
        anim.name.len,
    );

    try std.testing.expectEqual(
        @as(usize, 0),
        anim.tracks.len,
    );
}

fn ownershipTestBlob(
    gpa: std.mem.Allocator,
) ![]u8 {
    var bones = [_]Bone{
        .{
            .name = "root",
        },
        .{
            .name = "child",
            .parent = 0,
            .rest_pos = .{ 0, 2, 0 },
        },
    };

    var verts = [_]Vert{
        .{
            .pos = .{ -1, 0, 0 },
            .norm = .{ 0, 0, -1 },
            .uv = .{ 0, 0 },
        },
        .{
            .pos = .{ 1, 0, 0 },
            .norm = .{ 0, 0, -1 },
            .uv = .{ 1, 0 },
        },
        .{
            .pos = .{ 0, 2, 0 },
            .norm = .{ 0, 0, -1 },
            .uv = .{ 0.5, 1 },
        },
    };

    var indices = [_]u32{
        0, 1, 2,
    };

    var parts = [_]Part{
        .{
            .bone = 0,
            .material = 0,
            .vert_start = 0,
            .vert_count = 3,
            .idx_start = 0,
            .idx_count = 3,
        },
    };

    // Empty PNGs use the engine's owned white texture fallback.
    var materials = [_]Material{
        .{},
        .{ .unlit = true },
    };

    var position_keys = [_]Key{
        .{
            .t = 0,
            .v = .{ 0, 0, 0 },
        },
        .{
            .t = 1,
            .v = .{ 0, 1, 0 },
        },
    };

    var rotation_keys = [_]Key{
        .{
            .t = 0,
            .v = .{ 0, 0, 0 },
        },
        .{
            .t = 1,
            .v = .{ 0, 30, 0 },
        },
    };

    var scale_keys = [_]Key{
        .{
            .t = 0,
            .v = .{ 1, 1, 1 },
        },
    };

    var tracks = [_]Track{
        .{
            .bone = 0,
            .position = .{
                .keys = &position_keys,
            },
            .rotation = .{
                .keys = &rotation_keys,
            },
            .scale = .{
                .keys = &scale_keys,
            },
        },
        .{
            .bone = 1,
            .rotation = .{
                .keys = &rotation_keys,
            },
        },
    };

    var anims = [_]Anim{
        .{
            .name = "idle",
            .length = 1,
            .tracks = &tracks,
        },
        .{
            .name = "rest",
            .length = 1,
            .loop = false,
        },
    };

    const model = Model{
        .id = "ownership-test",
        .name = "Ownership Test",

        .bones = &bones,
        .parts = &parts,
        .verts = &verts,
        .indices = &indices,
        .materials = &materials,
        .anims = &anims,
    };

    // This model borrows stack storage.
    // Do not call model.deinit().
    return encodeBlob(gpa, &model);
}

fn testDecodeAllocationFailure(
    gpa: std.mem.Allocator,
    blob: []const u8,
) !void {
    var model = try decodeBlob(gpa, blob);
    defer model.deinit(gpa);

    try std.testing.expectEqualStrings(
        "ownership-test",
        model.id,
    );

    try std.testing.expectEqual(
        @as(usize, 2),
        model.bones.len,
    );

    try std.testing.expectEqual(
        @as(usize, 2),
        model.materials.len,
    );

    try std.testing.expectEqual(
        @as(usize, 2),
        model.anims.len,
    );

    try std.testing.expect(
        model.anims[0].tracks[0].position != null,
    );

    try std.testing.expect(
        model.anims[0].tracks[0].rotation != null,
    );

    try std.testing.expect(
        model.anims[0].tracks[0].scale != null,
    );

    try std.testing.expectEqual(
        @as(usize, 4),
        model.materials[0].rgba.len,
    );
}

test "decodeBlob owns and releases every allocation" {
    const gpa = std.testing.allocator;

    const blob = try ownershipTestBlob(gpa);
    defer gpa.free(blob);

    try std.testing.checkAllAllocationFailures(
        gpa,
        testDecodeAllocationFailure,
        .{@as([]const u8, blob)},
    );
}

fn testEncodeAllocationFailure(
    gpa: std.mem.Allocator,
) !void {
    const blob = try ownershipTestBlob(gpa);
    defer gpa.free(blob);

    try std.testing.expect(
        std.mem.startsWith(
            u8,
            blob,
            "ZPK1",
        ),
    );
}

test "encodeBlob releases partial output on allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        testEncodeAllocationFailure,
        .{},
    );
}

test "pet empty animation does not need ticks" {
    const anim = Anim{
        .length = 1.0,
        .loop = true,
    };

    try std.testing.expect(!animHasKeys(&anim));
    try std.testing.expect(!animNeedsTick(&anim, 0));
}

test "pet empty track does not need ticks" {
    var tracks = [_]Track{
        .{},
        .{},
    };

    const anim = Anim{
        .length = 1.0,
        .loop = true,
        .tracks = tracks[0..],
    };

    try std.testing.expect(!animHasKeys(&anim));
    try std.testing.expect(!animNeedsTick(&anim, 0));
}

test "pet animation ticking respects duration and looping" {
    // The helper only examines the slice length, not key contents.
    var keys = [_]Key{
        .{ .t = 0, .v = .{ 0, 0, 0 } },
        .{ .t = 1, .v = .{ 0, 0, 0 } },
    };

    var tracks = [_]Track{
        .{
            .position = .{
                .keys = keys[0..],
            },
        },
    };

    var anim = Anim{
        .length = 2.0,
        .loop = false,
        .tracks = tracks[0..],
    };

    try std.testing.expect(animHasKeys(&anim));
    try std.testing.expect(animNeedsTick(&anim, 0));
    try std.testing.expect(animNeedsTick(&anim, 1.99));
    try std.testing.expect(!animNeedsTick(&anim, 2.0));
    try std.testing.expect(!animNeedsTick(&anim, 3.0));

    anim.loop = true;

    try std.testing.expect(animNeedsTick(&anim, 2.0));
    try std.testing.expect(animNeedsTick(&anim, 3.0));

    anim.length = 0;

    try std.testing.expect(!animNeedsTick(&anim, 0));

    anim.length = -1;

    try std.testing.expect(!animNeedsTick(&anim, 0));
}

test "player settles on static, empty and finished animations" {
    var keys = [_]Key{
        .{ .t = 0, .v = .{ 0, 0, 0 } },
        .{ .t = 1, .v = .{ 0, 1, 0 } },
    };
    var tracks = [_]Track{
        .{ .position = .{ .keys = keys[0..] } },
    };
    var anims = [_]Anim{
        .{ .name = "idle", .length = 1, .loop = true, .tracks = tracks[0..] },
        .{ .name = "once", .length = 1, .loop = false, .tracks = tracks[0..] },
        .{ .name = "empty", .length = 1, .loop = true },
    };
    const model = Model{ .anims = anims[0..] };

    // Rest pose (invalid anim sentinel) settles.
    var rest = Player{};
    rest.anim = anims.len;
    try std.testing.expect(!rest.active(&model));

    // ...unless spinning or crossfading.
    rest.spin = true;
    try std.testing.expect(rest.active(&model));
    rest.spin = false;
    rest.blend = 0.5;
    try std.testing.expect(rest.active(&model));

    // Looping clip with keys ticks; empty clip does not.
    var p = Player{};
    p.anim = 0;
    try std.testing.expect(p.active(&model));
    p.anim = 2;
    try std.testing.expect(!p.active(&model));

    // Non-looping clip ticks until its end, then settles.
    p.anim = 1;
    p.time = 0.5;
    try std.testing.expect(p.active(&model));
    p.time = 1.0;
    try std.testing.expect(!p.active(&model));
}

test "player initial selection does not crossfade" {
    var anims = [_]Anim{
        .{ .name = "idle" },
        .{ .name = "walk" },
    };
    const model = Model{ .anims = anims[0..] };

    var p = Player{ .anim = 0, .prev_anim = 1, .time = 0.7, .blend = 0.2, .yaw_deg = 42 };
    p.selectInitialAnim(&model, 1);
    try std.testing.expectEqual(@as(u32, 1), p.anim);
    try std.testing.expect(p.prev_anim == null);
    try std.testing.expectEqual(@as(f32, 1), p.blend);
    try std.testing.expectEqual(@as(f32, 0), p.time);
    try std.testing.expectEqual(@as(f32, 42), p.yaw_deg);

    // Null and out-of-range both select the rest sentinel.
    p.selectInitialAnim(&model, null);
    try std.testing.expectEqual(@as(u32, 2), p.anim);
    p.selectInitialAnim(&model, 99);
    try std.testing.expectEqual(@as(u32, 2), p.anim);
}

test "projectedHalfExtents matches brute-force corner rotation" {
    const half: Vec3 = .{ 3, 7, 5 };
    const rots = [_]Mat4{
        eulerZYXdeg(0, 0, 0),
        eulerZYXdeg(23, 37, 0),
        eulerZYXdeg(-30, 90, 0),
        eulerZYXdeg(10, -135, 0),
    };
    for (rots) |rot| {
        const projected = projectedHalfExtents(rot, half);
        var brute: Vec3 = .{ 0, 0, 0 };
        for ([_]f32{ -1, 1 }) |sx| {
            for ([_]f32{ -1, 1 }) |sy| {
                for ([_]f32{ -1, 1 }) |sz| {
                    const p = transformPoint(rot, .{ sx * half[0], sy * half[1], sz * half[2] });
                    for (0..3) |ax| brute[ax] = @max(brute[ax], @abs(p[ax]));
                }
            }
        }
        for (0..3) |ax| {
            try std.testing.expect(approx(projected[ax], brute[ax]));
        }
    }
}

test "frameMatrices contains envelope corners in NDC at arbitrary angles" {
    const Case = struct {
        min: Vec3,
        max: Vec3,
        yaw: f32,
        pitch: f32,
        aspect: f32,
        zoom: f32,
        check_xy: bool = true,
    };
    const cases = [_]Case{
        // Non-cubic boxes at cardinal and non-cardinal angles.
        .{ .min = .{ -10, 0, -3 }, .max = .{ 10, 24, 3 }, .yaw = 0, .pitch = 0, .aspect = 1.0, .zoom = 1.0 },
        .{ .min = .{ -10, 0, -3 }, .max = .{ 10, 24, 3 }, .yaw = 90, .pitch = 0, .aspect = 1.0, .zoom = 1.0 },
        .{ .min = .{ -10, 0, -3 }, .max = .{ 10, 24, 3 }, .yaw = 37, .pitch = 23, .aspect = 0.8, .zoom = 1.0 },
        .{ .min = .{ -10, 0, -3 }, .max = .{ 10, 24, 3 }, .yaw = -135, .pitch = -30, .aspect = 1.4, .zoom = 1.0 },
        // Tall narrow and wide shallow extremes.
        .{ .min = .{ -2, 0, -2 }, .max = .{ 2, 48, 2 }, .yaw = 45, .pitch = 10, .aspect = 0.6, .zoom = 1.0 },
        .{ .min = .{ -30, 0, -2 }, .max = .{ 30, 6, 2 }, .yaw = 200, .pitch = -15, .aspect = 1.8, .zoom = 1.0 },
        // Deeper than the old fixed +-20 depth range: Z must fit at
        // every yaw, including when depth becomes screen width.
        .{ .min = .{ -4, 0, -40 }, .max = .{ 4, 16, 40 }, .yaw = 45, .pitch = 0, .aspect = 1.0, .zoom = 1.0 },
        .{ .min = .{ -4, 0, -40 }, .max = .{ 4, 16, 40 }, .yaw = 90, .pitch = 20, .aspect = 1.2, .zoom = 1.0 },
        // Degenerate flat box: zero depth extent.
        .{ .min = .{ -5, 0, 0 }, .max = .{ 5, 10, 0 }, .yaw = 30, .pitch = 15, .aspect = 1.0, .zoom = 1.0 },
        // Extreme zooms: Z containment must hold regardless of zoom.
        // Zoom > 1 magnifies (XY intentionally crops); zoom < 1 shrinks.
        .{ .min = .{ -6, 0, -20 }, .max = .{ 6, 20, 20 }, .yaw = 60, .pitch = -20, .aspect = 1.0, .zoom = 8.0, .check_xy = false },
        .{ .min = .{ -6, 0, -20 }, .max = .{ 6, 20, 20 }, .yaw = 60, .pitch = -20, .aspect = 1.0, .zoom = 0.1 },
    };

    var bones = [_]Bone{.{ .name = "root" }};
    const world = [_]Mat4{matIdentity()};
    var mvp: [1]Mat4 = undefined;
    var nrm: [1]Mat4 = undefined;

    for (cases) |c| {
        const model = Model{
            .bones = bones[0..],
            .bounds_min = c.min,
            .bounds_max = c.max,
            .height = 24,
        };
        frameMatrices(&model, &world, null, c.yaw, c.pitch, c.aspect, c.zoom, &mvp, &nrm);
        for ([_]f32{ c.min[0], c.max[0] }) |x| {
            for ([_]f32{ c.min[1], c.max[1] }) |y| {
                for ([_]f32{ c.min[2], c.max[2] }) |z| {
                    const p = transformPoint(mvp[0], .{ x, y, z });
                    if (c.check_xy) {
                        try std.testing.expect(p[0] >= -1.001 and p[0] <= 1.001);
                        try std.testing.expect(p[1] >= -1.001 and p[1] <= 1.001);
                    }
                    try std.testing.expect(p[2] >= -1.001 and p[2] <= 1.001);
                }
            }
        }
    }
}

test "computeRestBounds follows the bone hierarchy" {
    const gpa = std.testing.allocator;

    // Root at (10,2,0); child offset (5,0,0) rotated +90deg about Z.
    // Child quad corners (0,0),(4,0),(4,3),(0,3) land at world
    // (15,2),(15,6),(12,6),(12,2): bounds x[12,15] y[2,6] — raw
    // bone-local bounds would wrongly report x[0,4] y[0,3].
    var bones = [_]Bone{
        .{ .name = "root", .parent = -1, .rest_pos = .{ 10, 2, 0 } },
        .{ .name = "child", .parent = 0, .rest_pos = .{ 5, 0, 0 }, .rest_rot = .{ 0, 0, 90 } },
    };
    var verts = [_]Vert{
        .{ .pos = .{ 0, 0, 0 }, .norm = .{ 0, 0, 1 }, .uv = .{ 0, 0 } },
        .{ .pos = .{ 4, 0, 0 }, .norm = .{ 0, 0, 1 }, .uv = .{ 1, 0 } },
        .{ .pos = .{ 4, 3, 0 }, .norm = .{ 0, 0, 1 }, .uv = .{ 1, 1 } },
        .{ .pos = .{ 0, 3, 0 }, .norm = .{ 0, 0, 1 }, .uv = .{ 0, 1 } },
    };
    var indices = [_]u32{ 0, 1, 2, 0, 2, 3 };
    var parts = [_]Part{
        .{ .bone = 1, .material = 0, .vert_start = 0, .vert_count = 4, .idx_start = 0, .idx_count = 6 },
    };
    var materials = [_]Material{.{}};

    var model = Model{
        .bones = bones[0..],
        .verts = verts[0..],
        .indices = indices[0..],
        .parts = parts[0..],
        .materials = materials[0..],
    };

    try model.computeRestBounds(gpa);

    try std.testing.expect(approx(model.bounds_min[0], 12));
    try std.testing.expect(approx(model.bounds_max[0], 15));
    try std.testing.expect(approx(model.bounds_min[1], 2));
    try std.testing.expect(approx(model.bounds_max[1], 6));
    try std.testing.expect(approx(model.height, 4));
}

test "player framing expands instantly and contracts gradually" {
    var keys = [_]Key{
        .{ .t = 0, .v = .{ 0, 0, 0 } },
        .{ .t = 1, .v = .{ 0, 1, 0 } },
    };
    var tracks = [_]Track{
        .{ .position = .{ .keys = keys[0..] } },
    };
    var anims = [_]Anim{
        .{ .name = "idle", .length = 1, .loop = true, .tracks = tracks[0..], .fit_min = .{ -5, 0, -5 }, .fit_max = .{ 5, 10, 5 } },
        .{ .name = "jump", .length = 1, .loop = false, .tracks = tracks[0..], .fit_min = .{ -5, 0, -5 }, .fit_max = .{ 5, 40, 5 } },
    };
    var bones = [_]Bone{.{ .name = "root" }};
    const model = Model{ .bones = bones[0..], .anims = anims[0..] };

    var p = Player{};
    p.selectInitialAnim(&model, 0);
    p.step(&model, 0.016);
    try std.testing.expect(p.frame_init);
    try std.testing.expect(approx(p.frame_max[1], 10));

    // Transition to the big envelope: expansion is immediate.
    p.setAnim(&model, 1);
    p.step(&model, 0.016);
    try std.testing.expect(p.frame_max[1] >= 39.9);

    // Blend finishes: envelope must not snap back to the small
    // target instantly, and the player stays active while it
    // contracts (jump is finished, so contraction is the only
    // reason to keep ticking).
    var guard: usize = 0;
    while (p.blend < 1.0 and guard < 100) : (guard += 1) p.step(&model, 0.05);
    try std.testing.expect(p.blend >= 1.0);
    try std.testing.expect(p.frame_max[1] > 15);
    try std.testing.expect(p.active(&model));

    // Given enough time it settles exactly on the target.
    for (0..200) |_| p.step(&model, 0.05);
    try std.testing.expect(approx(p.frame_max[1], 40) or p.frame_max[1] < 40);
    p.setAnim(&model, 0);
    for (0..400) |_| p.step(&model, 0.05);
    try std.testing.expect(approx(p.frame_max[1], 10));
    try std.testing.expect(p.frame_min[1] == model.anims[0].fit_min[1]);
}

test "normalMatrix preserves perpendicularity under composed transforms" {
    // Invariant: for n . t == 0, (N n) . (M t) == 0 where
    // N = inverse-transpose(M). Checked independently of the
    // cofactor implementation.
    const mats = [_]Mat4{
        eulerZYXdeg(20, 30, 40),
        matMul(eulerZYXdeg(0, 30, 0), matMul(matScale(3), eulerZYXdeg(15, 0, 0))),
        // Parent nonuniform scale + child rotation (shear case):
        matMul(matMul(matTranslation(1, 2, 3), .{ 2, 0, 0, 0, 0, 0.5, 0, 0, 0, 0, 1.5, 0, 0, 0, 0, 1 }), eulerZYXdeg(25, -40, 10)),
        // Reflection (negative determinant):
        matMul(.{ -1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 }, eulerZYXdeg(10, 70, 0)),
    };
    const pairs = [_][2]Vec3{
        .{ .{ 1, 0, 0 }, .{ 0, 1, 0 } },
        .{ .{ 1, 0, 0 }, .{ 0, 0, 1 } },
        .{ .{ 0, 1, 0 }, .{ 0, 0, 1 } },
        .{ normalize3(.{ 1, 1, 0 }), normalize3(.{ 1, -1, 0 }) },
    };
    for (mats) |m| {
        const nm = normalMatrix(m);
        for (pairs) |pair| {
            const nn = transformDir(nm, pair[0]);
            const mt = transformDir(m, pair[1]);
            const d = nn[0] * mt[0] + nn[1] * mt[1] + nn[2] * mt[2];
            try std.testing.expect(@abs(d) < 1e-3);
        }
    }
}

test "normalMatrix rigid rotation preserves direction" {
    const rot = eulerZYXdeg(0, 0, 90);
    const nm = normalMatrix(rot);
    const got = normalize3(transformDir(nm, .{ 1, 0, 0 }));
    try std.testing.expect(approx(got[0], 0));
    try std.testing.expect(approx(got[1], 1));
    try std.testing.expect(approx(got[2], 0));
}

test "normalMatrix singular scale stays finite" {
    const zero_scale = matMul(matScale(0), eulerZYXdeg(10, 20, 30));
    const nm = normalMatrix(zero_scale);
    for (nm) |v| {
        try std.testing.expect(std.math.isFinite(v));
    }
    const partial = matMul(.{ 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 }, eulerZYXdeg(0, 45, 0));
    const nm2 = normalMatrix(partial);
    for (nm2) |v| {
        try std.testing.expect(std.math.isFinite(v));
    }
}

test "software render opacity zero leaves destination unchanged" {
    const gpa = std.testing.allocator;
    var model = try testModel(gpa);
    defer model.deinit(gpa);
    try model.ensureDecoded(gpa);

    var world: [1]Mat4 = undefined;
    var mvp: [1]Mat4 = undefined;
    var nrm: [1]Mat4 = undefined;
    var player = Player{};
    player.computeMats(&model, 1.0, &world, &mvp, &nrm);

    const W: usize = 32;
    const H: usize = 32;
    const dst = try gpa.alloc(u32, W * H);
    defer gpa.free(dst);
    const depth = try gpa.alloc(f32, W * H);
    defer gpa.free(depth);

    @memset(dst, 0xFF202020);
    @memset(depth, std.math.inf(f32));
    renderSoftware(&model, &mvp, &nrm, dst, W, 0, 0, 32, 32, depth, .{ .opacity = 0 });
    for (dst) |px| {
        try std.testing.expectEqual(@as(u32, 0xFF202020), px);
    }

    @memset(depth, std.math.inf(f32));
    renderSoftware(&model, &mvp, &nrm, dst, W, 0, 0, 32, 32, depth, .{ .opacity = 1 });
    var changed = false;
    for (dst) |px| {
        if (px != 0xFF202020) changed = true;
    }
    try std.testing.expect(changed);
}

test "track index matches linear search semantics" {
    const gpa = std.testing.allocator;

    var keys = [_]Key{.{ .t = 0, .v = .{ 0, 0, 0 } }};
    var tracks = [_]Track{
        .{ .bone = 1, .rotation = .{ .keys = keys[0..] } },
        .{ .bone = 0, .position = .{ .keys = keys[0..] } },
        // Duplicate bone: first track must win.
        .{ .bone = 1, .scale = .{ .keys = keys[0..] } },
    };
    var anims = [_]Anim{
        .{ .name = "idle", .tracks = tracks[0..] },
    };
    var bones = [_]Bone{
        .{ .name = "root" },
        .{ .name = "child", .parent = 0 },
        .{ .name = "leaf", .parent = 1 },
    };
    var model = Model{ .bones = bones[0..], .anims = anims[0..] };

    // Before preparation the linear fallback finds the same tracks.
    const anim = &model.anims[0];
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(trackFor(anim, 1).?) - @intFromPtr(&tracks[0]));

    try model.prepareTrackIndex(gpa);
    defer {
        for (model.anims) |*a| {
            gpa.free(a.track_by_bone);
            a.track_by_bone = &.{};
        }
    }

    const prepared = &model.anims[0];
    try std.testing.expectEqual(@as(u16, 0), prepared.track_by_bone[1]);
    try std.testing.expectEqual(@as(u16, 1), prepared.track_by_bone[0]);
    try std.testing.expectEqual(std.math.maxInt(u16), prepared.track_by_bone[2]);
    try std.testing.expect(trackFor(prepared, 1) == &prepared.tracks[0]);
    try std.testing.expect(trackFor(prepared, 0) == &prepared.tracks[1]);
    try std.testing.expect(trackFor(prepared, 2) == null);
    try std.testing.expect(trackFor(prepared, 99) == null);
}
