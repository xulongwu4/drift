//! The overview: the windows of a workspace next to each other, and above them small versions of all workspaces.
//! Every output shows its own windows. The real windows are hidden, because River cannot draw them smaller, and
//! what the user sees are pictures of them.
const Overview = @This();

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;
const xkb = @import("xkbcommon");

const linux = std.os.linux;

const c = @import("c");
const cfg = @import("config.zig");
const draw = @import("draw.zig");
const geometry = @import("geometry.zig");
const Rect = geometry.Rect;
const Icons = @import("Icons.zig");
const Output = @import("Output.zig");
const Seat = @import("Seat.zig");
const Switcher = @import("Switcher.zig");
const Window = @import("Window.zig");
const Wm = @import("Wm.zig");
const wm = &@import("main.zig").wm;

const log = std.log.scoped(.overview);

/// Between the edge of the output, the workspaces and the windows.
const margin = 24;
/// Between two windows, and between two workspaces.
const gap = 32;
const thumb_gap = 12;
/// Above and below the field for the filter.
const field_gap = 16;
const icon_size = 20;
/// How dark the wallpaper gets.
const dim = 0.5;
/// Largest width and height of the picture at the pointer.
const drag_size = 260;
const drag_threshold = 8;
/// The overview appears when there are pictures of all windows, or after this time. Later this is the time
/// between two pictures of a window.
const interval_ms = 120;

const Tile = struct {
    window: *Window,
    screen: *Screen,
    /// Where the picture is, in the global coordinate space.
    box: Rect,
};

const Thumb = struct {
    ws: *Wm.Workspace,
    box: Rect,
    /// The one which opens an empty workspace.
    new: bool,
};

/// The overview on one output.
pub const Screen = struct {
    output: *Output,
    /// The workspace whose windows are shown. It is not opened before a window is chosen.
    ws: *Wm.Workspace,
    surface: *wl.Surface,
    shell: *river.ShellSurfaceV1,
    node: *river.NodeV1,
    target: Seat.Target,
    swapchain: draw.Swapchain = .{},
    thumbs: std.ArrayList(Thumb) = .empty,
    wallpaper: enum { unknown, asked, done } = .unknown,
    /// Hash of what is on the screen, without the content of the pictures.
    drawn: u64 = 0,
    pictures_changed: bool = false,
    mapped: bool = false,
    /// Complete except for the workspaces, which may need the wallpaper.
    unfinished: ?*draw.Canvas = null,

    fn create(output: *Output, ws: *Wm.Workspace) !*Screen {
        const screen = try wm.gpa.create(Screen);
        errdefer wm.gpa.destroy(screen);
        const surface = try wm.compositor.createSurface();
        const shell = try wm.obj.getShellSurface(surface);
        screen.* = .{
            .output = output,
            .ws = ws,
            .surface = surface,
            .shell = shell,
            .node = try shell.getNode(),
            .target = .{ .overview = screen },
        };
        Seat.setTarget(surface, &screen.target);
        return screen;
    }

    fn destroy(screen: *Screen) void {
        if (wm.seat.target == &screen.target) wm.seat.target = null;
        screen.node.destroy();
        screen.shell.destroy();
        screen.surface.destroy();
        screen.swapchain.deinit();
        screen.thumbs.deinit(wm.gpa);
        wm.gpa.destroy(screen);
    }

    fn shows(screen: *const Screen, window: *const Window) bool {
        const ws = window.workspace;
        if (ws == screen.ws) return true;
        // These would come along to the workspace.
        return ws.part_of == screen.output and window.pinned() == .everywhere;
    }
};

/// The picture at the pointer while a window is dragged.
const Drag = struct {
    window: *Window,
    x: i32,
    y: i32,
    /// The workspace below the pointer.
    onto: ?*Wm.Workspace = null,
    surface: ?struct {
        wl_surface: *wl.Surface,
        shell: *river.ShellSurfaceV1,
        node: *river.NodeV1,
        canvas: draw.Canvas,
    } = null,
};

open: bool = false,
/// The pictures are there, or it is time to go on without them.
ready: bool = false,
/// The overview is on the screen and the real windows are not.
shown: bool = false,
/// The windows have just come back below a pointer that did not enter them.
closed: bool = false,
timer: i32 = -1,
screens: std.ArrayList(*Screen) = .empty,
/// Where the pointer or the selected window is. What the user types appears there.
current: ?*Screen = null,
tiles: std.ArrayList(Tile) = .empty,
selected: ?*Window = null,
/// Where the selected window was when it was closed.
selected_box: ?Rect = null,
filter: std.ArrayList(u8) = .empty,
pressed: ?struct { window: *Window, x: i32, y: i32 } = null,
drag: ?Drag = null,

keyboard: ?*wl.Keyboard = null,
xkb_context: ?*xkb.Context = null,
xkb_state: ?*xkb.State = null,

