//! The shadow around a window. Twelve surfaces lie around the frame, so that
//! nothing is drawn behind a translucent window. They show parts of an image
//! which all windows share: the corners as they are, and the edges stretched to
//! the size of the window.
//!
//! The layers and their strength follow Cutefish: cutefish-compositor,
//! src/decoration/decoration_theme.h, Copyright 2026 Reion Wong, BSD-3-Clause.
const Shadow = @This();

const std = @import("std");
const c = @import("c");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const river = wayland.client.river;

const draw = @import("draw.zig");
const Rect = @import("geometry.zig").Rect;
const Window = @import("Window.zig");
const wm = &@import("main.zig").wm;

const Level = enum { active, inactive };
const part_count = 12;

pieces: [part_count]Piece,
drawn: ?Drawn = null,

const Drawn = struct { frame: Rect, level: Level, generation: u32 };

const Piece = struct {
    surface: *wl.Surface,
    decoration: *river.DecorationV1,
    viewport: *wp.Viewport,

    fn hide(piece: Piece) void {
        piece.decoration.syncNextCommit();
        piece.surface.attach(null, 0, 0);
        piece.surface.commit();
    }
};

pub fn create(window: *Window) !Shadow {
    // Clicks go through the shadow.
    const nowhere = try wm.compositor.createRegion();
    defer nowhere.destroy();
    var s: Shadow = .{ .pieces = undefined };
    for (&s.pieces) |*piece| {
        const surface = try wm.compositor.createSurface();
        surface.setInputRegion(nowhere);
        piece.* = .{
            .surface = surface,
            .decoration = try window.obj.getDecorationBelow(surface),
            .viewport = try wm.viewporter.getViewport(surface),
        };
    }
    return s;
}

pub fn destroy(s: *Shadow) void {
    for (s.pieces) |piece| {
        piece.viewport.destroy();
        piece.decoration.destroy();
        piece.surface.destroy();
    }
}

/// Must be called during a render sequence, after the window has its size.
pub fn render(s: *Shadow, window: *const Window) !void {
    const shape: Shape = .{ .size = wm.config().shadow.size };
    const want: ?Drawn = if (shape.size == 0 or window.fullscreen or window.placement == .maximized) null else .{
        .frame = window.frame().outer(.{ .w = window.w, .h = window.h }),
        .level = if (window.isActive()) .active else .inactive,
        .generation = wm.generation,
    };
    if (std.meta.eql(s.drawn, want)) return;
    const new = want orelse {
        for (s.pieces) |piece| piece.hide();
        s.drawn = null;
        return;
    };
    const buffers = try wm.shadow_images.get(new.level);
    for (s.pieces, buffers, shape.imageParts(), shape.parts(new.frame.w, new.frame.h)) |piece, buffer, whole, part| {
        if (part.dst.w == 0 or part.dst.h == 0) {
            piece.hide();
            continue;
        }
        piece.decoration.setOffset(new.frame.x + part.dst.x, new.frame.y + part.dst.y);
        piece.viewport.setSource(
            .fromInt(@intCast(part.src.x - whole.src.x)),
            .fromInt(@intCast(part.src.y - whole.src.y)),
            .fromInt(@intCast(part.src.w)),
            .fromInt(@intCast(part.src.h)),
        );
        piece.viewport.setDestination(part.dst.w, part.dst.h);
        piece.decoration.syncNextCommit();
        piece.surface.attach(buffer, 0, 0);
        piece.surface.damageBuffer(0, 0, whole.src.w, whole.src.h);
        piece.surface.commit();
    }
    s.drawn = new;
}

/// The images for all windows, made when they are needed first.
pub const Images = struct {
    buffers: std.EnumArray(Level, ?[part_count]*wl.Buffer) = .initFill(null),
    generation: u32 = 0,

    fn get(images: *Images, level: Level) ![part_count]*wl.Buffer {
        if (images.generation != wm.generation) {
            for (&images.buffers.values) |*slot| {
                if (slot.*) |buffers| for (buffers) |buffer| buffer.destroy();
                slot.* = null;
            }
            images.generation = wm.generation;
        }
        const slot = images.buffers.getPtr(level);
        if (slot.* == null) {
            const config = &wm.config().shadow;
            slot.* = try drawImage(.{ .size = config.size }, switch (level) {
                .active => config.active,
                .inactive => config.inactive,
            });
        }
        return slot.*.?;
    }
};

