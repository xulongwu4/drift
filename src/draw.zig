//! Shared memory buffers which are drawn with cairo and pango.
const std = @import("std");
const c = @import("c");
const wl = @import("wayland").client.wl;

const Rect = @import("geometry.zig").Rect;

pub const Shared = struct {
    fd: std.posix.fd_t,
    memory: []align(std.heap.page_size_min) u8,

    /// The compositor keeps its own reference to the memory.
    pub fn close(shared: Shared) void {
        std.posix.munmap(shared.memory);
        _ = std.c.close(shared.fd);
    }
};

/// Memory for buffers, filled with zeros.
pub fn allocateShared(size: usize) !Shared {
    const fd = try std.posix.memfd_create("zig-wm", std.os.linux.MFD.CLOEXEC);
    errdefer _ = std.c.close(fd);
    if (std.c.ftruncate(fd, @intCast(size)) != 0) return error.OutOfMemory;
    return .{ .fd = fd, .memory = try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0) };
}

pub const Canvas = struct {
    buffer: *wl.Buffer,
    memory: []align(std.heap.page_size_min) u8,
    w: i32,
    h: i32,
    cairo_surface: *c.cairo_surface_t,
    cr: *c.cairo_t,

    pub fn create(shm: *wl.Shm, w: i32, h: i32) !Canvas {
        const stride = w * 4;
        const shared = try allocateShared(@intCast(stride * h));
        defer _ = std.c.close(shared.fd);
        const memory = shared.memory;
        errdefer std.posix.munmap(memory);
        const pool = try shm.createPool(shared.fd, @intCast(memory.len));
        defer pool.destroy();
        const buffer = try pool.createBuffer(0, w, h, stride, .argb8888);
        errdefer buffer.destroy();
        const cairo_surface = c.cairo_image_surface_create_for_data(memory.ptr, c.CAIRO_FORMAT_ARGB32, w, h, stride) orelse
            return error.OutOfMemory;
        return .{
            .buffer = buffer,
            .memory = memory,
            .w = w,
            .h = h,
            .cairo_surface = cairo_surface,
            .cr = c.cairo_create(cairo_surface) orelse return error.OutOfMemory,
        };
    }

    pub fn destroy(canvas: *Canvas) void {
        c.cairo_destroy(canvas.cr);
        c.cairo_surface_destroy(canvas.cairo_surface);
        canvas.buffer.destroy();
        std.posix.munmap(canvas.memory);
    }

    pub fn fill(canvas: *Canvas, color: u32) void {
        setColor(canvas.cr, color);
        c.cairo_paint(canvas.cr);
    }

    pub fn rect(canvas: *Canvas, color: u32, x: i32, y: i32, w: i32, h: i32) void {
        setColor(canvas.cr, color);
        c.cairo_rectangle(canvas.cr, @floatFromInt(x), @floatFromInt(y), @floatFromInt(w), @floatFromInt(h));
        c.cairo_fill(canvas.cr);
    }

    /// Make everything transparent.
    pub fn clear(canvas: *Canvas) void {
        c.cairo_save(canvas.cr);
        c.cairo_set_operator(canvas.cr, c.CAIRO_OPERATOR_CLEAR);
        c.cairo_paint(canvas.cr);
        c.cairo_restore(canvas.cr);
    }

    pub fn roundRect(canvas: *Canvas, color: u32, box: Rect, radius: f64) void {
        roundPath(canvas.cr, box, radius, 0);
        setColor(canvas.cr, color);
        c.cairo_fill(canvas.cr);
    }

    /// A line of this width along the inside of the edge.
    pub fn outline(canvas: *Canvas, color: u32, opacity: f64, box: Rect, radius: f64, width: f64) void {
        roundPath(canvas.cr, box, radius, width / 2);
        setColorAlpha(canvas.cr, color, opacity);
        c.cairo_set_line_width(canvas.cr, width);
        c.cairo_stroke(canvas.cr);
    }

    /// The shadow of a box with round corners. The middle stays empty, because
    /// the box itself is drawn over it.
    pub fn shadow(canvas: *Canvas, box: Rect, radius: i32, sigma: i32, opacity: f64) void {
        const reach = shadowReach(sigma);
        const xs = [_]i32{ box.x - reach, box.x + radius, box.right() - radius, box.right() + reach };
        const ys = [_]i32{ box.y - reach, box.y + radius, box.bottom() - radius, box.bottom() + reach };
        const length: f64 = @floatFromInt(radius + reach);
        for (0..3) |row| for (0..3) |column| {
            if (row == 1 and column == 1) continue;
            // The shadow fades from here to the outside.
            const x: f64 = @floatFromInt(xs[@max(1, column)]);
            const y: f64 = @floatFromInt(ys[@max(1, row)]);
            const right = @as(f64, @floatFromInt(column)) - 1;
            const down = @as(f64, @floatFromInt(row)) - 1;
            const pattern = (if (row != 1 and column != 1)
                c.cairo_pattern_create_radial(x, y, 0, x, y, length)
            else
                c.cairo_pattern_create_linear(x, y, x + right * length, y + down * length)) orelse return;
            defer c.cairo_pattern_destroy(pattern);
            const steps = 24;
            for (0..steps + 1) |i| {
                const part = @as(f64, @floatFromInt(i)) / steps;
                const distance = part * length - @as(f64, @floatFromInt(radius));
                const strength = (1 - c.erf(distance / (@as(f64, @floatFromInt(sigma)) * std.math.sqrt2))) / 2;
                c.cairo_pattern_add_color_stop_rgba(pattern, part, 0, 0, 0, opacity * strength);
            }
            c.cairo_set_source(canvas.cr, pattern);
            c.cairo_rectangle(canvas.cr, @floatFromInt(xs[column]), @floatFromInt(ys[row]), @floatFromInt(xs[column + 1] - xs[column]), @floatFromInt(ys[row + 1] - ys[row]));
            c.cairo_fill(canvas.cr);
        };
    }

    /// Scale an image to the box.
    pub fn image(canvas: *Canvas, source: *c.cairo_surface_t, box: Rect, radius: f64, opacity: f64) void {
        const cr = canvas.cr;
        const w = c.cairo_image_surface_get_width(source);
        const h = c.cairo_image_surface_get_height(source);
        if (w == 0 or h == 0) return;
        // One pixel more or less does not matter, and without scaling this is many times faster.
        const fits = @abs(box.w - w) <= 1 and @abs(box.h - h) <= 1;
        const area: Rect = if (fits) .{ .x = box.x, .y = box.y, .w = w, .h = h } else box;
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        roundPath(cr, area, radius, 0);
        c.cairo_clip(cr);
        c.cairo_translate(cr, @floatFromInt(area.x), @floatFromInt(area.y));
        c.cairo_scale(
            cr,
            @as(f64, @floatFromInt(area.w)) / @as(f64, @floatFromInt(w)),
            @as(f64, @floatFromInt(area.h)) / @as(f64, @floatFromInt(h)),
        );
        c.cairo_set_source_surface(cr, source, 0, 0);
        c.cairo_pattern_set_extend(c.cairo_get_source(cr), c.CAIRO_EXTEND_PAD);
        c.cairo_paint_with_alpha(cr, opacity);
    }

    /// Draw one line of text, vertically centered and shortened to the width.
    pub fn text(canvas: *Canvas, string: []const u8, font: [:0]const u8, scale: f64, color: u32, x: i32, y: i32, w: i32, h: i32) void {
        canvas.textAt(null, string, font, scale, color, x, y, w, h);
    }

    /// Text in the given box, around the position `center` if there is one.
    pub fn textAt(canvas: *Canvas, center: ?i32, string: []const u8, font: [:0]const u8, scale: f64, color: u32, x: i32, y: i32, w: i32, h: i32) void {
        const layout = canvas.arrangeText(string, font, scale, w) orelse return;
        defer c.g_object_unref(layout);
        var text_w: c_int = 0;
        var text_h: c_int = 0;
        c.pango_layout_get_pixel_size(layout, &text_w, &text_h);
        const start = if (center) |position| centered(position, text_w, x, x + w) else x;
        setColor(canvas.cr, color);
        c.cairo_move_to(canvas.cr, @floatFromInt(start), @floatFromInt(y + @divTrunc(h - text_h, 2)));
        c.pango_cairo_show_layout(canvas.cr, layout);
    }

    /// How much of the width `w` a text needs.
    pub fn textWidth(canvas: *Canvas, string: []const u8, font: [:0]const u8, scale: f64, w: i32) i32 {
        const layout = canvas.arrangeText(string, font, scale, w) orelse return 0;
        defer c.g_object_unref(layout);
        var text_w: c_int = 0;
        c.pango_layout_get_pixel_size(layout, &text_w, null);
        return text_w;
    }

    fn arrangeText(canvas: *Canvas, string: []const u8, font: [:0]const u8, scale: f64, w: i32) ?*c.PangoLayout {
        if (w <= 0) return null;
        const layout = c.pango_cairo_create_layout(canvas.cr) orelse return null;
        const description = c.pango_font_description_from_string(font.ptr);
        defer c.pango_font_description_free(description);
        const size: f64 = @floatFromInt(c.pango_font_description_get_size(description));
        c.pango_font_description_set_size(description, @intFromFloat(@round(size * scale)));
        c.pango_layout_set_font_description(layout, description);
        c.pango_layout_set_single_paragraph_mode(layout, 1);
        c.pango_layout_set_ellipsize(layout, c.PANGO_ELLIPSIZE_END);
        c.pango_layout_set_width(layout, w * c.PANGO_SCALE);
        c.pango_layout_set_text(layout, string.ptr, @intCast(string.len));
        return layout;
    }

    pub fn commit(canvas: *Canvas, surface: *wl.Surface) void {
        canvas.attach(surface);
        surface.commit();
    }

    pub fn attach(canvas: *Canvas, surface: *wl.Surface) void {
        c.cairo_surface_flush(canvas.cairo_surface);
        surface.attach(canvas.buffer, 0, 0);
        surface.damageBuffer(0, 0, canvas.w, canvas.h);
    }
};

