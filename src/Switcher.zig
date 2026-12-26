//! The window switcher (Alt+Tab).
//!
//! If it is opened by a key with modifiers, releasing them picks the window.
//! Otherwise it stays open until a window is picked with Return or the mouse.
const Switcher = @This();

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;
const xkb = @import("xkbcommon");

const cfg = @import("config.zig");
const draw = @import("draw.zig");
const Rect = @import("geometry.zig").Rect;
const Output = @import("Output.zig");
const Seat = @import("Seat.zig");
const Window = @import("Window.zig");
const Wm = @import("Wm.zig");
const wm = &@import("main.zig").wm;

const padding = 8;

const Command = enum { next, prev, accept, cancel };

const Key = struct {
    obj: ?*river.XkbBindingV1 = null,
    sym: xkb.Keysym,
    shift: bool = false,
    command: Command,
};

const key_list = [_]Key{
    .{ .sym = .Escape, .command = .cancel },
    .{ .sym = .Return, .command = .accept },
    .{ .sym = .Down, .command = .next },
    .{ .sym = .Up, .command = .prev },
    .{ .sym = .Tab, .command = .next },
    .{ .sym = .Tab, .shift = true, .command = .prev },
};

const Surface = struct {
    wl_surface: *wl.Surface,
    shell: *river.ShellSurfaceV1,
    node: *river.NodeV1,
    swapchain: draw.Swapchain = .{},
    mapped: bool = false,
};

open: bool = false,
/// Held modifiers, without shift. Empty if the switcher stays open.
mods: cfg.Modifiers = .{},
watched: cfg.Modifiers = .{},
windows: std.ArrayList(*Window) = .empty,
selected: usize = 0,
keys: [key_list.len]Key = key_list,
surface: ?Surface = null,
target: Seat.Target = .switcher,

pub fn shellSurface(s: *const Switcher) ?*river.ShellSurfaceV1 {
    if (!s.open) return null;
    return if (s.surface) |surface| surface.shell else null;
}

pub fn step(s: *Switcher, action: cfg.Action.SwitcherAction, mods: cfg.Modifiers) void {
    if (s.open) return s.advance(action.step == .next);

    s.windows.clearRetainingCapacity();
    for (wm.recent.items) |window| {
        const include = switch (action.scope) {
            .all => true,
            .workspace => window.workspace == wm.activeWorkspace(),
            .app => if (wm.focused) |focused|
                std.mem.eql(u8, focused.app_id orelse "", window.app_id orelse "")
            else
                true,
        };
        if (include and !window.new) s.windows.append(wm.gpa, window) catch Wm.oom();
    }
    if (s.windows.items.len == 0) return;
    s.open = true;
    s.mods = mods;
    s.mods.shift = false;
    s.selected = 0;
    wm.focus_dirty = true;
    // Start with the previous window, not with the current one.
    if (action.step == .prev or s.windows.items[0] == wm.focused) s.advance(action.step == .next);
}

fn advance(s: *Switcher, forward: bool) void {
    const n = s.windows.items.len;
    s.selected = (s.selected + (if (forward) 1 else n - 1)) % n;
}

pub fn finish(s: *Switcher, accept: bool) void {
    if (!s.open) return;
    s.open = false;
    wm.focus_dirty = true;
    for (&s.keys) |*key| {
        if (key.obj) |obj| obj.destroy();
        key.obj = null;
    }
    if (accept) wm.activate(s.windows.items[s.selected]);
}

pub fn forgetWindow(s: *Switcher, window: *Window) void {
    if (!s.open) return;
    const i = std.mem.indexOfScalar(*Window, s.windows.items, window) orelse return;
    _ = s.windows.orderedRemove(i);
    if (s.windows.items.len == 0) return s.finish(false);
    if (s.selected > i or s.selected == s.windows.items.len) s.selected -= 1;
}

pub fn modifiersChanged(s: *Switcher, held: cfg.Modifiers) void {
    if (!s.open or none(s.mods)) return;
    const all: u32 = @bitCast(s.mods);
    if (@as(u32, @bitCast(held)) & all != all) s.finish(true);
}

fn none(mods: cfg.Modifiers) bool {
    return @as(u32, @bitCast(mods)) == 0;
}

/// Must be called during a manage sequence.
pub fn manage(s: *Switcher) void {
    const watch: cfg.Modifiers = if (s.open) s.mods else .{};
    if (wm.seat.bound and !std.meta.eql(watch, s.watched)) {
        wm.seat.xkb.modifiersWatch(watch);
        s.watched = watch;
    }
    if (s.open) s.setup() catch |err| {
        std.log.err("failed to open the switcher: {t}", .{err});
        s.finish(false);
    };
}

