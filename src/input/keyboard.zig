//! Keyboard encoding: physical keys -> VT100/ANSI + kitty protocol.
//! Routes through write callback (to PTY) like sfte_input_key.

const std = @import("std");

pub const Key = enum(u16) {
    none = 0,
    tab = 9,
    enter = 13,
    escape = 27,
    backspace = 127,
    up = 1000,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    insert,
    delete,
    backtab,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
};

pub const Mods = packed struct(u4) {
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
    super: bool = false,
};

/// Encode key into `out`. Returns bytes written. Unmodified keys keep
/// their classic sequences; modified keys use CSI u when the app enabled
/// kitty keyboard disambiguation, otherwise xterm modify encodings
/// (CSI 1 ; m for arrows/home/end, CSI param ; m for tilde keys, CSI u
/// for enter/tab/escape) so shells can bind word jumps, word erase,
/// and Shift+Enter newline continuations. cursor_app (DECCKM) sends
/// unmodified arrows/home/end as SS3 (ESC O x) for ncurses apps.
pub fn encode(key: Key, mods: Mods, kitty_mode: bool, cursor_app: bool, out: []u8) []u8 {
    const m: u8 = modParam(mods);
    if (kitty_mode and m != 1) {
        if (kittyCode(key)) |code| {
            return std.mem.print(out, "\x1b[{d};{d}u", .{ code, m }) catch out[0..0];
        }
    }
    switch (key) {
        .none => return out[0..0],
        .backtab => {
            const seq = "\x1b[Z";
            @memcpy(out[0..seq.len], seq);
            return out[0..seq.len];
        },
        .enter => {
            if (m == 1) return plain("\r", out);
            return std.fmt.bufPrint(out, "\x1b[13;{d}u", .{m}) catch out[0..0];
        },
        .tab => {
            if (m == 1) return plain("\t", out);
            return std.fmt.bufPrint(out, "\x1b[9;{d}u", .{m}) catch out[0..0];
        },
        .escape => {
            if (m == 1) return plain("\x1b", out);
            return std.fmt.bufPrint(out, "\x1b[27;{d}u", .{m}) catch out[0..0];
        },
        .backspace => {
            // Legacy ESC DEL is bound as word erase by readline/zle/fish;
            // kitty disambiguation uses the CSI u path above.
            const base: u8 = if (mods.ctrl and mods.alt) 0x08 else 0x7f;
            if (mods.alt or mods.ctrl) {
                if (out.len < 2) return out[0..0];
                out[0] = 0x1b;
                out[1] = base;
                return out[0..2];
            }
            if (out.len < 1) return out[0..0];
            out[0] = base;
            return out[0..1];
        },
        .up, .down, .right, .left, .home, .end => {
            const c: u8 = switch (key) {
                .up => 'A',
                .down => 'B',
                .right => 'C',
                .left => 'D',
                .home => 'H',
                .end => 'F',
                else => unreachable,
            };
            if (m == 1 and !cursor_app) return std.fmt.bufPrint(out, "\x1b[{c}", .{c}) catch out[0..0];
            if (m == 1) return std.fmt.bufPrint(out, "\x1bO{c}", .{c}) catch out[0..0];
            return std.fmt.bufPrint(out, "\x1b[1;{d}{c}", .{ m, c }) catch out[0..0];
        },
        .page_up, .page_down, .insert, .delete => {
            const p: u8 = switch (key) {
                .page_up => 5,
                .page_down => 6,
                .insert => 2,
                .delete => 3,
                else => unreachable,
            };
            if (m == 1) return std.fmt.bufPrint(out, "\x1b[{d}~", .{p}) catch out[0..0];
            return std.fmt.bufPrint(out, "\x1b[{d};{d}~", .{ p, m }) catch out[0..0];
        },
        .f1, .f2, .f3, .f4 => {
            const c: u8 = switch (key) {
                .f1 => 'P',
                .f2 => 'Q',
                .f3 => 'R',
                .f4 => 'S',
                else => unreachable,
            };
            if (m == 1) return std.fmt.bufPrint(out, "\x1bO{c}", .{c}) catch out[0..0];
            return std.fmt.bufPrint(out, "\x1b[1;{d}{c}", .{ m, c }) catch out[0..0];
        },
        .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => {
            const p: u8 = switch (key) {
                .f5 => 15,
                .f6 => 17,
                .f7 => 18,
                .f8 => 19,
                .f9 => 20,
                .f10 => 21,
                .f11 => 23,
                .f12 => 24,
                else => unreachable,
            };
            if (m == 1) return std.fmt.bufPrint(out, "\x1b[{d}~", .{p}) catch out[0..0];
            return std.fmt.bufPrint(out, "\x1b[{d};{d}~", .{ p, m }) catch out[0..0];
        },
    }
}