/// Distance from a box at which its shadow is not visible any more.
pub fn shadowReach(sigma: i32) i32 {
    return @divTrunc(sigma * 5 + 1, 2);
}

pub fn roundPath(cr: *c.cairo_t, box: Rect, radius: f64, inset: f64) void {
    const left = @as(f64, @floatFromInt(box.x)) + inset;
    const top = @as(f64, @floatFromInt(box.y)) + inset;
    const right = @as(f64, @floatFromInt(box.right())) - inset;
    const bottom = @as(f64, @floatFromInt(box.bottom())) - inset;
    const r = radius - inset;
    const quarter = std.math.pi / 2.0;
    c.cairo_new_path(cr);
    c.cairo_arc(cr, left + r, top + r, r, 2 * quarter, 3 * quarter);
    c.cairo_arc(cr, right - r, top + r, r, 3 * quarter, 4 * quarter);
    c.cairo_arc(cr, right - r, bottom - r, r, 0, quarter);
    c.cairo_arc(cr, left + r, bottom - r, r, quarter, 2 * quarter);
    c.cairo_close_path(cr);
}

/// The order of the channels in memory.
pub const Order = enum {
    bgra,
    bgrx,
    bgr,
    rgba,
    rgbx,
    rgb,

    pub fn bytes(order: Order) usize {
        return @tagName(order).len;
    }
};