pub fn init(o: *Overview) !void {
    const timer = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
    if (linux.errno(timer) != .SUCCESS) return error.TimerFailed;
    o.timer = @intCast(timer);
}

fn setTimer(o: *Overview, ms: i32) void {
    const time = Seat.timespec(ms);
    _ = linux.timerfd_settime(o.timer, .{}, &.{ .it_value = time, .it_interval = time }, null);
}

pub fn handleTimer(o: *Overview) void {
    var expirations: [8]u8 = undefined;
    _ = std.posix.read(o.timer, &expirations) catch return;
    if (!o.open) return;
    if (!o.ready) {
        o.ready = true;
        wm.markDirty();
    }
    // The overview is late already, so it appears without the wallpaper.
    for (o.screens.items) |screen| if (screen.wallpaper == .asked) {
        wm.previews.forget(.{ .output = screen.output });
        screen.wallpaper = .done;
        wm.markDirty();
    };
    wm.previews.refresh();
}

pub fn start(o: *Overview) void {
    // The surfaces of the last time are still there until the next render sequence.
    if (o.open or o.screens.items.len > 0 or wm.locked or wm.active_output == null) return;
    wm.switcher.finish(false);
    o.open = true;
    o.selected = wm.focused;
    o.setTimer(interval_ms);
    wm.focus_dirty = true;
    wm.markDirty();
}

/// The surfaces disappear in the next render sequence, together with the return of the windows.
pub fn finish(o: *Overview) void {
    if (!o.open) return;
    o.open = false;
    o.ready = false;
    o.shown = false;
    o.selected = null;
    o.selected_box = null;
    o.pressed = null;
    o.filter.clearRetainingCapacity();
    o.setTimer(0);
    wm.previews.stop();
    wm.focus_dirty = true;
    wm.markDirty();
}

fn dropSurfaces(o: *Overview) void {
    if (o.screens.items.len == 0) return;
    o.tiles.clearRetainingCapacity();
    o.current = null;
    for (o.screens.items) |screen| screen.destroy();
    o.screens.clearRetainingCapacity();
    o.dropDrag();
    o.closed = true;
}

fn dropDrag(o: *Overview) void {
    const drag = &(o.drag orelse return);
    if (drag.surface) |*s| {
        s.node.destroy();
        s.shell.destroy();
        s.wl_surface.destroy();
        s.canvas.destroy();
    }
    o.drag = null;
}

pub fn shellSurface(o: *const Overview) ?*river.ShellSurfaceV1 {
    if (!o.open or o.screens.items.len == 0) return null;
    // Always the same one, it does not matter where the keys arrive.
    return o.screens.items[0].shell;
}

pub fn forgetWindow(o: *Overview, window: *Window) void {
    if (!o.open) return;
    wm.previews.forget(.{ .window = window });
    if (o.selected == window) {
        o.selected = null;
        o.selected_box = if (o.tileOf(window)) |tile| tile.box else null;
    }
    if (o.pressed) |pressed| if (pressed.window == window) {
        o.pressed = null;
    };
    if (o.drag) |drag| if (drag.window == window) o.dropDrag();
    // The tiles are arranged again in the next manage sequence.
    for (o.tiles.items, 0..) |tile, i| if (tile.window == window) {
        _ = o.tiles.orderedRemove(i);
        break;
    };
}

/// An output is gone.
pub fn forgetOutput(o: *Overview) void {
    o.finish();
    o.dropSurfaces();
}

fn screenOf(o: *const Overview, output: ?*const Output) ?*Screen {
    for (o.screens.items) |screen| if (screen.output == output) return screen;
    return null;
}

fn tileOf(o: *const Overview, window: *const Window) ?*Tile {
    for (o.tiles.items) |*tile| if (tile.window == window) return tile;
    return null;
}

// What the user does

/// Whether a key binding works while the overview is open.
pub fn accepts(action: cfg.Action) bool {
    return switch (action) {
        .overview, .close, .focus, .workspace, .workspace_next, .workspace_prev, .move_to_workspace => true,
        else => false,
    };
}

/// These actions are for the selected window and the shown workspace. Returns false for all others.
pub fn run(o: *Overview, action: cfg.Action) bool {
    if (!accepts(action)) return false;
    if (action == .overview) {
        o.finish();
        return true;
    }
    const screen = o.current orelse return false;
    const number: i32 = screen.ws.number;
    switch (action) {
        .close => o.closeWindow(o.selected),
        .focus => |dir| o.moveSelection(dir),
        .workspace => |n| o.view(screen, n),
        .workspace_next => o.view(screen, @intCast(@mod(number, cfg.workspace_count) + 1)),
        .workspace_prev => o.view(screen, @intCast(@mod(number - 2, cfg.workspace_count) + 1)),
        .move_to_workspace => |n| if (o.selected) |window| wm.moveToWorkspace(window, wm.sibling(window.workspace, n)),
        else => unreachable,
    }
    return true;
}

