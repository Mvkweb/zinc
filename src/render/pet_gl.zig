//! GLES 3.0 pet mesh renderer (Phase 6B extraction from gl.zig —
//! pure organization, no behavior change). Owns the pet shaders,
//! PetGpu state, transactional geometry/texture upload, and pet draw
//! submission (viewport + scissor). The shared GL function table
//! (Procs) and GL constants live in gl.zig; the shared depth
//! renderbuffer lifetime stays with the worker/surface (Phase 4),
//! not here — model geometry lifetime follows model identity,
//! depth attachment lifetime follows the rendering surface.

const std = @import("std");
const gl_mod = @import("gl.zig");
const pet_mod = @import("../gfx/pet.zig");

const Procs = gl_mod.Procs;
const GLchar = gl_mod.GLchar;
const GLenum = gl_mod.GLenum;
const GLint = gl_mod.GLint;
const GLsizeiptr = gl_mod.GLsizeiptr;
const GLuint = gl_mod.GLuint;
const GL_ARRAY_BUFFER = gl_mod.GL_ARRAY_BUFFER;
const GL_BLEND = gl_mod.GL_BLEND;
const GL_CLAMP_TO_EDGE = gl_mod.GL_CLAMP_TO_EDGE;
const GL_COMPILE_STATUS = gl_mod.GL_COMPILE_STATUS;
const GL_DEPTH_BUFFER_BIT = gl_mod.GL_DEPTH_BUFFER_BIT;
const GL_DEPTH_TEST = gl_mod.GL_DEPTH_TEST;
const GL_ELEMENT_ARRAY_BUFFER = gl_mod.GL_ELEMENT_ARRAY_BUFFER;
const GL_FALSE = gl_mod.GL_FALSE;
const GL_FLOAT = gl_mod.GL_FLOAT;
const GL_FRAGMENT_SHADER = gl_mod.GL_FRAGMENT_SHADER;
const GL_LESS = gl_mod.GL_LESS;
const GL_LINK_STATUS = gl_mod.GL_LINK_STATUS;
const GL_NEAREST = gl_mod.GL_NEAREST;
const GL_ONE = gl_mod.GL_ONE;
const GL_ONE_MINUS_SRC_ALPHA = gl_mod.GL_ONE_MINUS_SRC_ALPHA;
const GL_RGBA = gl_mod.GL_RGBA;
const GL_RGBA8 = gl_mod.GL_RGBA8;
const GL_SCISSOR_TEST = gl_mod.GL_SCISSOR_TEST;
const GL_STATIC_DRAW = gl_mod.GL_STATIC_DRAW;
const GL_TEXTURE0 = gl_mod.GL_TEXTURE0;
const GL_TEXTURE_2D = gl_mod.GL_TEXTURE_2D;
const GL_TEXTURE_MAG_FILTER = gl_mod.GL_TEXTURE_MAG_FILTER;
const GL_TEXTURE_MIN_FILTER = gl_mod.GL_TEXTURE_MIN_FILTER;
const GL_TEXTURE_WRAP_S = gl_mod.GL_TEXTURE_WRAP_S;
const GL_TEXTURE_WRAP_T = gl_mod.GL_TEXTURE_WRAP_T;
const GL_TRIANGLES = gl_mod.GL_TRIANGLES;
const GL_TRUE = gl_mod.GL_TRUE;
const GL_UNPACK_ALIGNMENT = gl_mod.GL_UNPACK_ALIGNMENT;
const GL_UNSIGNED_BYTE = gl_mod.GL_UNSIGNED_BYTE;
const GL_UNSIGNED_INT = gl_mod.GL_UNSIGNED_INT;
const GL_VERTEX_SHADER = gl_mod.GL_VERTEX_SHADER;

pub const PetTexUpload = struct {
    w: u32,
    h: u32,
    rgba: []const u8, // GL order: bottom row first
};

/// Flip RGBA rows (image-top-first -> GL bottom-first). Caller owns result.
pub fn flipRgbaRows(gpa: std.mem.Allocator, rgba: []const u8, w: u32, h: u32) ![]u8 {
    const row_bytes: usize = @as(usize, w) * 4;
    if (rgba.len < row_bytes * h) return error.InvalidData;
    const out = try gpa.alloc(u8, rgba.len);
    errdefer gpa.free(out);
    for (0..@as(usize, @intCast(h))) |row| {
        const src_row = h - 1 - @as(u32, @intCast(row));
        @memcpy(out[row * row_bytes ..][0..row_bytes], rgba[@as(usize, @intCast(src_row)) * row_bytes ..][0..row_bytes]);
    }
    return out;
}