/// How many columns on the left and rows at the top of an image show nothing, up to a limit.
pub fn emptyMargin(pixels: []const u8, w: i32, limit: [2]i32, order: Order) [2]i32 {
    const names = @tagName(order);
    const row_len = @as(usize, @intCast(w)) * names.len;
    var left: usize = @intCast(limit[0]);
    var top: usize = @intCast(limit[1]);
    for (0..pixels.len / row_len) |y| {
        if (left == 0 and y >= top) break;
        const row = pixels[y * row_len ..][0..row_len];
        const seen = if (y < top) row else row[0 .. left * names.len];
        for (seen, 0..) |byte, i| if (byte != 0 and names[i % names.len] != 'x') {
            left = @min(left, i / names.len);
            top = @min(top, y);
            break;
        };
    }
    return .{ @intCast(left), @intCast(top) };
}

/// Make a smaller copy of a part of an image, which is `stride` bytes wide. Every new pixel is the average of the
/// pixels which it covers.
pub fn shrink(gpa: std.mem.Allocator, pixels: []const u8, stride: usize, part: Rect, to_w: i32, to_h: i32, order: Order) !*c.cairo_surface_t {
    const start = @as(usize, @intCast(part.y)) * stride + @as(usize, @intCast(part.x)) * order.bytes();
    return switch (order) {
        inline else => |known| shrinkFrom(known, gpa, pixels[start..], stride, part.w, part.h, to_w, to_h),
    };
}

