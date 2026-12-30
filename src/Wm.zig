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
const drift = wayland.client.drift;

const ButtonLayout = @import("ButtonLayout.zig");
const cfg = @import("config.zig");
const geometry = @import("geometry.zig");
const Direction = geometry.Direction;
const Rect = geometry.Rect;
const Displays = @import("Displays.zig");
const Input = @import("Input.zig");
const Icons = @import("Icons.zig");
const Ipc = @import("Ipc.zig");
const Nudge = @import("Nudge.zig");
const Output = @import("Output.zig");
const Previews = @import("Previews.zig");
const Seat = @import("Seat.zig");
const Shadow = @import("Shadow.zig");
const Stage = @import("Stage.zig");
const Overview = @import("Overview.zig");
const Switcher = @import("Switcher.zig");
const Window = @import("Window.zig");

const log = std.log.scoped(.wm);

/// With `.workspaces = .shared`, each output has its own part of all workspaces, and all
/// outputs show the part with the same number.
pub const Workspace = struct {
    number: u8,
    /// The output which this is a part for, null if the workspace is not shared.
    part_of: ?*Output = null,
    /// The output which shows this now.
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
/// Changes with the configuration and the button layout, so that everything is redrawn.
generation: u32 = 0,
reload_requested: bool = false,
autostart: bool,
running: bool = true,

display: *wl.Display,
compositor: *wl.Compositor,
subcompositor: *wl.Subcompositor,
shm: *wl.Shm,
viewporter: *wp.Viewporter,
single_pixel: *wp.SinglePixelBufferManagerV1,
/// The compositor can lack this, then there are no animations with pictures.
alpha_modifier: ?*wp.AlphaModifierV1,
cursor_shape: ?*wp.CursorShapeManagerV1,
registry: *wl.Registry,
obj: *river.WindowManagerV1,
xkb_bindings: *river.XkbBindingsV1,
layer_shell: *river.LayerShellV1,

/// If the workspaces are shared, these have the windows for which there is no output.
workspaces: [cfg.workspace_count]Workspace,
/// The workspace which the outputs show if they share it.
shared_number: u8 = 1,
outputs: std.ArrayList(*Output) = .empty,
/// In the order of creation.
windows: std.ArrayList(*Window) = .empty,
/// Most recently raised last. Pinned windows are shown above the others.
stack: std.ArrayList(*Window) = .empty,
/// Most recently focused first.
recent: std.ArrayList(*Window) = .empty,

active_output: ?*Output = null,
default_output: ?*Output = null,
focused: ?*Window = null,
focus_dirty: bool = true,
stack_dirty: bool = false,
minimize_counter: u32 = 0,
attention_counter: u32 = 0,
locked: bool = false,
/// 0 is the default mode, others are an index into the configuration plus one.
mode: usize = 0,

seat: Seat = .{},
switcher: Switcher = .{},
overview: Overview = .{},
stage_timer: i32 = -1,
wallpaper_timer: i32 = -1,
previews: Previews = .{},
nudge: Nudge = .{},
icons: Icons = .{},
displays: Displays = .{},
input: Input = .{},
ipc: Ipc = .{},
shadow_images: Shadow.Images = .{},
button_layout: ButtonLayout = .{},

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
            // In another mode, the keys that work while the session is locked would not.
            w.mode = 0;
            w.seat.stopRepeat();
            w.switcher.finish(false);
            w.overview.finish();
            Stage.finishAll();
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
    w.carryPinned();
    if (w.focused) |window| if (!window.visible()) w.refocus();
    w.overview.manage();
    for (w.windows.items) |window| {
        if (window.visible()) window.attention_serial = 0;
        window.manage();
    }

    w.switcher.manage();
    if (w.focus_dirty and w.seat.bound) {
        w.focus_dirty = false;
        if (w.overview.shellSurface() orelse w.switcher.shellSurface()) |shell_surface| {
            w.seat.obj.focusShellSurface(shell_surface);
        } else if (w.focused) |window| {
            w.seat.obj.focusWindow(window.obj);
        } else {
            w.seat.obj.clearFocus();
        }
    }
    w.seat.manageBindings();
    w.seat.entered = false;
    w.overview.closed = false;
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
    for (w.outputs.items) |output| output.desktop.render(output.usable);
    for (w.windows.items) |window| window.render();
    if (w.stack_dirty) {
        for ([_]bool{ false, true }) |pinned| for (w.stack.items) |window| {
            if ((window.pinned() != .none) == pinned) window.node.placeTop();
        };
        w.stack_dirty = false;
    }
    for (w.outputs.items) |output| if (output.stage) |stage| stage.render();
    for (w.outputs.items) |output| output.wallpaper.update(output);
    w.overview.render() catch |err| log.err("failed to draw the overview: {t}", .{err});
    w.switcher.render() catch |err| log.err("failed to draw the switcher: {t}", .{err});
    w.nudge.render() catch |err| log.err("failed to redraw the shared output: {t}", .{err});
    w.obj.renderFinish();
}

