//! The configuration file: types, loading and validation.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

const river = @import("wayland").client.river;
const xkb = @import("xkbcommon");

const geometry = @import("geometry.zig");
const Direction = geometry.Direction;
const Placement = geometry.Placement;

pub const Modifiers = river.SeatV1.Modifiers;

pub const Config = struct {
    /// Space in pixels between snapped windows and the edges of the output.
    gaps: i32 = 0,
    /// Whether all outputs show the same workspace, or each output its own one.
    workspaces: enum { shared, per_output } = .shared,
    border: Border = .{},
    shadow: Shadow = .{},
    titlebar: Titlebar = .{},
    switcher: Switcher = .{},
    animations: Animations = .{},
    /// If false, a window is focused by clicking on it.
    focus_follows_mouse: bool = false,
    /// Snap windows which are dropped with the pointer at an edge of the output.
    edge_snap: bool = true,
    mouse: Mouse = .{},
    keyboard: Keyboard = .{},
    pointers: []const Pointer = &.{},
    outputs: []const Output = &.{},
    /// Like the one of an output, for the outputs which have none of their own.
    wallpaper: ?[]const u8 = null,
    env: []const Env = &.{},
    /// Shell commands which run once when the session starts.
    autostart: []const []const u8 = &.{},
    idle: Idle = .{},
    lock: Lock = .{},
    rules: []const Rule = &.{},
    binds: []const Bind = &.{},
    modes: []const Mode = &.{},

    pub const Border = struct {
        width: i32 = 1,
        active: u32 = 0x1a1d23,
        inactive: u32 = 0x1a1d23,
    };

    /// Around windows which are neither maximized nor fullscreen.
    pub const Shadow = struct {
        /// Blur in pixels, 0 turns shadows off.
        size: i32 = 24,
        /// Strength for the focused window and for the others.
        active: f64 = 1,
        inactive: f64 = 0.55,
    };

    pub const Animations = struct {
        /// The pictures glide into the overview and back.
        overview: bool = false,
        /// Workspaces slide sideways.
        workspaces: bool = false,
        /// Windows shrink to the bottom of the output, and come back from there.
        minimize: bool = false,
        /// Windows grow and shrink when they are maximized, tiled or fullscreen.
        resize: bool = false,
        /// New windows fade in. Windows which are closed by a key or a button of the window manager fade out.
        open_close: bool = false,
    };

    pub const ButtonStyle = enum { colorful, plain };

    pub const Titlebar = struct {
        /// 0 turns titlebars off.
        height: i32 = 38,
        font: [:0]const u8 = "Sans Bold 10",
        active_bg: u32 = 0x2b313c,
        active_fg: u32 = 0xd8dee9,
        inactive_bg: u32 = 0x2b313c,
        inactive_fg: u32 = 0x8e95a4,
        /// The buttons are coloured circles, or symbols in the colour of the title.
        /// Their order and side follow the setting button-layout of GNOME.
        button_style: ButtonStyle = .colorful,
        /// The colorful buttons of the focused window. In other windows all of
        /// them have the colour `inactive_button`, except below the pointer.
        minimize: u32 = 0xebcb8b,
        maximize: u32 = 0xa3be8c,
        close: u32 = 0xbf616a,
        inactive_button: u32 = 0x3b4252,
    };

    pub const Switcher = struct {
        /// Largest height of the pictures of the windows, 40-600.
        preview_height: i32 = 160,
        font: [:0]const u8 = "Sans 11",
        icon_theme: []const u8 = "hicolor",
        bg: u32 = 0x2e3440,
        fg: u32 = 0xd8dee9,
        dim: u32 = 0x8e95a4,
        selected_bg: u32 = 0x3b4252,
        /// The active workspace in waybar.
        accent: u32 = 0x88c0d0,
    };

    pub const Mouse = struct {
        move: []const u8 = "super+left",
        resize: []const u8 = "super+right",
    };

    pub const Keyboard = struct {
        repeat_rate: i32 = 25,
        repeat_delay: i32 = 600,
    };

    pub const Pointer = struct {
        /// Device name, * matches any text.
        name: []const u8 = "*",
        natural_scroll: ?bool = null,
        tap: ?bool = null,
        /// Between -1 and 1.
        accel_speed: ?f64 = null,
        accel_profile: ?enum { flat, adaptive } = null,
        scroll_factor: ?f64 = null,
    };

    pub const Output = struct {
        /// The connector, for example DP-3. The log tells if it is not connected.
        name: []const u8,
        enabled: bool = true,
        mode: ?struct { w: i32, h: i32, hz: f64 = 0 } = null,
        /// Of the top left corner. Not negative, because of a limitation of Xwayland. An output without a
        /// position stays where River has put it, or moves to the right of the others if it overlaps one.
        position: ?[2]i32 = null,
        scale: ?f64 = null,
        transform: ?enum(i32) {
            normal,
            @"90",
            @"180",
            @"270",
            flipped,
            flipped_90,
            flipped_180,
            flipped_270,
        } = null,
        /// A JPEG or PNG file which "zig-wm wallpaper" shows on this output.
        wallpaper: ?[]const u8 = null,
    };

    pub const Env = struct { name: []const u8, value: []const u8 };

    /// For the program `zig-wm idle`, which has to be started in `.autostart`.
    pub const Idle = struct {
        /// Also runs before the computer sleeps, which waits until the screen is locked.
        lock: ?struct {
            /// Seconds without input.
            after: u32,
            /// Shell command which starts the lock screen.
            run: []const u8 = "zig-wm lock",
        } = null,
        screens_off: ?struct {
            /// Seconds without input.
            after: u32,
            /// The same while the screen is locked. Videos and calls do not hold it back.
            after_lock: ?u32 = null,
        } = null,
        /// Shell command which runs when the computer wakes up.
        after_sleep: ?[]const u8 = null,
    };

    /// The lock screen, `zig-wm lock`.
    pub const Lock = struct {
        /// A JPEG or PNG file which covers every output. An absolute path, or one that starts with ~/.
        image: ?[]const u8 = null,
        /// Used without an image.
        background: u32 = 0x2e3440,
        /// Without a size.
        font: []const u8 = "Sans",
    };

    pub const Rule = struct {
        /// * matches any text, null matches every window.
        app_id: ?[]const u8 = null,
        title: ?[]const u8 = null,

        workspace: ?u8 = null,
        size: ?union(enum) { px: [2]i32, percent: [2]i32 } = null,
        /// Relative to the top left corner of the output.
        position: ?[2]i32 = null,
        placement: ?Placement = null,
        /// Ignored by windows with a fixed size.
        fullscreen: ?bool = null,
        minimized: ?bool = null,
        /// If false, the window does not take the focus when it opens.
        focus: ?bool = null,
        titlebar: ?bool = null,
        pinned: ?Pin = null,
    };

    pub const Bind = struct {
        key: []const u8,
        do: Action,
        /// Run again while the key is held down.
        repeat: bool = false,
        /// Also available while the session is locked.
        locked: bool = false,
    };

    pub const Mode = struct { name: []const u8, binds: []const Bind };
};

