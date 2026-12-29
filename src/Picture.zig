//! The picture of a window in the overview. It has a surface of its own, so that River can move and scale it without
//! drawing anything here.
const Picture = @This();

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;

const Decoration = @import("Decoration.zig");
const draw = @import("draw.zig");
const Icons = @import("Icons.zig");
const geometry = @import("geometry.zig");
const Rect = geometry.Rect;
const Window = @import("Window.zig");
const wm = &@import("main.zig").wm;

const log = std.log.scoped(.picture);

const radius = 8;
/// How long a movement takes.
pub const glide_ms = 220;

/// Fast at first and slow at the end.
pub fn ease(part: f64) f64 {
    return 1 - std.math.pow(f64, 1 - part, 3);
}

pub const Place = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    opacity: f64,
    /// The height of the titlebar above it, and how much smaller its text and buttons are.
    bar: f64 = 0,
    zoom: f64 = 1,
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
            .bar = place.bar * (1 - less),
            .zoom = place.zoom * (1 - less),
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

const Crop = struct { part: Rect, w: i32, h: i32, right: *Picture, bottom: *Picture };

/// The colours of the edge come from this column, counted from the right. Most terminals have no text there, and a
/// round corner is almost at its full height.
const edge = 2.5;
/// The colour below the picture comes from this row, counted from the bottom, which is above a round corner.
const above_corner = 16.5;

/// Null after it was closed.
window: ?*Window,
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
/// If set, the picture keeps its size. What does not fit into its place is cut off, and what is missing on the right
/// and at the bottom gets the colours of its edge.
crop: ?Crop = null,
/// How much of the picture is left. This is not for its titlebar.
fade: f64 = 1,
/// The picture of the titlebar, and the width for which it was drawn.
bar: ?*Picture = null,
bar_width: i32 = 0,

