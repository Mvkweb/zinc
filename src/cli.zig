//! Command-line parser (foot-style subset zinc actually supports).
//! A command to run instead of a shell can follow `-e`, follow `--`, or be
//! the first bare argument (foot form: `zinc --cwd /path -- micro file`).
//! Everything after the command starts is the command's, verbatim.

const std = @import("std");

pub const Mode = enum {
    run,
    help,
    version,
    smoke,
    wayland_probe,
    bench,
};

/// Startup window state from `-m` / `-F`.
pub const WindowMode = enum { auto, maximized, fullscreen };

pub const Size = struct { w: u16, h: u16 };
/// Backwards-compatible alias used by the Wayland backend.
pub const PixelSize = Size;

pub const Options = struct {
    mode: Mode = .run,
    /// Argument for --bench.
    bench_path: ?[]const u8 = null,
    /// -D/--working-directory (alias --cwd): directory to start in.
    cwd: ?[]const u8 = null,
    /// Command and arguments to run instead of the shell (owned copies).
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
    /// -W/--window-size-chars: initial size in character cells.
    window_size_chars: ?Size = null,
    /// -w/--window-size-pixels: initial size in pixels.
    window_size_pixels: ?Size = null,
};

pub const ParseFailure = struct {
    message: []const u8 = "",
};

pub const usage =
    \\Usage: zinc [OPTIONS...]
    \\       zinc [OPTIONS...] command [ARGS...]
    \\
    \\Options:
    \\  -D, --working-directory=DIR           directory to start in
    \\      --cwd=DIR                         alias for --working-directory
    \\  -t, --term=TERM                       value for the TERM environment variable
    \\  -T, --title=TITLE                     initial window title
    \\  -a, --app-id=ID                       window application ID
    \\  -m, --maximized                       start maximized
    \\  -F, --fullscreen                      start fullscreen
    \\  -W, --window-size-chars=WIDTHxHEIGHT  initial size in character cells
    \\  -w, --window-size-pixels=WIDTHxHEIGHT initial size in pixels
    \\  -H, --hold                            stay open after the child exits
    \\  -e COMMAND [ARGS...]                  run a command, like xterm -e
    \\  -v, --version                         show version and exit
    \\  -h, --help                            show this help and exit
    \\
    \\With no command, zinc opens a window running your shell. A command may
    \\also follow --, or be given directly as the first bare argument.
    \\
;

fn failf(gpa: std.mem.Allocator, fail: *ParseFailure, comptime fmt: []const u8, args: anytype) anyerror {
    fail.message = gpa.print(fmt, args) catch return error.OutOfMemory;
    return error.InvalidArguments;
}

