const Window = @This();

const std = @import("std");
const c = @import("c");
const river = @import("wayland").client.river;

const config = @import("config.zig");
const geometry = @import("geometry.zig");
const Rect = geometry.Rect;
const Placement = geometry.Placement;
const Decoration = @import("Decoration.zig");
const Output = @import("Output.zig");
const Picture = @import("Picture.zig");
const Stage = @import("Stage.zig");
const Wm = @import("Wm.zig");
const wm = &@import("main.zig").wm;

const log = std.log.scoped(.window);

obj: *river.WindowV1,
node: *river.NodeV1,
workspace: *Wm.Workspace,
/// Where the window goes back to when its output is plugged in again.
home: ?Home = null,

app_id: ?[:0]const u8 = null,
/// The name of the window in other protocols.
identifier: ?[:0]const u8 = null,
title: ?[:0]const u8 = null,
parent: ?*Window = null,
hint: river.WindowV1.DecorationHint = .no_preference,
limits: geometry.Limits = .{},

/// The window has not been part of a manage sequence yet.
new: bool = true,
/// The floating position is known.
positioned: bool = false,
placement: Placement = .floating,
fullscreen: bool = false,
minimized: bool = false,
/// Order in which windows were minimized.
minimize_serial: u32 = 0,
hidden_by_show_desktop: bool = false,
/// Order in which hidden windows have asked for attention, 0 for those which have not.
attention_serial: u32 = 0,
want_close: bool = false,
/// A size was proposed and the window has not answered yet.
awaiting: bool = false,
/// Edges which are being dragged. The opposite edges stay in place even if the
/// window does not take the exact size.
anchor: geometry.Edges = .{},
titlebar_rule: ?bool = null,
pin: config.Pin = .none,

/// Content geometry while floating, in the global coordinate space.
float: Rect = .{},
/// Actual size and position of the content.
w: i32 = 0,
h: i32 = 0,
x: i32 = 0,
y: i32 = 0,

/// A picture of the window moves, or waits for that.
effect: ?*Stage.Effect = null,
/// The next change appears at once.
unanimated: bool = false,
/// The window has been on the screen, or could have been.
opened: bool = false,
decoration: ?*Decoration = null,
/// A small picture of the content for the switcher, from the last time it was open.
picture: ?*c.cairo_surface_t = null,

sent: struct {
    size: ?[2]i32 = null,
    bounds: ?[2]i32 = null,
    placement: Placement = .floating,
    minimized: bool = false,
    fullscreen: ?*Output = null,
    inform_fullscreen: bool = false,
    ssd: ?bool = null,
    visible: bool = true,
    position: ?[2]i32 = null,
    clip: ?Rect = null,
    frame: geometry.Frame = .{},
    borders: ?Borders = null,
} = .{},

const Borders = struct { width: i32, color: u32, title: bool };

pub const Home = struct {
    /// Hash of the name of the output.
    output: u64,
    /// Relative to the area of the workspace.
    float: Rect,
};

pub fn create(obj: *river.WindowV1) !*Window {
    const window = try wm.gpa.create(Window);
    errdefer wm.gpa.destroy(window);
    window.* = .{
        .obj = obj,
        .node = try obj.getNode(),
        .workspace = wm.activeWorkspace(),
    };
    obj.setListener(*Window, handleEvent, window);
    return window;
}

pub fn destroy(window: *Window) void {
    if (window.decoration) |d| d.destroy();
    window.node.destroy();
    window.obj.destroy();
    if (window.picture) |picture| c.cairo_surface_destroy(picture);
    if (window.identifier) |s| wm.gpa.free(s);
    if (window.app_id) |s| wm.gpa.free(s);
    if (window.title) |s| wm.gpa.free(s);
    wm.gpa.destroy(window);
}

pub fn from(obj: ?*river.WindowV1) ?*Window {
    const data = (obj orelse return null).getUserData() orelse return null;
    return @ptrCast(@alignCast(data));
}

pub fn visible(window: *const Window) bool {
    return window.workspace.output != null and !window.minimized;
}