/// The picture is below the surface `above`, which is the parent or has the same parent.
pub fn create(window: ?*Window, parent: *wl.Surface, above: *wl.Surface, now: Place) !*Picture {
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

/// Show the titlebar as well.
pub fn addBar(p: *Picture, parent: *wl.Surface) !void {
    p.bar = try create(p.window, parent, parent, p.now);
}

/// Show the part of the buffer in this size, wherever the picture moves.
pub fn keepSize(p: *Picture, parent: *wl.Surface, buffer: *wl.Buffer, part: Rect, w: i32, h: i32) !void {
    const right = try create(null, parent, parent, p.now);
    errdefer right.destroy();
    const bottom = try create(null, parent, parent, p.now);
    for ([_]*Picture{ right, bottom }) |picture| picture.useBuffer(buffer, part);
    p.crop = .{ .part = part, .w = w, .h = h, .right = right, .bottom = bottom };
}

pub fn destroy(p: *Picture) void {
    if (p.bar) |bar| bar.destroy();
    if (p.crop) |crop| {
        crop.right.destroy();
        crop.bottom.destroy();
    }
    if (p.alpha) |alpha| alpha.destroy();
    p.viewport.destroy();
    p.subsurface.destroy();
    p.surface.destroy();
    p.swapchain.deinit();
    wm.gpa.destroy(p);
}

/// Use the small picture, which has the size of the box and is nicer than what River makes of the large one.
pub fn drawSmall(p: *Picture, w: i32, h: i32, opacity: f64) !void {
    const window = p.window orelse return;
    if (p.drawn) |drawn| {
        if (!p.stale and std.meta.eql(drawn, .{ .w = w, .h = h, .opacity = opacity, .generation = wm.generation })) return;
    }
    const canvas = try p.swapchain.next(wm.shm, w, h);
    canvas.clear();
    const box: Rect = .{ .w = w, .h = h };
    drawWindow(canvas, window, box, radius, opacity);
    if (window.picture == null) if ((try wm.icons.get(window.app_id orelse "")).icon) |icon| {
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
    const large = wm.previews.large(p.window orelse return false) orelse return false;
    p.useBuffer(large.buffer, large.part);
    return true;
}

/// Show this part of a buffer.
pub fn useBuffer(p: *Picture, buffer: *wl.Buffer, part: Rect) void {
    p.viewport.setSource(.fromInt(@intCast(part.x)), .fromInt(@intCast(part.y)), .fromInt(@intCast(part.w)), .fromInt(@intCast(part.h)));
    p.surface.attach(buffer, 0, 0);
    p.surface.damageBuffer(0, 0, std.math.maxInt(i32), std.math.maxInt(i32));
    p.drawn = null;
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
    var w: i32 = @max(1, round(p.now.w));
    var h: i32 = @max(1, round(p.now.h));
    if (p.crop) |crop| {
        p.commitEdges(crop, w, h, area);
        w = @min(w, crop.w);
        h = @min(h, crop.h);
        p.viewport.setSource(.fromInt(@intCast(crop.part.x)), .fromInt(@intCast(crop.part.y)), share(crop.part.w, w, crop.w), share(crop.part.h, h, crop.h));
    }
    p.viewport.setDestination(w, h);
    // The small picture is already transparent.
    const opacity = p.fade * p.now.opacity / if (p.drawn) |drawn| drawn.opacity else 1;
    if (p.alpha) |alpha| setOpacity(alpha, opacity);
    p.surface.commit();
    if (p.bar) |bar| p.commitBar(bar, area) catch |err| log.err("no titlebar: {t}", .{err});
}

fn commitEdges(p: *Picture, crop: Crop, w: i32, h: i32, area: Rect) void {
    const part_right: f64 = @floatFromInt(crop.part.right());
    const part_bottom: f64 = @floatFromInt(crop.part.bottom());
    const x: wl.Fixed = .fromDouble(@max(0, part_right - edge));
    const y: wl.Fixed = .fromDouble(@max(0, part_bottom - above_corner));
    // So narrow that River does not mix the colour with the ones next to it.
    const narrow: wl.Fixed = @fromBackingInt(@intCast(1));
    const inner_h = @min(h, crop.h);
    // The first row is transparent in a round corner.
    crop.right.viewport.setSource(x, .fromInt(@intCast(crop.part.y + 1)), narrow, share(crop.part.h - 1, inner_h, crop.h));
    crop.bottom.viewport.setSource(x, y, narrow, narrow);
    const left = round(p.now.x);
    const top = round(p.now.y);
    crop.right.now = .init(.{ .x = left + crop.w, .y = top, .w = w - crop.w, .h = inner_h }, if (w > crop.w) p.now.opacity else 0);
    crop.bottom.now = .init(.{ .x = left, .y = top + crop.h, .w = w, .h = h - crop.h }, if (h > crop.h) p.now.opacity else 0);
    for ([_]*Picture{ crop.right, crop.bottom }) |picture| {
        picture.fade = p.fade;
        picture.commit(area);
    }
}

/// The pixels of a buffer for this part of a length.
fn share(pixels: i32, part: i32, whole: i32) wl.Fixed {
    return .fromDouble(@as(f64, @floatFromInt(pixels)) * @as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(whole)));
}

fn commitBar(p: *Picture, bar: *Picture, area: Rect) !void {
    const frame: geometry.Frame = .{ .border = wm.config().border.width, .title = wm.config().titlebar.height };
    // The titlebar gets longer instead of wider letters.
    const width = @max(1, round(p.now.w / p.now.zoom));
    if (width != p.bar_width) if (p.window) |window| {
        const canvas = try bar.swapchain.next(wm.shm, width + 2 * frame.border, frame.title + frame.border);
        const drawn = if (window.decoration) |decoration| decoration.drawn else null;
        Decoration.drawBar(canvas, window, width, frame, if (drawn) |d| d.focused else true, null);
        canvas.attach(bar.surface);
        p.bar_width = width;
    };
    const border = p.now.zoom * @as(f64, @floatFromInt(frame.border));
    bar.now = .{
        .x = p.now.x - border,
        .y = p.now.y - p.now.bar,
        .w = p.now.w + 2 * border,
        .h = p.now.bar,
        .opacity = if (p.now.bar < 1) 0 else p.now.opacity,
    };
    bar.commit(area);
}

pub fn setOpacity(alpha: *wp.AlphaModifierSurfaceV1, opacity: f64) void {
    alpha.setMultiplier(@intFromFloat(std.math.clamp(opacity, 0, 1) * std.math.maxInt(u32)));
}

pub fn round(value: f64) i32 {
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
