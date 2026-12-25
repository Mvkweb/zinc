//! A Surface is one terminal tab: its own VT context (grid, scrollback,
//! images, indium layers), its own PTY, and a parking slot for the
//! window-shared interaction state (selection, find, copy mode, scrollbar,
//! hover, flow). The App keeps the *active* tab's interaction state live in
//! its own fields and swaps it in/out of `ui` on tab switches, so the
//! hundreds of existing `self.sel` / `self.find_*` call sites stay untouched.
//!
//! Ghostty parity: every tab parses its PTY independently (background
//! history stays live), inherits the active tab's cwd on creation, and is
//! torn down (SIGHUP + reap) when closed.

const std = @import("std");
const linux = std.os.linux;
const config_mod = @import("config.zig");
const context_mod = @import("context.zig");
const selection_mod = @import("input/selection.zig");
const search_mod = @import("term/search.zig");
const flow_mod = @import("render/flow.zig");

extern fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;

/// One visible find match plus its index in the full match list. Mirrors
/// the App-local FindVis so parked find state round-trips exactly.
pub const FindVis = struct {
    m: search_mod.Match,
    idx: usize,
};

/// Window-shared interaction state, parked per tab while it is inactive.
/// Field names and types MUST mirror the App fields listed in `ui_fields`.
pub const UiState = struct {
    sel: selection_mod.Selection = .{},
    sel_drag: bool = false,
    clickmove_pending: bool = false,
    clickmove_col: u16 = 0,
    clickmove_row: u16 = 0,
    find_active: bool = false,
    find_query: [256]u8 = undefined,
    find_qlen: usize = 0,
    find_matches: std.ArrayList(search_mod.Match) = .empty,
    find_idx: usize = 0,
    find_saved_off: usize = 0,
    find_vis: [64]FindVis = @splat(.{ .m = .{ .row = 0, .col = 0, .erow = 0, .ecol = 0 }, .idx = 0 }),
    find_vis_n: usize = 0,
    copy_active: bool = false,
    copy_arow: usize = 0,
    copy_acol: u16 = 0,
    copy_anchor_arow: usize = 0,
    copy_anchor_acol: u16 = 0,
    copy_selecting: bool = false,
    hover_col: u16 = 0,
    hover_row: u16 = 0,
    hover_c0: u16 = 0,
    hover_c1: u16 = 0,
    hover_active: bool = false,
    hover_uri: ?[]u8 = null,
    hover_is_file: bool = false,
    proc_cwd_buf: [4096]u8 = undefined,
    sb_dragging: bool = false,
    sb_active_ms: i64 = 0,
    sb_show: bool = false,
    sb_alpha: u8 = 0,
    sb_last_ms: i64 = 0,
    sb_hover: bool = false,
    axis_accum: i32 = 0,
    flow: flow_mod.Flow = .{},
    indium_hover_id: ?u16 = null,

    pub fn deinitOwned(self: *UiState, gpa: std.mem.Allocator) void {
        if (self.hover_uri) |u| gpa.free(u);
        self.hover_uri = null;
        self.find_matches.deinit(gpa);
        self.find_matches = .empty;
    }
};

/// The App fields swapped with `UiState` on every tab switch. Kept as a
/// comptime name list so the swap is one inline-for, never hand-maintained
/// per-field copies that can drift.
pub const ui_fields = .{
    "sel",              "sel_drag",         "clickmove_pending", "clickmove_col",
    "clickmove_row",    "find_active",      "find_query",        "find_qlen",
    "find_matches",     "find_idx",         "find_saved_off",    "find_vis",
    "find_vis_n",       "copy_active",      "copy_arow",         "copy_acol",
    "copy_anchor_arow", "copy_anchor_acol", "copy_selecting",    "hover_col",
    "hover_row",        "hover_c0",         "hover_c1",          "hover_active",
    "hover_uri",        "hover_is_file",    "proc_cwd_buf",      "sb_dragging",
    "sb_active_ms",     "sb_show",          "sb_alpha",          "sb_last_ms",
    "sb_hover",         "axis_accum",       "flow",              "indium_hover_id",
};

pub fn Surface(comptime cfg: config_mod.Config) type {
    return struct {
        const Self = @This();

        ctx: context_mod.Context(cfg),
        pty_pid: i32 = 0,
        pty_fd: i32 = -1,
        /// Keep primary padding while a child may be using the alternate
        /// screen to repaint in response to SIGWINCH.
        normal_padding_until_ms: i64 = 0,
        pty_out_q: std.ArrayList(u8) = .empty,
        pty_out_off: usize = 0,
        /// Last indium clear-seq observed for this tab (per-tab, so a
        /// background overlay reset never disturbs the active queue).
        last_indium_clear_seq: u64 = 0,
        /// Background tab produced output since it was last viewed; drives
        /// the activity dot on the tab bar (Adwaita/Ghostty parity).
        activity: bool = false,
        /// Parked interaction state while this tab is inactive.
        ui: UiState = .{},

        pub fn usesAltPadding(self: *const Self) bool {
            if (!cfg.alt_screen) return false;
            return self.ctx.alt_active and self.normal_padding_until_ms == 0;
        }

        pub fn altPaddingDeadline(self: *const Self) i64 {
            if (!cfg.alt_screen) return 0;
            return if (self.ctx.alt_active) self.normal_padding_until_ms else 0;
        }

        pub fn init(gpa: std.mem.Allocator) !*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            self.* = .{ .ctx = try context_mod.Context(cfg).init(gpa) };
            return self;
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            self.ui.deinitOwned(gpa);
            self.pty_out_q.deinit(gpa);
            if (self.pty_fd >= 0) {
                _ = linux.close(self.pty_fd);
                self.pty_fd = -1;
            }
            terminateChild(self.pty_pid);
            self.pty_pid = 0;
            self.ctx.deinit();
            gpa.destroy(self);
        }

        /// True when a foreground process other than the shell owns the
        /// terminal (a command is running) — the close-confirm trigger.
        pub fn hasRunningCommand(self: *const Self) bool {
            if (self.pty_fd < 0 or self.pty_pid <= 0) return false;
            const fg = tcgetpgrp(self.pty_fd);
            return fg > 0 and fg != self.pty_pid;
        }
    };
}

extern fn tcgetpgrp(fd: c_int) c_int;

/// SIGHUP the shell, give it a brief grace to exit, then SIGKILL. Reaps the
/// child so closing tabs never accumulates zombies (the single-window path
/// used to leave reaping to process exit).
pub fn terminateChild(pid: i32) void {
    if (pid <= 0) return;
    _ = linux.kill(pid, .HUP);
    var tries: u32 = 0;
    while (tries < 100) : (tries += 1) {
        const rc = waitpid(pid, null, 1); // WNOHANG
        if (rc == pid or rc < 0) return;
        const ts = linux.timespec{ .sec = 0, .nsec = 2_000_000 };
        _ = linux.nanosleep(&ts, null);
    }
    _ = linux.kill(pid, .KILL);
    _ = waitpid(pid, null, 0);
}

test "ui_fields mirror UiState declarations" {
    inline for (ui_fields) |name| {
        if (!@hasField(UiState, name)) @compileError("ui_fields name missing from UiState: " ++ name);
    }
}
