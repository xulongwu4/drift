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

    pub fn overlaps(a: Rect, b: Rect) bool {
        return a.x < b.right() and b.x < a.right() and a.y < b.bottom() and b.y < a.bottom();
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

    /// The smallest rectangle with both in it.
    pub fn including(a: Rect, b: Rect) Rect {
        const x = @min(a.x, b.x);
        const y = @min(a.y, b.y);
        return .{ .x = x, .y = y, .w = @max(a.right(), b.right()) - x, .h = @max(a.bottom(), b.bottom()) - y };
    }
};

/// Make the area in which a window slides large enough for its part on another output. If that is a good part of the
/// window, it crosses the whole width of the output, otherwise only the edge of the window is visible there.
pub fn growSlide(area: Rect, window: Rect, output: Rect) Rect {
    const x = @max(window.x, output.x);
    const y = @max(window.y, output.y);
    const w = @min(window.right(), output.right()) - x;
    const h = @min(window.bottom(), output.bottom()) - y;
    if (w <= 0 or h <= 0) return area;
    const whole = w * 4 >= window.w;
    return area.including(.{
        .x = if (whole) output.x else x,
        .y = y,
        .w = if (whole) output.w else w,
        .h = h,
    });
}

/// The place of an output: where it is, or to the right of the others if it overlaps one of them.
pub fn besideOthers(output: Rect, others: []const Rect) Rect {
    var rightmost: Rect = .{};
    var free = true;
    for (others) |other| {
        if (output.overlaps(other)) free = false;
        if (other.right() > rightmost.right()) rightmost = other;
    }
    return if (free) output else .{ .x = rightmost.right(), .y = rightmost.y, .w = output.w, .h = output.h };
}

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

/// Put windows next to each other in rows, as large as possible and roughly where they are now. Below each of
/// them stays room for its title. The rectangles of the windows are replaced by the new ones.
pub fn spread(gpa: std.mem.Allocator, windows: []Rect, area: Rect, gap: i32, title: i32) !void {
    if (windows.len == 0) return;
    const items = try gpa.alloc(Item, windows.len);
    defer gpa.free(items);
    for (items, windows) |*item, *window| {
        // Small windows shrink less than large ones, otherwise nothing in them can be recognised.
        const part = @min(1, float(window.h) / float(@max(1, area.h)));
        item.* = .{ .window = window, .from = window.*, .weight = 1.5 - part / 2 };
    }
    std.mem.sort(Item, items, {}, Item.isAbove);

    var best: f64 = 0;
    var best_rows: usize = 1;
    for (1..windows.len + 1) |rows| {
        const scale = assignRows(items, rows, area, gap, title);
        if (scale <= best) continue;
        best = scale;
        best_rows = rows;
    }
    _ = assignRows(items, best_rows, area, gap, title);

    var height: i32 = -gap;
    var rows: Rows = .{ .items = items };
    while (rows.next()) |row| {
        std.mem.sort(Item, row, {}, Item.isLeftOf);
        var tallest: i32 = 0;
        for (row) |item| {
            const size = item.scaled(best);
            item.window.* = size;
            tallest = @max(tallest, size.h);
        }
        height += tallest + title + gap;
    }
    var y = area.y + @divTrunc(area.h - height, 2);
    rows = .{ .items = items };
    while (rows.next()) |row| {
        var width: i32 = -gap;
        var tallest: i32 = 0;
        for (row) |item| {
            width += item.window.w + gap;
            tallest = @max(tallest, item.window.h);
        }
        var x = area.x + @divTrunc(area.w - width, 2);
        for (row) |item| {
            item.window.x = x;
            item.window.y = y + @divTrunc(tallest - item.window.h, 2);
            x += item.window.w + gap;
        }
        y += tallest + title + gap;
    }
}

