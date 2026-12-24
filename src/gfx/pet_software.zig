//! Software triangle rasterizer for pet models (CPU fallback and
//! headless --shot rendering). Extracted from pet.zig (Phase 6A) —
//! no algorithm change. Shared math/types stay in pet.zig (core);
//! lighting mirrors the GLES pet shader.

const std = @import("std");
const pet = @import("pet.zig");

const Vec3 = pet.Vec3;
const Mat4 = pet.Mat4;
const Vert = pet.Vert;
const Material = pet.Material;
const Model = pet.Model;
const transformPoint = pet.transformPoint;
const transformDir = pet.transformDir;
const normalize3 = pet.normalize3;

// -------------------------------------------------------- software renderer

pub const RenderOpts = struct {
    accent_rgb: u32 = 0x828EFF,
    /// Layer opacity 0..1, applied to effective alpha AFTER the
    /// texel-alpha cutout (mirrors the GLES u_opacity uniform).
    opacity: f32 = 1.0,
};

const LIGHT_DIR: Vec3 = normalize3(.{ -0.42, 0.72, 0.66 });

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