fn parseSize(raw: []const u8, fail: *ParseFailure, gpa: std.mem.Allocator, opt: []const u8) !Size {
    const sep = std.mem.indexOfScalar(u8, raw, 'x') orelse std.mem.indexOfScalar(u8, raw, 'X');
    const idx = sep orelse return failf(gpa, fail, "{s}: expected WIDTHxHEIGHT, got '{s}'", .{ opt, raw });
    const w_s = std.mem.trim(u8, raw[0..idx], " \t");
    const h_s = std.mem.trim(u8, raw[idx + 1 ..], " \t");
    const w = std.fmt.parseInt(u16, w_s, 10) catch return failf(gpa, fail, "{s}: invalid width in '{s}'", .{ opt, raw });
    const h = std.fmt.parseInt(u16, h_s, 10) catch return failf(gpa, fail, "{s}: invalid height in '{s}'", .{ opt, raw });
    if (w == 0 or h == 0) return failf(gpa, fail, "{s}: width and height must be positive", .{opt});
    return .{ .w = w, .h = h };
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
    errdefer {
        for (opts.command) |arg| gpa.free(arg);
        if (opts.command.len > 0) gpa.free(opts.command);
    }

    var i: usize = 1;
    args_loop: while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len == 0 or arg[0] != '-') {
            opts.command = try collectCommand(gpa, args[i..]);
            break;
        }
        if (std.mem.eql(u8, arg, "--")) {
            if (i + 1 >= args.len) return failf(gpa, fail, "--: missing command", .{});
            opts.command = try collectCommand(gpa, args[i + 1 ..]);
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
            } else if (std.mem.eql(u8, name, "smoke")) {
                opts.mode = .smoke;
            } else if (std.mem.eql(u8, name, "wayland-probe")) {
                opts.mode = .wayland_probe;
            } else if (std.mem.eql(u8, name, "bench")) {
                opts.mode = .bench;
                opts.bench_path = try longValue(args, &i, inline_value, "--bench", gpa, fail);
            } else if (std.mem.eql(u8, name, "term")) {
                opts.term = try longValue(args, &i, inline_value, "--term", gpa, fail);
            } else if (std.mem.eql(u8, name, "title")) {
                opts.title = try longValue(args, &i, inline_value, "--title", gpa, fail);
            } else if (std.mem.eql(u8, name, "app-id") or std.mem.eql(u8, name, "class")) {
                opts.app_id = try longValue(args, &i, inline_value, "--app-id", gpa, fail);
            } else if (std.mem.eql(u8, name, "maximized")) {
                opts.window_mode = .maximized;
            } else if (std.mem.eql(u8, name, "fullscreen")) {
                opts.window_mode = .fullscreen;
            } else if (std.mem.eql(u8, name, "working-directory") or std.mem.eql(u8, name, "cwd")) {
                opts.cwd = try longValue(args, &i, inline_value, "--working-directory", gpa, fail);
            } else if (std.mem.eql(u8, name, "window-size-chars")) {
                const v = try longValue(args, &i, inline_value, "--window-size-chars", gpa, fail);
                opts.window_size_chars = try parseSize(v, fail, gpa, "--window-size-chars");
                opts.window_size_pixels = null;
            } else if (std.mem.eql(u8, name, "window-size-pixels")) {
                const v = try longValue(args, &i, inline_value, "--window-size-pixels", gpa, fail);
                opts.window_size_pixels = try parseSize(v, fail, gpa, "--window-size-pixels");
                opts.window_size_chars = null;
            } else if (std.mem.eql(u8, name, "hold")) {
                opts.hold = true;
            } else if (std.mem.eql(u8, name, "server") or std.mem.eql(u8, name, "pty") or
                std.mem.eql(u8, name, "toplevel-tag") or std.mem.eql(u8, name, "print-pid") or
                std.mem.eql(u8, name, "log-level") or std.mem.eql(u8, name, "log-colorize") or
                std.mem.eql(u8, name, "log-no-syslog") or std.mem.eql(u8, name, "config") or
                std.mem.eql(u8, name, "check-config") or std.mem.eql(u8, name, "override") or
                std.mem.eql(u8, name, "font") or std.mem.eql(u8, name, "login-shell"))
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
                'm' => opts.window_mode = .maximized,
                'F' => opts.window_mode = .fullscreen,
                'H' => opts.hold = true,
                // `-e` ends option parsing: everything after it is the
                // command, even when it starts with `-` (xterm/foot style).
                // Attached forms (-ebtop, -mebtop) are an error, matching
                // foot (invalid option) and xterm (standalone token).
                'e' => {
                    if (arg[p + 1 ..].len > 0) return failf(gpa, fail, "'-e' does not take an attached value", .{});
                    if (i + 1 >= args.len) return failf(gpa, fail, "-e: missing command", .{});
                    opts.command = try collectCommand(gpa, args[i + 1 ..]);
                    break :args_loop;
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
                    opts.window_size_chars = try parseSize(v, fail, gpa, "-W");
                    opts.window_size_pixels = null;
                    break;
                },
                'w' => {
                    const v = try shortValue(args, &i, arg[p + 1 ..], "-w", gpa, fail);
                    opts.window_size_pixels = try parseSize(v, fail, gpa, "-w");
                    opts.window_size_chars = null;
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

    return opts;
}

fn freeCommand(gpa: std.mem.Allocator, opts: *const Options) void {
    for (opts.command) |c| gpa.free(c);
    if (opts.command.len > 0) gpa.free(opts.command);
}

test "parse identity, sizes, clustering and -e command" {
    const gpa = std.testing.allocator;
    var fail = ParseFailure{};
    const args = [_][]const u8{
        "zinc", "-mF",    "-T", "title",   "-a", "dev.test", "-t", "xterm-kitty",
        "-W",   "100x30", "-w", "640x480", "-e", "htop",     "-d",
    };
    const opts = parse(gpa, &args, &fail) catch unreachable;
    defer freeCommand(gpa, &opts);
    try std.testing.expectEqual(opts.mode, .run);
    try std.testing.expectEqual(opts.window_mode, .fullscreen);
    try std.testing.expectEqualStrings("title", opts.title.?);
    try std.testing.expectEqualStrings("dev.test", opts.app_id.?);
    try std.testing.expectEqualStrings("xterm-kitty", opts.term.?);
    // -W then -w: last wins, the chars size is cleared.
    try std.testing.expect(opts.window_size_chars == null);
    try std.testing.expectEqual(Size{ .w = 640, .h = 480 }, opts.window_size_pixels.?);
    try std.testing.expectEqualStrings("htop", opts.command[0]);
    try std.testing.expectEqualStrings("-d", opts.command[1]);
}