/// A window in `spread`.
const Item = struct {
    window: *Rect,
    from: Rect,
    weight: f64,
    row: usize = 0,

    fn isAbove(_: void, a: Item, b: Item) bool {
        return a.from.centerY() < b.from.centerY();
    }

    fn isLeftOf(_: void, a: Item, b: Item) bool {
        return a.from.centerX() < b.from.centerX();
    }

    /// Never larger than the window.
    fn scaled(item: Item, scale: f64) Rect {
        const factor = @min(1, item.weight * scale);
        return .{
            .w = @max(1, @as(i32, @intFromFloat(float(item.from.w) * factor))),
            .h = @max(1, @as(i32, @intFromFloat(float(item.from.h) * factor))),
        };
    }
};

const Rows = struct {
    items: []Item,

    fn next(rows: *Rows) ?[]Item {
        if (rows.items.len == 0) return null;
        const end = for (rows.items, 0..) |item, i| {
            if (item.row != rows.items[0].row) break i;
        } else rows.items.len;
        defer rows.items = rows.items[end..];
        return rows.items[0..end];
    }
};

/// Divide the windows, which are sorted from top to bottom, into rows of about the same width. Returns the scale at
/// which they fit into the area.
fn assignRows(items: []Item, count: usize, area: Rect, gap: i32, title: i32) f64 {
    var total: f64 = 0;
    for (items) |item| total += float(item.from.w) * item.weight;
    const share = total / @as(f64, @floatFromInt(count));
    var before: f64 = 0;
    for (items) |*item| {
        const width = float(item.from.w) * item.weight;
        item.row = @min(count - 1, @as(usize, @intFromFloat((before + width / 2) / share)));
        before += width;
    }

    var scale: f64 = 1;
    var heights: f64 = 0;
    var room = area.h + gap;
    var rows: Rows = .{ .items = items };
    while (rows.next()) |row| {
        var width: f64 = 0;
        var tallest: f64 = 0;
        for (row) |item| {
            width += float(item.from.w) * item.weight;
            tallest = @max(tallest, float(item.from.h) * item.weight);
        }
        scale = @min(scale, float(area.w - gap * @as(i32, @intCast(row.len - 1))) / width);
        heights += tallest;
        room -= gap + title;
    }
    return @max(0.001, @min(scale, float(room) / heights));
}

