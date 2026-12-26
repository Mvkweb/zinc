//! Native Indium globe (`G` op): Arctic Shell's dithered Earth, turning on
//! its own. The app sends one op and may exit; Zinc keeps the spin and
//! rewrites the globe's rows as ordinary dither ops, so every renderer draws
//! it without knowing about it.
//!
//! Port of dither-sdk's DitherGlobe / Arctic's globe.frag. Everything that
//! doesn't depend on the spin is computed once per cell.

const std = @import("std");
const land = @import("world_land.zig");
const DrawOp = @import("indium.zig").DrawOp;

/// Arctic's own idle rate; a cell takes far longer than this to change.
const frame_ms = 22.0;
const hatched = 2;

pub const Ink = struct { rgb: u32 = 0, op: u8 = 0 };

pub const Spec = struct {
    pub const max_radius = 128;

    x: i32 = 0,
    y: i32 = 0,
    /// Dither cell in pixels, globe radius in cells. The grid adds four
    /// cells of atmosphere on every side.
    cell: u8 = 2,
    radius: u16 = 0,
    spin_deg: f32 = 0,
    tilt_deg: f32 = 18,
    /// Degrees per second.
    speed_deg: f32 = 6,
    sun_lat_deg: f32 = 0,
    sun_lon_deg: f32 = 0,
    day: Ink = .{},
    night: Ink = .{},
    air: Ink = .{},

    /// `x,y,cell,radius,spin,tilt,speed,sun_lat,sun_lon,day,op,night,op,air,op`
    pub fn parse(rest: []const u8) ?Spec {
        var it = std.mem.splitScalar(u8, rest, ',');
        var self: Spec = .{};
        self.x = int(i32, &it, 10) orelse return null;
        self.y = int(i32, &it, 10) orelse return null;
        self.cell = std.math.clamp(int(u8, &it, 10) orelse return null, 1, 8);
        self.radius = int(u16, &it, 10) orelse return null;
        if (self.radius == 0 or self.radius > max_radius) return null;
        inline for (.{ "spin_deg", "tilt_deg", "speed_deg", "sun_lat_deg", "sun_lon_deg" }) |field| {
            const v = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
            if (!std.math.isFinite(v) or @abs(v) > 100_000) return null;
            @field(self, field) = v;
        }
        inline for (.{ "day", "night", "air" }) |field| {
            @field(self, field) = .{ .rgb = int(u24, &it, 16) orelse return null, .op = int(u8, &it, 10) orelse return null };
        }
        return self;
    }

    fn int(comptime T: type, it: *std.mem.SplitIterator(u8, .scalar), base: u8) ?T {
        return std.fmt.parseInt(T, it.next() orelse return null, base) catch null;
    }

    fn size(self: Spec) usize {
        return 2 * @as(usize, self.radius) + 8;
    }
};

const Zone = enum(u8) { none, surface, air };

/// The spin-independent half of globe.frag for one cell.
const Cell = struct {
    zone: Zone = .none,
    threshold: f32 = 0,
    /// Surface normal after the tilt, before the spin.
    normal: [3]f32 = undefined,
    /// Longitude before the spin, in mask columns, and the mask row.
    column: f32 = 0,
    row: u16 = 0,
    rim: f32 = 0,
    model: f32 = 0,
    /// Glow left at this distance from the rim, and the direction outwards.
    glow: f32 = 0,
    out: [2]f32 = undefined,
};

