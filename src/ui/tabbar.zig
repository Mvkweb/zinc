//! Tab bar geometry and hit-testing (pure, headless-testable). Drawing
//! lives in the App (software.fillRect / glyph blits); this module only
//! decides where tabs, per-tab close buttons and the "+" button sit.
//!
//! Layout: uniform-width tabs, shrink-to-fit between scaled MIN_TAB_W and
//! MAX_TAB_W, a fixed "+" button pinned at the right edge. In CSD mode the
//! strip shares the header row (window controls keep the right 3 * csdBtnW);
//! otherwise it is a standalone row above the terminal.

const std = @import("std");

pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn contains(self: Rect, px: i32, py: i32) bool {
        return px >= self.x and px < self.x + self.w and py >= self.y and py < self.y + self.h;
    }
};

pub const Hit = union(enum) {
    none,
    tab: usize,
    close: usize,
    plus,
};

pub const MARGIN: i32 = 6;
pub const GAP: i32 = 3;
pub const MIN_TAB_W: i32 = 36;
pub const MAX_TAB_W: i32 = 240;
pub const CLOSE_W: i32 = 18;
/// Tabs narrower than this hide the per-tab close affordance (middle-click
/// and Ctrl+Shift+W still close).
pub const CLOSE_MIN_TAB_W: i32 = 64;

fn sPx(logical: i32, scale_120: u32) i32 {
    if (logical <= 0) return 0;
    return @intCast(@max(@as(i64, 1), @divFloor(@as(i64, logical) * @as(i64, scale_120) + 60, 120)));
}

pub const Layout = struct {
    x0: i32,
    y0: i32,
    /// Total strip width available (tabs + plus); hits beyond it are none.
    avail_w: i32,
    h: i32,
    n: usize,
    tab_w: i32,
    plus: Rect,
    scale_120: u32 = 120,
    gap: i32 = GAP,
    close_w: i32 = CLOSE_W,
    close_min_tab_w: i32 = CLOSE_MIN_TAB_W,

    pub fn tabRect(self: Layout, i: usize) Rect {
        return .{
            .x = self.x0 + @as(i32, @intCast(i)) * (self.tab_w + self.gap),
            .y = self.y0,
            .w = self.tab_w,
            .h = self.h,
        };
    }

    pub fn hasClose(self: Layout) bool {
        return self.tab_w >= self.close_min_tab_w;
    }

    pub fn closeRect(self: Layout, i: usize) Rect {
        const r = self.tabRect(i);
        const pad_v = sPx(12, self.scale_120);
        const min_side = sPx(8, self.scale_120);
        const margin = sPx(5, self.scale_120);
        const side = @min(self.close_w, @max(min_side, self.h - pad_v));
        return .{
            .x = r.x + r.w - side - margin,
            .y = r.y + @divFloor(r.h - side, 2),
            .w = side,
            .h = side,
        };
    }

    pub fn textStartX(self: Layout, i: usize, has_dot: bool) i32 {
        const r = self.tabRect(i);
        return r.x + sPx(if (has_dot) 18 else 10, self.scale_120);
    }

    pub fn textMaxX(self: Layout, i: usize) i32 {
        const r = self.tabRect(i);
        const max_pill_x = @min(r.x + r.w, self.plus.x - self.gap);
        const right_pad = sPx(6, self.scale_120);
        if (self.hasClose()) {
            return @min(max_pill_x - right_pad, self.closeRect(i).x - right_pad);
        }
        return max_pill_x - right_pad;
    }

    /// Max title codepoints that fit cleanly between start pad (+ optional
    /// activity dot) and the close affordance / pill right edge.
    pub fn titleCharsFor(self: Layout, cw: i32, has_dot: bool) usize {
        if (cw <= 0 or self.n == 0) return 0;
        const left_pad = sPx(if (has_dot) 18 else 10, self.scale_120);
        const right_pad = sPx(6, self.scale_120) + (if (self.hasClose()) self.close_w + sPx(6, self.scale_120) else 0);
        const avail = self.tab_w - left_pad - right_pad;
        if (avail <= 0) return 0;
        return @intCast(@divFloor(avail, cw));
    }

    /// Max title codepoints that fit beside the close affordance.
    pub fn titleChars(self: Layout, cw: i32) usize {
        return self.titleCharsFor(cw, false);
    }

    pub fn hit(self: Layout, px: i32, py: i32) Hit {
        if (py < self.y0 or py >= self.y0 + self.h) return .none;
        if (px < self.x0 or px >= self.x0 + self.avail_w) return .none;
        if (self.plus.contains(px, py)) return .plus;
        var i: usize = 0;
        while (i < self.n) : (i += 1) {
            const r = self.tabRect(i);
            if (r.x >= self.plus.x) break;
            if (r.contains(px, py)) {
                if (self.hasClose() and self.closeRect(i).contains(px, py)) return .{ .close = i };
                return .{ .tab = i };
            }
        }
        return .none;
    }
};