/// Every buffer is a view of one part of the same image.
fn drawImage(shape: Shape, strength: f64) ![part_count]*wl.Buffer {
    const image_size = shape.frame() + 2 * shape.reach();
    const stride = image_size * 4;
    // One more row, because the last row of a view ends after the row of the image.
    const shared = try draw.allocateShared(@intCast(stride * (image_size + 1)));
    defer shared.close();
    const pixels = std.mem.bytesAsSlice(u32, shared.memory);
    const pool = try wm.shm.createPool(shared.fd, @intCast(shared.memory.len));
    defer pool.destroy();

    var buffers: [part_count]*wl.Buffer = undefined;
    for (&buffers, shape.imageParts()) |*buffer, part| {
        const left = part.src.x + shape.reach();
        const top = part.src.y + shape.top();
        var y: i32 = 0;
        while (y < part.src.h) : (y += 1) {
            var x: i32 = 0;
            while (x < part.src.w) : (x += 1) {
                const opacity = shape.opacity(strength, shape.frame(), shape.frame(), part.src.x + x, part.src.y + y);
                const alpha: u32 = @intFromFloat(@round(opacity * 255));
                pixels[@intCast((top + y) * image_size + left + x)] = alpha << 24;
            }
        }
        buffer.* = try pool.createBuffer(top * stride + left * 4, part.src.w, part.src.h, stride, .argb8888);
    }
    return buffers;
}

/// A part of the shadow. `src` is relative to the frame in the image, `dst` to
/// the frame of the window.
const Part = struct { src: Rect, dst: Rect };

/// The sizes which follow from the blur.
const Shape = struct {
    size: i32,

    fn offset(s: Shape) i32 {
        return @divTrunc(s.size * 7 + 6, 12);
    }

    /// Distance from the shadow box at which nothing is visible any more.
    fn reach(s: Shape) i32 {
        return 3 * s.size + 2;
    }

    fn top(s: Shape) i32 {
        return s.reach() - s.offset();
    }

    fn bottom(s: Shape) i32 {
        return s.reach() + s.offset();
    }

    /// Distance from a corner along the frame after which the shadow is even.
    fn corner(s: Shape) i32 {
        return s.bottom();
    }

    /// Width and height of the frame in the image.
    fn frame(s: Shape) i32 {
        return 2 * s.corner() + 1;
    }

    fn imageParts(s: Shape) [part_count]Part {
        return s.parts(s.frame(), s.frame());
    }

    fn parts(s: Shape, w: i32, h: i32) [part_count]Part {
        const r = s.reach();
        const n = s.frame();
        var result: [part_count]Part = undefined;
        for (s.split(w, r), s.split(h, 0), 0..) |column, row, i| {
            result[4 * i ..][0..4].* = .{
                column.with(.{ .at = -s.top(), .len = s.top(), .from = -s.top(), .from_len = s.top() }),
                column.with(.{ .at = h, .len = s.bottom(), .from = n, .from_len = s.bottom() }),
                (Span{ .at = -r, .len = r, .from = -r, .from_len = r }).with(row),
                (Span{ .at = w, .len = r, .from = n, .from_len = r }).with(row),
            };
        }
        return result;
    }

    /// Split one side of the frame into a corner, an even part and a corner.
    /// The corners of a small frame meet in the middle.
    fn split(s: Shape, length: i32, beyond: i32) [3]Span {
        const first = @min(s.corner(), @divTrunc(length + 1, 2));
        const last = @min(s.corner(), @divTrunc(length, 2));
        return .{
            .{ .at = -beyond, .len = beyond + first, .from = -beyond, .from_len = beyond + first },
            .{ .at = first, .len = length - first - last, .from = s.corner(), .from_len = 1 },
            .{ .at = length - last, .len = last + beyond, .from = s.frame() - last, .from_len = last + beyond },
        };
    }

    /// Opacity of the shadow of a frame at a pixel, relative to the frame.
    fn opacity(s: Shape, strength: f64, w: i32, h: i32, x: i32, y: i32) f64 {
        const size: f64 = @floatFromInt(s.size);
        // Blur, distance down, opacity.
        const layers = [_][3]f64{
            .{ size, @floatFromInt(s.offset()), 0.22 },
            .{ size * 0.375, @floatFromInt(@divTrunc(s.offset() + 1, 2)), 0.15 },
            .{ 1.5, 1, 0.16 },
        };
        const px = @as(f64, @floatFromInt(x)) + 0.5;
        const py = @as(f64, @floatFromInt(y)) + 0.5;
        var light: f64 = 1;
        for (layers) |layer| {
            const sigma, const down, const alpha = layer;
            light *= 1 - @min(1, alpha * strength) * blurred(px, w, sigma) * blurred(py - down, h, sigma);
        }
        return 1 - light;
    }
};