pub fn isActive(window: *const Window) bool {
    return wm.focused == window and !wm.seat.layer_focus;
}

pub fn resizable(window: *const Window) bool {
    const l = window.limits;
    const fixed = l.max_w > 0 and l.max_w == l.min_w and l.max_h > 0 and l.max_h == l.min_h;
    return !window.fullscreen and window.placement != .maximized and !fixed;
}

fn serverDecorated(window: *const Window) bool {
    if (wm.config().titlebar.height == 0) return false;
    if (window.hint == .only_supports_csd) return false;
    return window.titlebar_rule orelse (window.hint != .prefers_csd);
}

pub fn frame(window: *const Window) geometry.Frame {
    if (window.fullscreen) return .{};
    return .{
        .border = if (window.placement == .maximized) 0 else wm.config().border.width,
        .title = if (window.serverDecorated()) wm.config().titlebar.height else 0,
    };
}

/// Where the content of the window should be. The workspace must be visible.
pub fn target(window: *const Window) Rect {
    const output = window.workspace.output.?;
    return if (window.fullscreen) output.rect else window.place(output.usable);
}

/// Where the window is on an output with this usable area.
pub fn place(window: *const Window, area: Rect) Rect {
    if (window.fullscreen) return area;
    if (window.placement == .floating) return window.float;
    return window.frame().content(geometry.placementRect(area, window.placement, wm.config().gaps));
}

pub fn currentRect(window: *const Window) Rect {
    return .{ .x = window.x, .y = window.y, .w = window.w, .h = window.h };
}

pub fn setMinimized(window: *Window, minimized: bool) void {
    window.minimized = minimized;
    window.hidden_by_show_desktop = false;
    if (minimized) {
        wm.minimize_counter += 1;
        window.minimize_serial = wm.minimize_counter;
    }
}

/// Dialogs are pinned like the window they belong to.
pub fn pinned(window: *const Window) config.Pin {
    const parent = window.parent orelse return window.pin;
    return @fromBackingInt(@intCast(@max(@backingInt(window.pin), @backingInt(parent.pinned()))));
}

/// Pin or unpin the window together with the windows it belongs to.
pub fn togglePin(window: *Window, pin: config.Pin) void {
    const new: config.Pin = if (window.pinned() == pin) .none else pin;
    var last = window;
    last.pin = new;
    while (last.parent) |parent| {
        last = parent;
        last.pin = new;
    }
    wm.raise(last);
}

/// Keep the floating window, including its frame, inside the output.
pub fn fitFloat(window: *Window) void {
    const area = if (window.workspace.output) |output| output.usable else window.workspace.area;
    if (area.w == 0) return;
    const saved = window.placement;
    window.placement = .floating;
    defer window.placement = saved;
    const f = window.frame();
    window.float = f.content(f.outer(window.float).fitInto(area));
}

pub fn toggleMaximized(window: *Window) void {
    window.fullscreen = false;
    window.placement = if (window.placement == .maximized) .floating else .maximized;
}

/// Accept the size which the window has chosen while floating.
pub fn settle(window: *Window, w: i32, h: i32) void {
    if (window.anchor.left) window.float.x = window.float.right() - w;
    if (window.anchor.top) window.float.y = window.float.bottom() - h;
    window.anchor = .{};
    window.float.w = w;
    window.float.h = h;
    window.sent.size = .{ w, h };
}

