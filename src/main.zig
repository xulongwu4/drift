const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const river = wayland.client.river;
const zwlr = wayland.client.zwlr;
const ext = wayland.client.ext;
const drift = wayland.client.drift;

const Background = @import("Background.zig");
const ButtonLayout = @import("ButtonLayout.zig");
const cfg = @import("config.zig");
const Idle = @import("Idle.zig");
const Ipc = @import("Ipc.zig");
const Lock = @import("Lock.zig");
const Stage = @import("Stage.zig");
const Wallpaper = @import("Wallpaper.zig");
const Wm = @import("Wm.zig");

pub var wm: Wm = undefined;

pub const std_options: std.Options = .{ .log_level = .info };

const usage =
    \\usage: drift [options]                  run the window manager (River must be running)
    \\       drift [options] session          start River with this window manager
    \\       drift [options] check            check the configuration
    \\       drift msg <action>               run an action, for example: drift msg .show_desktop
    \\       drift watch <topic> [output]     print workspaces, title, mode or lock for waybar
    \\       drift windows                    list the windows as JSON
    \\       drift activate <id>              switch to a window from that list
    \\       drift pick                       choose a monitor or window to share, for a portal
    \\       drift idle                       lock and turn monitors off when idle, lock before sleep
    \\       drift lock                       lock the screen, returns when it is locked
    \\       drift wallpaper                  show the wallpapers of the monitors
    \\
    \\options:
    \\  --config <path>   default: $XDG_CONFIG_HOME/drift/config.zon
    \\  --no-autostart    do not run the autostart commands
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var config_path: ?[]const u8 = null;
    var autostart = true;
    var i: usize = 1;
    while (i < args.len and std.mem.startsWith(u8, args[i], "-")) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--config") and i + 1 < args.len) {
            i += 1;
            config_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--no-autostart")) {
            autostart = false;
        } else fail(usage, .{});
    }
    const rest = args[i..];
    const command = if (rest.len > 0) rest[0] else "";
    if (std.mem.eql(u8, command, "msg") or std.mem.eql(u8, command, "watch")) {
        if (rest.len < 2) fail(usage, .{});
        return talk(init, arena, rest);
    }

    if (std.mem.eql(u8, command, "windows")) return talk(init, arena, rest[0..1]);
    if (std.mem.eql(u8, command, "activate")) {
        if (rest.len != 2) fail(usage, .{});
        return talk(init, arena, rest);
    }

    if (std.mem.eql(u8, command, "pick")) return pick(init, arena);

    const idle = std.mem.eql(u8, command, "idle");
    const lock = std.mem.eql(u8, command, "lock");
    const wallpaper = std.mem.eql(u8, command, "wallpaper");
    // They are started in the session, and read the same file as the window manager.
    if ((idle or lock or wallpaper) and config_path == null) config_path = init.environ_map.get("DRIFT_CONFIG");
    const path = config_path orelse try userPath(init, arena, "drift/config.zon") orelse fail("HOME is not set\n", .{});
    if (lock) {
        Lock.run(init, path) catch |err| fail("the screen is not locked: {t}\n", .{err});
        std.process.exit(0);
    }
    var message: std.Io.Writer.Allocating = .init(arena);
    var broken = false;
    const loaded = load(init.gpa, init.io, path, &message.writer) catch |err| blk: {
        std.debug.print("{s}: {t}\n{s}\n", .{ path, err, message.written() });
        if (std.mem.eql(u8, command, "check")) std.process.exit(1);
        // A mistake must not lock the user out of the session.
        broken = true;
        break :blk try builtin(init.gpa);
    };

    if (std.mem.eql(u8, command, "check")) std.process.exit(0);
    if (std.mem.eql(u8, command, "session")) return session(init, arena, path, &loaded.config, autostart);
    if (idle) {
        try Idle.run(init, path, loaded);
        std.process.exit(0);
    }
    if (wallpaper) {
        try Background.run(init, path, loaded);
        std.process.exit(0);
    }
    if (command.len > 0) fail(usage, .{});
    try run(init, path, loaded, autostart, if (broken) message.written() else null);
    std.process.exit(0);
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format, args);
    std.process.exit(1);
}