/// Show the windows of a workspace, on all outputs if they share it.
fn view(o: *Overview, screen: *Screen, number: u8) void {
    const ws = wm.sibling(screen.ws, number);
    if (ws == screen.ws) return;
    for (o.screens.items) |other| {
        if (ws.part_of != null) {
            other.ws = wm.sibling(other.ws, number);
        } else if (other.ws == ws) other.ws = screen.ws;
    }
    screen.ws = ws;
    o.selected = null;
    o.selected_box = null;
    wm.markDirty();
}

fn closeWindow(_: *Overview, optional: ?*Window) void {
    const window = optional orelse return;
    window.want_close = true;
    wm.markDirty();
}

fn moveSelection(o: *Overview, dir: geometry.Direction) void {
    const from = if (o.selected) |window| o.tileOf(window) orelse return else return;
    var boxes: [128]Rect = undefined;
    const n = @min(o.tiles.items.len, boxes.len);
    for (o.tiles.items[0..n], boxes[0..n]) |tile, *box| box.* = tile.box;
    const tile = o.tiles.items[geometry.nearest(from.box, boxes[0..n], dir) orelse return];
    o.selected = tile.window;
    o.current = tile.screen;
    wm.markDirty();
}

/// Go to a window.
fn choose(o: *Overview, window: *Window) void {
    o.enter((o.tileOf(window) orelse return).screen);
    wm.carryPinned();
    wm.activate(window);
}

/// Go to the workspace which an output shows.
fn enter(o: *Overview, screen: *Screen) void {
    o.finish();
    wm.active_output = screen.output;
    if (screen.ws.output != screen.output) wm.showWorkspace(screen.ws, screen.output);
}

fn tileAt(o: *const Overview, x: i32, y: i32) ?*Tile {
    for (o.tiles.items) |*tile| if (card(tile.box).contains(x, y)) return tile;
    return null;
}

fn thumbAt(o: *const Overview, x: i32, y: i32) ?struct { *Screen, *Wm.Workspace } {
    for (o.screens.items) |screen| for (screen.thumbs.items) |thumb| {
        if (thumb.box.contains(x, y)) return .{ screen, thumb.ws };
    };
    return null;
}

/// The coordinates are those in the surface of the screen.
pub fn motion(o: *Overview, screen: *Screen, local_x: i32, local_y: i32, moved: bool) void {
    if (!o.shown) return;
    const x = local_x + screen.output.usable.x;
    const y = local_y + screen.output.usable.y;
    if (o.pressed) |pressed| if (o.drag == null) {
        if (@max(@abs(x - pressed.x), @abs(y - pressed.y)) < drag_threshold) return;
        o.drag = .{ .window = pressed.window, .x = x, .y = y };
    };
    if (o.drag) |*drag| {
        drag.x = x;
        drag.y = y;
        drag.onto = o.workspaceAt(x, y);
        return wm.markDirty();
    }
    // The overview may open below the pointer, that is not a choice.
    if (!moved) return;
    if (screen != o.current) {
        o.current = screen;
        o.selected = null;
        o.selected_box = null;
        wm.markDirty();
    }
    const tile = o.tileAt(x, y) orelse return;
    if (o.selected == tile.window) return;
    o.selected = tile.window;
    wm.markDirty();
}

/// Where a window goes when it is dropped here.
fn workspaceAt(o: *const Overview, x: i32, y: i32) ?*Wm.Workspace {
    if (o.thumbAt(x, y)) |thumb| return thumb[1];
    return if (o.screenOf(wm.outputAt(x, y))) |screen| screen.ws else null;
}

pub fn press(o: *Overview, screen: *Screen, local_x: i32, local_y: i32) void {
    if (!o.shown) return;
    const x = local_x + screen.output.usable.x;
    const y = local_y + screen.output.usable.y;
    if (o.tileAt(x, y)) |tile| {
        o.selected = tile.window;
        o.pressed = .{ .window = tile.window, .x = x, .y = y };
        return wm.markDirty();
    }
    if (o.thumbAt(x, y)) |thumb| if (thumb[1] != screen.ws) return o.view(screen, thumb[1].number);
    o.enter(screen);
}

pub fn pressMiddle(o: *Overview, screen: *Screen, local_x: i32, local_y: i32) void {
    if (!o.shown) return;
    const tile = o.tileAt(local_x + screen.output.usable.x, local_y + screen.output.usable.y) orelse return;
    o.closeWindow(tile.window);
}

pub fn release(o: *Overview) void {
    const pressed = o.pressed orelse return;
    o.pressed = null;
    const drag = o.drag orelse return o.choose(pressed.window);
    if (drag.onto) |ws| wm.moveToWorkspace(drag.window, ws);
    o.dropDrag();
    wm.markDirty();
}