const Span = struct {
    at: i32,
    len: i32,
    from: i32,
    from_len: i32,

    fn with(column: Span, row: Span) Part {
        return .{
            .src = .{ .x = column.from, .y = row.from, .w = column.from_len, .h = row.from_len },
            .dst = .{ .x = column.at, .y = row.at, .w = column.len, .h = row.len },
        };
    }
};

/// Value of a gaussian blurred line from 0 to `length`.
fn blurred(at: f64, length: i32, sigma: f64) f64 {
    const scale = 1 / (sigma * std.math.sqrt2);
    return (c.erf(at * scale) - c.erf((at - @as(f64, @floatFromInt(length))) * scale)) / 2;
}

test "the parts surround the frame without gaps or overlaps" {
    const shape: Shape = .{ .size = 24 };
    const r = shape.reach();
    for ([_][2]i32{ .{ 400, 300 }, .{ 177, 177 }, .{ 176, 100 }, .{ 61, 40 }, .{ 1, 1 } }) |size| {
        const w, const h = size;
        const columns: usize = @intCast(w + 2 * r);
        const count = try std.testing.allocator.alloc(u8, columns * @as(usize, @intCast(h + 2 * r)));
        defer std.testing.allocator.free(count);
        @memset(count, 0);
        for (shape.parts(w, h)) |part| {
            var y = part.dst.y;
            while (y < part.dst.bottom()) : (y += 1) {
                var x = part.dst.x;
                while (x < part.dst.right()) : (x += 1) {
                    count[@as(usize, @intCast(y + shape.top())) * columns + @as(usize, @intCast(x + r))] += 1;
                }
            }
        }
        for (count, 0..) |n, i| {
            const x = @as(i32, @intCast(i % columns)) - r;
            const y = @as(i32, @intCast(i / columns)) - shape.top();
            const inside = x >= 0 and x < w and y >= 0 and y < h;
            try std.testing.expectEqual(@as(u8, if (inside) 0 else 1), n);
        }
    }
}

test "stretched parts look like the shadow of the whole frame" {
    const shape: Shape = .{ .size = 24 };
    for (shape.parts(400, 300)) |part| {
        var y = part.dst.y;
        while (y < part.dst.bottom()) : (y += 1) {
            var x = part.dst.x;
            while (x < part.dst.right()) : (x += 1) {
                const from_x = if (part.src.w == part.dst.w) part.src.x + x - part.dst.x else part.src.x;
                const from_y = if (part.src.h == part.dst.h) part.src.y + y - part.dst.y else part.src.y;
                const expected = shape.opacity(1, 400, 300, x, y);
                const found = shape.opacity(1, shape.frame(), shape.frame(), from_x, from_y);
                try std.testing.expectApproxEqAbs(expected, found, 0.5 / 255.0);
            }
        }
    }
}

test "the shadow is strongest below the frame and ends where the parts end" {
    const shape: Shape = .{ .size = 24 };
    const above = shape.opacity(1, 400, 300, 200, -1);
    const below = shape.opacity(1, 400, 300, 200, 300);
    try std.testing.expect(below > above and above > 0.1);
    try std.testing.expect(shape.opacity(0.55, 400, 300, 200, 300) < 0.6 * below);
    try std.testing.expect(shape.opacity(1, 400, 300, 200, -shape.top()) < 0.5 / 255.0);
    try std.testing.expect(shape.opacity(1, 400, 300, 200, 299 + shape.bottom()) < 0.5 / 255.0);
}
