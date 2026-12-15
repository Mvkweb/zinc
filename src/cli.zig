//! Zero-dependency command-line parser.
//! Options that map to config keys are kept as ordered `key=value` overrides,
//! so the config file, `-o`, and dedicated flags share one precedence path.

const std = @import("std");

pub const Mode = enum {
    run,
    help,
    version,
    check_config,
    smoke,
    wayland_probe,
    bench,
};

/// Startup window state from `-m` / `-F`.
pub const WindowMode = enum { auto, maximized, fullscreen };

pub const PixelSize = struct { w: u16, h: u16 };

pub const Options = struct {
    mode: Mode = .run,
    /// Argument for --bench.
    bench_path: ?[]const u8 = null,
    /// Explicit config file passed with -c/--config.
    config_path: ?[]const u8 = null,
    /// Ordered config edits. Applied after the config file, last wins.
    overrides: []const []const u8 = &.{},
    /// User-facing warnings collected while translating options.
    warnings: []const []const u8 = &.{},
    /// -D/--working-directory.
    cwd: ?[]const u8 = null,
    /// Command and arguments to run instead of the shell.
    command: []const [:0]const u8 = &.{},
    /// -H/--hold: keep the last tab open after its child exits.
    hold: bool = false,
    /// -t/--term: TERM value for spawned children.
    term: ?[]const u8 = null,
    /// -T/--title: initial window title.
    title: ?[]const u8 = null,
    /// -a/--app-id: Wayland application ID.
    app_id: ?[]const u8 = null,
    /// -m/-F: startup maximized/fullscreen (last flag wins).
    window_mode: WindowMode = .auto,
    /// -w/--window-size-pixels: initial size in pixels.
    window_size_pixels: ?PixelSize = null,
};

pub const ParseFailure = struct {
    message: []const u8 = "",
};

pub const usage =
    \\Usage: zinc [OPTIONS...]
    \\       zinc [OPTIONS...] command [ARGS...]
    \\
    \\Options:
    \\  -c, --config=PATH                     load configuration from PATH
    \\  -C, --check-config                    validate configuration and exit
    \\  -o, --override=key=value              override a config setting (repeatable)
    \\  -f, --font=FONT                       font family, optional :size=N
    \\  -t, --term=TERM                       value for the TERM environment variable
    \\  -T, --title=TITLE                     initial window title
    \\  -a, --app-id=ID                       window application ID
    \\  -m, --maximized                       start maximized
    \\  -F, --fullscreen                      start fullscreen
    \\  -L, --login-shell                     start the shell as a login shell
    \\  -D, --working-directory=DIR           directory to start in
    \\      --cwd=DIR                         alias for --working-directory
    \\  -W, --window-size-chars=WIDTHxHEIGHT  initial size in character cells
    \\  -w, --window-size-pixels=WIDTHxHEIGHT initial size in pixels
    \\  -H, --hold                            stay open after the child exits
    \\  -e COMMAND [ARGS...]                  run a command, like xterm -e
    \\  -v, --version                         show version and exit
    \\  -h, --help                            show this help and exit
    \\
;

const OverrideList = std.ArrayList([]const u8);

fn failf(gpa: std.mem.Allocator, fail: *ParseFailure, comptime fmt: []const u8, args: anytype) anyerror {
    fail.message = std.fmt.allocPrint(gpa, fmt, args) catch return error.OutOfMemory;
    return error.InvalidArguments;
}

fn addOverride(gpa: std.mem.Allocator, list: *OverrideList, key: []const u8, value: []const u8) !void {
    const text = try std.fmt.allocPrint(gpa, "{s}={s}", .{ key, value });
    try list.append(gpa, text);
}

fn addOverrideFmt(gpa: std.mem.Allocator, list: *OverrideList, key: []const u8, comptime fmt: []const u8, args: anytype) !void {
    const value = try std.fmt.allocPrint(gpa, fmt, args);
    defer gpa.free(value);
    try addOverride(gpa, list, key, value);
}

fn deinitOverrides(gpa: std.mem.Allocator, list: *OverrideList) void {
    for (list.items) |entry| gpa.free(entry);
    list.deinit(gpa);
}

fn deinitWarnings(gpa: std.mem.Allocator, list: *std.ArrayList([]const u8)) void {
    for (list.items) |entry| gpa.free(entry);
    list.deinit(gpa);
}