/// Apply the rules and choose where the window opens. Must be called during a
/// manage sequence.
pub fn setup(window: *Window) void {
    window.new = false;
    window.obj.setCapabilities(.{ .maximize = true, .fullscreen = true, .minimize = true });
    if (window.parent) |parent| window.workspace = parent.workspace;
    var take_focus = true;
    var position: ?[2]i32 = null;
    for (wm.config().rules) |rule| {
        if (rule.app_id) |pattern| if (!config.glob(pattern, window.app_id orelse "")) continue;
        if (rule.title) |pattern| if (!config.glob(pattern, window.title orelse "")) continue;
        if (rule.workspace) |n| window.workspace = wm.sibling(window.workspace, n);
        if (rule.placement) |p| window.placement = p;
        if (rule.fullscreen) |f| window.fullscreen = f and window.resizable();
        if (rule.minimized) |m| window.setMinimized(m);
        if (rule.focus) |f| take_focus = f;
        if (rule.titlebar) |t| window.titlebar_rule = t;
        if (rule.pinned) |p| window.pin = p;
        if (rule.position) |p| position = p;
        if (rule.size) |size| {
            const output = window.workspace.output orelse wm.active_output orelse continue;
            const area = output.usable;
            window.float.w, window.float.h = switch (size) {
                .px => |px| px,
                .percent => |p| .{ @divTrunc(area.w * p[0], 100), @divTrunc(area.h * p[1], 100) },
            };
        }
    }
    if (position) |p| if (window.workspace.output orelse wm.active_output) |output| {
        window.float.x = output.rect.x + p[0];
        window.float.y = output.rect.y + p[1];
        window.positioned = true;
        if (window.workspace.area.w == 0) window.workspace.area = output.usable;
    };
    if (take_focus and window.visible()) wm.focus(window);
    wm.raise(window);
}

/// Start an animation if the window is about to change. Must be called during a manage sequence.
fn animate(window: *Window) void {
    if (window.effect) |effect| {
        // While it is asking, this manage sequence sends the change for which it exists.
        if (window.workspace.output != effect.stage.output) effect.drop() else if (effect.holds() or effect.state == .asking) return;
    }
    const minimized = window.minimized != window.sent.minimized;
    window.sent.minimized = window.minimized;
    if (window.unanimated) {
        window.unanimated = false;
        return;
    }
    const animations = wm.config().animations;
    const shown = window.effect != null or (window.sent.visible and window.sent.position != null);
    if (minimized) {
        if (!animations.minimize or !window.opened) return;
        if (!window.minimized) Stage.change(window, .restore) else if (shown) Stage.change(window, .minimize);
    } else if (!shown or !window.visible()) {
        return;
    } else if (window.placement != window.sent.placement or window.fullscreen != window.sent.inform_fullscreen) {
        if (animations.resize and !wm.seat.isMoving(window)) Stage.change(window, .resize);
    } else if (window.want_close and window.effect == null and animations.open_close) Stage.change(window, .close);
}

/// Send window management state. Must be called during a manage sequence.
pub fn manage(window: *Window) void {
    window.animate();
    if (window.effect) |effect| if (effect.holds()) return;
    if (window.want_close) {
        window.obj.close();
        window.want_close = false;
    }

    const ssd = window.serverDecorated();
    if (window.sent.ssd != ssd) {
        if (ssd) window.obj.useSsd() else window.obj.useCsd();
        window.sent.ssd = ssd;
    }

    const output = window.workspace.output orelse {
        // River shows no window before it has a size.
        if (window.sent.size == null) window.propose(.{ window.float.w, window.float.h });
        return;
    };

    const bounds: [2]i32 = .{ output.usable.w, output.usable.h };
    if (window.sent.bounds == null or !std.meta.eql(window.sent.bounds.?, bounds)) {
        window.obj.setDimensionBounds(bounds[0], bounds[1]);
        window.sent.bounds = bounds;
    }

    // River shows a fullscreen window above all others, so the window leaves
    // fullscreen for as long as another window is raised above it.
    const on_top = !window.minimized and !wm.overview.shown and wm.topWindow(window.workspace) == window;
    // Until its edges are there, it is a normal window with the size of the output.
    const grows = if (window.effect) |effect| effect.edges() != null else false;
    const fullscreen = if (window.fullscreen and on_top and !grows) output else null;
    if (window.sent.fullscreen != fullscreen) {
        if (fullscreen) |o| window.obj.fullscreen(o.obj) else window.obj.exitFullscreen();
        window.sent.fullscreen = fullscreen;
        window.sent.size = null;
        window.sent.position = null;
    }
    if (window.sent.inform_fullscreen != window.fullscreen) {
        if (window.fullscreen) window.obj.informFullscreen() else window.obj.informNotFullscreen();
        window.sent.inform_fullscreen = window.fullscreen;
    }

    if (window.sent.placement != window.placement) {
        if (window.placement == .maximized) {
            window.obj.informMaximized();
        } else if (window.sent.placement == .maximized) {
            window.obj.informUnmaximized();
        }
        window.obj.setTiled(switch (window.placement) {
            .floating => .{},
            .maximized => .{ .top = true, .bottom = true, .left = true, .right = true },
            .left => .{ .top = true, .bottom = true, .left = true },
            .right => .{ .top = true, .bottom = true, .right = true },
            .top_left => .{ .top = true, .left = true },
            .top_right => .{ .top = true, .right = true },
            .bottom_left => .{ .bottom = true, .left = true },
            .bottom_right => .{ .bottom = true, .right = true },
        });
        window.sent.placement = window.placement;
    }

    const rect = window.target();
    window.propose(.{ rect.w, rect.h });
    if (window.effect) |effect| effect.sent();
}