pub const Pin = enum {
    none,
    /// Above the other windows of its workspace. A fullscreen window still covers it.
    workspace,
    /// The same, and it comes along when another workspace is opened.
    everywhere,
};

pub const Action = union(enum) {
    /// Run a shell command.
    spawn: []const u8,
    close,
    minimize,
    /// Bring back the window which was minimized last on the active workspace.
    restore,
    toggle_maximize,
    toggle_fullscreen,
    /// Keep the window above the others, or stop that.
    toggle_pin: Pin,
    place: Placement,
    /// Move through the placements like Super+Arrow on other desktops.
    tile: Direction,
    center,
    /// Move or resize a floating window by pixels.
    move: [2]i32,
    resize: [2]i32,
    focus: Direction,
    focus_output: Direction,
    move_to_output: Direction,
    workspace: u8,
    workspace_next,
    workspace_prev,
    move_to_workspace: u8,
    /// Only for `.workspaces = .per_output`.
    workspace_to_output: Direction,
    /// Minimize all windows of the active workspace, or bring them back.
    show_desktop,
    switcher: SwitcherAction,
    /// Show all windows of the workspace next to each other, or go back.
    overview,
    /// "default" returns to the normal key bindings.
    mode: []const u8,
    reload,
    quit,

    pub const SwitcherAction = struct {
        pub const Scope = enum { all, workspace, app };

        step: enum { next, prev } = .next,
        scope: Scope = .all,
    };
};

