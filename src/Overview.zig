//! The overview: the windows of a workspace next to each other, and above them small versions of all workspaces.
//! Every output shows its own windows. The real windows are hidden, because River cannot draw them smaller, and
//! what the user sees are pictures of them. They glide between the place of the window and the one in the overview.
const Overview = @This();

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const river = wayland.client.river;
const xkb = @import("xkbcommon");

const linux = std.os.linux;

const c = @import("c");
const cfg = @import("config.zig");
const draw = @import("draw.zig");
const geometry = @import("geometry.zig");
const Rect = geometry.Rect;
const Output = @import("Output.zig");
const Picture = @import("Picture.zig");
const Seat = @import("Seat.zig");
const Stage = @import("Stage.zig");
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
/// So many intervals after its start, an animation ends even if River draws nothing.
const glide_intervals = 5;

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
    /// This one makes the wallpaper darker. The others are its subsurfaces, so that all change together.
    surface: *wl.Surface,
    shell: *river.ShellSurfaceV1,
    node: *river.NodeV1,
    viewport: *wp.Viewport,
    buffer: *wl.Buffer,
    alpha: ?*wp.AlphaModifierSurfaceV1,
    pictures: std.ArrayList(*Picture) = .empty,
    /// Everything else, above the pictures.
    front: Front,
    target: Seat.Target,
    swapchain: draw.Swapchain = .{},
    thumbs: std.ArrayList(Thumb) = .empty,
    wallpaper: enum { unknown, asked, done } = .unknown,
    /// The windows have disappeared for the picture of the wallpaper.
    blinked: bool = false,
    /// Hash of what is on the screen, without the content of the pictures.
    drawn: u64 = 0,
    pictures_changed: bool = false,
    mapped: bool = false,
    /// Complete except for the workspaces, which may need the wallpaper.
    unfinished: ?*draw.Canvas = null,
    glide: ?Glide = null,
    /// Set while the pictures go back to the windows, and after that.
    leaving: bool = false,
    /// How dark the wallpaper is, and how visible the front is, as a part of the final value.
    shade: f64 = 0,
    front_opacity: f64 = 0,
    callback: ?*wl.Callback = null,

    const Front = struct {
        surface: *wl.Surface,
        subsurface: *wl.Subsurface,
        alpha: ?*wp.AlphaModifierSurfaceV1,
    };

    const Glide = struct {
        /// The time of the first picture in milliseconds.
        start: ?u32 = null,
        shade: f64,
        front_opacity: f64,
    };
    fn create(output: *Output, ws: *Wm.Workspace) !*Screen {
        const screen = try wm.gpa.create(Screen);
        errdefer wm.gpa.destroy(screen);
        const surface = try wm.compositor.createSurface();
        const shell = try wm.obj.getShellSurface(surface);
        const front = try wm.compositor.createSurface();
        const nowhere = try wm.compositor.createRegion();
        defer nowhere.destroy();
        front.setInputRegion(nowhere);
        screen.* = .{
            .output = output,
            .ws = ws,
            .surface = surface,
            .shell = shell,
            .node = try shell.getNode(),
            .viewport = try wm.viewporter.getViewport(surface),
            .buffer = try wm.single_pixel.createU32RgbaBuffer(0, 0, 0, @intFromFloat(dim * std.math.maxInt(u32))),
            .alpha = if (wm.alpha_modifier) |alpha| try alpha.getSurface(surface) else null,
            .front = .{
                .surface = front,
                .subsurface = try wm.subcompositor.getSubsurface(front, surface),
                .alpha = if (wm.alpha_modifier) |alpha| try alpha.getSurface(front) else null,
            },
            .target = .{ .overview = screen },
        };
        Seat.setTarget(surface, &screen.target);
        return screen;
    }

    fn destroy(screen: *Screen) void {
        if (wm.seat.target == &screen.target) wm.seat.target = null;
        if (screen.callback) |callback| callback.destroy();
        for (screen.pictures.items) |picture| picture.destroy();
        screen.pictures.deinit(wm.gpa);
        if (screen.front.alpha) |alpha| alpha.destroy();
        screen.front.subsurface.destroy();
        screen.front.surface.destroy();
        if (screen.alpha) |alpha| alpha.destroy();
        screen.viewport.destroy();
        screen.node.destroy();
        screen.shell.destroy();
        screen.surface.destroy();
        screen.buffer.destroy();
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

    fn pictureOf(screen: *const Screen, window: *const Window) ?*Picture {
        for (screen.pictures.items) |picture| if (picture.window == window) return picture;
        return null;
    }

    fn forgetPicture(screen: *Screen, window: *const Window) void {
        for (screen.pictures.items, 0..) |picture, i| if (picture.window == window) {
            picture.destroy();
            _ = screen.pictures.swapRemove(i);
            return;
        };
    }

    /// Where the window itself is, if it can be seen on this output.
    fn windowPlace(screen: *const Screen, window: *const Window) ?Picture.Place {
        if (!window.visible() or window.workspace.output != screen.output) return null;
        if (!window.positioned or window.w == 0) return null;
        const box = window.target();
        return .init(.{ .x = box.x, .y = box.y, .w = window.w, .h = window.h }, 1);
    }

    /// Put the pictures above each other like the windows.
    fn sortPictures(screen: *Screen) void {
        for ([_]bool{ false, true }) |pinned| for (wm.stack.items) |window| {
            if ((window.pinned() != .none) != pinned) continue;
            if (screen.pictureOf(window)) |picture| picture.subsurface.placeBelow(screen.front.surface);
        };
    }

    /// Let everything move from where it is now to the place in `to` of the pictures.
    fn startGlide(screen: *Screen) !void {
        screen.glide = .{ .shade = screen.shade, .front_opacity = screen.front_opacity };
        for (screen.pictures.items) |picture| picture.from = picture.now;
        screen.sortPictures();
        try screen.askForFrame();
        wm.overview.glide_intervals_left = glide_intervals;
        wm.overview.setTimer(interval_ms);
    }

    fn askForFrame(screen: *Screen) !void {
        if (screen.callback != null) return;
        const callback = try screen.surface.frame();
        callback.setListener(*Screen, handleFrame, screen);
        screen.callback = callback;
    }

    fn handleFrame(callback: *wl.Callback, event: wl.Callback.Event, screen: *Screen) void {
        callback.destroy();
        screen.callback = null;
        if (screen.glide == null) return;
        const glide = &screen.glide.?;
        const time = event.done.callback_data;
        if (glide.start == null) glide.start = time;
        screen.advance(@as(f64, @floatFromInt(time -% glide.start.?)) / Picture.glide_ms) catch |err| {
            log.err("{t}", .{err});
            wm.overview.finish();
        };
    }

    /// Show a moment of the animation, which ends at 1.
    fn advance(screen: *Screen, time: f64) !void {
        if (time >= 1) return wm.overview.endGlide(screen);
        const glide = screen.glide.?;
        const part = Picture.ease(time);
        for (screen.pictures.items) |picture| picture.advance(part);
        // The titles are at their final places, so they are only visible while the pictures are close to them.
        if (screen.leaving) {
            screen.shade = std.math.lerp(glide.shade, 0, part);
            screen.front_opacity = std.math.lerp(glide.front_opacity, 0, @min(1, time * 3));
        } else {
            screen.shade = std.math.lerp(glide.shade, 1, part);
            screen.front_opacity = std.math.lerp(glide.front_opacity, 1, @max(0, time * 2 - 1));
        }
        try screen.askForFrame();
        screen.commit();
    }

    /// Show all changes of this output at once.
    fn commit(screen: *Screen) void {
        for (screen.pictures.items) |picture| picture.commit(screen.output.usable);
        if (screen.front.alpha) |alpha| Picture.setOpacity(alpha, screen.front_opacity);
        screen.front.surface.commit();
        if (screen.alpha) |alpha| Picture.setOpacity(alpha, screen.shade);
        screen.surface.commit();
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
/// It is closed, but the pictures are still on the way back to the windows.
leaving: bool = false,
glide_intervals_left: u8 = 0,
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
    if (!o.open and !o.leaving) return;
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
    // New pictures would take time which the animation needs.
    if (!o.gliding()) return wm.previews.refresh();
    if (o.glide_intervals_left > 0) {
        o.glide_intervals_left -= 1;
        return;
    }
    for (o.screens.items) |screen| if (screen.glide != null) o.endGlide(screen) catch |err| {
        log.err("{t}", .{err});
        o.finish();
    };
}

fn animated() bool {
    return wm.config().animations.overview and wm.alpha_modifier != null;
}

fn gliding(o: *const Overview) bool {
    for (o.screens.items) |screen| if (screen.glide != null) return true;
    return false;
}

/// The pictures of an output are at their places.
fn endGlide(o: *Overview, screen: *Screen) !void {
    screen.glide = null;
    if (!screen.leaving) {
        screen.shade = 1;
        screen.front_opacity = 1;
        for (screen.pictures.items) |picture| try picture.settle();
        screen.commit();
        // Something may have changed in the meantime.
        return wm.markDirty();
    }
    screen.shade = 0;
    screen.front_opacity = 0;
    for (screen.pictures.items) |picture| picture.now = picture.to;
    screen.commit();
    // The windows come back on all outputs at once.
    if (!o.gliding()) o.finish();
}

pub fn start(o: *Overview) void {
    if (o.leaving) {
        // The pictures turn round.
        o.leaving = false;
        o.open = true;
        o.selected = wm.focused;
        o.current = o.screenOf(wm.active_output) orelse o.current;
        wm.focus_dirty = true;
        return wm.markDirty();
    }
    // The surfaces of the last time are still there until the next render sequence.
    if (o.open or o.screens.items.len > 0 or wm.locked or wm.active_output == null) return;
    wm.switcher.finish(false);
    Stage.finishAll();
    o.open = true;
    o.selected = wm.focused;
    o.setTimer(interval_ms);
    wm.focus_dirty = true;
    wm.markDirty();
}

/// Let the pictures go back to the windows. The windows are used at once, but not visible before the end.
fn leave(o: *Overview) void {
    for (o.screens.items) |screen| if (!screen.mapped) return o.finish();
    if (!o.shown or !animated()) return o.finish();
    o.stop();
    o.leaving = true;
}

/// The surfaces disappear in the next render sequence, together with the return of the windows.
pub fn finish(o: *Overview) void {
    if (!o.open and !o.leaving) return;
    o.stop();
    o.leaving = false;
    o.ready = false;
    o.shown = false;
    o.setTimer(0);
    wm.previews.stop();
}

fn stop(o: *Overview) void {
    o.open = false;
    o.selected = null;
    o.selected_box = null;
    o.pressed = null;
    o.dropDrag();
    o.filter.clearRetainingCapacity();
    wm.focus_dirty = true;
    wm.markDirty();
}

fn dropSurfaces(o: *Overview) void {
    if (o.screens.items.len == 0) return;
    o.tiles.clearRetainingCapacity();
    o.current = null;
    for (o.screens.items) |screen| screen.destroy();
    o.screens.clearRetainingCapacity();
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
    if (!o.open and !o.leaving) return;
    for (o.screens.items) |screen| screen.forgetPicture(window);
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
        o.leave();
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
    o.leave();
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
    if (!o.open or !o.shown) return;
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
    if (!o.open or !o.shown) return;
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
    if (!o.open or !o.shown) return;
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
        .Escape => if (o.filter.items.len == 0) return o.leave() else o.filter.clearRetainingCapacity(),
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
    try arrangeThumbs(screen);
    const room = roomOf(screen);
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

/// The space for the windows, below the workspaces and the field for the filter.
fn roomOf(screen: *const Screen) Rect {
    const area = screen.output.usable;
    const top = screen.thumbs.items[0].box.bottom() + field_gap + fieldHeight() + field_gap;
    return .{
        .x = area.x + 2 * margin,
        .y = top,
        .w = @max(1, area.w - 4 * margin),
        .h = @max(1, area.bottom() - margin - top),
    };
}

fn arrangeThumbs(screen: *Screen) !void {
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
        if (screen.pictureOf(window)) |picture| picture.stale = true;
    }
    if (!o.ready) {
        for (o.tiles.items) |tile| if (!wm.previews.isTaken(.{ .window = tile.window })) return;
        o.ready = true;
    }
    if (!o.gliding()) wm.markDirty();
}

// Drawing

/// Must be called during a render sequence.
pub fn render(o: *Overview) !void {
    if (!o.open and !o.leaving) return o.dropSurfaces();
    if (!o.shown) return;
    for (o.screens.items) |screen| {
        if (o.leaving) {
            if (!screen.leaving) try leaveScreen(screen);
        } else if (screen.glide == null or screen.leaving) try o.renderScreen(screen);
    }
    if (o.drag) |*drag| try drawDrag(drag);
}

fn renderScreen(o: *Overview, screen: *Screen) !void {
    const ready = hasWallpaper(screen);
    const hash = try o.fingerprint(screen);
    if (screen.drawn != hash or screen.leaving or (screen.pictures_changed and screen.unfinished == null)) {
        // This takes longer than the rest. River hides the windows afterwards, so only the rest is left when
        // the picture of the wallpaper arrives.
        screen.unfinished = try o.drawScreen(screen);
        screen.drawn = hash;
        screen.pictures_changed = false;
    }
    const canvas = screen.unfinished orelse return;
    if (!ready) return o.setTimer(interval_ms);
    try o.finishScreen(screen, canvas);
    screen.unfinished = null;
    if (screen.pictures_changed) wm.markDirty();
}

/// Send the pictures back to the windows.
fn leaveScreen(screen: *Screen) !void {
    screen.leaving = true;
    for (screen.pictures.items) |picture| picture.to = picture.now.gone();
    for (wm.windows.items) |window| {
        const place = screen.windowPlace(window) orelse continue;
        // There is no picture yet if the window did not match the filter, or is on another workspace.
        const picture = screen.pictureOf(window) orelse try addPicture(screen, window, place.gone());
        picture.to = place;
        if (!picture.useLarge() and picture.drawn == null) try picture.drawSmall(window.w, window.h, 1);
    }
    try screen.startGlide();
    screen.commit();
}

fn addPicture(screen: *Screen, window: *Window, now: Picture.Place) !*Picture {
    const picture = try Picture.create(window, screen.surface, screen.front.surface, now);
    errdefer picture.destroy();
    try screen.pictures.append(wm.gpa, picture);
    return picture;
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
            screen.blinked = !bare;
        } else screen.wallpaper = .done;
    }
    if (screen.wallpaper == .asked and wm.previews.isTaken(item)) {
        wm.previews.forget(item);
        screen.wallpaper = .done;
    }
    return screen.wallpaper == .done;
}