fn shrinkFrom(comptime order: Order, gpa: std.mem.Allocator, pixels: []const u8, from_stride: usize, w: i32, h: i32, to_w: i32, to_h: i32) !*c.cairo_surface_t {
    const names = @tagName(order);
    const blue = comptime std.mem.indexOfScalar(u8, names, 'b').?;
    const red = comptime std.mem.indexOfScalar(u8, names, 'r').?;
    const alpha = comptime std.mem.indexOfScalar(u8, names, 'a');
    std.debug.assert(to_w > 0 and to_h > 0 and to_w <= w and to_h <= h);
    const columns: usize = @intCast(to_w);
    const rows: usize = @intCast(to_h);
    const width: usize = @intCast(w);
    const Pixel = @Vector(4, f32);

    const across = try gpa.alloc(Share, width);
    defer gpa.free(across);
    for (across, 0..) |*share, x| share.* = .init(x, width, columns);
    // The sum of the old rows which belong to the current new row.
    const sums = try gpa.alloc([names.len]f32, width);
    defer gpa.free(sums);
    @memset(sums, @splat(0));
    // The last pixel can have a rest of zero for a column after the end.
    const line = try gpa.alloc(Pixel, columns + 1);
    defer gpa.free(line);

    const result = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, to_w, to_h) orelse return error.OutOfMemory;
    errdefer c.cairo_surface_destroy(result);
    const data = c.cairo_image_surface_get_data(result) orelse return error.OutOfMemory;
    const stride: usize = @intCast(@divExact(c.cairo_image_surface_get_stride(result), 4));
    const target: [*]u32 = @ptrCast(@alignCast(data));

    // Most of the time is spent on the old rows, so they are only added up here.
    const flat: []f32 = @ptrCast(sums);
    const height: usize = @intCast(h);
    for (0..height) |y| {
        const row = pixels[y * from_stride ..][0..flat.len];
        const down: Share = .init(y, height, rows);
        addScaled(flat, row, down.first);
        if ((y + 1) * rows < (down.index + 1) * height) continue;

        @memset(line, @splat(0));
        for (sums, across) |pixel, share| {
            // This is the order of cairo.
            const value: Pixel = .{ pixel[blue], pixel[1], pixel[red], if (alpha) |a| pixel[a] else 0 };
            line[share.index] += value * @as(Pixel, @splat(share.first));
            line[share.index + 1] += value * @as(Pixel, @splat(share.rest));
        }
        for (target[down.index * stride ..][0..columns], line[0..columns]) |*to, value| {
            var bytes: @Vector(4, u8) = @intFromFloat(@min(@round(value), @as(Pixel, @splat(255))));
            if (alpha == null) bytes[3] = 255;
            to.* = @bitCast(bytes);
        }
        @memset(flat, 0);
        addScaled(flat, row, down.rest);
    }
    c.cairo_surface_mark_dirty(result);
    return result;
}

pub fn isSideways(transform: wl.Output.Transform) bool {
    return @backingInt(transform) & 1 != 0;
}

/// A copy of a picture from an output with this transform, the right way up.
pub fn upright(picture: *c.cairo_surface_t, transform: wl.Output.Transform) !*c.cairo_surface_t {
    if (transform == .normal) return c.cairo_surface_reference(picture).?;
    const w = c.cairo_image_surface_get_width(picture);
    const h = c.cairo_image_surface_get_height(picture);
    const to_w, const to_h = if (isSideways(transform)) .{ h, w } else .{ w, h };
    const result = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, to_w, to_h) orelse return error.OutOfMemory;
    errdefer c.cairo_surface_destroy(result);
    const cr = c.cairo_create(result) orelse return error.OutOfMemory;
    defer c.cairo_destroy(cr);
    const bits: u32 = @intCast(@backingInt(transform));
    const quarters: f64 = @floatFromInt(bits & 3);
    c.cairo_translate(cr, @as(f64, @floatFromInt(to_w)) / 2, @as(f64, @floatFromInt(to_h)) / 2);
    c.cairo_rotate(cr, quarters * std.math.pi / 2);
    if (bits & 4 != 0) c.cairo_scale(cr, -1, 1);
    c.cairo_set_source_surface(cr, picture, @as(f64, @floatFromInt(w)) / -2, @as(f64, @floatFromInt(h)) / -2);
    c.cairo_pattern_set_filter(c.cairo_get_source(cr), c.CAIRO_FILTER_NEAREST);
    c.cairo_paint(cr);
    return result;
}

