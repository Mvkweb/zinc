//! Ordered tab list with an active index. Pure bookkeeping — no Wayland,
//! no PTYs — so the ordering/active-index rules are unit-testable headless.
//! The App owns the surfaces themselves (creation, spawn, teardown).

const std = @import("std");

pub fn Tabs(comptime S: type) type {
    return struct {
        const Self = @This();

        items: std.ArrayList(*S) = .empty,
        active: usize = 0,

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            self.items.deinit(gpa);
            self.items = .empty;
        }

        pub fn count(self: *const Self) usize {
            return self.items.items.len;
        }

        pub fn activeItem(self: *const Self) ?*S {
            if (self.items.items.len == 0) return null;
            return self.items.items[self.active];
        }

        /// Append a tab (does not activate it). Returns its index.
        pub fn add(self: *Self, gpa: std.mem.Allocator, s: *S) !usize {
            try self.items.append(gpa, s);
            return self.items.items.len - 1;
        }

        /// Remove and return the tab at `index`, keeping order. The active
        /// index follows the content: removing a tab left of it shifts it
        /// down; removing the active tab lands on the right neighbor (or
        /// the new last tab when the rightmost was active).
        pub fn remove(self: *Self, index: usize) *S {
            const s = self.items.orderedRemove(index);
            if (self.items.items.len == 0) {
                self.active = 0;
            } else if (index < self.active) {
                self.active -= 1;
            } else if (index == self.active and self.active >= self.items.items.len) {
                self.active = self.items.items.len - 1;
            }
            return s;
        }

        /// Index of the next/previous tab, wrapping. Null when <2 tabs.
        pub fn cycleTarget(self: *const Self, dir: i32) ?usize {
            const n = self.items.items.len;
            if (n < 2) return null;
            const cur: i64 = @intCast(self.active);
            const d: i64 = if (dir >= 0) 1 else -1;
            return @intCast(@mod(cur + d, @as(i64, @intCast(n))));
        }

        /// Resolve a 1-based goto (Alt+N): 9 means "last tab" (Ghostty).
        /// Null when out of range.
        pub fn gotoTarget(self: *const Self, one_based: usize) ?usize {
            const n = self.items.items.len;
            if (n == 0) return null;
            if (one_based == 9) return n - 1;
            if (one_based == 0 or one_based > n) return null;
            return one_based - 1;
        }

        /// Move the tab at `from` to `to` (drag/key reorder). The active
        /// index follows the active tab across the move.
        pub fn move(self: *Self, gpa: std.mem.Allocator, from: usize, to: usize) void {
            const n = self.items.items.len;
            if (n < 2 or from >= n or to >= n or from == to) return;
            const s = self.items.items[from];
            const was_active = self.active == from;
            _ = self.items.orderedRemove(from);
            self.items.insert(gpa, to, s) catch {
                // insert only fails on OOM; restore the original position
                self.items.insert(gpa, from, s) catch {};
                return;
            };
            if (was_active) {
                self.active = to;
            } else if (from < self.active and to >= self.active) {
                self.active -= 1;
            } else if (from > self.active and to <= self.active) {
                self.active += 1;
            }
        }
    };
}

test "tabs add/remove keep active index following content" {
    const S = struct { id: u8 };
    var a = S{ .id = 'a' };
    var b = S{ .id = 'b' };
    var c = S{ .id = 'c' };
    var t = Tabs(S){};
    defer t.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), try t.add(std.testing.allocator, &a));
    try std.testing.expectEqual(@as(usize, 1), try t.add(std.testing.allocator, &b));
    try std.testing.expectEqual(@as(usize, 2), try t.add(std.testing.allocator, &c));

    t.active = 2;
    // Remove left of active: active shifts down.
    try std.testing.expectEqual(@as(u8, 'a'), t.remove(0).id);
    try std.testing.expectEqual(@as(usize, 1), t.active);
    // Remove the active (rightmost): lands on new last.
    try std.testing.expectEqual(@as(u8, 'c'), t.remove(1).id);
    try std.testing.expectEqual(@as(usize, 0), t.active);
    try std.testing.expectEqual(@as(u8, 'b'), t.activeItem().?.id);
    // Last tab: list empty, active reset.
    try std.testing.expectEqual(@as(u8, 'b'), t.remove(0).id);
    try std.testing.expectEqual(@as(usize, 0), t.count());
    try std.testing.expect(t.activeItem() == null);
}

test "tabs cycle wraps and needs two tabs" {
    const S = struct {};
    var a = S{};
    var b = S{};
    var c = S{};
    var t = Tabs(S){};
    defer t.deinit(std.testing.allocator);
    try std.testing.expect(t.cycleTarget(1) == null);
    _ = try t.add(std.testing.allocator, &a);
    try std.testing.expect(t.cycleTarget(1) == null);
    _ = try t.add(std.testing.allocator, &b);
    _ = try t.add(std.testing.allocator, &c);
    t.active = 0;
    try std.testing.expectEqual(@as(?usize, 1), t.cycleTarget(1));
    try std.testing.expectEqual(@as(?usize, 2), t.cycleTarget(-1));
    t.active = 2;
    try std.testing.expectEqual(@as(?usize, 0), t.cycleTarget(1));
}

test "tabs goto: alt-9 is last, out of range rejected" {
    const S = struct {};
    var a = S{};
    var b = S{};
    var t = Tabs(S){};
    defer t.deinit(std.testing.allocator);
    _ = try t.add(std.testing.allocator, &a);
    _ = try t.add(std.testing.allocator, &b);
    try std.testing.expectEqual(@as(?usize, 0), t.gotoTarget(1));
    try std.testing.expectEqual(@as(?usize, 1), t.gotoTarget(2));
    try std.testing.expectEqual(@as(?usize, 1), t.gotoTarget(9));
    try std.testing.expect(t.gotoTarget(3) == null);
    try std.testing.expect(t.gotoTarget(0) == null);
}

test "tabs move keeps active tab active" {
    const S = struct { id: u8 };
    var a = S{ .id = 'a' };
    var b = S{ .id = 'b' };
    var c = S{ .id = 'c' };
    var t = Tabs(S){};
    defer t.deinit(std.testing.allocator);
    _ = try t.add(std.testing.allocator, &a);
    _ = try t.add(std.testing.allocator, &b);
    _ = try t.add(std.testing.allocator, &c);

    // Move active tab right: active follows.
    t.active = 0;
    t.move(std.testing.allocator, 0, 2);
    try std.testing.expectEqual(@as(usize, 2), t.active);
    try std.testing.expectEqual(@as(u8, 'b'), t.items.items[0].id);
    try std.testing.expectEqual(@as(u8, 'a'), t.items.items[2].id);

    // Move a tab across the active from the right: active shifts down.
    t.active = 1; // 'c'
    t.move(std.testing.allocator, 2, 0); // 'a' to front
    try std.testing.expectEqual(@as(usize, 2), t.active);
    try std.testing.expectEqual(@as(u8, 'c'), t.activeItem().?.id);

    // Move a tab across the active from the left: active shifts down.
    t.active = 1; // 'b' in [a, b, c]
    t.move(std.testing.allocator, 0, 2); // 'a' to back -> [b, c, a]
    try std.testing.expectEqual(@as(usize, 0), t.active);
    try std.testing.expectEqual(@as(u8, 'b'), t.activeItem().?.id);
}