fn addWarning(gpa: std.mem.Allocator, list: *std.ArrayList([]const u8), comptime fmt: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(gpa, fmt, args);
    try list.append(gpa, text);
}

fn parseSize(raw: []const u8, fail: *ParseFailure, gpa: std.mem.Allocator, opt: []const u8) !PixelSize {
    const sep = std.mem.indexOfScalar(u8, raw, 'x') orelse std.mem.indexOfScalar(u8, raw, 'X');
    const idx = sep orelse return failf(gpa, fail, "{s}: expected WIDTHxHEIGHT, got '{s}'", .{ opt, raw });
    const w_s = std.mem.trim(u8, raw[0..idx], " \t");
    const h_s = std.mem.trim(u8, raw[idx + 1 ..], " \t");
    const w = std.fmt.parseInt(u16, w_s, 10) catch return failf(gpa, fail, "{s}: invalid width in '{s}'", .{ opt, raw });
    const h = std.fmt.parseInt(u16, h_s, 10) catch return failf(gpa, fail, "{s}: invalid height in '{s}'", .{ opt, raw });
    if (w == 0 or h == 0) return failf(gpa, fail, "{s}: width and height must be positive", .{opt});
    return .{ .w = w, .h = h };
}

fn applyFont(
    gpa: std.mem.Allocator,
    overrides: *OverrideList,
    warnings: *std.ArrayList([]const u8),
    spec_raw: []const u8,
    fail: *ParseFailure,
) !void {
    var spec = std.mem.trim(u8, spec_raw, " \t\r\n");
    if (spec.len == 0) return failf(gpa, fail, "--font: empty font specification", .{});
    if (std.mem.indexOfScalar(u8, spec, ',')) |comma| {
        try addWarning(gpa, warnings, "-f: fontconfig fallback lists are not supported, using '{s}'", .{std.mem.trim(u8, spec[0..comma], " \t")});
        spec = spec[0..comma];
    }

    var family = spec;
    var mods: []const u8 = "";
    if (std.mem.indexOfScalar(u8, spec, ':')) |colon| {
        family = spec[0..colon];
        mods = spec[colon + 1 ..];
    }
    family = std.mem.trim(u8, family, " \t\r\n\"'");
    if (family.len == 0) return failf(gpa, fail, "--font: empty font family", .{});
    try addOverride(gpa, overrides, "font-family", family);

    var it = std.mem.splitScalar(u8, mods, ':');
    while (it.next()) |mod| {
        const m = std.mem.trim(u8, mod, " \t");
        if (m.len == 0) continue;
        if (std.mem.startsWith(u8, m, "size=")) {
            const px = std.fmt.parseFloat(f32, m[5..]) catch return failf(gpa, fail, "--font: invalid size '{s}'", .{m[5..]});
            if (px < 1.0) return failf(gpa, fail, "--font: size must be at least 1", .{});
            try addOverrideFmt(gpa, overrides, "font-size", "{d}", .{px});
        } else if (std.mem.startsWith(u8, m, "pixelsize=")) {
            const px = std.fmt.parseFloat(f32, m[10..]) catch return failf(gpa, fail, "--font: invalid pixel size '{s}'", .{m[10..]});
            if (px < 1.0) return failf(gpa, fail, "--font: pixel size must be at least 1", .{});
            const pt = px * 72.0 / 96.0;
            try addOverrideFmt(gpa, overrides, "font-size", "{d}", .{pt});
        } else {
            try addWarning(gpa, warnings, "-f: ignoring unsupported font attribute '{s}'", .{m});
        }
    }
}

/// Long option value: `--name=value` or the next argv entry.
fn longValue(
    args: []const []const u8,
    i: *usize,
    inline_value: ?[]const u8,
    opt: []const u8,
    gpa: std.mem.Allocator,
    fail: *ParseFailure,
) ![]const u8 {
    if (inline_value) |v| {
        if (v.len == 0) return failf(gpa, fail, "{s}: value cannot be empty", .{opt});
        return v;
    }
    if (i.* + 1 >= args.len) return failf(gpa, fail, "{s}: missing value", .{opt});
    i.* += 1;
    return args[i.*];
}

fn shortValue(
    args: []const []const u8,
    i: *usize,
    rest: []const u8,
    opt: []const u8,
    gpa: std.mem.Allocator,
    fail: *ParseFailure,
) ![]const u8 {
    if (rest.len > 0) return rest;
    if (i.* + 1 >= args.len) return failf(gpa, fail, "{s}: missing value", .{opt});
    i.* += 1;
    return args[i.*];
}