// Keyboard

pub fn setKeyboard(o: *Overview, wl_seat: ?*wl.Seat) void {
    if ((wl_seat != null) == (o.keyboard != null)) return;
    if (o.keyboard) |keyboard| {
        keyboard.release();
        o.keyboard = null;
    } else {
        const keyboard = wl_seat.?.getKeyboard() catch Wm.oom();
        keyboard.setListener(*Overview, handleKeyboard, o);
        o.keyboard = keyboard;
    }
}

fn handleKeyboard(_: *wl.Keyboard, event: wl.Keyboard.Event, o: *Overview) void {
    switch (event) {
        .keymap => |args| {
            defer _ = linux.close(args.fd);
            o.useKeymap(args.format, args.fd, args.size) catch |err| log.err("keymap: {t}", .{err});
        },
        .modifiers => |args| if (o.xkb_state) |state| {
            _ = state.updateMask(args.mods_depressed, args.mods_latched, args.mods_locked, 0, 0, args.group);
        },
        .key => |args| if (args.state == .pressed) o.handleKey(args.key + 8),
        else => {},
    }
}

fn useKeymap(o: *Overview, format: wl.Keyboard.KeymapFormat, fd: i32, size: u32) !void {
    if (format != .xkb_v1 or size == 0) return error.UnknownFormat;
    const file = try std.posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    defer std.posix.munmap(file);
    if (o.xkb_context == null) o.xkb_context = xkb.Context.new(.no_flags) orelse return error.OutOfMemory;
    // It ends with a zero.
    const keymap = xkb.Keymap.newFromBuffer(o.xkb_context.?, file.ptr, file.len - 1, .text_v1, .no_flags) orelse
        return error.InvalidKeymap;
    defer keymap.unref();
    const state = xkb.State.new(keymap) orelse return error.OutOfMemory;
    if (o.xkb_state) |old| old.unref();
    o.xkb_state = state;
}

fn handleKey(o: *Overview, key: u32) void {
    const state = o.xkb_state orelse return;
    if (!o.open) return;
    switch (state.keyGetOneSym(key)) {
        .Escape => if (o.filter.items.len == 0) return o.finish() else o.filter.clearRetainingCapacity(),
        .Return, .KP_Enter => if (o.selected) |window| o.choose(window),
        .Left => o.moveSelection(.left),
        .Right => o.moveSelection(.right),
        .Up => o.moveSelection(.up),
        .Down => o.moveSelection(.down),
        .Delete => o.closeWindow(o.selected),
        .BackSpace => {
            var n = o.filter.items.len;
            while (n > 0) {
                n -= 1;
                if (o.filter.items[n] & 0xc0 != 0x80) break; // the first byte of a character
            }
            o.filter.shrinkRetainingCapacity(n);
        },
        else => o.typeText(state, key),
    }
    wm.markDirty();
}

fn typeText(o: *Overview, state: *xkb.State, key: u32) void {
    for ([_][*:0]const u8{ xkb.names.mod.ctrl, xkb.names.mod.alt, xkb.names.mod.logo }) |mod| {
        if (state.modNameIsActive(mod, @fromBackingInt(xkb.State.Component.mods_effective)) == 1) return;
    }
    var buf: [32]u8 = undefined;
    const len = state.keyGetUtf8(key, &buf);
    if (len == 0 or len >= buf.len or o.filter.items.len + len > 64) return;
    if (o.filter.items.len == 0 and buf[0] == ' ') return;
    for (buf[0..len]) |byte| if (std.ascii.isControl(byte)) return;
    o.filter.appendSlice(wm.gpa, buf[0..len]) catch Wm.oom();
}

fn matches(o: *const Overview, window: *const Window) bool {
    const text = o.filter.items;
    if (text.len == 0) return true;
    const name = if (wm.icons.get(window.app_id orelse "")) |app| app.name else |_| "";
    for ([_][]const u8{ window.title orelse "", name, window.app_id orelse "" }) |place| {
        if (std.ascii.findIgnoreCase(place, text) != null) return true;
    }
    return false;
}

// Arranging

/// Must be called during a manage sequence.
pub fn manage(o: *Overview) void {
    if (!o.open) return;
    o.update() catch |err| {
        log.err("{t}", .{err});
        o.finish();
    };
}

fn update(o: *Overview) !void {
    for (wm.outputs.items) |output| {
        const ws = output.workspace orelse continue;
        if (o.screenOf(output) != null) continue;
        const screen = try Screen.create(output, if (o.current) |current| wm.sibling(ws, current.ws.number) else ws);
        try o.screens.append(wm.gpa, screen);
    }
    if (o.current == null) o.current = o.screenOf(wm.active_output);
    if (o.current == null) return o.finish();
    // River gives no picture of a window which had no size when it was asked.
    for (wm.windows.items) |window| if (window.w > 0) wm.previews.include(.{ .window = window });

    o.tiles.clearRetainingCapacity();
    for (o.screens.items) |screen| try o.arrange(screen);
    if (o.selected) |window| if (o.tileOf(window) == null) {
        o.selected = null;
    };
    if (o.selected == null) o.selected = o.defaultSelection();
    if (o.ready) o.shown = true;
}

