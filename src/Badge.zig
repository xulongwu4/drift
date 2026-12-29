//! The mark of a pinned window: a small round badge on its top left corner, with a drawing pin if it is pinned on
//! its workspace and with a globe if it is pinned everywhere. It works for windows which draw their own titlebar,
//! too.
const Badge = @This();

const std = @import("std");
const c = @import("c");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const Pin = @import("config.zig").Pin;
const Decoration = @import("Decoration.zig");
const draw = @import("draw.zig");
const Window = @import("Window.zig");
const wm = &@import("main.zig").wm;

/// The center is on the middle pixel.
const size = 23;
const half = size / 2;

surface: *wl.Surface,
obj: *river.DecorationV1,
swapchain: draw.Swapchain = .{},
/// Null while it is hidden.
drawn: ?Drawn = null,

const Drawn = struct { pin: Pin, generation: u32 };

pub fn create(window: *Window) !Badge {
    // Clicks go through the badge.
    const nowhere = try wm.compositor.createRegion();
    defer nowhere.destroy();
    const surface = try wm.compositor.createSurface();
    surface.setInputRegion(nowhere);
    return .{ .surface = surface, .obj = try window.obj.getDecorationAbove(surface) };
}

pub fn destroy(b: *Badge) void {
    b.obj.destroy();
    b.surface.destroy();
    b.swapchain.deinit();
}

/// Must be called during a render sequence, after the window has its size and position.
pub fn render(b: *Badge, window: *const Window) !void {
    const want: Drawn = .{ .pin = window.pinned(), .generation = wm.generation };
    if (want.pin == .none or window.fullscreen) {
        if (b.drawn == null) return;
        b.obj.syncNextCommit();
        b.surface.attach(null, 0, 0);
        b.surface.commit();
        b.drawn = null;
        return;
    }
    // Half outside of the window, but not outside of the output.
    const corner = window.frame().outer(window.currentRect());
    const area = window.workspace.output.?.usable;
    b.obj.setOffset(@max(corner.x - half, area.x) - window.x, @max(corner.y - half, area.y) - window.y);
    if (std.meta.eql(b.drawn, want)) return;

    const config = &wm.config().titlebar;
    const canvas = try b.swapchain.next(wm.shm, size, size);
    const center = half + 0.5;
    canvas.clear();
    Decoration.drawCircle(canvas.cr, center, center, 11.25, 0x000000, 0.25);
    Decoration.drawCircle(canvas.cr, center, center, 10.5, config.active_bg, 1);
    Decoration.drawCircle(canvas.cr, center, center, 10.5, config.active_fg, 0.2);
    Decoration.drawCircle(canvas.cr, center, center, 9.5, config.active_bg, 1);
    if (want.pin == .everywhere) drawGlobe(canvas.cr, config.active_fg) else drawPin(canvas.cr, config.active_fg);
    b.obj.syncNextCommit();
    canvas.commit(b.surface);
    b.drawn = want;
}

fn drawGlobe(cr: *c.cairo_t, color: u32) void {
    const center = half + 0.5;
    c.cairo_new_path(cr);
    draw.setColor(cr, color);
    c.cairo_set_line_width(cr, 1);
    c.cairo_arc(cr, center, center, 5.5, 0, 2 * std.math.pi);
    c.cairo_move_to(cr, center - 5.5, center);
    c.cairo_line_to(cr, center + 5.5, center);
    // The meridians.
    c.cairo_new_sub_path(cr);
    c.cairo_save(cr);
    c.cairo_translate(cr, center, center);
    c.cairo_scale(cr, 2.5 / 5.5, 1);
    c.cairo_arc(cr, 0, 0, 5.5, 0, 2 * std.math.pi);
    c.cairo_restore(cr);
    c.cairo_stroke(cr);
}

fn drawPin(cr: *c.cairo_t, color: u32) void {
    c.cairo_new_path(cr);
    draw.setColor(cr, color);
    c.cairo_rectangle(cr, 9, 5, 5, 1);
    c.cairo_rectangle(cr, 11, 13, 1, 4);
    const outline = [_][2]f64{ .{ 10, 6 }, .{ 13, 6 }, .{ 13, 9 }, .{ 16, 12 }, .{ 16, 13 }, .{ 7, 13 }, .{ 7, 12 }, .{ 10, 9 } };
    c.cairo_new_sub_path(cr);
    for (outline) |point| c.cairo_line_to(cr, point[0], point[1]);
    c.cairo_close_path(cr);
    c.cairo_fill(cr);
}