/// A path in the directory for configurations, null if there is no such directory.
fn userPath(init: std.process.Init, arena: std.mem.Allocator, name: []const u8) !?[]const u8 {
    if (init.environ_map.get("XDG_CONFIG_HOME")) |dir| {
        if (dir.len > 0) return try std.fs.path.join(arena, &.{ dir, name });
    }
    const home = init.environ_map.get("HOME") orelse return null;
    return try std.fs.path.join(arena, &.{ home, ".config", name });
}

/// Read the configuration. If there is no file, the built-in one is used.
fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8, message: *std.Io.Writer) !cfg.Loaded {
    const text = readConfig(gpa, io, path) catch |err| switch (err) {
        error.FileNotFound => return builtin(gpa),
        else => return err,
    };
    defer gpa.free(text);
    return cfg.parse(gpa, text, path, message);
}

/// The settings of the lock screen. A mistake in the file must not keep the screen unlocked.
pub fn lockConfig(init: std.process.Init, path: []const u8) cfg.Config.Lock {
    var message: std.Io.Writer.Allocating = .init(init.gpa);
    const loaded = load(init.gpa, init.io, path, &message.writer) catch |err| {
        std.debug.print("{s}: {t}\n{s}\n", .{ path, err, message.written() });
        return .{};
    };
    return loaded.config.lock;
}

/// src/default_config.zon
fn builtin(gpa: std.mem.Allocator) !cfg.Loaded {
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    return cfg.parse(gpa, @embedFile("default_config"), "built-in configuration", &discarding.writer);
}

pub fn readConfig(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![:0]u8 {
    return std.Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .limited(1 << 20), .of(u8), 0);
}

/// Replace this process with River, which starts the window manager again.
fn session(init: std.process.Init, arena: std.mem.Allocator, path: []const u8, config: *const cfg.Config, autostart: bool) !void {
    const env = init.environ_map;
    if (!env.contains("XDG_CURRENT_DESKTOP")) try env.put("XDG_CURRENT_DESKTOP", "river:wlroots");
    for (config.env) |e| try env.put(e.name, e.value);
    const exe = try std.process.executablePathAlloc(init.io, arena);
    // River and drift are found next to this program, display managers often have a short PATH.
    const dir = std.fs.path.dirname(exe).?;
    try env.put("PATH", try withDir(arena, env.get("PATH") orelse "/usr/bin:/bin", dir));
    try env.put("DRIFT", exe);
    try env.put("DRIFT_CONFIG", path);
    try env.put("DRIFT_OPTIONS", if (autostart) "" else "--no-autostart");
    // If the window manager crashes, River keeps all windows and it is started again.
    const script =
        \\"$DRIFT" --config "$DRIFT_CONFIG" $DRIFT_OPTIONS
        \\while [ $? -ne 0 ]; do sleep 1; "$DRIFT" --config "$DRIFT_CONFIG" --no-autostart; done
    ;
    // env looks for River in the new PATH, replace() would use the old one.
    const err = std.process.replace(init.io, .{ .argv = &.{ "/usr/bin/env", "river", "-c", script }, .environ_map = env });
    fail("failed to start river: {t}\n", .{err});
}

/// PATH with the directory in front. If it is in there already, the order is kept, because programs in
/// ~/.local/bin would be hidden when drift is in /usr/bin.
fn withDir(arena: std.mem.Allocator, path: []const u8, dir: []const u8) ![]const u8 {
    var dirs = std.mem.tokenizeScalar(u8, path, ':');
    while (dirs.next()) |d| if (std.mem.eql(u8, d, dir)) return path;
    return std.fmt.allocPrint(arena, "{s}:{s}", .{ dir, path });
}