pub const workspace_count = 10;

pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    config: Config,

    pub fn deinit(l: *Loaded) void {
        l.arena.deinit();
    }
};

/// Parse and validate. On error, a description is written to `message`.
pub fn parse(gpa: Allocator, source: [:0]const u8, path: []const u8, message: *std.Io.Writer) !Loaded {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    @setEvalBranchQuota(10_000);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const config = std.zon.parse.fromSlice(Config, .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| {
        if (err == error.ParseZon) try message.print("{f}", .{diagnostics.fmt(path)});
        return err;
    };
    try validate(&config, message);
    return .{ .arena = arena, .config = config };
}

fn validate(config: *const Config, message: *std.Io.Writer) !void {
    for ([_][]const u8{ config.mouse.move, config.mouse.resize }) |combo| {
        _ = parseButton(combo) catch return invalid(message, "unknown mouse binding", combo);
    }
    const shadow = &config.shadow;
    if (shadow.size < 0 or shadow.size > 64) return invalid(message, "size outside 0-64 for", "shadow");
    // Written so that nan is refused, too.
    for ([_]f64{ shadow.active, shadow.inactive }) |strength| if (!(strength >= 0 and strength <= 4))
        return invalid(message, "strength outside 0-4 for", "shadow");
    const preview_height = config.switcher.preview_height;
    if (preview_height < 40 or preview_height > 600) return invalid(message, "preview_height outside 40-600 for", "switcher");
    if (config.lock.image) |path| try validatePath(path, message);
    const idle = &config.idle;
    for ([_]?u32{
        if (idle.lock) |lock| lock.after else null,
        if (idle.screens_off) |screens_off| screens_off.after else null,
        if (idle.screens_off) |screens_off| screens_off.after_lock else null,
    }) |after| if (after) |seconds| {
        if (seconds < 1 or seconds > std.time.s_per_day) return invalid(message, "after outside 1-86400 for", "idle");
    };
    try validateBinds(config, config.binds, message);
    for (config.modes) |mode| try validateBinds(config, mode.binds, message);
    for (config.rules) |rule| if (rule.workspace) |n| {
        if (n < 1 or n > workspace_count) return invalid(message, "a rule uses a workspace outside 1-10", "");
    };
    // River rejects the configuration of all outputs if one of them has negative coordinates.
    for (config.outputs) |output| if (output.position) |p| {
        if (p[0] < 0 or p[1] < 0) return invalid(message, "negative position for output", output.name);
    };
    if (config.wallpaper) |path| try validatePath(path, message);
    for (config.outputs) |output| if (output.wallpaper) |path| try validatePath(path, message);
}

fn validatePath(path: []const u8, message: *std.Io.Writer) !void {
    if (!mem.startsWith(u8, path, "/") and !mem.startsWith(u8, path, "~/")) return invalid(message, "not an absolute path", path);
}

/// Parse a single action which is written like in the configuration.
pub fn parseAction(arena: Allocator, source: []const u8, config: *const Config, message: *std.Io.Writer) !Action {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const action = std.zon.parse.fromSlice(Action, .{
        .gpa = arena,
        .arena = arena,
        .source = try arena.dupeSentinel(u8, source, 0),
        .diagnostics = &diagnostics,
    }) catch |err| {
        if (err == error.ParseZon) try message.print("{f}", .{diagnostics.fmt("action")});
        return err;
    };
    try validateBinds(config, &.{.{ .key = "a", .do = action }}, message);
    return action;
}

fn validateBinds(config: *const Config, binds: []const Config.Bind, message: *std.Io.Writer) !void {
    for (binds) |bind| {
        _ = parseKey(bind.key) catch return invalid(message, "unknown key or modifier", bind.key);
        switch (bind.do) {
            .workspace, .move_to_workspace => |n| if (n < 1 or n > workspace_count)
                return invalid(message, "workspace outside 1-10 for key", bind.key),
            .mode => |name| if (!mem.eql(u8, name, "default") and findMode(config, name) == null)
                return invalid(message, "unknown mode", name),
            else => {},
        }
    }
}

fn invalid(message: *std.Io.Writer, what: []const u8, value: []const u8) error{InvalidConfig} {
    message.print("{s}: \"{s}\"", .{ what, value }) catch {};
    return error.InvalidConfig;
}

pub fn findMode(config: *const Config, name: []const u8) ?usize {
    for (config.modes, 0..) |mode, i| {
        if (mem.eql(u8, mode.name, name)) return i;
    }
    return null;
}

pub const Key = struct { mods: Modifiers, sym: xkb.Keysym };

pub fn parseKey(text: []const u8) error{Invalid}!Key {
    const mods, const name = try splitMods(text);
    var buf: [64]u8 = undefined;
    const name_z = std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0) catch return error.Invalid;
    const sym = xkb.Keysym.fromName(name_z, .case_insensitive);
    if (sym == .NoSymbol) return error.Invalid;
    return .{ .mods = mods, .sym = sym };
}

