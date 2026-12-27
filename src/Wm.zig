//! Window manager state, the actions which change it, and the manage/render loop.
//!
//! Events and actions only change the state in memory. The differences are sent
//! to River in the next manage and render sequence.
const Wm = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const river = wayland.client.river;

const cfg = @import("config.zig");
const geometry = @import("geometry.zig");
const Direction = geometry.Direction;
const Rect = geometry.Rect;
const Displays = @import("Displays.zig");
const Input = @import("Input.zig");
const Icons = @import("Icons.zig");
const Ipc = @import("Ipc.zig");
const Output = @import("Output.zig");
const Previews = @import("Previews.zig");
const Seat = @import("Seat.zig");
const Shadow = @import("Shadow.zig");
const Switcher = @import("Switcher.zig");
const Window = @import("Window.zig");

const log = std.log.scoped(.wm);

pub const Workspace = struct {
    number: u8,
    output: ?*Output = null,
    /// The area which the window positions refer to.
    area: Rect = .{},
    /// Hash of the name of the output which was unplugged while showing this.
    home: ?u64 = null,

    fn setArea(ws: *Workspace, area: Rect) void {
        const old = ws.area;
        if (std.meta.eql(old, area)) return;
        ws.area = area;
        if (old.w == 0) return;
        for (wm().windows.items) |window| {
            if (window.workspace != ws or !window.positioned) continue;
            window.float.x += area.x - old.x;
            window.float.y += area.y - old.y;
            if (ws.output != null) window.fitFloat();
        }
    }
};

gpa: Allocator,
io: std.Io,
env: *std.process.Environ.Map,
config_path: []const u8,
loaded: cfg.Loaded,
/// Changes when the configuration is loaded, so that everything is redrawn.
generation: u32 = 0,
reload_requested: bool = false,
autostart: bool,
running: bool = true,

compositor: *wl.Compositor,
shm: *wl.Shm,
viewporter: *wp.Viewporter,
single_pixel: *wp.SinglePixelBufferManagerV1,
cursor_shape: ?*wp.CursorShapeManagerV1,
registry: *wl.Registry,
obj: *river.WindowManagerV1,
xkb_bindings: *river.XkbBindingsV1,
layer_shell: *river.LayerShellV1,

workspaces: [cfg.workspace_count]Workspace,
outputs: std.ArrayList(*Output) = .empty,
/// In the order of creation.
windows: std.ArrayList(*Window) = .empty,
/// From bottom to top.
stack: std.ArrayList(*Window) = .empty,
/// Most recently focused first.
recent: std.ArrayList(*Window) = .empty,

active_output: ?*Output = null,
default_output: ?*Output = null,
focused: ?*Window = null,
focus_dirty: bool = true,
stack_dirty: bool = false,
minimize_counter: u32 = 0,
locked: bool = false,
/// 0 is the default mode, others are an index into the configuration plus one.
mode: usize = 0,

seat: Seat = .{},
switcher: Switcher = .{},
previews: Previews = .{},
icons: Icons = .{},
displays: Displays = .{},
input: Input = .{},
ipc: Ipc = .{},
shadow_images: Shadow.Images = .{},

fn wm() *Wm {
    return &@import("main.zig").wm;
}

pub fn listen(w: *Wm) void {
    w.obj.setListener(*Wm, handleEvent, w);
}

pub fn config(w: *const Wm) *const cfg.Config {
    return &w.loaded.config;
}

pub fn borderColor(w: *const Wm, active: bool) u32 {
    return if (active) w.config().border.active else w.config().border.inactive;
}

pub fn modeName(w: *const Wm) []const u8 {
    return if (w.mode == 0) "default" else w.config().modes[w.mode - 1].name;
}

/// Ask River for a new manage sequence.
pub fn markDirty(w: *Wm) void {
    w.obj.manageDirty();
}

fn handleEvent(_: *river.WindowManagerV1, event: river.WindowManagerV1.Event, w: *Wm) void {
    switch (event) {
        .unavailable => std.process.fatal("another window manager is already running", .{}),
        .finished => w.running = false,
        .manage_start => w.manage(),
        .render_start => w.render(),
        .session_locked => {
            w.locked = true;
            w.switcher.finish(false);
        },
        .session_unlocked => {
            w.locked = false;
            w.focus_dirty = true;
        },
        .window => |args| {
            const window = Window.create(args.id) catch |err| std.process.fatal("window: {t}", .{err});
            w.windows.append(w.gpa, window) catch oom();
            w.stack.append(w.gpa, window) catch oom();
            w.recent.append(w.gpa, window) catch oom();
        },
        .output => |args| {
            const output = Output.create(args.id) catch |err| std.process.fatal("output: {t}", .{err});
            w.outputs.append(w.gpa, output) catch oom();
        },
        .seat => |args| w.seat.init(args.id) catch |err| std.process.fatal("seat: {t}", .{err}),
    }
}