/// Compute a HiDPI-scaled strip layout. `avail_w` is the width left for
/// tabs + plus (window width minus CSD controls when merged). `n` may be 0.
pub fn layoutScaled(x0: i32, y0: i32, avail_w: i32, h: i32, n: usize, scale_120: u32) Layout {
    const gap = sPx(GAP, scale_120);
    const min_tab_w = sPx(MIN_TAB_W, scale_120);
    const max_tab_w = sPx(MAX_TAB_W, scale_120);
    const close_w = sPx(CLOSE_W, scale_120);
    const close_min_tab_w = sPx(CLOSE_MIN_TAB_W, scale_120);
    const plus_max = sPx(28, scale_120);
    const plus_min = sPx(16, scale_120);
    const plus_pad = sPx(8, scale_120);
    const plus_w: i32 = @min(plus_max, @max(plus_min, h - plus_pad));
    const plus_x = x0 + @max(0, avail_w - plus_w);
    const plus: Rect = .{ .x = plus_x, .y = y0 + @divFloor(h - plus_w, 2), .w = plus_w, .h = plus_w };
    var tab_w: i32 = 0;
    if (n > 0) {
        const tabs_avail = @max(0, avail_w - plus_w - gap);
        const slot = @divFloor(tabs_avail, @as(i32, @intCast(n)));
        tab_w = std.math.clamp(slot - gap, min_tab_w, max_tab_w);
    }
    return .{
        .x0 = x0,
        .y0 = y0,
        .avail_w = avail_w,
        .h = h,
        .n = n,
        .tab_w = tab_w,
        .plus = plus,
        .scale_120 = scale_120,
        .gap = gap,
        .close_w = close_w,
        .close_min_tab_w = close_min_tab_w,
    };
}

/// Compute a strip layout at 1x scale (120/120).
pub fn layout(x0: i32, y0: i32, avail_w: i32, h: i32, n: usize) Layout {
    return layoutScaled(x0, y0, avail_w, h, n, 120);
}

test "tabbar layout fits uniform tabs and pins plus" {
    const l = layout(6, 0, 600, 30, 3);
    try std.testing.expectEqual(@as(usize, 3), l.n);
    try std.testing.expect(l.tab_w >= MIN_TAB_W and l.tab_w <= MAX_TAB_W);
    // plus pinned at right edge of the available width
    try std.testing.expectEqual(@as(i32, 6 + 600 - l.plus.w), l.plus.x);
    // tabs do not overlap the plus button at sane counts
    const last = l.tabRect(2);
    try std.testing.expect(last.x + last.w <= l.plus.x);
}

test "tabbar hit routes tab, close and plus" {
    const l = layout(6, 0, 600, 30, 3);
    try std.testing.expect(l.hasClose());
    const r0 = l.tabRect(0);
    try std.testing.expectEqual(Hit{ .tab = 0 }, l.hit(r0.x + 4, r0.y + 15));
    const c0 = l.closeRect(0);
    try std.testing.expectEqual(Hit{ .close = 0 }, l.hit(c0.x + 2, c0.y + 2));
    try std.testing.expectEqual(Hit.plus, l.hit(l.plus.x + 2, l.plus.y + 2));
    try std.testing.expectEqual(Hit.none, l.hit(6 + 600 + 10, 15));
    try std.testing.expectEqual(Hit.none, l.hit(10, 31));
}

test "tabbar narrow tabs hide close but stay clickable" {
    const l = layout(0, 0, 120, 30, 3);
    try std.testing.expect(!l.hasClose());
    const r1 = l.tabRect(1);
    try std.testing.expectEqual(Hit{ .tab = 1 }, l.hit(r1.x + 2, r1.y + 2));
}

test "tabbar title budget shrinks with close affordance" {
    const wide = layout(0, 0, 800, 30, 2);
    const narrow = layout(0, 0, 160, 30, 2);
    try std.testing.expect(wide.titleChars(8) > narrow.titleChars(8));
    try std.testing.expectEqual(@as(usize, 0), narrow.titleChars(0));
}

test "tabbar HiDPI layout scales geometry and accounts for dot/bounds" {
    const l2x = layoutScaled(12, 0, 1200, 60, 3, 240);
    try std.testing.expect(l2x.hasClose());
    try std.testing.expectEqual(@as(i32, 377), l2x.tab_w);
    const l2x_wide = layoutScaled(12, 0, 1600, 60, 3, 240);
    try std.testing.expectEqual(@as(i32, 480), l2x_wide.tab_w);
    const cr0 = l2x.closeRect(0);
    try std.testing.expect(l2x.textMaxX(0) <= cr0.x);
    try std.testing.expect(l2x.textStartX(0, true) > l2x.textStartX(0, false));
    try std.testing.expect(l2x.titleCharsFor(16, true) <= l2x.titleCharsFor(16, false));
}