/// Whether the middle of a picture is black. There can be a bar at the edges.
pub fn isBlack(picture: *c.cairo_surface_t) bool {
    c.cairo_surface_flush(picture);
    const w: usize = @intCast(c.cairo_image_surface_get_width(picture));
    const h: usize = @intCast(c.cairo_image_surface_get_height(picture));
    const stride: usize = @intCast(c.cairo_image_surface_get_stride(picture));
    const data = c.cairo_image_surface_get_data(picture) orelse return true;
    for (h / 4..h - h / 4) |y| {
        const row: [*]align(1) const u32 = @ptrCast(data + y * stride);
        for (row[w / 4 .. w - w / 4]) |pixel| if (pixel & 0xffffff != 0) return false;
    }
    return true;
}

/// Written with vectors because the compiler does not find them by itself, which
/// makes shrink() four times slower.
fn addScaled(sums: []f32, values: []const u8, factor: f32) void {
    const n = 16;
    const Floats = @Vector(n, f32);
    var i: usize = 0;
    while (i + n <= sums.len) : (i += n) {
        const some: Floats = @floatFromInt(@as(@Vector(n, u8), values[i..][0..n].*));
        sums[i..][0..n].* = @as(Floats, sums[i..][0..n].*) + some * @as(Floats, @splat(factor));
    }
    for (sums[i..], values[i..]) |*sum, value| sum.* += @as(f32, @floatFromInt(value)) * factor;
}

/// The part of an old pixel which belongs to the new pixel `index`, and the
/// part which belongs to the one after it. Both are fractions of a new pixel.
const Share = struct {
    index: usize,
    first: f32,
    rest: f32,

    fn init(position: usize, old: usize, new: usize) Share {
        const start = position * new;
        const index = start / old;
        const first = @min(new, (index + 1) * old - start);
        const all: f32 = @floatFromInt(old);
        return .{
            .index = index,
            .first = @as(f32, @floatFromInt(first)) / all,
            .rest = @as(f32, @floatFromInt(new - first)) / all,
        };
    }
};

/// Where to start a text of this width so that its middle is at `center`, or as
/// close to it as possible between `left` and `right`.
fn centered(center: i32, text_w: i32, left: i32, right: i32) i32 {
    return @max(left, @min(center - @divTrunc(text_w, 2), right - text_w));
}

pub fn setColor(cr: *c.cairo_t, color: u32) void {
    setColorAlpha(cr, color, 1);
}

pub fn setColorAlpha(cr: *c.cairo_t, color: u32, opacity: f64) void {
    c.cairo_set_source_rgba(cr, channel(color, 16), channel(color, 8), channel(color, 0), opacity);
}

/// Room for one line of text.
pub fn lineHeight(font: [:0]const u8) i32 {
    const description = c.pango_font_description_from_string(font.ptr);
    defer c.pango_font_description_free(description);
    const points = @as(f64, @floatFromInt(c.pango_font_description_get_size(description))) / c.PANGO_SCALE;
    return @intFromFloat(@ceil(points * 96 / 72 * 1.4));
}

fn channel(color: u32, shift: u5) f64 {
    return @as(f64, @floatFromInt((color >> shift) & 0xff)) / 255.0;
}

/// Two buffers which are used in turn, so that the buffer which the compositor
/// shows is not the one being drawn.
pub const Swapchain = struct {
    canvases: [2]?Canvas = .{ null, null },
    index: u1 = 0,

    pub fn next(s: *Swapchain, shm: *wl.Shm, w: i32, h: i32) !*Canvas {
        s.index +%= 1;
        const slot = &s.canvases[s.index];
        if (slot.*) |*canvas| {
            if (canvas.w == w and canvas.h == h) return canvas;
            canvas.destroy();
            slot.* = null;
        }
        slot.* = try Canvas.create(shm, w, h);
        return &slot.*.?;
    }

    pub fn deinit(s: *Swapchain) void {
        for (&s.canvases) |*slot| if (slot.*) |*canvas| canvas.destroy();
        s.* = .{};
    }
};

test "centred text makes room for what is beside it" {
    try std.testing.expectEqual(250, centered(300, 100, 10, 500));
    try std.testing.expectEqual(110, centered(300, 380, 10, 500));
    try std.testing.expectEqual(80, centered(300, 420, 10, 500));
    try std.testing.expectEqual(10, centered(300, 490, 10, 500));
}