/// Kitty protocol key codes for keys requiring disambiguation under
/// progressive enhancement flag 1 (disambiguate escape codes). Keys that
/// already have unambiguous xterm modifier encodings (arrows, home/end,
/// page navigation, function keys) continue to use their standard sequences
/// so shells (fish, readline) retain word jumps and navigation.
fn kittyCode(key: Key) ?u32 {
    return switch (key) {
        .backspace => 127,
        .tab, .backtab => 9,
        .enter => 13,
        .escape => 27,
        else => null,
    };
}

/// Foot-style scrollback paging: only unmodified Shift+PageUp/PageDown on
/// the primary screen scrolls terminal history. Plain PageUp/PageDown (even
/// on primary screen for `less -X`, `git`, `more`, shells), other modifier
/// chords, and any PageUp/PageDown on alt-screen forward to the PTY.
pub fn scrollbackPageDelta(key: Key, mods: Mods, alt_active: bool, rows: u16) ?i32 {
    if (alt_active) return null;
    if (!mods.shift or mods.ctrl or mods.alt or mods.super) return null;
    const page: i32 = @max(1, @as(i32, rows) - 1);
    return switch (key) {
        .page_up => page,
        .page_down => -page,
        else => null,
    };
}

/// xterm modifier parameter: 1 + shift(1) + alt(2) + ctrl(4) [+ super(8)].
fn modParam(mods: Mods) u8 {
    var m: u8 = 1;
    if (mods.shift) m += 1;
    if (mods.alt) m += 2;
    if (mods.ctrl) m += 4;
    if (mods.super) m += 8;
    return m;
}

fn plain(seq: []const u8, out: []u8) []u8 {
    const n = @min(seq.len, out.len);
    @memcpy(out[0..n], seq[0..n]);
    return out[0..n];
}