fn collectCommand(gpa: std.mem.Allocator, args: []const []const u8) ![]const [:0]const u8 {
    const out = try gpa.alloc([:0]const u8, args.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |s| gpa.free(s);
        gpa.free(out);
    }
    for (args) |a| {
        out[n] = try gpa.dupeSentinel(u8, a, 0);
        n += 1;
    }
    return out[0..n];
}

pub fn parse(gpa: std.mem.Allocator, args: []const []const u8, fail: *ParseFailure) !Options {
    var opts = Options{};
    var overrides = OverrideList.empty;
    errdefer deinitOverrides(gpa, &overrides);
    var warnings = std.ArrayList([]const u8).empty;
    errdefer deinitWarnings(gpa, &warnings);
    errdefer {
        for (opts.command) |arg| gpa.free(arg);
        gpa.free(opts.command);
    }

    var i: usize = 1;
    args_loop: while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len == 0 or arg[0] != '-') {
            opts.command = try collectCommand(gpa, args[i..]);
            break;
        }
        if (std.mem.eql(u8, arg, "--")) {
            if (i + 1 < args.len) opts.command = try collectCommand(gpa, args[i + 1 ..]);
            break;
        }

        if (std.mem.startsWith(u8, arg, "--")) {
            const body = arg[2..];
            const eq = std.mem.indexOfScalar(u8, body, '=');
            const name = if (eq) |e| body[0..e] else body;
            const inline_value: ?[]const u8 = if (eq) |e| body[e + 1 ..] else null;

            if (std.mem.eql(u8, name, "help")) {
                opts.mode = .help;
            } else if (std.mem.eql(u8, name, "version")) {
                opts.mode = .version;
            } else if (std.mem.eql(u8, name, "check-config")) {
                opts.mode = .check_config;
            } else if (std.mem.eql(u8, name, "smoke")) {
                opts.mode = .smoke;
            } else if (std.mem.eql(u8, name, "wayland-probe")) {
                opts.mode = .wayland_probe;
            } else if (std.mem.eql(u8, name, "bench")) {
                opts.mode = .bench;
                opts.bench_path = try longValue(args, &i, inline_value, "--bench", gpa, fail);
            } else if (std.mem.eql(u8, name, "config")) {
                opts.config_path = try longValue(args, &i, inline_value, "--config", gpa, fail);
            } else if (std.mem.eql(u8, name, "override")) {
                const v = try longValue(args, &i, inline_value, "--override", gpa, fail);
                if (std.mem.indexOfScalar(u8, v, '=') == null) {
                    return failf(gpa, fail, "--override: expected key=value, got '{s}'", .{v});
                }
                try overrides.append(gpa, try gpa.dupe(u8, v));
            } else if (std.mem.eql(u8, name, "font")) {
                const v = try longValue(args, &i, inline_value, "--font", gpa, fail);
                try applyFont(gpa, &overrides, &warnings, v, fail);
            } else if (std.mem.eql(u8, name, "term")) {
                opts.term = try longValue(args, &i, inline_value, "--term", gpa, fail);
            } else if (std.mem.eql(u8, name, "title")) {
                opts.title = try longValue(args, &i, inline_value, "--title", gpa, fail);
            } else if (std.mem.eql(u8, name, "app-id")) {
                opts.app_id = try longValue(args, &i, inline_value, "--app-id", gpa, fail);
            } else if (std.mem.eql(u8, name, "maximized")) {
                opts.window_mode = .maximized;
            } else if (std.mem.eql(u8, name, "fullscreen")) {
                opts.window_mode = .fullscreen;
            } else if (std.mem.eql(u8, name, "login-shell")) {
                try addOverride(gpa, &overrides, "login-shell", "true");
            } else if (std.mem.eql(u8, name, "working-directory") or std.mem.eql(u8, name, "cwd")) {
                opts.cwd = try longValue(args, &i, inline_value, "--working-directory", gpa, fail);
            } else if (std.mem.eql(u8, name, "window-size-chars")) {
                const v = try longValue(args, &i, inline_value, "--window-size-chars", gpa, fail);
                const size = try parseSize(v, fail, gpa, "--window-size-chars");
                try addOverrideFmt(gpa, &overrides, "window-width", "{d}", .{size.w});
                try addOverrideFmt(gpa, &overrides, "window-height", "{d}", .{size.h});
            } else if (std.mem.eql(u8, name, "window-size-pixels")) {
                const v = try longValue(args, &i, inline_value, "--window-size-pixels", gpa, fail);
                opts.window_size_pixels = try parseSize(v, fail, gpa, "--window-size-pixels");
            } else if (std.mem.eql(u8, name, "hold")) {
                opts.hold = true;
            } else if (std.mem.eql(u8, name, "server") or std.mem.eql(u8, name, "pty") or
                std.mem.eql(u8, name, "toplevel-tag") or std.mem.eql(u8, name, "print-pid") or
                std.mem.eql(u8, name, "log-level") or std.mem.eql(u8, name, "log-colorize") or
                std.mem.eql(u8, name, "log-no-syslog"))
            {
                return failf(gpa, fail, "--{s}: not supported by zinc", .{name});
            } else {
                return failf(gpa, fail, "unknown option '--{s}'", .{name});
            }
            continue;
        }

        // Short options, including clusters such as -mF and attached values.
        var p: usize = 1;
        while (p < arg.len) : (p += 1) {
            const ch = arg[p];
            switch (ch) {
                'h' => opts.mode = .help,
                'v' => opts.mode = .version,
                'C' => opts.mode = .check_config,
                'm' => opts.window_mode = .maximized,
                'F' => opts.window_mode = .fullscreen,
                'L' => try addOverride(gpa, &overrides, "login-shell", "true"),
                'H' => opts.hold = true,
                // `-e` ends option parsing: everything after it is the
                // command, even when it starts with `-` (xterm/foot style).
                'e' => {
                    if (i + 1 < args.len) opts.command = try collectCommand(gpa, args[i + 1 ..]);
                    break :args_loop;
                },
                'c' => {
                    opts.config_path = try shortValue(args, &i, arg[p + 1 ..], "-c", gpa, fail);
                    break;
                },
                'o' => {
                    const v = try shortValue(args, &i, arg[p + 1 ..], "-o", gpa, fail);
                    if (std.mem.indexOfScalar(u8, v, '=') == null) {
                        return failf(gpa, fail, "-o: expected key=value, got '{s}'", .{v});
                    }
                    try overrides.append(gpa, try gpa.dupe(u8, v));
                    break;
                },
                'f' => {
                    const v = try shortValue(args, &i, arg[p + 1 ..], "-f", gpa, fail);
                    try applyFont(gpa, &overrides, &warnings, v, fail);
                    break;
                },
                't' => {
                    opts.term = try shortValue(args, &i, arg[p + 1 ..], "-t", gpa, fail);
                    break;
                },
                'T' => {
                    opts.title = try shortValue(args, &i, arg[p + 1 ..], "-T", gpa, fail);
                    break;
                },
                'a' => {
                    opts.app_id = try shortValue(args, &i, arg[p + 1 ..], "-a", gpa, fail);
                    break;
                },
                'D' => {
                    opts.cwd = try shortValue(args, &i, arg[p + 1 ..], "-D", gpa, fail);
                    break;
                },
                'W' => {
                    const v = try shortValue(args, &i, arg[p + 1 ..], "-W", gpa, fail);
                    const size = try parseSize(v, fail, gpa, "-W");
                    try addOverrideFmt(gpa, &overrides, "window-width", "{d}", .{size.w});
                    try addOverrideFmt(gpa, &overrides, "window-height", "{d}", .{size.h});
                    break;
                },
                'w' => {
                    const v = try shortValue(args, &i, arg[p + 1 ..], "-w", gpa, fail);
                    opts.window_size_pixels = try parseSize(v, fail, gpa, "-w");
                    break;
                },
                's', 'p', 'd', 'l', 'S' => return failf(gpa, fail, "-{c}: not supported by zinc", .{ch}),
                else => return failf(gpa, fail, "unknown option '-{c}'", .{ch}),
            }
        }
    }

    if (opts.mode != .run and opts.command.len > 0) {
        return failf(gpa, fail, "cannot combine a command with mode option", .{});
    }

    opts.overrides = try overrides.toOwnedSlice(gpa);
    opts.warnings = try warnings.toOwnedSlice(gpa);
    return opts;
}