pub fn oom() noreturn {
    std.process.fatal("out of memory", .{});
}

// Outputs and workspaces

pub fn activeWorkspace(w: *Wm) *Workspace {
    const hidden = &w.workspaces[if (w.shared()) w.shared_number - 1 else 0];
    const output = w.active_output orelse return hidden;
    return output.workspace orelse hidden;
}

fn shared(w: *const Wm) bool {
    return w.config().workspaces == .shared;
}

/// The workspace with this number, on the same output if the workspaces are shared.
pub fn sibling(w: *Wm, ws: *Workspace, number: u8) *Workspace {
    return if (ws.part_of) |output| &output.parts[number - 1] else &w.workspaces[number - 1];
}

/// Place of an output in the configuration.
fn rank(w: *const Wm, output: *const Output) usize {
    for (w.config().outputs, 0..) |*o, i| if (std.mem.eql(u8, o.name, output.name orelse "")) return i;
    return std.math.maxInt(usize);
}

/// Show the shared workspace on new outputs, and bring back the windows which were there.
fn assignShared(w: *Wm) void {
    var changed = false;
    for (w.outputs.items) |output| {
        if (output.workspace != null or output.name == null or output.rect.w == 0) continue;
        changed = true;
        for (&output.parts) |*part| part.area = output.usable;
        const ws = &output.parts[w.shared_number - 1];
        ws.output = output;
        output.workspace = ws;
        const name = std.hash.Wyhash.hash(0, output.name.?);
        for (w.windows.items) |window| {
            const home = window.home orelse continue;
            if (home.output != name) continue;
            window.workspace = w.sibling(ws, window.workspace.number);
            window.float = home.float;
            window.float.x += ws.area.x;
            window.float.y += ws.area.y;
            window.home = null;
        }
        // Until something has the focus, the first output of the configuration is the active one.
        const first = if (w.active_output) |active|
            active.workspace == null or (w.focused == null and w.rank(output) < w.rank(active))
        else
            true;
        if (first) w.active_output = output;
    }
    if (!changed) return;
    const active = w.activeWorkspace();
    if (active.part_of != null) for (w.windows.items) |window| {
        if (window.workspace.part_of != null) continue;
        const home = window.home;
        relocate(window, w.sibling(active, window.workspace.number));
        window.home = home;
    };
    if (w.focused == null) w.refocus();
}

/// Move the windows of an unplugged output to the active one.
fn evacuate(w: *Wm, output: *Output) void {
    const active = w.activeWorkspace();
    for (w.windows.items) |window| {
        const ws = window.workspace;
        if (ws.part_of != output) continue;
        var float = window.float;
        float.x -= ws.area.x;
        float.y -= ws.area.y;
        const home: Window.Home = window.home orelse .{
            .output = std.hash.Wyhash.hash(0, output.name orelse ""),
            .float = float,
        };
        relocate(window, w.sibling(active, ws.number));
        window.home = home;
    }
}

/// Follow a change of `.workspaces` in the configuration.
fn regroup(w: *Wm) void {
    const active = w.activeWorkspace();
    const number = active.number;
    if (w.shared()) {
        for (w.outputs.items) |output| for (&output.parts) |*part| {
            part.area = output.usable;
        };
        for (w.windows.items) |window| {
            const ws = window.workspace;
            const output = ws.output orelse w.active_output orelse continue;
            // The visible windows stay visible.
            relocate(window, &output.parts[(if (ws.output != null) number else ws.number) - 1]);
        }
        w.shared_number = number;
    } else {
        for (&w.workspaces) |*ws| ws.area = active.area;
        for (w.windows.items) |window| relocate(window, &w.workspaces[window.workspace.number - 1]);
    }
    for (w.outputs.items) |output| {
        if (output.workspace) |ws| ws.output = null;
        output.workspace = null;
    }
    for (&w.workspaces) |*ws| ws.home = null;
    if (!w.shared()) if (w.active_output) |output| w.showWorkspace(&w.workspaces[number - 1], output);
}