pub const Globe = struct {
    spec: Spec,
    cells: []Cell,
    mask: land.Mask,
    /// How many of the layer's leading ops are the globe's.
    op_count: usize = 0,
    since_ms: f32 = 0,

    pub fn create(gpa: std.mem.Allocator, spec: Spec) !*Globe {
        const self = try gpa.create(Globe);
        errdefer gpa.destroy(self);
        self.* = .{ .spec = spec, .cells = try gpa.alloc(Cell, spec.size() * spec.size()), .mask = undefined };
        land.decode(&self.mask);
        const n = spec.size();
        for (0..n) |y| for (0..n) |x| {
            self.cells[y * n + x] = prepare(spec, x, y);
        };
        return self;
    }

    pub fn destroy(self: *Globe, gpa: std.mem.Allocator) void {
        gpa.free(self.cells);
        gpa.destroy(self);
    }

    pub fn moving(self: *const Globe) bool {
        return self.spec.speed_deg != 0;
    }

    /// Advance by `dt_ms`. True when the globe is due for new ops.
    pub fn step(self: *Globe, dt_ms: f32) bool {
        if (!self.moving()) return false;
        self.since_ms += dt_ms;
        if (self.since_ms < frame_ms) return false;
        // Coming back from being off-screen must not jump.
        self.spec.spin_deg = @mod(self.spec.spin_deg + self.spec.speed_deg * @min(self.since_ms, 100) / 1000, 360);
        self.since_ms = 0;
        return true;
    }

    /// Replace the globe's ops at the front of `ops`.
    pub fn draw(self: *Globe, gpa: std.mem.Allocator, ops: *std.ArrayList(DrawOp)) !void {
        const n = self.spec.size();
        var fresh: std.ArrayList(DrawOp) = .empty;
        defer fresh.deinit(gpa);
        try fresh.ensureTotalCapacity(gpa, self.op_count + 64);

        const spin = std.math.degreesToRadians(self.spec.spin_deg);
        const turned = self.spec.spin_deg / 360 * land.columns;
        const sun = self.sunBeforeSpin(spin);
        const sun_view = self.sunInView(sun);
        const inks = [_]Ink{ self.spec.day, self.spec.night, self.spec.air };

        var row: [2 * Spec.max_radius + 8]u8 = undefined;
        for (0..n) |y| {
            for (self.cells[y * n ..][0..n], row[0..n]) |*cell, *out| out.* = switch (cell.zone) {
                .none => 0,
                .air => if (airTone(cell, sun_view) > cell.threshold) 3 else 0,
                .surface => self.surface(cell, sun, turned),
            };
            // Lit cells of one Bayer column sit 4 apart: one op per run.
            for (0..4) |phase| {
                var x = phase;
                while (x < n) {
                    const start = x;
                    const shade = row[x];
                    x += 4;
                    if (shade == 0) continue;
                    while (x < n and row[x] == shade) x += 4;
                    try fresh.append(gpa, self.run(start, y, x - start, inks[shade - 1]));
                }
            }
        }
        try ops.replaceRange(gpa, 0, self.op_count, fresh.items);
        self.op_count = fresh.items.len;
    }

    /// 0 dark, 1 day ink, 2 night ink.
    fn surface(self: *const Globe, cell: *const Cell, sun: [3]f32, turned: f32) u8 {
        const lit = cell.normal[0] * sun[0] + cell.normal[1] * sun[1] + cell.normal[2] * sun[2];
        const shade = std.math.clamp((lit + 0.08) / 1.08, 0, 1);
        const day = shade > 0.12;
        const column: usize = @intFromFloat(@mod(cell.column + turned, land.columns));
        const on_land = self.mask.isSet(@as(usize, cell.row) * land.columns + @min(column, land.columns - 1));
        const ocean = 0.18;
        const tone = if (on_land)
            (if (day) 0.07 + 0.93 * shade else 0.22 + 0.4 * cell.model)
        else if (day)
            shade * (ocean * (0.5 + cell.rim) + cell.rim * 0.1)
        else
            (0.05 + 0.25 * cell.rim) * cell.model;
        if (tone <= cell.threshold) return 0;
        return if (day) 1 else 2;
    }

    fn airTone(cell: *const Cell, sun_view: [2]f32) f32 {
        const len = @max(@sqrt(sun_view[0] * sun_view[0] + sun_view[1] * sun_view[1]), 0.0001);
        const facing = @max(0, (cell.out[0] * sun_view[0] + cell.out[1] * sun_view[1]) / len) * @min(1, len * 1.4);
        return cell.glow * cell.glow * (0.2 + 0.5 * facing);
    }

    /// The sun turned back by the spin, in the frame of `Cell.normal`.
    fn sunBeforeSpin(self: *const Globe, spin: f32) [3]f32 {
        const lat = std.math.degreesToRadians(self.spec.sun_lat_deg);
        const lon = std.math.degreesToRadians(self.spec.sun_lon_deg) - spin;
        return .{ @cos(lat) * @sin(lon), @sin(lat), @cos(lat) * @cos(lon) };
    }

    fn sunInView(self: *const Globe, sun: [3]f32) [2]f32 {
        const tilt = -std.math.degreesToRadians(self.spec.tilt_deg);
        return .{ sun[0], sun[1] * @cos(tilt) + sun[2] * @sin(tilt) };
    }

    fn run(self: *const Globe, x: usize, y: usize, len: usize, ink: Ink) DrawOp {
        const cell: i32 = self.spec.cell;
        const left = self.spec.x + @as(i32, @intCast(x)) * cell;
        const top = self.spec.y + @as(i32, @intCast(y)) * cell;
        if (len <= 4) return .{ .line = .{ .x = left, .y = top, .w = cell, .h = cell, .rgb = ink.rgb, .op = ink.op } };
        // `hatched` inks every 4th cell of a one-row rect, from the 4th on.
        return .{ .dither_rect = .{
            .x = left - 3 * cell,
            .y = top,
            .w = @as(i32, @intCast(len)) * cell,
            .h = cell,
            .radius = 0,
            .c0_rgb = ink.rgb,
            .c0_op = ink.op,
            .c1_rgb = 0,
            .c1_op = 0,
            .dir = .horizontal,
            .dither = true,
            .cell = self.spec.cell,
            .pattern = hatched,
        } };
    }
};