fn testShrink(pixels: []const u8, w: i32, h: i32, to_w: i32, to_h: i32, order: Order, expected: []const u32) !void {
    const from_stride = @as(usize, @intCast(w)) * order.bytes();
    const surface = try shrink(std.testing.allocator, pixels, from_stride, .{ .w = w, .h = h }, to_w, to_h, order);
    defer c.cairo_surface_destroy(surface);
    const stride: usize = @intCast(@divExact(c.cairo_image_surface_get_stride(surface), 4));
    const data: [*]const u32 = @ptrCast(@alignCast(c.cairo_image_surface_get_data(surface).?));
    for (expected, 0..) |pixel, i| {
        const columns: usize = @intCast(to_w);
        try std.testing.expectEqual(pixel, data[i / columns * stride + i % columns]);
    }
}

test "a picture with nothing but a bar is black" {
    const picture = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 40, 20).?;
    defer c.cairo_surface_destroy(picture);
    const cr = c.cairo_create(picture).?;
    defer c.cairo_destroy(cr);
    setColor(cr, 0x000000);
    c.cairo_paint(cr);
    setColor(cr, 0xffffff);
    c.cairo_rectangle(cr, 0, 0, 40, 3);
    c.cairo_fill(cr);
    try std.testing.expect(isBlack(picture));
    setColor(cr, 0x000100);
    c.cairo_rectangle(cr, 20, 10, 1, 1);
    c.cairo_fill(cr);
    try std.testing.expect(!isBlack(picture));
}

test "a smaller image is the average of the pixels it covers" {
    try testShrink(&.{ 0, 0, 0, 100, 0, 0, 0, 100, 0, 0, 0, 100 }, 2, 2, 1, 1, .bgr, &.{0xff191919});
    // The middle pixel belongs to both halves.
    try testShrink(&.{ 90, 0, 0, 0, 0, 0, 30, 0, 0 }, 3, 1, 2, 1, .bgr, &.{ 0xff00003c, 0xff000014 });
    try testShrink(&.{ 3, 2, 1, 255, 16, 32, 64, 128 }, 1, 2, 1, 2, .bgra, &.{ 0xff010203, 0x80402010 });
}

test "a smaller image has the channels in the order of cairo" {
    // Long enough for the vectors.
    var wide: [28 * 3]u8 = undefined;
    for (0..28) |i| wide[i * 3 ..][0..3].* = if (i < 14) .{ 10, 20, 30 } else .{ 30, 40, 50 };
    try testShrink(&wide, 7, 4, 1, 1, .bgr, &.{0xff281e14});
    try testShrink(&.{ 3, 2, 1, 128 }, 1, 1, 1, 1, .bgra, &.{0x80010203});
    try testShrink(&.{ 3, 2, 1, 0 }, 1, 1, 1, 1, .bgrx, &.{0xff010203});
    try testShrink(&.{ 3, 2, 1 }, 1, 1, 1, 1, .bgr, &.{0xff010203});
    try testShrink(&.{ 1, 2, 3, 128 }, 1, 1, 1, 1, .rgba, &.{0x80010203});
    try testShrink(&.{ 1, 2, 3, 0 }, 1, 1, 1, 1, .rgbx, &.{0xff010203});
    try testShrink(&.{ 1, 2, 3 }, 1, 1, 1, 1, .rgb, &.{0xff010203});
}

test "a part of an image without its empty margin" {
    // Two empty columns and one empty row, the unused byte does not count.
    const x: [4]u8 = .{ 0, 0, 0, 255 };
    const p: [4]u8 = .{ 10, 20, 30, 255 };
    const pixels = x ++ x ++ x ++ x ++ x ++ x ++ x ++ p ++ x ++ x ++ p ++ p;
    try std.testing.expectEqual([2]i32{ 2, 1 }, emptyMargin(&pixels, 4, .{ 3, 2 }, .bgrx));
    try std.testing.expectEqual([2]i32{ 1, 1 }, emptyMargin(&pixels, 4, .{ 1, 1 }, .bgrx));
    try std.testing.expectEqual([2]i32{ 0, 0 }, emptyMargin(&pixels, 4, .{ 3, 2 }, .bgra));

    const surface = try shrink(std.testing.allocator, &pixels, 16, .{ .x = 2, .y = 2, .w = 2, .h = 1 }, 1, 1, .bgrx);
    defer c.cairo_surface_destroy(surface);
    try std.testing.expectEqualSlices(u8, &p, c.cairo_image_surface_get_data(surface)[0..4]);
}