/// Send a command to the running window manager and print the replies.
fn talk(init: std.process.Init, arena: std.mem.Allocator, words: []const [:0]const u8) !void {
    var line: std.Io.Writer.Allocating = .init(arena);
    for (words, 0..) |word, i| try line.writer.print("{s}{s}", .{ if (i > 0) " " else "", word });
    if (std.mem.eql(u8, words[0], "watch") and words.len == 2) {
        // Waybar sets this for every bar.
        if (init.environ_map.get("WAYBAR_OUTPUT_NAME")) |name| try line.writer.print(" {s}", .{name});
    }
    try line.writer.writeByte('\n');

    const fd = try send(init, line.written());
    var buf: [4096]u8 = undefined;
    var failed: ?bool = null;
    while (true) {
        const n = try posix.read(fd, &buf);
        if (n == 0) break;
        // Only the first piece, a long answer may have a window title at the start of a later one.
        if (failed == null) failed = std.mem.startsWith(u8, buf[0..n], "error");
        _ = linux.write(1, &buf, n);
    }
    if (failed orelse false) std.process.exit(1);
}

/// Send a line to the running window manager. Returns the socket for the answer.
fn send(init: std.process.Init, line: []const u8) !i32 {
    const fd = Ipc.connect(init.environ_map, 0) catch fail("drift is not running\n", .{});
    _ = linux.sendto(fd, line.ptr, line.len, linux.MSG.NOSIGNAL, null, 0);
    return fd;
}

/// Let the user choose what to share and print it. xdg-desktop-portal-wlr can send a list
/// of what the application accepts, then the answer is a line of it.
fn pick(init: std.process.Init, arena: std.mem.Allocator) !void {
    const list = if (std.c.isatty(0) != 0) "" else try readAll(arena, 0);
    const outputs = std.mem.startsWith(u8, list, "Monitor: ");
    const windows = std.mem.startsWith(u8, list, "Window: ") or std.mem.indexOf(u8, list, "\nWindow: ") != null;
    const answer = try readAll(arena, try send(init, if (outputs == windows) "pick\n" else if (outputs) "pick outputs\n" else "pick windows\n"));
    const choice = std.mem.trimEnd(u8, answer, "\n");
    if (choice.len == 0) std.process.exit(1);
    const line = if (list.len == 0) choice else findChoice(list, choice) orelse fail("not in the list: {s}\n", .{choice});
    const text = try std.fmt.allocPrint(arena, "{s}\n", .{line});
    _ = linux.write(1, text.ptr, text.len);
}

/// The lines are "Monitor: <name> <description>" and "Window: <title> (<id>)".
fn findChoice(list: []const u8, choice: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |line| {
        if (std.mem.cutPrefix(u8, choice, "Window: ")) |id| {
            const rest = std.mem.cutSuffix(u8, line, ")") orelse continue;
            if (std.mem.startsWith(u8, line, "Window: ") and std.mem.endsWith(u8, std.mem.cutSuffix(u8, rest, id) orelse continue, " (")) return line;
        } else {
            const rest = std.mem.cutPrefix(u8, line, choice) orelse continue;
            if (rest.len == 0 or rest[0] == ' ') return line;
        }
    }
    return null;
}

fn readAll(arena: std.mem.Allocator, fd: i32) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    while (true) {
        try text.ensureUnusedCapacity(arena, 4096);
        const n = try posix.read(fd, text.unusedCapacitySlice());
        if (n == 0) return text.items;
        text.items.len += n;
    }
}

const Globals = struct {
    compositor: ?*wl.Compositor = null,
    subcompositor: ?*wl.Subcompositor = null,
    shm: ?*wl.Shm = null,
    viewporter: ?*wp.Viewporter = null,
    single_pixel: ?*wp.SinglePixelBufferManagerV1 = null,
    alpha_modifier: ?*wp.AlphaModifierV1 = null,
    cursor_shape: ?*wp.CursorShapeManagerV1 = null,
    wm: ?*river.WindowManagerV1 = null,
    xkb_bindings: ?*river.XkbBindingsV1 = null,
    layer_shell: ?*river.LayerShellV1 = null,
    input_manager: ?*river.InputManagerV1 = null,
    libinput: ?*river.LibinputConfigV1 = null,
    output_manager: ?*zwlr.OutputManagerV1 = null,
    toplevels: ?*ext.ForeignToplevelListV1 = null,
    window_sources: ?*ext.ForeignToplevelImageCaptureSourceManagerV1 = null,
    output_sources: ?*ext.OutputImageCaptureSourceManagerV1 = null,
    copier: ?*ext.ImageCopyCaptureManagerV1 = null,
    attention: ?*drift.AttentionV1 = null,
};