const PET_VERT_SRC: [:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\layout(location = 0) in vec3 a_pos;
    \\layout(location = 1) in vec3 a_norm;
    \\layout(location = 2) in vec2 a_uv;
    \\uniform mat4 u_mvp;
    \\uniform mat4 u_nrm;
    \\uniform float u_y_sign;
    \\out vec2 v_uv;
    \\out vec3 v_n;
    \\void main() {
    \\    v_uv = a_uv;
    \\    v_n = (u_nrm * vec4(a_norm, 0.0)).xyz;
    \\    gl_Position = u_mvp * vec4(a_pos, 1.0);
    \\    gl_Position.y *= u_y_sign;
    \\}
;

const PET_FRAG_SRC: [:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_uv;
    \\in vec3 v_n;
    \\uniform sampler2D u_tex;
    \\uniform vec3 u_accent;
    \\uniform float u_unlit;
    \\uniform float u_opacity;
    \\out vec4 o_color;
    \\void main() {
    \\    vec4 t = texture(u_tex, v_uv);
    \\    if (t.a < 0.5) discard;
    \\    vec3 N = normalize(v_n);
    \\    if (N.z < 0.0) N = -N;
    \\    float ndl = max(dot(N, normalize(vec3(-0.42, 0.72, 0.66))), 0.0);
    \\    float diff = u_unlit > 0.5 ? 1.0 : 0.70 + 0.30 * ndl;
    \\    float rim = pow(1.0 - abs(N.z), 2.2) * 0.42;
    \\    vec3 col = t.rgb * diff + u_accent * rim * (1.0 - t.rgb);
    \\    float alpha = t.a * u_opacity;
    \\    o_color = vec4(col * alpha, alpha);
    \\}
;

/// Why the last draw() emitted nothing. Diagnostic only.
pub const SkipReason = enum { none, no_program, empty_rect, no_parts, no_textured_parts };

/// GLES 3.0 mesh renderer for one Indium pet. Crisp voxel look contract:
/// NEAREST textures, no mipmaps, alpha cutout, double-sided (no cull),
/// depth-tested, soft Lambert + Fresnel accent rim (mirrors
/// `pet.shadeTexel` used by the CPU rasterizer).
pub const PetGpu = struct {
    gl: Procs,
    program: GLuint = 0,
    vao: GLuint = 0,
    vbo: GLuint = 0,
    ibo: GLuint = 0,
    textures: [4]GLuint = @splat(0),
    tex_unlit: [4]bool = @splat(false),
    tex_count: u32 = 0,
    geo_version: u64 = 0,
    skip_reason: SkipReason = .none,
    u_mvp: GLint = -1,
    u_nrm: GLint = -1,
    u_tex: GLint = -1,
    u_accent: GLint = -1,
    u_unlit: GLint = -1,
    u_opacity: GLint = -1,
    u_y_sign: GLint = -1,
    /// Rendering into a top-row-first target (the dmabuf worker's slot
    /// FBO): mirror clip-space Y and use top-left viewport/scissor math,
    /// matching the 2D renderer's `flip_y`. Without this the mesh came
    /// out vertically mirrored on the dmabuf path only.
    flip_y: bool = false,
    parts: std.ArrayList(pet_mod.Part) = .empty,

    fn compile(gl: Procs, kind: GLenum, src: [:0]const u8) !GLuint {
        const sh = gl.createShader(kind);
        if (sh == 0) return error.GlShaderFailed;
        const ptrs = [_][*]const GLchar{src.ptr};
        const lens = [_]GLint{@intCast(src.len)};
        gl.shaderSource(sh, 1, &ptrs, &lens);
        gl.compileShader(sh);
        var ok: GLint = 0;
        gl.getShaderiv(sh, GL_COMPILE_STATUS, &ok);
        if (ok == 0) {
            gl.deleteShader(sh);
            return error.GlCompileFailed;
        }
        return sh;
    }

    pub fn init(gpa: std.mem.Allocator, gl: Procs) !PetGpu {
        _ = gpa;
        var p = PetGpu{ .gl = gl };
        const vs = try compile(gl, GL_VERTEX_SHADER, PET_VERT_SRC);
        defer gl.deleteShader(vs);
        const fs = try compile(gl, GL_FRAGMENT_SHADER, PET_FRAG_SRC);
        defer gl.deleteShader(fs);
        const prog = gl.createProgram();
        if (prog == 0) return error.GlProgramFailed;
        errdefer gl.deleteProgram(prog);
        gl.attachShader(prog, vs);
        gl.attachShader(prog, fs);
        gl.linkProgram(prog);
        var linked: GLint = 0;
        gl.getProgramiv(prog, GL_LINK_STATUS, &linked);
        if (linked == 0) return error.GlLinkFailed;
        p.program = prog;
        p.u_mvp = gl.getUniformLocation(prog, "u_mvp");
        p.u_nrm = gl.getUniformLocation(prog, "u_nrm");
        p.u_tex = gl.getUniformLocation(prog, "u_tex");
        p.u_accent = gl.getUniformLocation(prog, "u_accent");
        p.u_unlit = gl.getUniformLocation(prog, "u_unlit");
        p.u_opacity = gl.getUniformLocation(prog, "u_opacity");
        p.u_y_sign = gl.getUniformLocation(prog, "u_y_sign");

        var vao: GLuint = 0;
        gl.genVertexArrays(1, @ptrCast(&vao));
        p.vao = vao;
        var bufs: [2]GLuint = undefined;
        gl.genBuffers(2, &bufs);
        p.vbo = bufs[0];
        p.ibo = bufs[1];
        return p;
    }

    pub fn deinit(self: *PetGpu, gpa: std.mem.Allocator) void {
        self.parts.deinit(gpa);
        for (&self.textures) |*t| {
            if (t.* != 0) {
                self.gl.deleteTextures(1, @ptrCast(t));
                t.* = 0;
            }
        }
        const bufs = [_]GLuint{ self.vbo, self.ibo };
        if (self.vbo != 0 or self.ibo != 0) self.gl.deleteBuffers(2, &bufs);
        if (self.vao != 0) self.gl.deleteVertexArrays(1, @ptrCast(&self.vao));
        if (self.program != 0) self.gl.deleteProgram(self.program);
        self.* = undefined;
    }

    pub fn upload(
        self: *PetGpu,
        gpa: std.mem.Allocator,
        verts: []const pet_mod.Vert,
        indices: []const u32,
        parts: []const pet_mod.Part,
        texes: []const PetTexUpload,
        unlit: []const bool,
        version: u64,
    ) !void {
        const gl = self.gl;
        // Transactional upload: prepare everything fallible BEFORE
        // touching existing GL state, commit the generation last.
        // On error the previously uploaded geometry/textures remain
        // bound and drawable; the caller must not draw with the new
        // version until this returns successfully.
        var parts_copy = try gpa.dupe(pet_mod.Part, parts);
        errdefer gpa.free(parts_copy);

        var new_textures: [4]GLuint = @splat(0);
        var new_unlit: [4]bool = @splat(false);
        const n = @min(texes.len, 4);
        for (texes[0..n], 0..) |tex, ti| {
            new_unlit[ti] = if (ti < unlit.len) unlit[ti] else false;
            if (tex.w == 0 or tex.h == 0 or tex.rgba.len < @as(usize, tex.w) * tex.h * 4) continue;
            var t: GLuint = 0;
            gl.genTextures(1, @ptrCast(&t));
            if (t == 0) continue;
            gl.bindTexture(GL_TEXTURE_2D, t);
            gl.pixelStorei(GL_UNPACK_ALIGNMENT, 1);
            gl.texParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
            gl.texParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
            gl.texParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
            gl.texParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
            gl.texImage2D(GL_TEXTURE_2D, 0, GLintCast(GL_RGBA8), @intCast(tex.w), @intCast(tex.h), 0, GL_RGBA, GL_UNSIGNED_BYTE, tex.rgba.ptr);
            gl.bindTexture(GL_TEXTURE_2D, 0);
            new_textures[ti] = t;
        }
        errdefer for (new_textures) |t| {
            if (t != 0) gl.deleteTextures(1, @ptrCast(&t));
        };

        // Vertex + index buffers (wholesale re-upload; pets are tiny).
        gl.bindVertexArray(self.vao);
        gl.bindBuffer(GL_ARRAY_BUFFER, self.vbo);
        const vbytes: GLsizeiptr = @intCast(verts.len * @sizeOf(pet_mod.Vert));
        gl.bufferData(GL_ARRAY_BUFFER, vbytes, if (verts.len > 0) @ptrCast(verts.ptr) else null, GL_STATIC_DRAW);
        gl.enableVertexAttribArray(0);
        gl.vertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, @sizeOf(pet_mod.Vert), @offsetOf(pet_mod.Vert, "pos"));
        gl.enableVertexAttribArray(1);
        gl.vertexAttribPointer(1, 3, GL_FLOAT, GL_FALSE, @sizeOf(pet_mod.Vert), @offsetOf(pet_mod.Vert, "norm"));
        gl.enableVertexAttribArray(2);
        gl.vertexAttribPointer(2, 2, GL_FLOAT, GL_FALSE, @sizeOf(pet_mod.Vert), @offsetOf(pet_mod.Vert, "uv"));
        gl.bindBuffer(GL_ELEMENT_ARRAY_BUFFER, self.ibo);
        const ibytes: GLsizeiptr = @intCast(indices.len * @sizeOf(u32));
        gl.bufferData(GL_ELEMENT_ARRAY_BUFFER, ibytes, if (indices.len > 0) @ptrCast(indices.ptr) else null, GL_STATIC_DRAW);
        gl.bindVertexArray(0);

        // Commit: retire old textures, install prepared state.
        for (&self.textures) |*t| {
            if (t.* != 0) {
                gl.deleteTextures(1, @ptrCast(t));
                t.* = 0;
            }
        }
        self.textures = new_textures;
        self.tex_unlit = new_unlit;
        self.tex_count = @intCast(n);
        self.parts.deinit(gpa);
        self.parts = std.ArrayList(pet_mod.Part).fromOwnedSlice(parts_copy);
        parts_copy = &.{};
        self.geo_version = version;
    }

    fn GLintCast(v: GLenum) GLint {
        return @bitCast(v);
    }

    pub fn draw(
        self: *PetGpu,
        bone_mvp: []const pet_mod.Mat4,
        bone_nrm: []const pet_mod.Mat4,
        accent_rgb: u32,
        opacity: f32,
        rx: i32,
        ry: i32,
        rw: i32,
        rh: i32,
        clip_x: i32,
        clip_y: i32,
        clip_w: i32,
        clip_h: i32,
        win_w: i32,
        win_h: i32,
    ) void {
        self.skip_reason = .none;
        if (rw <= 0 or rh <= 0 or clip_w <= 0 or clip_h <= 0 or win_w <= 0 or win_h <= 0) {
            self.skip_reason = .empty_rect;
            return;
        }
        if (self.program == 0) {
            self.skip_reason = .no_program;
            return;
        }
        if (self.parts.items.len == 0) {
            self.skip_reason = .no_parts;
            return;
        }
        const gl = self.gl;
        // Screen rects are top-left origin; GL viewport/scissor are
        // bottom-left. The viewport stays the FULL mesh rect (matrices
        // were framed for it); only the scissor clips. Depth clear is
        // scissor-constrained too.
        // With flip_y the target's row 0 is the image top, so top-left
        // coords map straight through.
        gl.viewport(rx, if (self.flip_y) ry else win_h - (ry + rh), rw, rh);
        gl.enable(GL_SCISSOR_TEST);
        gl.scissor(clip_x, if (self.flip_y) clip_y else win_h - (clip_y + clip_h), clip_w, clip_h);
        gl.enable(GL_DEPTH_TEST);
        gl.depthFunc(GL_LESS); // matches CPU rasterizer (strict <)
        gl.depthMask(GL_TRUE);
        gl.clearDepthf(1.0);
        gl.clear(GL_DEPTH_BUFFER_BIT);
        gl.enable(GL_BLEND);
        gl.blendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
        gl.useProgram(self.program);
        gl.uniform3f(
            self.u_accent,
            @as(f32, @floatFromInt((accent_rgb >> 16) & 0xFF)) / 255.0,
            @as(f32, @floatFromInt((accent_rgb >> 8) & 0xFF)) / 255.0,
            @as(f32, @floatFromInt(accent_rgb & 0xFF)) / 255.0,
        );
        gl.uniform1f(self.u_opacity, std.math.clamp(opacity, 0.0, 1.0));
        gl.uniform1f(self.u_y_sign, if (self.flip_y) -1.0 else 1.0);
        gl.activeTexture(GL_TEXTURE0);
        gl.uniform1i(self.u_tex, 0);
        gl.bindVertexArray(self.vao);

        var drawn: usize = 0;
        for (self.parts.items) |part| {
            if (part.bone >= bone_mvp.len or part.bone >= bone_nrm.len) continue;
            if (part.material >= self.tex_count) continue;
            const tex = self.textures[part.material];
            if (tex == 0) continue;
            drawn += 1;
            gl.bindTexture(GL_TEXTURE_2D, tex);
            gl.uniformMatrix4fv(self.u_mvp, 1, GL_FALSE, &bone_mvp[part.bone]);
            gl.uniformMatrix4fv(self.u_nrm, 1, GL_FALSE, &bone_nrm[part.bone]);
            gl.uniform1f(self.u_unlit, if (self.tex_unlit[part.material]) 1.0 else 0.0);
            gl.drawElements(GL_TRIANGLES, @intCast(part.idx_count), GL_UNSIGNED_INT, @as(usize, @intCast(part.idx_start)) * @sizeOf(u32));
        }

        if (drawn == 0) self.skip_reason = .no_textured_parts;
        gl.bindTexture(GL_TEXTURE_2D, 0);
        gl.bindVertexArray(0);
        gl.depthMask(GL_TRUE);
        gl.disable(GL_DEPTH_TEST);
        gl.disable(GL_SCISSOR_TEST);
        gl.viewport(0, 0, win_w, win_h);
    }
};