/// Everything which is drawn on a screen, except for the content of the pictures.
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
    const area = screen.output.usable;
    const canvas = try screen.swapchain.next(wm.shm, area.w, area.h);
    const cr = canvas.cr;
    canvas.clear();
    c.cairo_save(cr);
    // From here on, everything is in the global coordinate space.
    c.cairo_translate(cr, @floatFromInt(-area.x), @floatFromInt(-area.y));
    var empty = true;
    for (o.tiles.items) |tile| if (tile.screen == screen) {
        empty = false;
        try o.drawTile(canvas, tile);
    };

    if (screen == o.current) o.drawField(canvas, area, screen.thumbs.items[0].box.bottom() + field_gap);
    if (empty) drawEmpty(canvas, roomOf(screen), o.filter.items.len > 0);
    c.cairo_restore(cr);
    return canvas;
}

fn opacityOf(o: *const Overview, window: *const Window) f64 {
    if (o.drag) |drag| if (drag.window == window) return 0.25;
    return if (window.minimized) 0.5 else 1;
}

/// Draw the workspaces and show everything.
fn finishScreen(o: *const Overview, screen: *Screen, canvas: *draw.Canvas) !void {
    const area = screen.output.usable;
    c.cairo_save(canvas.cr);
    c.cairo_translate(canvas.cr, @floatFromInt(-area.x), @floatFromInt(-area.y));
    for (screen.thumbs.items) |thumb| try o.drawThumb(canvas, screen, thumb);
    c.cairo_restore(canvas.cr);
    canvas.attach(screen.front.surface);

    const glides = (!screen.mapped or screen.leaving) and animated();
    for (screen.pictures.items) |picture| picture.used = false;
    for (o.tiles.items) |tile| {
        if (tile.screen != screen) continue;
        const window = tile.window;
        const to: Picture.Place = .init(tile.box, o.opacityOf(window));
        const picture = screen.pictureOf(window) orelse blk: {
            const from = if (screen.blinked) null else screen.windowPlace(window);
            const new = try addPicture(screen, window, from orelse to.gone());
            if (glides and (from == null or !new.useLarge())) try new.drawSmall(tile.box.w, tile.box.h, to.opacity);
            break :blk new;
        };
        picture.used = true;
        picture.to = to;
        if (!glides) try picture.settle();
    }
    var i = screen.pictures.items.len;
    while (i > 0) {
        i -= 1;
        if (!screen.pictures.items[i].used) screen.pictures.swapRemove(i).destroy();
    }
    screen.leaving = false;
    if (glides) {
        try screen.startGlide();
    } else {
        screen.shade = 1;
        screen.front_opacity = 1;
    }

    screen.node.setPosition(area.x, area.y);
    if (!screen.mapped) screen.node.placeTop();
    screen.mapped = true;
    screen.viewport.setDestination(area.w, area.h);
    screen.surface.attach(screen.buffer, 0, 0);
    screen.surface.damageBuffer(0, 0, 1, 1);
    screen.shell.syncNextCommit();
    screen.commit();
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

    draw.setColor(cr, if (filter.len > 0) config.fg else config.dim);
    drawLens(cr, box.x + padding, box.centerY() - 7, 1, 1.75);

    const x = box.x + text_x;
    if (filter.len == 0) {
        canvas.text("Type to filter", config.font, 1, config.dim, x + 5, y, box.right() - padding - x - 5, h);
    } else canvas.text(filter, config.font, 1, config.fg, x, y, text_w + 1, h);
    const line = lineHeight();
    canvas.rect(config.accent, x + text_w + 1, y + @divTrunc(h - line, 2), 1, line);
}