fn propose(window: *Window, size: [2]i32) void {
    if (window.sent.size) |sent| if (std.meta.eql(sent, size)) return;
    window.obj.proposeDimensions(size[0], size[1]);
    window.sent.size = size;
    window.awaiting = true;
}

/// Send rendering state. Must be called during a render sequence.
pub fn render(window: *Window) void {
    if (window.w > 0 and !window.opened) {
        window.opened = true;
        if (window.visible() and wm.config().animations.open_close) {
            if (!window.positioned) window.choosePosition();
            Stage.change(window, .open);
        }
    }
    const offset = Stage.offsetOf(window);
    const show = !wm.overview.shown and if (window.effect) |effect|
        effect.showsWindow()
    else
        window.visible() or (offset != null and window.positioned and !window.minimized);
    if (window.sent.visible != show) {
        if (show) window.obj.show() else window.obj.hide();
        window.sent.visible = show;
    }
    if (!show or window.w == 0) return;
    if (window.effect) |effect| if (effect.holds()) return;

    if (!window.positioned) window.choosePosition();
    // The workspace has no output any more while it slides away.
    var rect = if (window.visible()) window.target() else window.place(window.workspace.area);
    if (window.placement == .floating and !window.fullscreen) {
        if (window.anchor.left) rect.x = rect.right() - window.w;
        if (window.anchor.top) rect.y = rect.bottom() - window.h;
    }
    window.x = rect.x;
    window.y = rect.y;
    const edges = if (window.effect) |effect| effect.edges() else null;
    const area = if (offset) |o| o.area(window.frame().outer(rect)) else null;
    const position: [2]i32 = if (edges) |now|
        .{ Picture.round(now.x), Picture.round(now.y) }
    else if (area) |a|
        .{ rect.x + Picture.round(offset.?.distance * @as(f64, @floatFromInt(a.w))), rect.y }
    else
        .{ rect.x, rect.y };
    if (window.sent.position == null or !std.meta.eql(window.sent.position.?, position)) {
        window.node.setPosition(position[0], position[1]);
        window.sent.position = position;
    }
    const clip: ?Rect = if (edges) |now| blk: {
        const border = window.frame().border;
        const top = @max(border, Picture.round(now.bar));
        const w = Picture.round(now.w);
        const h = Picture.round(now.h);
        // The border is around the whole window, which can be larger.
        break :blk .{
            .x = -border,
            .y = -top,
            .w = border + w + if (w < window.w) 0 else border,
            .h = top + h + if (h < window.h) 0 else border,
        };
    } else if (area) |a| .{ .x = a.x - position[0], .y = a.y - position[1], .w = a.w, .h = a.h } else null;
    if (!std.meta.eql(window.sent.clip, clip)) {
        const box = clip orelse Rect{};
        window.obj.setClipBox(box.x, box.y, box.w, box.h);
        window.sent.clip = clip;
    }

    const f = window.frame();
    window.sent.frame = f;
    const borders: Borders = .{ .width = f.border, .color = wm.borderColor(window.isActive()), .title = f.title > 0 };
    if (window.sent.borders == null or !std.meta.eql(window.sent.borders.?, borders)) {
        // The top border is part of the titlebar.
        window.obj.setBorders(
            .{ .left = true, .right = true, .bottom = true, .top = !borders.title },
            borders.width,
            channel(borders.color, 16),
            channel(borders.color, 8),
            channel(borders.color, 0),
            std.math.maxInt(u32),
        );
        window.sent.borders = borders;
    }

    if (window.decoration == null) {
        window.decoration = Decoration.create(window) catch |err| {
            log.err("failed to create decoration: {t}", .{err});
            return;
        };
    }
    window.decoration.?.render() catch |err| log.err("failed to draw titlebar: {t}", .{err});
}