test "parse config, overrides, command and ordering" {
    const gpa = std.testing.allocator;
    var fail = ParseFailure{};
    const args = [_][]const u8{
        "zinc", "-c",           "/tmp/zinc.conf", "-mF",                                  "-o", "background=#000",
        "-o",   "font-size=13", "-f",             "JetBrainsMono Nerd Font:pixelsize=16", "-W", "100x30",
        "-e",   "htop",         "-d",
    };
    const opts = parse(gpa, &args, &fail) catch unreachable;
    defer {
        for (opts.overrides) |o| gpa.free(o);
        gpa.free(opts.overrides);
        for (opts.warnings) |w| gpa.free(w);
        gpa.free(opts.warnings);
        for (opts.command) |c| gpa.free(c);
        gpa.free(opts.command);
    }
    try std.testing.expectEqual(opts.mode, .run);
    try std.testing.expectEqual(opts.window_mode, .fullscreen);
    try std.testing.expectEqualStrings("/tmp/zinc.conf", opts.config_path.?);
    try std.testing.expectEqualStrings("background=#000", opts.overrides[0]);
    try std.testing.expectEqualStrings("font-size=13", opts.overrides[1]);
    try std.testing.expectEqualStrings("font-family=JetBrainsMono Nerd Font", opts.overrides[2]);
    try std.testing.expectEqualStrings("font-size=12", opts.overrides[3]);
    try std.testing.expectEqualStrings("window-width=100", opts.overrides[4]);
    try std.testing.expectEqualStrings("window-height=30", opts.overrides[5]);
    try std.testing.expectEqualStrings("htop", opts.command[0]);
}