test "arrows encode" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualSlices(u8, "\x1b[A", encode(.up, .{}, false, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[3~", encode(.delete, .{}, false, false, &buf));
    // Home/End are CSI in normal cursor mode (xterm-compatible), SS3 in
    // application cursor mode (matches xterm-256color terminfo khome/kend).
    try std.testing.expectEqualSlices(u8, "\x1b[H", encode(.home, .{}, false, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[F", encode(.end, .{}, false, false, &buf));
    // DECCKM: unmodified arrows/home/end go SS3; modified stay CSI.
    try std.testing.expectEqualSlices(u8, "\x1bOA", encode(.up, .{}, false, true, &buf));
    try std.testing.expectEqualSlices(u8, "\x1bOH", encode(.home, .{}, false, true, &buf));
    try std.testing.expectEqualSlices(u8, "\x1bOF", encode(.end, .{}, false, true, &buf));
    const ctrl = Mods{ .ctrl = true };
    try std.testing.expectEqualSlices(u8, "\x1b[1;5D", encode(.left, ctrl, false, true, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[1;5H", encode(.home, ctrl, false, true, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[1;5F", encode(.end, ctrl, false, true, &buf));
}

test "modified keys encode" {
    var buf: [16]u8 = undefined;
    const ctrl = Mods{ .ctrl = true };
    const shift = Mods{ .shift = true };
    const alt = Mods{ .alt = true };
    // Ctrl+arrows for word jumps.
    try std.testing.expectEqualSlices(u8, "\x1b[1;5D", encode(.left, ctrl, false, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[1;5C", encode(.right, ctrl, false, false, &buf));
    // Word erase forward/backward.
    try std.testing.expectEqualSlices(u8, "\x1b[3;5~", encode(.delete, ctrl, false, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b\x7f", encode(.backspace, ctrl, false, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b\x7f", encode(.backspace, alt, false, false, &buf));
    // Shift+Enter newline continuation, Shift+Tab backtab.
    try std.testing.expectEqualSlices(u8, "\x1b[13;2u", encode(.enter, shift, false, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[Z", encode(.backtab, shift, false, false, &buf));
    // Plain keys unchanged.
    try std.testing.expectEqualSlices(u8, "\r", encode(.enter, .{}, false, false, &buf));
    try std.testing.expectEqualSlices(u8, "\t", encode(.tab, .{}, false, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1bOP", encode(.f1, .{}, false, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[1;5P", encode(.f1, ctrl, false, false, &buf));
    // PageUp/PageDown remain CSI even under DECCKM (smkx in pagers like less).
    try std.testing.expectEqualSlices(u8, "\x1b[5~", encode(.page_up, .{}, false, true, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[6~", encode(.page_down, .{}, false, true, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[5;2~", encode(.page_up, shift, false, true, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[6;2~", encode(.page_down, shift, false, true, &buf));
}

test "scrollback paging forwards plain and alt-screen PageUp/PageDown" {
    const shift = Mods{ .shift = true };
    const ctrl = Mods{ .ctrl = true };
    const alt = Mods{ .alt = true };
    const super = Mods{ .super = true };
    const ctrl_shift = Mods{ .ctrl = true, .shift = true };

    // Plain PageUp/PageDown always forward to the PTY, even on primary screen.
    try std.testing.expectEqual(@as(?i32, null), scrollbackPageDelta(.page_up, .{}, false, 24));
    try std.testing.expectEqual(@as(?i32, null), scrollbackPageDelta(.page_down, .{}, false, 24));
    try std.testing.expectEqual(@as(?i32, null), scrollbackPageDelta(.page_up, .{}, true, 24));
    try std.testing.expectEqual(@as(?i32, null), scrollbackPageDelta(.page_down, .{}, true, 24));

    // Only unmodified Shift+PageUp/PageDown on primary screen scrolls history.
    try std.testing.expectEqual(@as(?i32, 23), scrollbackPageDelta(.page_up, shift, false, 24));
    try std.testing.expectEqual(@as(?i32, -23), scrollbackPageDelta(.page_down, shift, false, 24));
    try std.testing.expectEqual(@as(?i32, 1), scrollbackPageDelta(.page_up, shift, false, 1));
    try std.testing.expectEqual(@as(?i32, -1), scrollbackPageDelta(.page_down, shift, false, 0));

    // Alt-screen apps receive Shift+PageUp/PageDown instead of a no-op scroll.
    try std.testing.expectEqual(@as(?i32, null), scrollbackPageDelta(.page_up, shift, true, 24));
    try std.testing.expectEqual(@as(?i32, null), scrollbackPageDelta(.page_down, shift, true, 24));

    // Other modifier chords and non-page keys always forward.
    try std.testing.expectEqual(@as(?i32, null), scrollbackPageDelta(.page_up, ctrl, false, 24));
    try std.testing.expectEqual(@as(?i32, null), scrollbackPageDelta(.page_down, alt, false, 24));
    try std.testing.expectEqual(@as(?i32, null), scrollbackPageDelta(.page_up, super, false, 24));
    try std.testing.expectEqual(@as(?i32, null), scrollbackPageDelta(.page_down, ctrl_shift, false, 24));
    try std.testing.expectEqual(@as(?i32, null), scrollbackPageDelta(.up, shift, false, 24));
}

test "kitty keyboard modified keys" {
    var buf: [24]u8 = undefined;
    const ctrl = Mods{ .ctrl = true };
    const shift = Mods{ .shift = true };
    try std.testing.expectEqualSlices(u8, "\x1b[127;5u", encode(.backspace, ctrl, true, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[127;3u", encode(.backspace, .{ .alt = true }, true, false, &buf));
    // Functional keys with legacy modifier sequences keep standard xterm encodings:
    try std.testing.expectEqualSlices(u8, "\x1b[1;5H", encode(.home, ctrl, true, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[1;5D", encode(.left, ctrl, true, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[1;5C", encode(.right, ctrl, true, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[1;5A", encode(.up, ctrl, true, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[1;5B", encode(.down, ctrl, true, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[1;5P", encode(.f1, ctrl, true, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[13;2u", encode(.enter, shift, true, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x1b[H", encode(.home, .{}, true, false, &buf));
    try std.testing.expectEqualSlices(u8, "\x7f", encode(.backspace, .{}, true, false, &buf));
}