fn channel(color: u32, shift: u5) u32 {
    return ((color >> shift) & 0xff) * 0x01010101;
}

fn choosePosition(window: *Window) void {
    const output = window.workspace.output.?;
    window.positioned = true;
    const f = window.frame();
    const outer = f.outer(.{ .w = window.w, .h = window.h });
    if (window.parent) |parent| if (parent.visible() and parent.w > 0) {
        window.float = f.content(outer.centeredIn(parent.currentRect()));
        window.fitFloat();
        return;
    };
    // Shift the window if it would exactly cover the title of another one.
    var rect = outer.centeredIn(output.usable);
    var tries: u32 = 0;
    while (tries < 10 and wm.windowAtCorner(window, f.content(rect))) : (tries += 1) {
        rect.x += 32;
        rect.y += 32;
    }
    window.float = f.content(rect);
    window.fitFloat();
    // The window is too large for the output, propose the smaller size.
    if (window.float.w != window.w or window.float.h != window.h) wm.markDirty();
}

pub fn center(window: *Window) void {
    const output = window.workspace.output orelse return;
    const f = window.frame();
    window.float = f.content(f.outer(window.float).centeredIn(output.usable));
}

fn handleEvent(_: *river.WindowV1, event: river.WindowV1.Event, window: *Window) void {
    switch (event) {
        .closed => wm.removeWindow(window),
        .app_id => |args| replace(&window.app_id, args.app_id),
        .title => |args| replace(&window.title, args.title),
        .identifier => |args| replace(&window.identifier, args.identifier),
        .parent => |args| window.parent = from(args.parent),
        .decoration_hint => |args| window.hint = args.hint,
        .dimensions_hint => |args| window.limits = .{
            .min_w = args.min_width,
            .min_h = args.min_height,
            .max_w = args.max_width,
            .max_h = args.max_height,
        },
        .dimensions => |args| {
            window.w = args.width;
            window.h = args.height;
            window.awaiting = false;
            if (window.placement == .floating and !window.fullscreen) {
                if (!wm.seat.isResizing(window)) window.settle(args.width, args.height);
            } else if (window.float.w == 0) {
                window.float.w = @divTrunc(args.width * 2, 3);
                window.float.h = @divTrunc(args.height * 2, 3);
            }
        },
        .maximize_requested => window.placement = .maximized,
        .unmaximize_requested => if (window.placement == .maximized) {
            window.placement = .floating;
        },
        .minimize_requested => window.setMinimized(true),
        .fullscreen_requested => window.fullscreen = true,
        .exit_fullscreen_requested => window.fullscreen = false,
        .pointer_move_requested => wm.seat.beginMove(window),
        .pointer_resize_requested => |args| wm.seat.beginResize(window, .{
            .left = args.edges.left,
            .right = args.edges.right,
            .top = args.edges.top,
            .bottom = args.edges.bottom,
        }),
        else => {},
    }
}

fn replace(field: *?[:0]const u8, value: ?[*:0]const u8) void {
    if (field.*) |old| wm.gpa.free(old);
    field.* = if (value) |v| wm.gpa.dupeSentinel(u8, std.mem.span(v), 0) catch null else null;
}