fn setup(s: *Switcher) !void {
    if (s.surface == null) {
        const wl_surface = try wm.compositor.createSurface();
        const shell = try wm.obj.getShellSurface(wl_surface);
        s.surface = .{ .wl_surface = wl_surface, .shell = shell, .node = try shell.getNode() };
        Seat.setTarget(wl_surface, &s.target);
    }
    for (&s.keys) |*key| {
        if (key.obj != null) continue;
        var mods = s.mods;
        mods.shift = key.shift;
        const obj = try wm.xkb_bindings.getXkbBinding(wm.seat.obj, @backingInt(key.sym), mods);
        obj.setListener(*Key, handleKey, key);
        obj.enable();
        key.obj = obj;
    }
}

fn handleKey(_: *river.XkbBindingV1, event: river.XkbBindingV1.Event, key: *Key) void {
    if (event != .pressed) return;
    const s = &wm.switcher;
    if (!s.open) return;
    switch (key.command) {
        .next => s.advance(true),
        .prev => s.advance(false),
        .accept => s.finish(true),
        .cancel => s.finish(false),
    }
}

/// Rows which fit on the output, and the first one shown.
fn visibleRows(s: *const Switcher, output: *const Output) struct { first: usize, count: usize } {
    const fit: usize = @intCast(@max(1, @divTrunc(output.usable.h - 4 * padding, wm.config().switcher.row_height)));
    const count = @min(fit, s.windows.items.len);
    return .{ .first = if (s.selected >= count) s.selected + 1 - count else 0, .count = count };
}

fn rowAt(s: *const Switcher, y: i32) ?usize {
    const output = wm.active_output orelse return null;
    const rows = s.visibleRows(output);
    if (y < padding) return null;
    const row: usize = @intCast(@divTrunc(y - padding, wm.config().switcher.row_height));
    return if (row < rows.count) rows.first + row else null;
}

pub fn hover(s: *Switcher, y: i32) void {
    if (!s.open) return;
    const row = s.rowAt(y) orelse return;
    if (row == s.selected) return;
    s.selected = row;
    wm.markDirty();
}

pub fn click(s: *Switcher, y: i32) void {
    if (!s.open) return;
    s.selected = s.rowAt(y) orelse return;
    s.finish(true);
}

/// Must be called during a render sequence.
pub fn render(s: *Switcher) !void {
    const surface = &(s.surface orelse return);
    const output = wm.active_output orelse return;
    if (!s.open) {
        if (surface.mapped) {
            surface.shell.syncNextCommit();
            surface.wl_surface.attach(null, 0, 0);
            surface.wl_surface.commit();
            surface.mapped = false;
        }
        return;
    }

    const config = &wm.config().switcher;
    const rows = s.visibleRows(output);
    const size: Rect = .{
        .w = @min(config.width, output.usable.w),
        .h = @as(i32, @intCast(rows.count)) * config.row_height + 2 * padding,
    };
    const canvas = try surface.swapchain.next(wm.shm, size.w, size.h);
    canvas.fill(config.selected_bg);
    canvas.rect(config.bg, 2, 2, size.w - 4, size.h - 4);
    for (s.windows.items[rows.first..][0..rows.count], rows.first.., 0..) |window, i, row| {
        const y = padding + @as(i32, @intCast(row)) * config.row_height;
        const selected = i == s.selected;
        if (selected) canvas.rect(config.selected_bg, padding, y, size.w - 2 * padding, config.row_height);
        const fg = if (selected) config.selected_fg else config.fg;
        const dim = if (selected) config.selected_fg else config.dim;

        const app_w = @divTrunc(size.w, 4);
        const info_w = 110;
        const x = 2 * padding;
        const app_id = window.app_id orelse "";
        canvas.text(app_id, config.font, dim, x, y, app_w - padding, config.row_height);
        canvas.text(window.title orelse "", config.font, if (window.minimized) dim else fg, x + app_w, y, size.w - app_w - info_w - 3 * padding, config.row_height);
        var buf: [32]u8 = undefined;
        const info = std.fmt.bufPrint(&buf, "{d}{s}", .{ window.workspace.number, if (window.minimized) " hidden" else "" }) catch unreachable;
        canvas.text(info, config.font, dim, size.w - info_w, y, info_w - x, config.row_height);
    }
    const position = size.centeredIn(output.usable);
    surface.node.setPosition(position.x, position.y);
    surface.node.placeTop();
    surface.shell.syncNextCommit();
    canvas.commit(surface.wl_surface);
    surface.mapped = true;
}