/// The window next to the one that was closed, or the one which was used last, if possible on the current screen.
fn defaultSelection(o: *Overview) ?*Window {
    if (o.selected_box) |box| {
        o.selected_box = null;
        var best: ?*Window = null;
        var best_distance: u32 = std.math.maxInt(u32);
        for (o.tiles.items) |tile| {
            const distance = @abs(tile.box.centerX() - box.centerX()) + @abs(tile.box.centerY() - box.centerY());
            if (distance >= best_distance) continue;
            best_distance = distance;
            best = tile.window;
        }
        return best;
    }
    var other: ?*Window = null;
    for (wm.recent.items) |window| {
        const tile = o.tileOf(window) orelse continue;
        if (tile.screen == o.current) return window;
        if (other == null) other = window;
    }
    return other;
}

fn lineHeight() i32 {
    return draw.lineHeight(wm.config().switcher.font);
}

/// Height of the field for the filter.
fn fieldHeight() i32 {
    return lineHeight() + 14;
}

/// Height of the title below a window.
fn titleHeight() i32 {
    return @max(icon_size, lineHeight()) + 8;
}

/// A picture together with its title.
fn card(box: Rect) Rect {
    return .{ .x = box.x, .y = box.y, .w = box.w, .h = box.h + 8 + titleHeight() };
}

/// Place the workspaces and the windows of a screen.
fn arrange(o: *Overview, screen: *Screen) !void {
    const area = screen.output.usable;
    const strip = try arrangeThumbs(screen);
    const top = strip.bottom() + field_gap + fieldHeight() + field_gap;
    const room: Rect = .{
        .x = area.x + 2 * margin,
        .y = top,
        .w = @max(1, area.w - 4 * margin),
        .h = @max(1, area.bottom() - margin - top),
    };

    const first = o.tiles.items.len;
    var boxes: std.ArrayList(Rect) = .empty;
    defer boxes.deinit(wm.gpa);
    for (wm.windows.items) |window| {
        if (window.new or window.w == 0 or !screen.shows(window) or !o.matches(window)) continue;
        var box = window.place(area);
        box.w = window.w;
        box.h = window.h;
        try boxes.append(wm.gpa, box);
        try o.tiles.append(wm.gpa, .{ .window = window, .screen = screen, .box = undefined });
    }
    try geometry.spread(wm.gpa, boxes.items, room, gap, 8 + titleHeight());
    for (o.tiles.items[first..], boxes.items) |*tile, box| {
        tile.box = box;
        wm.previews.setSize(.{ .window = tile.window }, box.w, box.h);
    }
}

fn arrangeThumbs(screen: *Screen) !Rect {
    const area = screen.output.usable;
    var used: [cfg.workspace_count]bool = @splat(false);
    for (wm.windows.items) |window| used[window.workspace.number - 1] = true;
    for ([_]?*const Wm.Workspace{ screen.ws, screen.output.workspace }) |ws| if (ws) |shown| {
        used[shown.number - 1] = true;
    };

    screen.thumbs.clearRetainingCapacity();
    for (used, 1..) |in_use, number| if (in_use) {
        try screen.thumbs.append(wm.gpa, .{ .ws = wm.sibling(screen.ws, @intCast(number)), .box = .{}, .new = false });
    };
    if (std.mem.indexOfScalar(bool, &used, false)) |i| {
        try screen.thumbs.append(wm.gpa, .{ .ws = wm.sibling(screen.ws, @intCast(i + 1)), .box = .{}, .new = true });
    }

    const n: i32 = @intCast(screen.thumbs.items.len);
    const height = std.math.clamp(@divTrunc(area.h, 9), 60, 160);
    const widest = @divTrunc(area.w - 2 * margin - (n - 1) * thumb_gap, n);
    const w = @min(widest, @divTrunc(area.w * height, area.h));
    const h = @divTrunc(area.h * w, area.w);
    const strip: Rect = .{
        .x = area.x + @divTrunc(area.w - n * w - (n - 1) * thumb_gap, 2),
        .y = area.y + margin,
        .w = n * w + (n - 1) * thumb_gap,
        .h = h,
    };
    for (screen.thumbs.items, 0..) |*thumb, i| {
        thumb.box = .{ .x = strip.x + @as(i32, @intCast(i)) * (w + thumb_gap), .y = strip.y, .w = w, .h = h };
    }
    return strip;
}