test "cwd forms, -- terminator, bare command and bench" {
    const gpa = std.testing.allocator;
    var fail = ParseFailure{};

    const a = [_][]const u8{ "zinc", "--cwd", "/tmp", "--", "micro", "file.txt" };
    const oa = parse(gpa, &a, &fail) catch unreachable;
    defer freeCommand(gpa, &oa);
    try std.testing.expectEqualStrings("/tmp", oa.cwd.?);
    try std.testing.expectEqualStrings("micro", oa.command[0]);
    try std.testing.expectEqualStrings("file.txt", oa.command[1]);

    const b = [_][]const u8{ "zinc", "-D/tmp", "micro" };
    const ob = parse(gpa, &b, &fail) catch unreachable;
    defer freeCommand(gpa, &ob);
    try std.testing.expectEqualStrings("/tmp", ob.cwd.?);
    try std.testing.expectEqualStrings("micro", ob.command[0]);

    const c = [_][]const u8{ "zinc", "--bench", "/tmp/in.txt" };
    const oc = parse(gpa, &c, &fail) catch unreachable;
    try std.testing.expectEqual(oc.mode, .bench);
    try std.testing.expectEqualStrings("/tmp/in.txt", oc.bench_path.?);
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

    const missing_e = [_][]const u8{ "zinc", "-e" };
    try std.testing.expectError(error.InvalidArguments, parse(gpa, &missing_e, &fail));
    gpa.free(fail.message);

    const missing_dd = [_][]const u8{ "zinc", "--" };
    try std.testing.expectError(error.InvalidArguments, parse(gpa, &missing_dd, &fail));
    gpa.free(fail.message);

    const conflict = [_][]const u8{ "zinc", "--version", "-e", "micro" };
    try std.testing.expectError(error.InvalidArguments, parse(gpa, &conflict, &fail));
    gpa.free(fail.message);

    const unsupported = [_][]const u8{ "zinc", "--config=/tmp/x.conf" };
    try std.testing.expectError(error.InvalidArguments, parse(gpa, &unsupported, &fail));
    gpa.free(fail.message);

    const server = [_][]const u8{ "zinc", "--server" };
    try std.testing.expectError(error.InvalidArguments, parse(gpa, &server, &fail));
    gpa.free(fail.message);

    const attached_e = [_][]const u8{ "zinc", "-ebtop" };
    try std.testing.expectError(error.InvalidArguments, parse(gpa, &attached_e, &fail));
    gpa.free(fail.message);

    const attached_cluster = [_][]const u8{ "zinc", "-mebtop" };
    try std.testing.expectError(error.InvalidArguments, parse(gpa, &attached_cluster, &fail));
    gpa.free(fail.message);

    const zero_size = [_][]const u8{ "zinc", "-W", "0x24" };
    try std.testing.expectError(error.InvalidArguments, parse(gpa, &zero_size, &fail));
    gpa.free(fail.message);
}

test "size last-wins in both orders and --class alias" {
    const gpa = std.testing.allocator;
    var fail = ParseFailure{};

    const a = [_][]const u8{ "zinc", "-w", "640x480", "-W", "80x24", "--class=dev.test", "-e", "top" };
    const oa = parse(gpa, &a, &fail) catch unreachable;
    defer freeCommand(gpa, &oa);
    try std.testing.expect(oa.window_size_pixels == null);
    try std.testing.expectEqual(Size{ .w = 80, .h = 24 }, oa.window_size_chars.?);
    try std.testing.expectEqualStrings("dev.test", oa.app_id.?);
    try std.testing.expectEqualStrings("top", oa.command[0]);
}

test "-e ends option parsing and runs the rest" {
    const gpa = std.testing.allocator;
    var fail = ParseFailure{};
    const args = [_][]const u8{ "zinc", "-T", "title", "-e", "-ls", "--flag" };
    const opts = parse(gpa, &args, &fail) catch unreachable;
    defer freeCommand(gpa, &opts);
    try std.testing.expectEqualStrings("title", opts.title.?);
    try std.testing.expectEqualStrings("-ls", opts.command[0]);
    try std.testing.expectEqualStrings("--flag", opts.command[1]);
}