test "short values and -- terminator" {
    const gpa = std.testing.allocator;
    var fail = ParseFailure{};
    const args = [_][]const u8{
        "zinc", "-ooutline=true", "-Tcustom title", "-w640x480",
        "-a",   "dev.test",       "-t",             "xterm-kitty",
        "--",   "sh",             "-c",             "echo hi",
    };
    const opts = parse(gpa, &args, &fail) catch unreachable;
    defer {
        for (opts.overrides) |o| gpa.free(o);
        gpa.free(opts.overrides);
        gpa.free(opts.warnings);
        for (opts.command) |c| gpa.free(c);
        gpa.free(opts.command);
    }
    try std.testing.expectEqualStrings("outline=true", opts.overrides[0]);
    try std.testing.expectEqualStrings("custom title", opts.title.?);
    try std.testing.expectEqualStrings("dev.test", opts.app_id.?);
    try std.testing.expectEqualStrings("xterm-kitty", opts.term.?);
    try std.testing.expectEqual(PixelSize{ .w = 640, .h = 480 }, opts.window_size_pixels.?);
    try std.testing.expectEqualStrings("sh", opts.command[0]);
    try std.testing.expectEqualStrings("-c", opts.command[1]);
}

test "parse errors" {
    const gpa = std.testing.allocator;
    var fail = ParseFailure{};
    const bad_size = [_][]const u8{ "zinc", "-W", "100" };
    try std.testing.expectError(error.InvalidArguments, parse(gpa, &bad_size, &fail));
    gpa.free(fail.message);

    const unknown = [_][]const u8{ "zinc", "--wat" };
    try std.testing.expectError(error.InvalidArguments, parse(gpa, &unknown, &fail));
    gpa.free(fail.message);

    const bad_override = [_][]const u8{ "zinc", "-o", "nope" };
    try std.testing.expectError(error.InvalidArguments, parse(gpa, &bad_override, &fail));
    gpa.free(fail.message);

    const server = [_][]const u8{ "zinc", "--server" };
    try std.testing.expectError(error.InvalidArguments, parse(gpa, &server, &fail));
    gpa.free(fail.message);
}

test "-e ends option parsing and runs the rest" {
    const gpa = std.testing.allocator;
    var fail = ParseFailure{};
    const args = [_][]const u8{ "zinc", "-T", "title", "-e", "-ls", "--flag" };
    const opts = parse(gpa, &args, &fail) catch unreachable;
    defer {
        for (opts.overrides) |o| gpa.free(o);
        gpa.free(opts.overrides);
        gpa.free(opts.warnings);
        for (opts.command) |c| gpa.free(c);
        gpa.free(opts.command);
    }
    try std.testing.expectEqualStrings("title", opts.title.?);
    try std.testing.expectEqualStrings("-ls", opts.command[0]);
    try std.testing.expectEqualStrings("--flag", opts.command[1]);
}