/// Where a window is in the small version of its workspace.
fn inThumb(window: *const Window, thumb: Rect) Rect {
    const area = if (window.workspace.output) |output| output.usable else window.workspace.area;
    if (area.w == 0 or area.h == 0) return thumb;
    const box = window.place(area);
    return .{
        .x = thumb.x + @divTrunc((box.x - area.x) * thumb.w, area.w),
        .y = thumb.y + @divTrunc((box.y - area.y) * thumb.h, area.h),
        .w = @max(2, @divTrunc(window.w * thumb.w, area.w)),
        .h = @max(2, @divTrunc(window.h * thumb.h, area.h)),
    };
}

/// There is a new picture of a window.
pub fn pictureChanged(o: *Overview, window: *const Window) void {
    if (!o.open) return;
    for (o.screens.items) |screen| {
        if (window.workspace.part_of == null or window.workspace.part_of == screen.output) screen.pictures_changed = true;
    }
    if (!o.ready) {
        for (o.tiles.items) |tile| if (!wm.previews.isTaken(.{ .window = tile.window })) return;
        o.ready = true;
    }
    wm.markDirty();
}

// Drawing

/// Must be called during a render sequence.
pub fn render(o: *Overview) !void {
    if (!o.open) return o.dropSurfaces();
    if (!o.shown) return;
    for (o.screens.items) |screen| {
        const ready = hasWallpaper(screen);
        const hash = try o.fingerprint(screen);
        if (screen.drawn != hash or (screen.pictures_changed and screen.unfinished == null)) {
            // This takes longer than the rest. River hides the windows afterwards, so only the rest is left when
            // the picture of the wallpaper arrives.
            screen.unfinished = try o.drawScreen(screen);
            screen.drawn = hash;
            screen.pictures_changed = false;
        }
        const canvas = screen.unfinished orelse continue;
        if (!ready) {
            o.setTimer(interval_ms);
            continue;
        }
        try o.finishScreen(screen, canvas);
        screen.unfinished = null;
        if (screen.pictures_changed) wm.markDirty();
    }
    if (o.drag) |*drag| try drawDrag(drag);
}

/// The first time, the wallpaper is visible for a moment before the overview covers it, because only then can
/// there be a picture of it. Without windows this costs nothing, so then there is always a new one.
fn hasWallpaper(screen: *Screen) bool {
    const output = screen.output;
    const item: Switcher.Item = .{ .output = output };
    if (screen.wallpaper == .unknown) {
        const bare = for (wm.windows.items) |window| {
            if (window.visible() and window.workspace.output == output) break false;
        } else true;
        if (output.wallpaper == null or bare) {
            // The windows are hidden before River gets to this.
            wm.previews.include(item);
            screen.wallpaper = .asked;
        } else screen.wallpaper = .done;
    }
    if (screen.wallpaper == .asked and wm.previews.isTaken(item)) {
        wm.previews.forget(item);
        screen.wallpaper = .done;
    }
    return screen.wallpaper == .done;
}

/// Everything which is drawn on a screen, except for the pictures.
fn fingerprint(o: *const Overview, screen: *const Screen) !u64 {
    var hash: std.hash.Wyhash = .init(wm.generation);
    std.hash.autoHash(&hash, screen.output.usable);
    std.hash.autoHash(&hash, screen.ws.number);
    if (o.drag) |drag| {
        std.hash.autoHash(&hash, @intFromPtr(drag.window));
        if (drag.onto) |ws| std.hash.autoHash(&hash, @intFromPtr(ws));
    }
    std.hash.autoHash(&hash, screen == o.current);
    if (screen == o.current) hash.update(o.filter.items);
    for (o.tiles.items) |tile| {
        if (tile.screen != screen) continue;
        std.hash.autoHash(&hash, .{ tile.box, tile.window == o.selected, tile.window.minimized });
        hash.update(tile.window.title orelse "");
    }
    for (screen.thumbs.items) |thumb| {
        std.hash.autoHash(&hash, .{ thumb.box, thumb.ws.number, thumb.new });
        for (wm.stack.items) |window| if (inWorkspace(window, thumb.ws)) {
            std.hash.autoHash(&hash, inThumb(window, thumb.box));
        };
    }
    return hash.final();
}

fn inWorkspace(window: *const Window, ws: *const Wm.Workspace) bool {
    return window.workspace == ws and !window.minimized and window.w > 0;
}

fn drawScreen(o: *Overview, screen: *Screen) !*draw.Canvas {
    const config = &wm.config().switcher;
    const area = screen.output.usable;
    const canvas = try screen.swapchain.next(wm.shm, area.w, area.h);
    const cr = canvas.cr;
    c.cairo_save(cr);
    // From here on, everything is in the global coordinate space.
    c.cairo_translate(cr, @floatFromInt(-area.x), @floatFromInt(-area.y));
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_SOURCE);
    draw.setColorAlpha(cr, 0, dim);
    c.cairo_paint(cr);
    c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);

    var empty = true;
    for (o.tiles.items) |tile| if (tile.screen == screen) {
        empty = false;
        try o.drawTile(canvas, tile);
    };

    if (screen == o.current) o.drawField(canvas, area, screen.thumbs.items[0].box.bottom() + field_gap);
    if (empty) {
        const text = if (o.filter.items.len > 0) "No window matches" else "No windows";
        drawLabel(canvas, text, null, config.dim, area.centerX(), area.centerY(), titleHeight(), area.w - 2 * margin, false);
    }
    c.cairo_restore(cr);
    return canvas;
}

