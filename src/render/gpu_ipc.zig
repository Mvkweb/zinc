//! Shared IPC wire protocol and shared-memory layout between `zinc` and the
//! ephemeral `zinc-gpu` DMA-BUF render worker.
//!
//! No Wayland, C-header, or GL library dependencies: imports only `std` and
//! `render/gl.zig` types so both processes compile cleanly against exact ABI layouts.

const std = @import("std");
const linux = std.os.linux;
const gl_mod = @import("gl.zig");

pub const SHM_SIZE: usize = 8 * 1024 * 1024;
pub const ATLAS_OFFSET: usize = 0;
pub const ATLAS_MAX_BYTES: usize = 3 * 1024 * 1024;
pub const COLOR_ATLAS_OFFSET: usize = ATLAS_MAX_BYTES;
pub const COLOR_ATLAS_BYTES: usize = 256 * 256 * 4;
/// 3D pet GPU regions (single pet, see wl_dmabuf sender):
/// PET_TEX: per-material RGBA, rows bottom-first (GL order), offsets in
/// ParentMsg.pet_tex_off. PET_GEOM: verts, then indices, then parts
/// (offsets via helpers below). PET_MATS: bone MVP[] then normal[].
/// SHM ownership invariant (single outstanding render): the parent
/// owns SHM while preparing a render request and must not overwrite
/// any SHM region (atlas, pet, instances) after submitting until the
/// worker replies `frame_ready` for that frame_seq. The worker owns
/// the submitted snapshot until then and calls glFinish before the
/// ack. Worker consumption, GPU completion, and compositor release
/// of the exported DMA-BUF slot are distinct lifetime events; the
/// MAX_SLOTS pool governs color buffers, while the single shared
/// regions are safe only under this one-in-flight rule.
pub const PET_TEX_OFFSET: usize = COLOR_ATLAS_OFFSET + COLOR_ATLAS_BYTES;
pub const PET_TEX_BYTES: usize = 1024 * 1024;
pub const PET_GEOM_OFFSET: usize = PET_TEX_OFFSET + PET_TEX_BYTES;
pub const PET_GEOM_BYTES: usize = 1024 * 1024;
pub const PET_MATS_OFFSET: usize = PET_GEOM_OFFSET + PET_GEOM_BYTES;
pub const PET_MATS_BYTES: usize = 64 * 1024;
pub const PET_MAX_BONES: usize = 256; // engine MAX_BONES; PET_MATS holds 256*2*64B = 32KiB
pub const PET_MAX_MATS: usize = 4;
pub const INSTANCES_OFFSET: usize = PET_MATS_OFFSET + PET_MATS_BYTES;
pub const MAX_INSTANCES: usize = (SHM_SIZE - INSTANCES_OFFSET) / @sizeOf(gl_mod.Instance);

pub fn petGeomIndicesOffset(vert_count: usize) usize {
    const bytes = vert_count * 32; // pet.Vert: pos3+norm3+uv2 f32
    return (bytes + 7) & ~@as(usize, 7);
}

pub fn petGeomPartsOffset(vert_count: usize, idx_count: usize) usize {
    const bytes = petGeomIndicesOffset(vert_count) + idx_count * 4;
    return (bytes + 7) & ~@as(usize, 7);
}

pub const MAX_SLOTS: usize = 3;
pub const MAX_PLANES: usize = 4;
pub const MAX_MODS: usize = 16;

pub const DRM_FORMAT_ARGB8888: u32 = 0x34325241;
pub const DRM_FORMAT_MOD_INVALID: u64 = 0x00ffffffffffffff;

pub const ParentTag = enum(u32) {
    init = 1,
    resize = 2,
    render = 3,
    shutdown = 4,
};

pub const ParentMsg = extern struct {
    tag: ParentTag,
    slot: u32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    atlas_size: u32 = 0,
    atlas_dirty: u32 = 0,
    color_atlas_size: u16 = 0,
    color_atlas_dirty: u16 = 0,
    instance_count: u32 = 0,
    fourcc: u32 = DRM_FORMAT_ARGB8888,
    gen: u32 = 0,
    mod_count: u32 = 0,
    frame_seq: u64 = 0,
    dev_id: u64 = 0,
    // 3D pet (single-pet GPU path). pet_generation changes => re-upload
    // geometry/textures from SHM pet regions; matrices upload every
    // frame. Descriptor fields (counts, tex dims/offsets, unlit) are
    // filled from the model every frame; only the bytes are versioned.
    pet_generation: u64 = 0,
    pet_tex_count: u32 = 0,
    pet_vert_count: u32 = 0,
    pet_idx_count: u32 = 0,
    pet_part_count: u32 = 0,
    pet_bone_count: u32 = 0,
    pet_x: i32 = 0,
    pet_y: i32 = 0,
    pet_w: i32 = 0,
    pet_h: i32 = 0,
    // Effective clip rect in window pixels (top-left origin), already
    // intersected with layer clip + window by the producer. The mesh
    // viewport (pet_x/y/w/h) stays whole; clipping is scissor-only.
    pet_clip_x: i32 = 0,
    pet_clip_y: i32 = 0,
    pet_clip_w: i32 = 0,
    pet_clip_h: i32 = 0,
    pet_opacity: f32 = 1.0,
    pet_accent: u32 = 0,
    pet_tex_w: [PET_MAX_MATS]u32 = @splat(0),
    pet_tex_h: [PET_MAX_MATS]u32 = @splat(0),
    pet_tex_off: [PET_MAX_MATS]u32 = @splat(0),
    pet_unlit: [PET_MAX_MATS]u32 = @splat(0),
    mods: [MAX_MODS]u64 = @splat(0),
};