fn handleRegistry(registry: *wl.Registry, event: wl.Registry.Event, globals: *Globals) void {
    const args = switch (event) {
        .global => |args| args,
        .global_remove => return,
    };
    inline for (@typeInfo(Globals).@"struct".field_names) |name| {
        const T = @typeInfo(@typeInfo(@FieldType(Globals, name)).optional.child).pointer.child;
        if (std.mem.orderZ(u8, args.interface, T.interface.name) == .eq) {
            const version = @min(args.version, T.generated_version);
            @field(globals, name) = registry.bind(args.name, T, version) catch null;
        }
    }
}

/// The kernel reaps programs which were started and have exited.
pub fn reapChildren() void {
    posix.sigaction(.CHLD, &.{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.NOCLDWAIT,
    }, null);
}

fn run(init: std.process.Init, path: []const u8, loaded: cfg.Loaded, autostart: bool, config_error: ?[]const u8) !void {
    reapChildren();
    // For `drift idle`, which is started in the session.
    try init.environ_map.put("DRIFT_CONFIG", path);

    const display = wl.Display.connect(null) catch fail("no Wayland compositor is running, use: drift session\n", .{});
    const registry = try display.getRegistry();
    var globals: Globals = .{};
    registry.setListener(*Globals, handleRegistry, &globals);
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

    const river_wm = globals.wm orelse fail("the compositor is not River 0.4 or newer, use: drift session\n", .{});
    wm = .{
        .gpa = init.gpa,
        .io = init.io,
        .env = init.environ_map,
        .config_path = path,
        .loaded = loaded,
        .autostart = autostart,
        .display = display,
        .compositor = globals.compositor orelse return error.MissingProtocol,
        .subcompositor = globals.subcompositor orelse return error.MissingProtocol,
        .shm = globals.shm orelse return error.MissingProtocol,
        .viewporter = globals.viewporter orelse return error.MissingProtocol,
        .single_pixel = globals.single_pixel orelse return error.MissingProtocol,
        .alpha_modifier = globals.alpha_modifier,
        .cursor_shape = globals.cursor_shape,
        .registry = registry,
        .obj = river_wm,
        .xkb_bindings = globals.xkb_bindings orelse return error.MissingProtocol,
        .layer_shell = globals.layer_shell orelse return error.MissingProtocol,
        .workspaces = undefined,
    };
    for (&wm.workspaces, 1..) |*ws, number| ws.* = .{ .number = @intCast(number) };
    wm.listen();
    if (globals.output_manager) |manager| wm.displays.init(manager);
    if (globals.input_manager) |manager| wm.input.init(manager, globals.libinput);
    if (globals.attention) |attention| attention.setListener(*Wm, Wm.handleAttention, &wm);
    wm.previews.init(globals.toplevels, globals.window_sources, globals.output_sources, globals.copier);
    try wm.switcher.init();
    try wm.overview.init();
    try Stage.initTimer();
    try Wallpaper.initTimer();
    try wm.nudge.init();
    wm.ipc.listen() catch |err| std.log.err("no socket for drift msg: {t}", .{err});
    wm.applyConfig();
    const watcher = watchConfig(init, path) catch |err| blk: {
        std.log.err("changes of the configuration are not noticed: {t}", .{err});
        break :blk -1;
    };
    // Wait until the autostart commands have made notifications possible.
    if (config_error) |text| notifyConfigError("sleep 3", text);
    try loop(display, watcher, try watchSettings(init));
}