/// Draw the workspaces and show everything.
fn finishScreen(o: *const Overview, screen: *Screen, canvas: *draw.Canvas) !void {
    const area = screen.output.usable;
    c.cairo_save(canvas.cr);
    c.cairo_translate(canvas.cr, @floatFromInt(-area.x), @floatFromInt(-area.y));
    for (screen.thumbs.items) |thumb| try o.drawThumb(canvas, screen, thumb);
    c.cairo_restore(canvas.cr);

    screen.node.setPosition(area.x, area.y);
    if (!screen.mapped) screen.node.placeTop();
    screen.mapped = true;
    screen.shell.syncNextCommit();
    canvas.commit(screen.surface);
}

/// What the user has typed, or a hint.
fn drawField(o: *const Overview, canvas: *draw.Canvas, area: Rect, y: i32) void {
    const config = &wm.config().switcher;
    const cr = canvas.cr;
    const filter = o.filter.items;
    const h = fieldHeight();
    const padding = 16;
    const text_x = padding + 24;
    const max_w = area.w - 2 * margin;
    const text_w = canvas.textWidth(filter, config.font, 1, max_w - text_x - padding);
    const w = std.math.clamp(text_x + text_w + padding, @min(320, max_w), max_w);
    const box: Rect = .{ .x = area.centerX() - @divTrunc(w, 2), .y = y, .w = w, .h = h };
    const radius = @as(f64, @floatFromInt(h)) / 2;
    canvas.roundRect(config.bg, box, radius);
    if (filter.len > 0) canvas.outline(config.accent, 0.8, box, radius, 1) else canvas.outline(config.fg, 0.2, box, radius, 1);

    // A magnifying glass.
    c.cairo_save(cr);
    c.cairo_translate(cr, @floatFromInt(box.x + padding), @floatFromInt(box.centerY() - 7));
    draw.setColor(cr, if (filter.len > 0) config.fg else config.dim);
    c.cairo_set_line_width(cr, 1.75);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    c.cairo_new_path(cr);
    c.cairo_arc(cr, 6, 6, 4.75, 0, 2 * std.math.pi);
    c.cairo_move_to(cr, 9.5, 9.5);
    c.cairo_line_to(cr, 13, 13);
    c.cairo_stroke(cr);
    c.cairo_restore(cr);

    const x = box.x + text_x;
    if (filter.len == 0) {
        canvas.text("Type to filter", config.font, 1, config.dim, x + 5, y, box.right() - padding - x - 5, h);
    } else canvas.text(filter, config.font, 1, config.fg, x, y, text_w + 1, h);
    const line = lineHeight();
    canvas.rect(config.accent, x + text_w + 1, y + @divTrunc(h - line, 2), 1, line);
}

/// Text with an optional icon in the middle of a dark box.
fn drawLabel(canvas: *draw.Canvas, text: []const u8, icon: ?*c.cairo_surface_t, color: u32, center: i32, y: i32, h: i32, max_w: i32, selected: bool) void {
    const config = &wm.config().switcher;
    const icon_w: i32 = if (icon != null) icon_size + 6 else 0;
    const padding = 10;
    const text_w = canvas.textWidth(text, config.font, 1, @max(1, max_w - icon_w - 2 * padding));
    const w = icon_w + text_w + 2 * padding;
    const box: Rect = .{ .x = center - @divTrunc(w, 2), .y = y, .w = w, .h = h };
    canvas.roundRect(if (selected) config.selected_bg else config.bg, box, 6);
    if (icon) |image| canvas.image(image, .{
        .x = box.x + padding,
        .y = y + @divTrunc(h - icon_size, 2),
        .w = icon_size,
        .h = icon_size,
    }, 0, 1);
    // One more pixel, so that rounding does not shorten the text.
    canvas.text(text, config.font, 1, color, box.x + padding + icon_w, y, text_w + 1, h);
}

fn drawPicture(canvas: *draw.Canvas, window: *const Window, box: Rect, radius: f64, opacity: f64) void {
    if (window.picture) |picture| {
        canvas.image(picture, box, radius, opacity);
    } else canvas.roundRect(wm.config().switcher.selected_bg, box, radius);
}