pub const WorkerTag = enum(u32) {
    buffer_export = 1,
    frame_ready = 2,
    failed = 3,
};

pub const WorkerMsg = extern struct {
    tag: WorkerTag,
    slot: u32 = 0,
    gen: u32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    fourcc: u32 = 0,
    num_planes: u32 = 0,
    pad: u32 = 0,
    modifier: u64 = DRM_FORMAT_MOD_INVALID,
    frame_seq: u64 = 0,
    offsets: [MAX_PLANES]u32 = @splat(0),
    strides: [MAX_PLANES]u32 = @splat(0),
};

fn cmsgAlign(n: usize) usize {
    const a: usize = linux.cmsg_align;
    return (n + a - 1) & ~(a - 1);
}

pub fn sendMsg(sock: linux.fd_t, payload: []const u8, fds: []const i32) !void {
    if (fds.len > MAX_PLANES) return error.TooManyFds;

    var iov = [1]std.posix.iovec_const{.{
        .base = payload.ptr,
        .len = payload.len,
    }};

    const hdr_len = cmsgAlign(@sizeOf(linux.cmsghdr));
    const fd_bytes = fds.len * @sizeOf(i32);
    const ctrl_space = cmsgAlign(hdr_len + fd_bytes);
    var ctrl_buf: [128]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);

    var msg: linux.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = null,
        .controllen = 0,
        .flags = 0,
    };

    if (fds.len > 0) {
        if (ctrl_space > ctrl_buf.len) return error.ControlOverflow;
        const cmsg: *linux.cmsghdr = @ptrCast(@alignCast(&ctrl_buf));
        cmsg.* = .{
            .len = hdr_len + fd_bytes,
            .level = linux.SOL.SOCKET,
            .type = linux.SCM.RIGHTS,
        };
        @memcpy(ctrl_buf[hdr_len .. hdr_len + fd_bytes], std.mem.sliceAsBytes(fds));
        msg.control = &ctrl_buf;
        msg.controllen = ctrl_space;
    }

    while (true) {
        const rc = linux.sendmsg(sock, &msg, linux.MSG.NOSIGNAL);
        const err = linux.errno(rc);
        switch (err) {
            .SUCCESS => {
                if (rc == 0) return error.Closed;
                return;
            },
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            else => return error.SendFailed,
        }
    }
}

pub const RecvResult = struct {
    bytes: usize = 0,
    fd_count: usize = 0,
    fds: [MAX_PLANES]i32 = @splat(-1),

    pub fn closeAll(self: *RecvResult) void {
        for (self.fds[0..self.fd_count]) |fd| {
            if (fd >= 0) _ = linux.close(fd);
        }
        self.fd_count = 0;
    }
};

pub fn recvMsg(sock: linux.fd_t, payload: []u8) !RecvResult {
    var iov = [1]std.posix.iovec{.{
        .base = payload.ptr,
        .len = payload.len,
    }};
    var ctrl_buf: [128]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var msg: linux.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = &ctrl_buf,
        .controllen = ctrl_buf.len,
        .flags = 0,
    };

    while (true) {
        const rc = linux.recvmsg(sock, &msg, linux.MSG.CMSG_CLOEXEC);
        const err = linux.errno(rc);
        switch (err) {
            .SUCCESS => {
                if (rc == 0) return error.Closed;
                var res = RecvResult{ .bytes = rc };
                const hdr_len = cmsgAlign(@sizeOf(linux.cmsghdr));
                var off: usize = 0;
                const clen: usize = msg.controllen;
                while (off + @sizeOf(linux.cmsghdr) <= clen) {
                    const chdr: *const linux.cmsghdr = @ptrCast(@alignCast(&ctrl_buf[off]));
                    if (chdr.len < @sizeOf(linux.cmsghdr) or off + chdr.len > clen) break;
                    if (chdr.level == linux.SOL.SOCKET and chdr.type == linux.SCM.RIGHTS and chdr.len >= hdr_len) {
                        const data_len = chdr.len - hdr_len;
                        const count = data_len / @sizeOf(i32);
                        const fd_bytes = ctrl_buf[off + hdr_len .. off + chdr.len];
                        var i: usize = 0;
                        while (i < count) : (i += 1) {
                            const b = i * @sizeOf(i32);
                            const fd = std.mem.bytesToValue(i32, fd_bytes[b..][0..4]);
                            if (res.fd_count < MAX_PLANES) {
                                res.fds[res.fd_count] = fd;
                                res.fd_count += 1;
                            } else if (fd >= 0) {
                                _ = linux.close(fd);
                            }
                        }
                    }
                    const step = cmsgAlign(chdr.len);
                    if (step == 0) break;
                    off += step;
                }
                return res;
            },
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            else => return error.RecvFailed,
        }
    }
}

test "ipc structs fit single seqpacket datagram and match shm layout" {
    try std.testing.expect(INSTANCES_OFFSET + @sizeOf(gl_mod.Instance) <= SHM_SIZE);
    try std.testing.expect(MAX_INSTANCES >= 10000);
    try std.testing.expect(@sizeOf(ParentMsg) <= 512);
    try std.testing.expect(@sizeOf(WorkerMsg) <= 256);
}