/// A magnifying glass of 14 pixels times `scale`, in the current colour.
fn drawLens(cr: *c.cairo_t, x: i32, y: i32, scale: f64, line: f64) void {
    c.cairo_save(cr);
    c.cairo_translate(cr, @floatFromInt(x), @floatFromInt(y));
    c.cairo_scale(cr, scale, scale);
    c.cairo_set_line_width(cr, line / scale);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    c.cairo_new_path(cr);
    c.cairo_arc(cr, 6, 6, 4.75, 0, 2 * std.math.pi);
    c.cairo_move_to(cr, 9.5, 9.5);
    c.cairo_line_to(cr, 13, 13);
    c.cairo_stroke(cr);
    c.cairo_restore(cr);
}

/// What is shown instead of the windows if there are none: a symbol with a line of text below it.
fn drawEmpty(canvas: *draw.Canvas, room: Rect, filtered: bool) void {
    const config = &wm.config().switcher;
    const cr = canvas.cr;
    const text = if (filtered) "No window matches" else "No windows";
    const scale = 1.35;
    const space = 16;
    const text_h: i32 = @intFromFloat(@as(f64, @floatFromInt(lineHeight())) * scale);
    const text_w = canvas.textWidth(text, config.font, scale, room.w);
    var icon: Rect = .{ .w = if (filtered) 48 else 64, .h = 48 };
    icon.x = room.centerX() - @divTrunc(icon.w, 2);
    icon.y = room.centerY() - @divTrunc(icon.h + space + text_h, 2);

    // Darker in the middle, so that it can be read in front of every wallpaper.
    const shade = c.cairo_pattern_create_radial(0, 0, 0, 0, 0, 1) orelse return;
    defer c.cairo_pattern_destroy(shade);
    for ([_]f64{ 0, 0.25, 0.5, 0.75, 1 }) |part| {
        c.cairo_pattern_add_color_stop_rgba(shade, part, 0, 0, 0, 0.6 * (1 - part) * (1 - part) * (1 + 2 * part));
    }
    c.cairo_save(cr);
    c.cairo_translate(cr, @floatFromInt(room.centerX()), @floatFromInt(room.centerY()));
    c.cairo_scale(cr, @floatFromInt(text_w + 80), 150);
    c.cairo_set_source(cr, shade);
    c.cairo_paint(cr);
    c.cairo_restore(cr);

    draw.setColorAlpha(cr, config.fg, 0.75);
    const line = 3;
    if (filtered) {
        drawLens(cr, icon.x, icon.y, 48.0 / 14.0, line);
    } else {
        // A window with its titlebar.
        c.cairo_save(cr);
        c.cairo_translate(cr, @floatFromInt(icon.x), @floatFromInt(icon.y));
        c.cairo_set_line_width(cr, line);
        draw.roundPath(cr, .{ .w = icon.w, .h = icon.h }, 8, 1.5);
        c.cairo_move_to(cr, 1.5, 14.5);
        c.cairo_line_to(cr, 62.5, 14.5);
        c.cairo_stroke(cr);
        c.cairo_restore(cr);
    }
    canvas.textAt(room.centerX(), text, config.font, scale, config.fg, room.x, icon.bottom() + space, room.w, text_h);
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

/// The edge and the title of a picture.
fn drawTile(o: *const Overview, canvas: *draw.Canvas, tile: Tile) !void {
    const config = &wm.config().switcher;
    const window = tile.window;
    const app = try wm.icons.get(window.app_id orelse "");
    const selected = window == o.selected;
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
        Picture.drawWindow(canvas, window, place, 2, 1);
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
        Picture.drawWindow(&s.canvas, window, box, 8, 0.9);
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
