//! Pure window geometry. Nothing in here talks to Wayland.
const std = @import("std");

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn right(r: Rect) i32 {
        return r.x + r.w;
    }

    pub fn bottom(r: Rect) i32 {
        return r.y + r.h;
    }

    pub fn centerX(r: Rect) i32 {
        return r.x + @divTrunc(r.w, 2);
    }

    pub fn centerY(r: Rect) i32 {
        return r.y + @divTrunc(r.h, 2);
    }

    pub fn contains(r: Rect, x: i32, y: i32) bool {
        return x >= r.x and x < r.right() and y >= r.y and y < r.bottom();
    }

    /// Shrink the rectangle to the area if it is too large, then move it inside.
    pub fn fitInto(r: Rect, area: Rect) Rect {
        const w = @min(r.w, area.w);
        const h = @min(r.h, area.h);
        return .{
            .x = std.math.clamp(r.x, area.x, area.right() - w),
            .y = std.math.clamp(r.y, area.y, area.bottom() - h),
            .w = w,
            .h = h,
        };
    }

    pub fn centeredIn(r: Rect, area: Rect) Rect {
        return .{
            .x = area.x + @divTrunc(area.w - r.w, 2),
            .y = area.y + @divTrunc(area.h - r.h, 2),
            .w = r.w,
            .h = r.h,
        };
    }
};

pub const Direction = enum { left, down, up, right };

pub const Placement = enum {
    floating,
    maximized,
    left,
    right,
    top_left,
    top_right,
    bottom_left,
    bottom_right,
};

/// Space the window manager draws around the content of a window.
pub const Frame = struct {
    border: i32 = 0,
    title: i32 = 0,

    pub fn content(f: Frame, r: Rect) Rect {
        return .{
            .x = r.x + f.border,
            .y = r.y + f.border + f.title,
            .w = @max(1, r.w - 2 * f.border),
            .h = @max(1, r.h - 2 * f.border - f.title),
        };
    }

    pub fn outer(f: Frame, inner: Rect) Rect {
        return .{
            .x = inner.x - f.border,
            .y = inner.y - f.border - f.title,
            .w = inner.w + 2 * f.border,
            .h = inner.h + 2 * f.border + f.title,
        };
    }
};

/// The outer rectangle for a window which is not floating.
pub fn placementRect(area: Rect, placement: Placement, gap: i32) Rect {
    if (placement == .maximized or placement == .floating) return area;
    const half_w = @divTrunc(area.w - 3 * gap, 2);
    const half_h = @divTrunc(area.h - 3 * gap, 2);
    const full_h = area.h - 2 * gap;
    const x_right = area.x + 2 * gap + half_w;
    const y_bottom = area.y + 2 * gap + half_h;
    const x = switch (placement) {
        .right, .top_right, .bottom_right => x_right,
        else => area.x + gap,
    };
    return switch (placement) {
        .left, .right => .{ .x = x, .y = area.y + gap, .w = half_w, .h = full_h },
        .top_left, .top_right => .{ .x = x, .y = area.y + gap, .w = half_w, .h = half_h },
        .bottom_left, .bottom_right => .{ .x = x, .y = y_bottom, .w = half_w, .h = half_h },
        .floating, .maximized => unreachable,
    };
}

/// The placement after pressing an arrow key. Null means minimize.
pub fn nextPlacement(current: Placement, dir: Direction) ?Placement {
    return switch (dir) {
        .left => switch (current) {
            .floating, .maximized, .left => .left,
            .right => .floating,
            .top_left, .top_right => .top_left,
            .bottom_left, .bottom_right => .bottom_left,
        },
        .right => switch (current) {
            .floating, .maximized, .right => .right,
            .left => .floating,
            .top_left, .top_right => .top_right,
            .bottom_left, .bottom_right => .bottom_right,
        },
        .up => switch (current) {
            .floating, .maximized, .top_left, .top_right => .maximized,
            .left => .top_left,
            .right => .top_right,
            .bottom_left => .left,
            .bottom_right => .right,
        },
        .down => switch (current) {
            .maximized => .floating,
            .left => .bottom_left,
            .right => .bottom_right,
            .top_left => .left,
            .top_right => .right,
            .floating, .bottom_left, .bottom_right => null,
        },
    };
}

/// The placement for a window dropped with the pointer at the edge of an output.
pub fn dropPlacement(output: Rect, x: i32, y: i32, threshold: i32) ?Placement {
    if (!output.contains(x, y)) return null;
    const upper = y < output.y + @divTrunc(output.h, 4);
    const lower = y >= output.bottom() - @divTrunc(output.h, 4);
    if (x < output.x + threshold) return if (upper) .top_left else if (lower) .bottom_left else .left;
    if (x >= output.right() - threshold) return if (upper) .top_right else if (lower) .bottom_right else .right;
    if (y < output.y + threshold) return .maximized;
    return null;
}