fn manage(w: *Wm) void {
    w.assignWorkspaces();
    w.seat.runQueue();
    w.seat.updateOp();

    for (w.outputs.items) |output| {
        if (output.workspace) |ws| ws.setArea(output.usable);
    }
    for (w.windows.items) |window| if (window.new) window.setup();
    if (w.focused) |window| if (!window.visible()) w.refocus();
    for (w.windows.items) |window| window.manage();

    w.switcher.manage();
    if (w.focus_dirty and w.seat.bound) {
        w.focus_dirty = false;
        if (w.switcher.shellSurface()) |shell_surface| {
            w.seat.obj.focusShellSurface(shell_surface);
        } else if (w.focused) |window| {
            w.seat.obj.focusWindow(window.obj);
        } else {
            w.seat.obj.clearFocus();
        }
    }
    w.seat.manageBindings();
    if (w.active_output) |output| if (w.default_output != output) {
        output.layer_shell.setDefault();
        w.default_output = output;
    };
    w.obj.manageFinish();

    w.ipc.publish();
    if (w.autostart and w.active_output != null) {
        w.autostart = false;
        for (w.config().autostart) |command| w.spawn(command);
    }
}

fn render(w: *Wm) void {
    for (w.windows.items) |window| window.render();
    if (w.stack_dirty) {
        for (w.stack.items) |window| window.node.placeTop();
        w.stack_dirty = false;
    }
    w.switcher.render() catch |err| log.err("failed to draw the switcher: {t}", .{err});
    w.obj.renderFinish();
}

pub fn oom() noreturn {
    std.process.fatal("out of memory", .{});
}

// Outputs and workspaces

pub fn activeWorkspace(w: *Wm) *Workspace {
    const output = w.active_output orelse return &w.workspaces[0];
    return output.workspace orelse &w.workspaces[0];
}

fn assignWorkspaces(w: *Wm) void {
    for (w.outputs.items) |output| {
        if (output.workspace != null or output.name == null or output.rect.w == 0) continue;
        const name = std.hash.Wyhash.hash(0, output.name.?);
        // Outputs get the workspaces in the order of the configuration.
        var choice: ?*Workspace = for (w.config().outputs, 0..) |*o, i| {
            if (std.mem.eql(u8, o.name, output.name.?) and i < w.workspaces.len and w.workspaces[i].output == null) {
                break &w.workspaces[i];
            }
        } else null;
        for (&w.workspaces) |*ws| {
            if (ws.output != null) continue;
            if (ws.home == name) {
                choice = ws;
                break;
            }
            if (choice == null) choice = ws;
        }
        const ws = choice orelse continue;
        ws.home = null;
        ws.output = output;
        output.workspace = ws;
        // River announces the outputs in no useful order. Until something has the focus, the
        // output with the first workspace is the active one.
        const first = if (w.active_output) |active|
            w.focused == null and @intFromPtr(ws) < @intFromPtr(active.workspace orelse ws)
        else
            true;
        if (first) w.active_output = output;
        if (w.focused == null) w.refocus();
    }
}

pub fn removeOutput(w: *Wm, output: *Output) void {
    remove(Output, &w.outputs, output);
    if (output.workspace) |ws| {
        ws.output = null;
        if (output.name) |name| ws.home = std.hash.Wyhash.hash(0, name);
    }
    for (w.windows.items) |window| if (window.sent.fullscreen == output) {
        window.sent.fullscreen = null;
    };
    if (w.default_output == output) w.default_output = null;
    if (w.active_output == output) {
        w.active_output = if (w.outputs.items.len > 0) w.outputs.items[0] else null;
    }
    w.seat.forgetOutput(output);
    output.destroy();
}

pub fn outputAt(w: *Wm, x: i32, y: i32) ?*Output {
    for (w.outputs.items) |output| if (output.rect.contains(x, y)) return output;
    return null;
}

fn outputTowards(w: *Wm, dir: Direction) ?*Output {
    const from = w.active_output orelse return null;
    var rects: [16]Rect = undefined;
    const n = @min(w.outputs.items.len, rects.len);
    for (w.outputs.items[0..n], rects[0..n]) |output, *rect| rect.* = output.rect;
    return w.outputs.items[geometry.nearest(from.rect, rects[0..n], dir) orelse return null];
}

