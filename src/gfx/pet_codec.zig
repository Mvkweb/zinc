//! ZPK1 binary codec for pet models: wire format, validation, and
//! blob encode/decode. Extracted from pet.zig (Phase 6A) — no format
//! or behavior change. Model types live in pet.zig (core); this file
//! only (de)serializes them. Fit envelopes and track indexes are
//! derived data and are never serialized.

const std = @import("std");
const pet = @import("pet.zig");

const Model = pet.Model;
const Bone = pet.Bone;
const Part = pet.Part;
const Vert = pet.Vert;
const Material = pet.Material;
const Anim = pet.Anim;
const Track = pet.Track;
const Channel = pet.Channel;
const Key = pet.Key;
const Interp = pet.Interp;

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

// --------------------------------------------------------------------- codec tests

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