/// Index of the closest candidate in the given direction.
pub fn nearest(from: Rect, candidates: []const Rect, dir: Direction) ?usize {
    var best: ?usize = null;
    var best_score: i64 = std.math.maxInt(i64);
    for (candidates, 0..) |r, i| {
        const dx: i64 = r.centerX() - from.centerX();
        const dy: i64 = r.centerY() - from.centerY();
        const along: i64 = switch (dir) {
            .left => -dx,
            .right => dx,
            .up => -dy,
            .down => dy,
        };
        if (along <= 0) continue;
        const across: i64 = @intCast(@abs(if (dir == .left or dir == .right) dy else dx));
        const score = along + 2 * across;
        if (score < best_score) {
            best_score = score;
            best = i;
        }
    }
    return best;
}

pub const Edges = struct {
    left: bool = false,
    right: bool = false,
    top: bool = false,
    bottom: bool = false,
};

pub const Limits = struct {
    min_w: i32 = 0,
    min_h: i32 = 0,
    max_w: i32 = 0,
    max_h: i32 = 0,

    /// A limit of 0 means that the window has no preference.
    pub fn clampW(l: Limits, w: i32) i32 {
        const lo = @max(l.min_w, 48);
        return if (l.max_w > 0) std.math.clamp(w, lo, @max(lo, l.max_w)) else @max(w, lo);
    }

    pub fn clampH(l: Limits, h: i32) i32 {
        const lo = @max(l.min_h, 32);
        return if (l.max_h > 0) std.math.clamp(h, lo, @max(lo, l.max_h)) else @max(h, lo);
    }
};

/// Resize by dragging the given edges. The opposite edges do not move.
pub fn resize(start: Rect, edges: Edges, dx: i32, dy: i32, limits: Limits) Rect {
    const w = limits.clampW(start.w + if (edges.left) -dx else if (edges.right) dx else 0);
    const h = limits.clampH(start.h + if (edges.top) -dy else if (edges.bottom) dy else 0);
    return .{
        .x = if (edges.left) start.right() - w else start.x,
        .y = if (edges.top) start.bottom() - h else start.y,
        .w = w,
        .h = h,
    };
}

const expectEqual = std.testing.expectEqual;
const screen: Rect = .{ .x = 0, .y = 30, .w = 1920, .h = 1050 };

test "fitInto keeps windows inside the area" {
    try expectEqual(Rect{ .x = 0, .y = 30, .w = 100, .h = 100 }, (Rect{ .x = -50, .y = 0, .w = 100, .h = 100 }).fitInto(screen));
    try expectEqual(screen, (Rect{ .x = 5, .y = 5, .w = 5000, .h = 5000 }).fitInto(screen));
}

test "halves and quarters fill the area with equal gaps" {
    const l = placementRect(screen, .left, 10);
    const r = placementRect(screen, .right, 10);
    try expectEqual(10, l.x - screen.x);
    try expectEqual(10, r.x - l.right());
    try expectEqual(10, screen.right() - r.right());
    const tl = placementRect(screen, .top_left, 10);
    const bl = placementRect(screen, .bottom_left, 10);
    try expectEqual(10, bl.y - tl.bottom());
    try expectEqual(10, screen.bottom() - bl.bottom());
    try expectEqual(screen, placementRect(screen, .maximized, 10));
}

test "frame content and outer are inverse" {
    const f: Frame = .{ .border = 2, .title = 28 };
    try expectEqual(screen, f.outer(f.content(screen)));
}

test "arrow keys walk through placements" {
    try expectEqual(.maximized, nextPlacement(.floating, .up).?);
    try expectEqual(.floating, nextPlacement(.maximized, .down).?);
    try expectEqual(null, nextPlacement(.floating, .down));
    try expectEqual(.top_left, nextPlacement(.left, .up).?);
    try expectEqual(.floating, nextPlacement(.left, .right).?);
}

test "dropping at screen edges" {
    try expectEqual(.maximized, dropPlacement(screen, 900, 31, 8).?);
    try expectEqual(.left, dropPlacement(screen, 2, 500, 8).?);
    try expectEqual(.bottom_right, dropPlacement(screen, 1919, 1070, 8).?);
    try expectEqual(null, dropPlacement(screen, 900, 500, 8));
}

test "nearest prefers windows straight ahead" {
    const from: Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    const candidates = [_]Rect{
        .{ .x = -100, .y = 0, .w = 10, .h = 10 },
        .{ .x = 50, .y = 200, .w = 10, .h = 10 },
        .{ .x = 100, .y = 0, .w = 10, .h = 10 },
    };
    try expectEqual(2, nearest(from, &candidates, .right).?);
    try expectEqual(0, nearest(from, &candidates, .left).?);
    try expectEqual(null, nearest(from, &candidates, .up));
}

test "resize anchors the opposite edge" {
    const start: Rect = .{ .x = 100, .y = 100, .w = 400, .h = 300 };
    const r = resize(start, .{ .left = true, .top = true }, 50, -20, .{});
    try expectEqual(Rect{ .x = 150, .y = 80, .w = 350, .h = 320 }, r);
    const limited = resize(start, .{ .left = true }, 390, 0, .{ .min_w = 200 });
    try expectEqual(start.right(), limited.right());
    try expectEqual(200, limited.w);
}
