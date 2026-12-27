//! An invisible surface between the wallpaper and the windows of an output. River
//! reports clicks only for windows and for our own surfaces, not for the wallpaper.
const Desktop = @This();

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const river = wayland.client.river;

const Rect = @import("geometry.zig").Rect;
const Seat = @import("Seat.zig");
const wm = &@import("main.zig").wm;

surface: *wl.Surface,
shell: *river.ShellSurfaceV1,
node: *river.NodeV1,
viewport: *wp.Viewport,
buffer: *wl.Buffer,
drawn: Rect = .{},

var target: Seat.Target = .desktop;

pub fn create() !Desktop {
    const surface = try wm.compositor.createSurface();
    const shell = try wm.obj.getShellSurface(surface);
    Seat.setTarget(surface, &target);
    return .{
        .surface = surface,
        .shell = shell,
        .node = try shell.getNode(),
        .viewport = try wm.viewporter.getViewport(surface),
        .buffer = try wm.single_pixel.createU32RgbaBuffer(0, 0, 0, 0),
    };
}

pub fn destroy(d: *Desktop) void {
    d.viewport.destroy();
    d.node.destroy();
    d.shell.destroy();
    d.surface.destroy();
    d.buffer.destroy();
}

/// Cover the area without the bars. Must be called during a render sequence.
pub fn render(d: *Desktop, area: Rect) void {
    if (area.w <= 0 or area.h <= 0 or std.meta.eql(d.drawn, area)) return;
    d.node.setPosition(area.x, area.y);
    d.node.placeBottom();
    d.viewport.setDestination(area.w, area.h);
    d.shell.syncNextCommit();
    d.surface.attach(d.buffer, 0, 0);
    d.surface.damageBuffer(0, 0, 1, 1);
    d.surface.commit();
    d.drawn = area;
}