fn float(value: i32) f64 {
    return @floatFromInt(value);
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

test "a window next to an output does not overlap it" {
    try std.testing.expect(screen.overlaps(.{ .x = -99, .y = 100, .w = 100, .h = 100 }));
    try std.testing.expect(!screen.overlaps(.{ .x = -100, .y = 100, .w = 100, .h = 100 }));
    try std.testing.expect(!screen.overlaps(.{ .x = 100, .y = -70, .w = 100, .h = 100 }));
    try std.testing.expect(!screen.overlaps(.{ .x = 1920, .y = 1080, .w = 100, .h = 100 }));
}

test besideOthers {
    const others = [_]Rect{ .{ .x = 1080, .w = 2560, .h = 1440 }, .{ .w = 1080, .h = 1920 } };
    // It stays where it is free, also directly beside another one.
    const free: Rect = .{ .x = 1080, .y = 1440, .w = 2560, .h = 1440 };
    try std.testing.expectEqual(free, besideOthers(free, &others));
    try std.testing.expectEqual(free, besideOthers(free, &.{}));
    // One pixel is enough to move it.
    try std.testing.expectEqual(
        Rect{ .x = 3640, .w = 1280, .h = 720 },
        besideOthers(.{ .x = 1079, .y = 1919, .w = 1280, .h = 720 }, &others),
    );
    // It is at the top of the one on the right.
    try std.testing.expectEqual(
        Rect{ .x = 3640, .y = 1440, .w = 1280, .h = 720 },
        besideOthers(.{ .w = 1280, .h = 720 }, &.{ others[1], free }),
    );
}

test "a window slides on all outputs which it is on" {
    const left: Rect = .{ .w = 1080, .h = 1920 };
    const top: Rect = .{ .x = 1080, .w = 2560, .h = 1440 };
    const below: Rect = .{ .x = 1080, .y = 1440, .w = 2560, .h = 1440 };
    const inside: Rect = .{ .x = 1200, .y = 100, .w = 800, .h = 600 };
    try expectEqual(top, growSlide(growSlide(top, inside, left), inside, below));
    const high: Rect = .{ .x = 1200, .y = 1000, .w = 800, .h = 600 };
    try expectEqual(Rect{ .x = 1080, .w = 2560, .h = 1600 }, growSlide(top, high, below));
    const wide: Rect = .{ .x = 600, .y = 100, .w = 1000, .h = 600 };
    try expectEqual(Rect{ .w = 3640, .h = 1440 }, growSlide(top, wide, left));
    try expectEqual(Rect{ .w = 3640, .h = 1920 }, growSlide(left, wide, top));
    const edge: Rect = .{ .x = 100, .y = 100, .w = 1000, .h = 600 };
    try expectEqual(Rect{ .w = 1100, .h = 1920 }, growSlide(left, edge, top));
}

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

fn testSpread(comptime n: usize, windows: [n]Rect, area: Rect) ![n]Rect {
    var result = windows;
    try spread(std.testing.allocator, &result, area, 20, 30);
    for (result, 0..) |a, i| {
        // Everything is inside of the area, with its title, and nothing overlaps.
        try std.testing.expect(a.x >= area.x and a.right() <= area.right());
        try std.testing.expect(a.y >= area.y and a.bottom() + 30 <= area.bottom());
        try std.testing.expect(a.w <= windows[i].w and a.h <= windows[i].h);
        for (result[0..i]) |b| {
            const beside = a.x >= b.right() + 20 or b.x >= a.right() + 20;
            const below = a.y >= b.bottom() + 50 or b.y >= a.bottom() + 50;
            try std.testing.expect(beside or below);
        }
    }
    return result;
}

test "spread windows are beside each other" {
    const area: Rect = .{ .x = 1080, .y = 1440, .w = 2560, .h = 1200 };
    // A single small window keeps its size.
    const one = try testSpread(1, .{.{ .x = 1100, .y = 1500, .w = 400, .h = 300 }}, area);
    try std.testing.expectEqual(Rect{ .x = 2160, .y = 1875, .w = 400, .h = 300 }, one[0]);

    // The one on the right stays on the right, although it is the first.
    const two = try testSpread(2, .{
        .{ .x = 2400, .y = 1500, .w = 1200, .h = 1000 },
        .{ .x = 1100, .y = 1500, .w = 1200, .h = 1000 },
    }, area);
    try std.testing.expect(two[1].right() < two[0].x);
    try std.testing.expectEqual(two[0].y, two[1].y);

    // Covered windows of the same place and size.
    _ = try testSpread(9, @splat(.{ .x = 1100, .y = 1500, .w = 1300, .h = 1100 }), area);
    // The wide window is above the others.
    const three = try testSpread(3, .{
        .{ .x = 1080, .y = 2000, .w = 1280, .h = 600 },
        .{ .x = 2360, .y = 2000, .w = 1280, .h = 600 },
        .{ .x = 1080, .y = 1440, .w = 2560, .h = 560 },
    }, area);
    try std.testing.expect(three[2].bottom() < three[0].y and three[0].right() < three[1].x);
}

test "windows are spread on a portrait output and in little room" {
    const maximized: Rect = .{ .x = 0, .y = 28, .w = 1080, .h = 1892 };
    const rects = try testSpread(4, @splat(maximized), .{ .x = 0, .y = 300, .w = 1080, .h = 1600 });
    try std.testing.expect(rects[0].w > 300);
    var many: [60]Rect = @splat(maximized);
    try spread(std.testing.allocator, &many, .{ .w = 300, .h = 100 }, 20, 30);
    for (many) |rect| try std.testing.expect(rect.w >= 1 and rect.h >= 1);
}
