//! The picture of a window in the overview. It has a surface of its own, so that River can move and scale it without
//! drawing anything here.
const Picture = @This();

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;

const draw = @import("draw.zig");
const Icons = @import("Icons.zig");
const Rect = @import("geometry.zig").Rect;
const Window = @import("Window.zig");
const wm = &@import("main.zig").wm;

const radius = 8;

pub const Place = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    opacity: f64,

    pub fn init(box: Rect, opacity: f64) Place {
        return .{
            .x = @floatFromInt(box.x),
            .y = @floatFromInt(box.y),
            .w = @floatFromInt(box.w),
            .h = @floatFromInt(box.h),
            .opacity = opacity,
        };
    }

    /// Invisible and a little smaller, for pictures which appear or disappear.
    pub fn gone(place: Place) Place {
        const less = 0.1;
        return .{
            .x = place.x + place.w * less / 2,
            .y = place.y + place.h * less / 2,
            .w = place.w * (1 - less),
            .h = place.h * (1 - less),
            .opacity = 0,
        };
    }

    fn between(a: Place, b: Place, part: f64) Place {
        var result: Place = undefined;
        inline for (@typeInfo(Place).@"struct".field_names) |name| {
            @field(result, name) = std.math.lerp(@field(a, name), @field(b, name), part);
        }
        return result;
    }
};

window: *Window,
surface: *wl.Surface,
subsurface: *wl.Subsurface,
viewport: *wp.Viewport,
/// Null if the compositor cannot do this, then nothing moves.
alpha: ?*wp.AlphaModifierSurfaceV1,
swapchain: draw.Swapchain = .{},
/// Where it is, in the global coordinate space.
now: Place,
from: Place = undefined,
to: Place = undefined,
/// How it was drawn the last time.
drawn: ?struct { w: i32, h: i32, opacity: f64, generation: u32 } = null,
/// There is a newer picture.
stale: bool = false,
/// It is still needed.
used: bool = true,

/// The picture is below the surface `above`, which has the same parent.
pub fn create(window: *Window, parent: *wl.Surface, above: *wl.Surface, now: Place) !*Picture {
    const p = try wm.gpa.create(Picture);
    errdefer wm.gpa.destroy(p);
    const surface = try wm.compositor.createSurface();
    // The pointer is always on the parent.
    const nowhere = try wm.compositor.createRegion();
    defer nowhere.destroy();
    surface.setInputRegion(nowhere);
    p.* = .{
        .window = window,
        .surface = surface,
        .subsurface = try wm.subcompositor.getSubsurface(surface, parent),
        .viewport = try wm.viewporter.getViewport(surface),
        .alpha = if (wm.alpha_modifier) |alpha| try alpha.getSurface(surface) else null,
        .now = now,
    };
    p.subsurface.placeBelow(above);
    return p;
}

pub fn destroy(p: *Picture) void {
    if (p.alpha) |alpha| alpha.destroy();
    p.viewport.destroy();
    p.subsurface.destroy();
    p.surface.destroy();
    p.swapchain.deinit();
    wm.gpa.destroy(p);
}

/// Use the small picture, which has the size of the box and is nicer than what River makes of the large one.
pub fn drawSmall(p: *Picture, w: i32, h: i32, opacity: f64) !void {
    if (p.drawn) |drawn| {
        if (!p.stale and std.meta.eql(drawn, .{ .w = w, .h = h, .opacity = opacity, .generation = wm.generation })) return;
    }
    const canvas = try p.swapchain.next(wm.shm, w, h);
    canvas.clear();
    const box: Rect = .{ .w = w, .h = h };
    drawWindow(canvas, p.window, box, radius, opacity);
    if (p.window.picture == null) if ((try wm.icons.get(p.window.app_id orelse "")).icon) |icon| {
        const size: Rect = .{ .w = Icons.size, .h = Icons.size };
        canvas.image(icon, size.centeredIn(box), 0, 1);
    };
    p.viewport.setSource(.fromInt(-1), .fromInt(-1), .fromInt(-1), .fromInt(-1));
    canvas.attach(p.surface);
    p.drawn = .{ .w = w, .h = h, .opacity = opacity, .generation = wm.generation };
    p.stale = false;
}

/// Use the picture in its full size, which looks like the window itself. Returns false if there is none.
pub fn useLarge(p: *Picture) bool {
    const large = wm.previews.large(p.window) orelse return false;
    p.viewport.setSource(
        .fromInt(@intCast(large.part.x)),
        .fromInt(@intCast(large.part.y)),
        .fromInt(@intCast(large.part.w)),
        .fromInt(@intCast(large.part.h)),
    );
    p.surface.attach(large.buffer, 0, 0);
    p.surface.damageBuffer(0, 0, std.math.maxInt(i32), std.math.maxInt(i32));
    p.drawn = null;
    return true;
}

/// Stay at `to`.
pub fn settle(p: *Picture) !void {
    p.now = p.to;
    try p.drawSmall(round(p.to.w), round(p.to.h), p.to.opacity);
}

/// Set the place between `from` and `to`.
pub fn advance(p: *Picture, part: f64) void {
    p.now = p.from.between(p.to, part);
}

/// Show the picture where it is now. This takes effect with the next commit of the parent.
pub fn commit(p: *Picture, area: Rect) void {
    p.subsurface.setPosition(round(p.now.x) - area.x, round(p.now.y) - area.y);
    p.viewport.setDestination(@max(1, round(p.now.w)), @max(1, round(p.now.h)));
    // The small picture is already transparent.
    const opacity = p.now.opacity / if (p.drawn) |drawn| drawn.opacity else 1;
    if (p.alpha) |alpha| setOpacity(alpha, opacity);
    p.surface.commit();
}

pub fn setOpacity(alpha: *wp.AlphaModifierSurfaceV1, opacity: f64) void {
    alpha.setMultiplier(@intFromFloat(std.math.clamp(opacity, 0, 1) * std.math.maxInt(u32)));
}

fn round(value: f64) i32 {
    return @intFromFloat(@round(value));
}

/// The last picture of a window, or a plain box.
pub fn drawWindow(canvas: *draw.Canvas, window: *const Window, box: Rect, corner: f64, opacity: f64) void {
    if (window.picture) |picture| {
        canvas.image(picture, box, corner, opacity);
    } else canvas.roundRect(wm.config().switcher.selected_bg, box, corner);
}

test "places between two others" {
    const a: Place = .init(.{ .x = 0, .y = 100, .w = 200, .h = 100 }, 1);
    const b: Place = .init(.{ .x = 100, .y = 0, .w = 100, .h = 50 }, 0.5);
    try std.testing.expectEqual(a, a.between(b, 0));
    try std.testing.expectEqual(b, a.between(b, 1));
    try std.testing.expectEqual(Place.init(.{ .x = 50, .y = 50, .w = 150, .h = 75 }, 0.75), a.between(b, 0.5));
}