/// Show a workspace on an output. If it is visible elsewhere, the two outputs swap.
fn showWorkspace(w: *Wm, ws: *Workspace, output: *Output) void {
    w.active_output = output;
    if (ws.output != output) {
        const previous = output.workspace;
        if (ws.output) |other| {
            other.workspace = previous;
            if (previous) |p| p.output = other;
        } else if (previous) |p| {
            p.output = null;
        }
        ws.output = output;
        output.workspace = ws;
        for (w.outputs.items) |o| if (o.workspace) |visible| visible.setArea(o.usable);
    }
    w.refocus();
}

/// The next workspace number which is not visible on another output.
fn neighbor(w: *Wm, step: i32) *Workspace {
    const current: i32 = w.activeWorkspace().number - 1;
    var i: i32 = 1;
    while (i < cfg.workspace_count) : (i += 1) {
        const ws = &w.workspaces[@intCast(@mod(current + i * step, cfg.workspace_count))];
        if (ws.output == null) return ws;
    }
    return w.activeWorkspace();
}

pub fn moveToWorkspace(w: *Wm, window: *Window, ws: *Workspace) void {
    const old = window.workspace;
    if (old == ws) return;
    if (ws.area.w == 0) ws.area = old.area;
    window.workspace = ws;
    window.float.x += ws.area.x - old.area.x;
    window.float.y += ws.area.y - old.area.y;
    if (window.positioned) window.fitFloat();
    w.raise(window);
    for (w.windows.items) |child| if (child.parent == window) w.moveToWorkspace(child, ws);
}

// Windows

pub fn removeWindow(w: *Wm, window: *Window) void {
    remove(Window, &w.windows, window);
    remove(Window, &w.stack, window);
    remove(Window, &w.recent, window);
    for (w.windows.items) |other| if (other.parent == window) {
        other.parent = null;
    };
    w.seat.forgetWindow(window);
    w.switcher.forgetWindow(window);
    if (w.focused == window) w.refocus();
    window.destroy();
}

fn remove(comptime T: type, list: *std.ArrayList(*T), item: *T) void {
    const i = std.mem.indexOfScalar(*T, list.items, item) orelse return;
    _ = list.orderedRemove(i);
}

/// Raise a window together with its dialogs.
pub fn raise(w: *Wm, window: *Window) void {
    remove(Window, &w.stack, window);
    w.stack.append(w.gpa, window) catch oom();
    w.stack_dirty = true;
    for (w.windows.items) |child| {
        if (child.parent == window and child != window) w.raise(child);
    }
}

pub fn topWindow(w: *Wm, ws: *Workspace) ?*Window {
    var it = std.mem.reverseIterator(w.stack.items);
    while (it.next()) |window| {
        if (window.workspace == ws and window.visible()) return window;
    }
    return null;
}

pub fn windowAtCorner(w: *Wm, except: *Window, rect: Rect) bool {
    for (w.windows.items) |window| {
        if (window == except or window.workspace != except.workspace or !window.visible()) continue;
        if (@abs(window.float.x - rect.x) < 16 and @abs(window.float.y - rect.y) < 16) return true;
    }
    return false;
}

/// Give a window the keyboard focus. It must be visible.
pub fn focus(w: *Wm, window: *Window) void {
    w.focused = window;
    w.focus_dirty = true;
    if (window.workspace.output) |output| w.active_output = output;
    remove(Window, &w.recent, window);
    w.recent.insert(w.gpa, 0, window) catch oom();
}

pub fn focusAndRaise(w: *Wm, window: *Window) void {
    w.focus(window);
    w.raise(window);
}

/// Focus the most recently used window of the active workspace.
pub fn refocus(w: *Wm) void {
    w.focused = null;
    w.focus_dirty = true;
    const ws = w.activeWorkspace();
    for (w.recent.items) |window| {
        if (!window.new and window.workspace == ws and window.visible()) return w.focusAndRaise(window);
    }
}

/// Bring a window to the user, wherever it is.
pub fn activate(w: *Wm, window: *Window) void {
    window.setMinimized(false);
    if (window.workspace.output == null) {
        if (w.active_output) |output| w.showWorkspace(window.workspace, output);
    }
    if (window.visible()) w.focusAndRaise(window);
}

fn restoreLast(w: *Wm) void {
    var last: ?*Window = null;
    for (w.windows.items) |window| {
        if (!window.minimized or window.workspace != w.activeWorkspace()) continue;
        if (last == null or window.minimize_serial > last.?.minimize_serial) last = window;
    }
    if (last) |window| w.activate(window);
}

fn showDesktop(w: *Wm) void {
    const ws = w.activeWorkspace();
    var hidden = false;
    for (w.windows.items) |window| {
        if (window.workspace != ws or !window.visible()) continue;
        window.setMinimized(true);
        window.hidden_by_show_desktop = true;
        hidden = true;
    }
    if (!hidden) for (w.windows.items) |window| {
        if (window.workspace == ws and window.hidden_by_show_desktop) window.setMinimized(false);
    };
    w.refocus();
}

