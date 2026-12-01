//! Tab bar geometry and hit-testing (pure, headless-testable). Drawing
//! lives in the App (software.fillRect / glyph blits); this module only
//! decides where tabs, per-tab close buttons and the "+" button sit.
//!
//! Layout: uniform-width tabs, shrink-to-fit between MIN_TAB_W and
//! MAX_TAB_W, a fixed "+" button pinned at the right edge. In CSD mode the
//! strip shares the header row (window controls keep the right 108px);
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

pub const Layout = struct {
    x0: i32,
    y0: i32,
    /// Total strip width available (tabs + plus); hits beyond it are none.
    avail_w: i32,
    h: i32,
    n: usize,
    tab_w: i32,
    plus: Rect,

    pub fn tabRect(self: Layout, i: usize) Rect {
        return .{
            .x = self.x0 + @as(i32, @intCast(i)) * (self.tab_w + GAP),
            .y = self.y0,
            .w = self.tab_w,
            .h = self.h,
        };
    }

    pub fn hasClose(self: Layout) bool {
        return self.tab_w >= CLOSE_MIN_TAB_W;
    }

    pub fn closeRect(self: Layout, i: usize) Rect {
        const r = self.tabRect(i);
        const side = @min(CLOSE_W, @max(8, self.h - 12));
        return .{
            .x = r.x + r.w - side - 5,
            .y = r.y + @divFloor(r.h - side, 2),
            .w = side,
            .h = side,
        };
    }

    /// Max title codepoints that fit beside the close affordance.
    pub fn titleChars(self: Layout, cw: i32) usize {
        if (cw <= 0) return 0;
        const pad: i32 = 10 + (if (self.hasClose()) CLOSE_W + 6 else 0);
        const avail = self.tab_w - pad;
        if (avail <= 0) return 0;
        return @intCast(@divFloor(avail, cw));
    }

    pub fn hit(self: Layout, px: i32, py: i32) Hit {
        if (py < self.y0 or py >= self.y0 + self.h) return .none;
        if (px < self.x0 or px >= self.x0 + self.avail_w) return .none;
        if (self.plus.contains(px, py)) return .plus;
        var i: usize = 0;
        while (i < self.n) : (i += 1) {
            const r = self.tabRect(i);
            if (r.contains(px, py)) {
                if (self.hasClose() and self.closeRect(i).contains(px, py)) return .{ .close = i };
                return .{ .tab = i };
            }
        }
        return .none;
    }
};

/// Compute a strip layout. `avail_w` is the width left for tabs + plus
/// (window width minus CSD controls when merged). `n` may be 0.
pub fn layout(x0: i32, y0: i32, avail_w: i32, h: i32, n: usize) Layout {
    const plus_w: i32 = @min(28, @max(16, h - 8));
    const plus_x = x0 + @max(0, avail_w - plus_w);
    const plus: Rect = .{ .x = plus_x, .y = y0 + @divFloor(h - plus_w, 2), .w = plus_w, .h = plus_w };
    var tab_w: i32 = 0;
    if (n > 0) {
        const tabs_avail = @max(0, avail_w - plus_w - GAP);
        const slot = @divFloor(tabs_avail, @as(i32, @intCast(n)));
        tab_w = std.math.clamp(slot - GAP, MIN_TAB_W, MAX_TAB_W);
    }
    return .{
        .x0 = x0,
        .y0 = y0,
        .avail_w = avail_w,
        .h = h,
        .n = n,
        .tab_w = tab_w,
        .plus = plus,
    };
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