/// Watch the directory of the configuration and, if it is a symbolic link, of its target.
pub fn watchConfig(init: std.process.Init, path: []const u8) !i32 {
    const rc = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
    if (linux.errno(rc) != .SUCCESS) return error.InotifyFailed;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    const real = std.Io.Dir.cwd().realPathFileAlloc(init.io, path, init.gpa) catch null;
    defer if (real) |r| init.gpa.free(r);
    var watched = false;
    for ([_]?[]const u8{ path, real }) |optional| {
        const dir = std.fs.path.dirname(optional orelse continue) orelse ".";
        const dir_z = try init.gpa.dupeSentinel(u8, dir, 0);
        defer init.gpa.free(dir_z);
        const watch = linux.inotify_add_watch(fd, dir_z, linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.CREATE);
        if (linux.errno(watch) == .SUCCESS) watched = true else std.log.warn("changes in {s} are not noticed", .{dir});
    }
    return if (watched) fd else error.InotifyFailed;
}

/// Watch the database with the settings of the desktop, the file is replaced after a change.
fn watchSettings(init: std.process.Init) !i32 {
    const dir = try userPath(init, init.gpa, "dconf") orelse return -1;
    defer init.gpa.free(dir);
    const dir_z = try init.gpa.dupeSentinel(u8, dir, 0);
    defer init.gpa.free(dir_z);
    const fd: i32 = @intCast(linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK));
    if (fd >= 0) _ = linux.inotify_add_watch(fd, dir_z, linux.IN.MOVED_TO);
    return fd;
}