fn prepare(spec: Spec, x: usize, y: usize) Cell {
    const bayer = [16]u8{ 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 };
    const r: f32 = @floatFromInt(spec.radius);
    const c = r + 4;
    const nx = (@as(f32, @floatFromInt(x)) + 0.5 - c) / r;
    const ny = (c - @as(f32, @floatFromInt(y)) - 0.5) / r;
    const r2 = nx * nx + ny * ny;
    var cell: Cell = .{ .threshold = (@as(f32, @floatFromInt(bayer[(y % 4) * 4 + x % 4])) + 0.5) / 16 };
    if (r2 <= 1) {
        const nz = @sqrt(1 - r2);
        const tilt = -std.math.degreesToRadians(spec.tilt_deg);
        const wy = std.math.clamp(ny * @cos(tilt) - nz * @sin(tilt), -1, 1);
        const wz = ny * @sin(tilt) + nz * @cos(tilt);
        cell.zone = .surface;
        cell.normal = .{ nx, wy, wz };
        cell.column = (std.math.atan2(nx, wz) / (2 * std.math.pi) + 0.5) * land.columns;
        const row = (0.5 - std.math.asin(wy) / std.math.pi) * land.rows;
        cell.row = @intFromFloat(std.math.clamp(row, 0, land.rows - 1));
        cell.rim = (1 - nz) * (1 - nz) * (1 - nz);
        // globe.frag's key light: upper left, towards the viewer.
        cell.model = std.math.clamp((nx * -0.668 + ny * 0.385 + nz * 0.637 + 0.3) / 1.3, 0, 1);
    } else {
        const len = @sqrt(r2);
        cell.glow = 1 - (len - 1) / 0.077;
        cell.out = .{ nx / len, ny / len };
        if (cell.glow > 0) cell.zone = .air;
    }
    return cell;
}

test "globe op parses and rejects junk" {
    const spec = Spec.parse("4,6,2,52,10,18,6,-23.4,-150,E5CCC9,255,DFBFBC,158,E5CCC9,178").?;
    try std.testing.expectEqual(@as(u16, 52), spec.radius);
    try std.testing.expectEqual(@as(f32, -150), spec.sun_lon_deg);
    try std.testing.expectEqual(Ink{ .rgb = 0xDFBFBC, .op = 158 }, spec.night);
    for ([_][]const u8{ "", "0,0,2", "0,0,2,0,0,0,0,0,0,0,0,0,0,0,0", "0,0,2,9999,0,0,0,0,0,0,0,0,0,0,0", "0,0,2,20,nan,0,0,0,0,0,0,0,0,0,0", "0,0,2,20,inf,0,0,0,0,0,0,0,0,0,0" }) |bad| {
        try std.testing.expect(Spec.parse(bad) == null);
    }
}

test "globe turns by itself and leaves the layer's other ops alone" {
    const gpa = std.testing.allocator;
    const globe = try Globe.create(gpa, .{ .radius = 40, .day = .{ .rgb = 1, .op = 255 }, .night = .{ .rgb = 2, .op = 255 }, .air = .{ .rgb = 3, .op = 255 } });
    defer globe.destroy(gpa);
    var ops: std.ArrayList(DrawOp) = .empty;
    defer ops.deinit(gpa);
    try ops.append(gpa, .{ .line = .{ .x = 77, .y = 0, .w = 1, .h = 1, .rgb = 9 } });
    try globe.draw(gpa, &ops);
    const before = try gpa.dupe(DrawOp, ops.items);
    defer gpa.free(before);

    try std.testing.expect(!globe.step(10));
    var turns: usize = 0;
    for (0..600) |_| turns += @intFromBool(globe.step(16));
    try std.testing.expect(turns > 250);
    try globe.draw(gpa, &ops);
    try std.testing.expectEqual(globe.op_count + 1, ops.items.len);
    try std.testing.expectEqual(@as(i32, 77), ops.items[ops.items.len - 1].line.x);
    var same = before.len == ops.items.len;
    if (same) for (before, ops.items) |a, b| {
        if (!std.meta.eql(a, b)) same = false;
    };
    try std.testing.expect(!same);
    const edge = 2 * (2 * 40 + 8);
    for (ops.items[0..globe.op_count]) |op| switch (op) {
        .line => |l| try std.testing.expect(l.x >= 0 and l.y >= 0 and l.x + l.w <= edge and l.y + l.h <= edge),
        .dither_rect => |d| try std.testing.expect(d.x >= -6 and d.y >= 0 and d.y + d.h <= edge),
        else => return error.TestUnexpectedResult,
    };
}

test "a run lights every fourth cell and nothing else" {
    const software = @import("../render/software.zig");
    const gpa = std.testing.allocator;
    const globe = try Globe.create(gpa, .{ .x = 8, .radius = 8 });
    defer globe.destroy(gpa);
    const d = globe.run(1, 2, 12, .{ .rgb = 0xFFFFFF, .op = 255 }).dither_rect;
    var px: [48 * 8]u32 = @splat(0);
    software.fillDitherRectPremult(&px, 48, 8, d.x, d.y, d.w, d.h, d.radius, d.c0_rgb, d.c0_op, d.c1_rgb, d.c1_op, d.dir == .horizontal, d.dither, d.cell, d.pattern, null);
    for (0..8) |y| for (0..48) |x| {
        const cx = x / 2;
        const lit = y / 2 == 2 and (cx == 4 + 1 or cx == 4 + 5 or cx == 4 + 9);
        try std.testing.expectEqual(lit, px[y * 48 + x] != 0);
    };
}