pub const Button = struct { mods: Modifiers, button: enum { left, right, middle } };

pub fn parseButton(text: []const u8) error{Invalid}!Button {
    const mods, const name = try splitMods(text);
    return .{
        .mods = mods,
        .button = std.meta.stringToEnum(@FieldType(Button, "button"), name) orelse return error.Invalid,
    };
}

fn splitMods(text: []const u8) error{Invalid}!struct { Modifiers, []const u8 } {
    var mods: Modifiers = .{};
    var rest = text;
    while (mem.indexOfScalar(u8, rest, '+')) |i| {
        const name = rest[0..i];
        rest = rest[i + 1 ..];
        if (mem.eql(u8, name, "super")) {
            mods.mod4 = true;
        } else if (mem.eql(u8, name, "alt")) {
            mods.mod1 = true;
        } else if (mem.eql(u8, name, "ctrl")) {
            mods.ctrl = true;
        } else if (mem.eql(u8, name, "shift")) {
            mods.shift = true;
        } else return error.Invalid;
    }
    if (rest.len == 0) return error.Invalid;
    return .{ mods, rest };
}

/// Match text against a pattern in which * stands for any text.
pub fn glob(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var retry: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            retry = t;
            p += 1;
        } else if (p < pattern.len and pattern[p] == text[t]) {
            p += 1;
            t += 1;
        } else if (star) |s| {
            p = s + 1;
            retry += 1;
            t = retry;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

test glob {
    try std.testing.expect(glob("mpv", "mpv"));
    try std.testing.expect(!glob("mpv", "mpv2"));
    try std.testing.expect(glob("*- Remote Desktop", "host - Remote Desktop"));
    try std.testing.expect(glob("a*b*c", "a--b-b--c"));
    try std.testing.expect(glob("", ""));
    try std.testing.expect(!glob("", "x"));
}

test parseKey {
    const key = try parseKey("super+shift+Return");
    try std.testing.expect(key.mods.mod4 and key.mods.shift and !key.mods.ctrl);
    try std.testing.expectEqual(xkb.Keysym.Return, key.sym);
    try std.testing.expectError(error.Invalid, parseKey("hyper+x"));
    try std.testing.expectError(error.Invalid, parseKey("super+notakey"));
}

fn testParse(source: [:0]const u8, message: *std.Io.Writer) !Loaded {
    return parse(std.testing.allocator, source, "config.zon", message);
}

test "parse a configuration" {
    var buf: [512]u8 = undefined;
    var message: std.Io.Writer = .fixed(&buf);
    var loaded = try testParse(
        \\.{
        \\    .gaps = 5,
        \\    .animations = .{ .workspaces = true },
        \\    .wallpaper = "~/a.jpg",
        \\    .outputs = .{.{ .name = "DP-3", .transform = .@"90", .position = .{ 1080, 1440 }, .wallpaper = "~/b.jpg" }},
        \\    .rules = .{.{ .app_id = "mpv", .workspace = 9, .size = .{ .percent = .{ 40, 50 } }, .pinned = .everywhere }},
        \\    .binds = .{
        \\        .{ .key = "super+Return", .do = .{ .spawn = "ghostty" } },
        \\        .{ .key = "super+q", .do = .close },
        \\        .{ .key = "super+t", .do = .{ .toggle_pin = .workspace } },
        \\        .{ .key = "alt+Tab", .do = .{ .switcher = .{} } },
        \\        .{ .key = "super+w", .do = .{ .mode = "window" } },
        \\    },
        \\    .modes = .{.{ .name = "window", .binds = .{.{ .key = "q", .do = .{ .mode = "default" } }} }},
        \\}
    , &message);
    defer loaded.deinit();
    try std.testing.expectEqual(5, loaded.config.gaps);
    try std.testing.expect(loaded.config.animations.workspaces and !loaded.config.animations.minimize);
    try std.testing.expectEqualStrings("ghostty", loaded.config.binds[0].do.spawn);
    try std.testing.expectEqual(.workspace, loaded.config.binds[2].do.toggle_pin);
    try std.testing.expectEqual(.everywhere, loaded.config.rules[0].pinned.?);
    try std.testing.expectEqual(1080, loaded.config.outputs[0].position.?[0]);
    try std.testing.expectEqualStrings("~/b.jpg", loaded.config.outputs[0].wallpaper.?);
    try std.testing.expectEqualStrings("~/a.jpg", loaded.config.wallpaper.?);
}

test "report mistakes" {
    var buf: [512]u8 = undefined;
    var message: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.ParseZon, testParse(".{\n    .gapz = 5,\n}", &message));
    try std.testing.expect(mem.indexOf(u8, message.buffered(), "config.zon:2") != null);
    message = .fixed(&buf);
    try std.testing.expectError(error.InvalidConfig, testParse(".{ .binds = .{.{ .key = \"super+x\", .do = .{ .mode = \"nope\" } }} }", &message));
    try std.testing.expect(mem.indexOf(u8, message.buffered(), "nope") != null);
    try std.testing.expectError(error.InvalidConfig, testParse(".{ .binds = .{.{ .key = \"super+x\", .do = .{ .workspace = 11 } }} }", &message));
    message = .fixed(&buf);
    try std.testing.expectError(error.InvalidConfig, testParse(".{ .outputs = .{.{ .name = \"DP-3\", .position = .{ 0, -1 } }} }", &message));
    try std.testing.expect(mem.indexOf(u8, message.buffered(), "DP-3") != null);
    message = .fixed(&buf);
    try std.testing.expectError(error.InvalidConfig, testParse(".{ .outputs = .{.{ .name = \"DP-3\", .wallpaper = \"b.jpg\" }} }", &message));
    try std.testing.expect(mem.indexOf(u8, message.buffered(), "b.jpg") != null);
    message = .fixed(&buf);
    try std.testing.expectError(error.InvalidConfig, testParse(".{ .wallpaper = \"a.jpg\" }", &message));
    try std.testing.expect(mem.indexOf(u8, message.buffered(), "a.jpg") != null);
    message = .fixed(&buf);
    try std.testing.expectError(error.InvalidConfig, testParse(".{ .shadow = .{ .size = 24, .active = -1 } }", &message));
    try std.testing.expect(mem.indexOf(u8, message.buffered(), "shadow") != null);
    try std.testing.expectError(error.InvalidConfig, testParse(".{ .shadow = .{ .size = 1000 } }", &message));
    message = .fixed(&buf);
    try std.testing.expectError(error.InvalidConfig, testParse(".{ .idle = .{ .lock = .{ .after = 0, .run = \"lock\" } } }", &message));
    try std.testing.expect(mem.indexOf(u8, message.buffered(), "idle") != null);
    message = .fixed(&buf);
    try std.testing.expectError(error.InvalidConfig, testParse(".{ .switcher = .{ .preview_height = 0 } }", &message));
    try std.testing.expect(mem.indexOf(u8, message.buffered(), "switcher") != null);
}