fn drawTile(o: *const Overview, canvas: *draw.Canvas, tile: Tile) !void {
    const config = &wm.config().switcher;
    const window = tile.window;
    const app = try wm.icons.get(window.app_id orelse "");
    const dragged = if (o.drag) |drag| drag.window == window else false;
    const selected = window == o.selected;
    drawPicture(canvas, window, tile.box, 8, if (dragged) 0.25 else if (window.minimized) 0.5 else 1);
    if (window.picture == null) if (app.icon) |icon| {
        const size: Rect = .{ .w = Icons.size, .h = Icons.size };
        canvas.image(icon, size.centeredIn(tile.box), 0, 1);
    };
    canvas.outline(config.fg, 0.15, tile.box, 8, 1);
    if (selected) {
        const around: Rect = .{ .x = tile.box.x - 5, .y = tile.box.y - 5, .w = tile.box.w + 10, .h = tile.box.h + 10 };
        canvas.outline(config.accent, 1, around, 12, 3);
    }
    var title: []const u8 = window.title orelse "";
    if (title.len == 0) title = app.name;
    // A little wider than a narrow window, but not into the next one.
    const width = tile.box.w + gap - 8;
    drawLabel(canvas, title, app.icon, if (window.minimized) config.dim else config.fg, tile.box.centerX(), tile.box.bottom() + 8, titleHeight(), width, selected);
}

fn drawThumb(o: *const Overview, canvas: *draw.Canvas, screen: *const Screen, thumb: Thumb) !void {
    const config = &wm.config().switcher;
    const cr = canvas.cr;
    const box = thumb.box;
    canvas.roundRect(config.bg, box, 8);
    c.cairo_save(cr);
    draw.roundPath(cr, box, 8, 0);
    c.cairo_clip(cr);
    if (screen.output.wallpaper) |wallpaper| {
        const all = screen.output.rect;
        const part = screen.output.usable;
        canvas.image(wallpaper, .{
            .x = box.x + @divTrunc((all.x - part.x) * box.w, part.w),
            .y = box.y + @divTrunc((all.y - part.y) * box.h, part.h),
            .w = @divTrunc(all.w * box.w, part.w),
            .h = @divTrunc(all.h * box.h, part.h),
        }, 0, if (thumb.new) 0.4 else 1);
    }
    for ([_]bool{ false, true }) |pinned| for (wm.stack.items) |window| {
        if (!inWorkspace(window, thumb.ws) or (window.pinned() != .none) != pinned) continue;
        const place = inThumb(window, box);
        drawPicture(canvas, window, place, 2, 1);
        canvas.outline(config.fg, 0.25, place, 2, 1);
    };
    c.cairo_restore(cr);

    if (if (o.drag) |drag| drag.onto == thumb.ws else false) {
        draw.roundPath(cr, box, 8, 0);
        draw.setColorAlpha(cr, config.accent, 0.35);
        c.cairo_fill(cr);
    }
    if (thumb.ws == screen.ws) {
        canvas.outline(config.accent, 1, .{ .x = box.x - 3, .y = box.y - 3, .w = box.w + 6, .h = box.h + 6 }, 10, 2);
    } else canvas.outline(config.fg, 0.2, box, 8, 1);

    if (thumb.new) {
        const size: i32 = 18;
        canvas.rect(config.fg, box.centerX() - @divTrunc(size, 2), box.centerY() - 1, size, 2);
        canvas.rect(config.fg, box.centerX() - 1, box.centerY() - @divTrunc(size, 2), 2, size);
        return;
    }
    var buffer: [4]u8 = undefined;
    const number = try std.fmt.bufPrint(&buffer, "{d}", .{thumb.ws.number});
    const line = lineHeight();
    const color = if (thumb.ws == screen.ws) config.accent else config.fg;
    drawLabel(canvas, number, null, color, box.centerX(), box.bottom() - line - 4, line, box.w, false);
}

fn drawDrag(drag: *Drag) !void {
    const window = drag.window;
    const box = Switcher.shrinkInto(window.w, window.h, drag_size, drag_size);
    if (box.w == 0) return;
    if (drag.surface == null) {
        const wl_surface = try wm.compositor.createSurface();
        const shell = try wm.obj.getShellSurface(wl_surface);
        drag.surface = .{
            .wl_surface = wl_surface,
            .shell = shell,
            .node = try shell.getNode(),
            .canvas = try .create(wm.shm, box.w, box.h),
        };
        const s = &drag.surface.?;
        drawPicture(&s.canvas, window, box, 8, 0.9);
        s.canvas.outline(wm.config().switcher.accent, 1, box, 8, 2);
        const region = try wm.compositor.createRegion();
        defer region.destroy();
        wl_surface.setInputRegion(region);
        s.node.placeTop();
        s.shell.syncNextCommit();
        s.canvas.commit(wl_surface);
    }
    drag.surface.?.node.setPosition(drag.x - @divTrunc(box.w, 2), drag.y - @divTrunc(box.h, 2));
}