fn focusTowards(w: *Wm, dir: Direction) void {
    const output = w.active_output orelse return;
    const from = if (w.focused) |window| window.currentRect() else output.rect;
    var rects: [128]Rect = undefined;
    var candidates: [128]*Window = undefined;
    var n: usize = 0;
    for (w.windows.items) |window| {
        if (window == w.focused or !window.visible() or n == rects.len) continue;
        rects[n] = window.currentRect();
        candidates[n] = window;
        n += 1;
    }
    if (geometry.nearest(from, rects[0..n], dir)) |i| w.focusAndRaise(candidates[i]);
}

// Actions

pub fn run(w: *Wm, action: cfg.Action, mods: cfg.Modifiers) void {
    switch (action) {
        .spawn => |command| w.spawn(command),
        .restore => w.restoreLast(),
        .focus => |dir| w.focusTowards(dir),
        .focus_output => |dir| if (w.outputTowards(dir)) |output| {
            w.active_output = output;
            w.refocus();
        },
        .workspace => |n| if (w.active_output) |output| w.showWorkspace(&w.workspaces[n - 1], output),
        .workspace_next => if (w.active_output) |output| w.showWorkspace(w.neighbor(1), output),
        .workspace_prev => if (w.active_output) |output| w.showWorkspace(w.neighbor(-1), output),
        .workspace_to_output => |dir| if (w.outputTowards(dir)) |output| w.showWorkspace(w.activeWorkspace(), output),
        .show_desktop => w.showDesktop(),
        .switcher => |s| w.switcher.step(s, mods),
        .mode => |name| w.mode = if (cfg.findMode(w.config(), name)) |i| i + 1 else 0,
        .reload => w.reload_requested = true,
        .quit => w.obj.exitSession(),
        else => if (w.focused) |window| w.runOnWindow(action, window),
    }
}

fn runOnWindow(w: *Wm, action: cfg.Action, window: *Window) void {
    switch (action) {
        .close => window.want_close = true,
        .minimize => window.setMinimized(true),
        .toggle_maximize => window.toggleMaximized(),
        .toggle_fullscreen => window.fullscreen = !window.fullscreen,
        .place => |placement| {
            window.fullscreen = false;
            window.placement = placement;
        },
        .tile => |dir| {
            window.fullscreen = false;
            if (geometry.nextPlacement(window.placement, dir)) |placement| {
                window.placement = placement;
            } else window.setMinimized(true);
        },
        .center => window.center(),
        .move => |delta| if (window.placement == .floating) {
            window.float.x += delta[0];
            window.float.y += delta[1];
        },
        .resize => |delta| if (window.placement == .floating and window.resizable()) {
            window.float.w = window.limits.clampW(window.float.w + delta[0]);
            window.float.h = window.limits.clampH(window.float.h + delta[1]);
        },
        .move_to_output => |dir| if (w.outputTowards(dir)) |output| if (output.workspace) |ws| {
            w.moveToWorkspace(window, ws);
            w.focusAndRaise(window);
        },
        .move_to_workspace => |n| {
            w.moveToWorkspace(window, &w.workspaces[n - 1]);
            if (window.workspace != w.activeWorkspace()) w.refocus();
        },
        else => unreachable,
    }
}

pub fn spawn(w: *Wm, command: []const u8) void {
    w.spawnArgv(&.{ "/bin/sh", "-c", command });
}

pub fn spawnArgv(w: *Wm, argv: []const []const u8) void {
    // Exited children are reaped by the kernel, see main.zig.
    _ = std.process.spawn(w.io, .{ .argv = argv, .environ_map = w.env, .stdin = .ignore }) catch |err| {
        log.err("failed to run {s}: {t}", .{ argv[argv.len - 1], err });
    };
}

/// Use a new configuration. Must not be called while events are handled.
pub fn setConfig(w: *Wm, loaded: cfg.Loaded) void {
    w.seat.dropBindings();
    w.switcher.finish(false);
    w.loaded.deinit();
    w.loaded = loaded;
    w.mode = 0;
    w.applyConfig();
}

pub fn applyConfig(w: *Wm) void {
    w.generation += 1;
    w.icons.clear();
    for (w.config().env) |env| w.env.put(env.name, env.value) catch oom();
    if (w.seat.bound) w.seat.createBindings() catch |err| log.err("failed to create key bindings: {t}", .{err});
    w.displays.apply();
    w.input.apply();
    w.markDirty();
}