fn assignWorkspaces(w: *Wm) void {
    if (w.shared()) return w.assignShared();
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
    w.evacuate(output);
    w.seat.forgetOutput(output);
    w.switcher.forget(.{ .output = output });
    w.overview.forgetOutput();
    w.nudge.forget(output);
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

/// Show a workspace on all outputs.
fn showShared(w: *Wm, number: u8) void {
    w.shared_number = number;
    for (w.outputs.items) |output| {
        const previous = output.workspace orelse continue;
        previous.output = null;
        const ws = &output.parts[number - 1];
        ws.output = output;
        output.workspace = ws;
        ws.setArea(output.usable);
        Stage.slideTo(output, previous, ws);
    }
    if (w.asking(number)) |window| return w.focusAndRaise(window);
    w.refocus();
    // Rather focus a window on another output than none.
    if (w.focused == null) for (w.recent.items) |window| {
        if (!window.new and window.visible()) return w.focusAndRaise(window);
    };
}

/// Show a workspace on an output, or on all of them if the workspaces are shared.
/// If it is visible elsewhere, the two outputs swap.
pub fn showWorkspace(w: *Wm, ws: *Workspace, output: *Output) void {
    w.active_output = output;
    if (w.shared()) return w.showShared(ws.number);
    if (ws.output != output) {
        const previous = output.workspace;
        const elsewhere = ws.output != null;
        if (ws.output) |other| {
            other.workspace = previous;
            if (previous) |p| p.output = other;
        } else if (previous) |p| {
            p.output = null;
        }
        ws.output = output;
        output.workspace = ws;
        for (w.outputs.items) |o| if (o.workspace) |visible| visible.setArea(o.usable);
        if (!elsewhere) if (previous) |p| Stage.slideTo(output, p, ws);
    }
    if (w.asking(ws.number)) |window| return w.focusAndRaise(window);
    w.refocus();
}

/// The window on a workspace which was opened just now that has asked last for attention.
fn asking(w: *Wm, number: u8) ?*Window {
    var last: ?*Window = null;
    for (w.windows.items) |window| {
        if (window.attention_serial == 0 or window.workspace.number != number or !window.visible()) continue;
        if (last == null or window.attention_serial > last.?.attention_serial) last = window;
    }
    return last;
}

/// The next workspace number which is not visible on another output.
fn neighbor(w: *Wm, step: i32) *Workspace {
    const active = w.activeWorkspace();
    const current: i32 = active.number - 1;
    var i: i32 = 1;
    while (i < cfg.workspace_count) : (i += 1) {
        const ws = w.sibling(active, @intCast(@mod(current + i * step, cfg.workspace_count) + 1));
        if (ws.output == null) return ws;
    }
    return active;
}

fn relocate(window: *Window, ws: *Workspace) void {
    const old = window.workspace;
    if (ws.area.w == 0) ws.area = old.area;
    if (ws.part_of != old.part_of) window.home = null;
    window.workspace = ws;
    window.float.x += ws.area.x - old.area.x;
    window.float.y += ws.area.y - old.area.y;
    if (window.positioned) window.fitFloat();
}

pub fn moveToWorkspace(w: *Wm, window: *Window, ws: *Workspace) void {
    if (window.workspace == ws) return;
    relocate(window, ws);
    w.raise(window);
    for (w.windows.items) |child| if (child.parent == window) w.moveToWorkspace(child, ws);
}

/// Bring the windows which are pinned everywhere to the workspace that was opened. They count as raised
/// before all others, so that a fullscreen window there still covers them.
pub fn carryPinned(w: *Wm) void {
    const active = w.active_output orelse return;
    var carried = false;
    var i = w.stack.items.len;
    for (0..w.stack.items.len) |_| {
        i -= 1;
        const window = w.stack.items[i];
        const old = window.workspace;
        if (old.output != null or window.pinned() != .everywhere) continue;
        relocate(window, (old.part_of orelse active).workspace orelse continue);
        carried = true;
        _ = w.stack.orderedRemove(i);
        w.stack.insertAssumeCapacity(0, window);
        i += 1;
    }
    if (carried and w.focused == null) w.refocus();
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
    w.switcher.forget(.{ .window = window });
    w.overview.forgetWindow(window);
    if (window.effect) |effect| effect.windowClosed();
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

/// The window which was raised last, not counting pinned windows above it.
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

/// Follow a click on the empty part of an output.
pub fn focusDesktop(w: *Wm, output: *Output) void {
    w.active_output = output;
    w.focus_dirty = true;
    if (w.focused) |window| if (window.workspace.output == output) return;
    w.refocus();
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

/// Activate a window that asks for it if it is on an open workspace. Otherwise only remember it, so that
/// applications cannot switch workspaces.
pub fn handleAttention(_: *drift.AttentionV1, event: drift.AttentionV1.Event, w: *Wm) void {
    const identifier = std.mem.span(event.requested.identifier);
    for (w.windows.items) |window| {
        if (!std.mem.eql(u8, window.identifier orelse continue, identifier)) continue;
        if (window.visible()) {
            if (window != w.focused) w.focusAndRaise(window);
        } else {
            w.attention_counter += 1;
            window.attention_serial = w.attention_counter;
        }
        w.markDirty();
    }
}

/// Bring a window to the user, wherever it is.
pub fn activate(w: *Wm, window: *Window) void {
    window.setMinimized(false);
    if (window.workspace.output == null) {
        if (w.active_output) |output| w.showWorkspace(window.workspace, output);
    }
    if (!window.visible()) return;
    if (window.positioned and !w.onScreen(window)) window.fitFloat();
    w.focusAndRaise(window);
}

/// Whether a part of the window is visible while it is floating.
fn onScreen(w: *const Wm, window: *const Window) bool {
    const rect = window.frame().outer(window.float);
    for (w.outputs.items) |output| if (output.usable.overlaps(rect)) return true;
    return false;
}

fn restoreLast(w: *Wm) void {
    var last: ?*Window = null;
    for (w.windows.items) |window| {
        if (!window.minimized or window.workspace.number != w.activeWorkspace().number) continue;
        if (last == null or window.minimize_serial > last.?.minimize_serial) last = window;
    }
    if (last) |window| w.activate(window);
}

fn showDesktop(w: *Wm) void {
    const ws = w.activeWorkspace();
    var hidden = false;
    for (w.windows.items) |window| {
        if (window.workspace.number != ws.number or !window.visible()) continue;
        window.setMinimized(true);
        window.hidden_by_show_desktop = true;
        hidden = true;
    }
    if (!hidden) for (w.windows.items) |window| {
        if (window.workspace.number == ws.number and window.hidden_by_show_desktop) window.setMinimized(false);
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
    if (w.overview.open and w.overview.run(action)) return;
    // The windows must be back before anything happens to them.
    if (w.overview.leaving and action != .overview) w.overview.finish();
    switch (action) {
        .spawn => |command| w.spawn(command),
        .restore => w.restoreLast(),
        .focus => |dir| w.focusTowards(dir),
        .focus_output => |dir| if (w.outputTowards(dir)) |output| {
            w.active_output = output;
            w.refocus();
        },
        .workspace => |n| if (w.active_output) |output| w.showWorkspace(w.sibling(w.activeWorkspace(), n), output),
        .workspace_next => if (w.active_output) |output| w.showWorkspace(w.neighbor(1), output),
        .workspace_prev => if (w.active_output) |output| w.showWorkspace(w.neighbor(-1), output),
        .workspace_to_output => |dir| if (!w.shared()) if (w.outputTowards(dir)) |output| w.showWorkspace(w.activeWorkspace(), output),
        .show_desktop => w.showDesktop(),
        .switcher => |s| w.switcher.step(s, mods),
        .overview => w.overview.start(),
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
        .toggle_pin => |pin| window.togglePin(pin),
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
        .move_to_workspace => |n| if (window.pinned() != .everywhere) {
            w.moveToWorkspace(window, w.sibling(window.workspace, n));
            if (window.workspace.number != w.activeWorkspace().number) w.refocus();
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
    w.overview.finish();
    Stage.finishAll();
    const workspaces = w.config().workspaces;
    w.loaded.deinit();
    w.loaded = loaded;
    if (w.config().workspaces != workspaces) w.regroup();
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