/// Returns the pipe for the answer, or -1 without the program gsettings.
fn askButtonLayout() i32 {
    const child = std.process.spawn(wm.io, .{
        .argv = &.{ "gsettings", "get", "org.gnome.desktop.wm.preferences", "button-layout" },
        .environ_map = wm.env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return -1;
    return child.stdout.?.handle;
}

fn useButtonLayout(pipe: i32) void {
    var buf: [1024]u8 = undefined;
    const n = posix.read(pipe, &buf) catch 0;
    // There is no answer if the setting does not exist on this system.
    if (n == 0) return;
    const layout: ButtonLayout = .parse(std.mem.trim(u8, buf[0..n], "'\n"));
    if (std.meta.eql(layout, wm.button_layout)) return;
    wm.button_layout = layout;
    wm.generation += 1;
    wm.markDirty();
}

fn loop(display: *wl.Display, watcher: i32, settings_watcher: i32) !void {
    var fds: std.ArrayList(posix.pollfd) = .empty;
    var button_layout = askButtonLayout();
    var config_hash = hashConfig();
    while (wm.running) {
        if (wm.reload_requested) {
            wm.reload_requested = false;
            reload();
        }
        while (!display.prepareRead()) {
            if (display.dispatchPending() != .SUCCESS) return disconnected(display);
        }
        wm.ipc.prune();
        const blocked = display.flush() == .AGAIN;

        fds.clearRetainingCapacity();
        const out: i16 = if (blocked) posix.POLL.OUT else 0;
        try fds.append(wm.gpa, .{ .fd = display.getFd(), .events = posix.POLL.IN | out, .revents = 0 });
        const others = [_]i32{
            watcher,
            wm.seat.timer,
            wm.ipc.fd,
            wm.switcher.timer,
            settings_watcher,
            button_layout,
            wm.nudge.timer,
            wm.overview.timer,
            wm.stage_timer,
            wm.wallpaper_timer,
        };
        for (others) |fd| try fds.append(wm.gpa, .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 });
        const clients = wm.ipc.clients.items;
        for (clients) |client| try fds.append(wm.gpa, .{ .fd = client.fd, .events = posix.POLL.IN, .revents = 0 });
        _ = posix.poll(fds.items, -1) catch |err| {
            display.cancelRead();
            return err;
        };

        if (fds.items[0].revents & ~@as(i16, posix.POLL.OUT) != 0) {
            if (display.readEvents() != .SUCCESS) return disconnected(display);
        } else display.cancelRead();
        if (display.dispatchPending() != .SUCCESS) return disconnected(display);

        if (fds.items[1].revents != 0) {
            var buf: [4096]u8 align(8) = undefined;
            _ = posix.read(watcher, &buf) catch 0;
            const hash = hashConfig();
            if (hash != null and hash != config_hash) {
                config_hash = hash;
                wm.reload_requested = true;
            }
        }
        if (fds.items[2].revents != 0) wm.seat.handleTimer();
        for (clients, fds.items[1 + others.len ..]) |client, fd| if (fd.revents != 0) Ipc.receive(client);
        if (fds.items[3].revents != 0) wm.ipc.accept();
        if (fds.items[4].revents != 0) wm.switcher.handleTimer();
        if (fds.items[7].revents != 0) wm.nudge.handleTimer();
        if (fds.items[8].revents != 0) wm.overview.handleTimer();
        if (fds.items[9].revents != 0) Stage.handleTimer();
        if (fds.items[10].revents != 0) Wallpaper.handleTimer();
        if (fds.items[6].revents != 0) {
            useButtonLayout(button_layout);
            _ = linux.close(button_layout);
            button_layout = -1;
        }
        if (fds.items[5].revents != 0) {
            var buf: [4096]u8 align(8) = undefined;
            _ = posix.read(settings_watcher, &buf) catch 0;
            if (button_layout >= 0) _ = linux.close(button_layout);
            button_layout = askButtonLayout();
        }
    }
}

pub fn disconnected(display: *wl.Display) !void {
    // River closes the connection at the end of the session.
    const err = display.getError();
    if (err != 0 and err != @backingInt(posix.E.PIPE) and err != @backingInt(posix.E.CONNRESET)) return error.ProtocolError;
}

/// Null if the file is missing or empty, which happens while it is being written.
fn hashConfig() ?u64 {
    const text = readConfig(wm.gpa, wm.io, wm.config_path) catch return null;
    defer wm.gpa.free(text);
    return if (text.len == 0) null else std.hash.Wyhash.hash(0, text);
}

fn reload() void {
    var message: std.Io.Writer.Allocating = .init(wm.gpa);
    defer message.deinit();
    const loaded = load(wm.gpa, wm.io, wm.config_path, &message.writer) catch |err| {
        std.log.err("the configuration was not loaded: {t}\n{s}", .{ err, message.written() });
        return notifyConfigError("true", message.written());
    };
    wm.setConfig(loaded);
    std.log.info("configuration loaded", .{});
}

fn notifyConfigError(comptime before: []const u8, text: []const u8) void {
    const script = before ++ "; exec notify-send -u critical 'drift: configuration not loaded' \"$0\"";
    wm.spawnArgv(&.{ "/bin/sh", "-c", script, text });
}

test {
    _ = @import("geometry.zig");
    _ = @import("Shadow.zig");
    _ = @import("ButtonLayout.zig");
    _ = @import("Icons.zig");
    _ = @import("Switcher.zig");
    _ = Idle;
    _ = Lock;
    _ = @import("draw.zig");
    _ = @import("images.zig");
    _ = cfg;
}

test "the choice is found in the list of the portal" {
    const list =
        \\Monitor: DP-1 Some Company (DP-1)
        \\Monitor: DP-11 Other Company (DP-11)
        \\Window: about (bbb) (aaa)
        \\Window:  (bbb)
        \\
    ;
    try std.testing.expectEqualStrings("Monitor: DP-1 Some Company (DP-1)", findChoice(list, "Monitor: DP-1").?);
    try std.testing.expectEqualStrings("Monitor: DP-11 Other Company (DP-11)", findChoice(list, "Monitor: DP-11").?);
    try std.testing.expectEqualStrings("Window: about (bbb) (aaa)", findChoice(list, "Window: aaa").?);
    try std.testing.expectEqualStrings("Window:  (bbb)", findChoice(list, "Window: bbb").?);
    try std.testing.expectEqual(null, findChoice(list, "Window: bb"));
    try std.testing.expectEqual(null, findChoice(list, "Monitor: DP"));
}

test "the directory of drift is added to PATH only if it is missing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/home/me/bin:/usr/bin", try withDir(a, "/home/me/bin:/usr/bin", "/usr/bin"));
    try std.testing.expectEqualStrings("/opt/drift:/usr/bin:/bin", try withDir(a, "/usr/bin:/bin", "/opt/drift"));
    try std.testing.expectEqualStrings("/usr:/usr/bin", try withDir(a, "/usr/bin", "/usr"));
}

test "the built-in configuration is valid" {
    var loaded = try builtin(std.testing.allocator);
    loaded.deinit();
}
