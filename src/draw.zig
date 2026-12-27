//! Shared memory buffers which are drawn with cairo and pango.
const std = @import("std");
const c = @import("c");
const wl = @import("wayland").client.wl;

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

    fn create(shm: *wl.Shm, w: i32, h: i32) !Canvas {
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

    fn destroy(canvas: *Canvas) void {
        c.cairo_destroy(canvas.cr);
        c.cairo_surface_destroy(canvas.cairo_surface);
        canvas.buffer.destroy();
        std.posix.munmap(canvas.memory);
    }

    /// Make the whole canvas transparent.
    pub fn clear(canvas: *Canvas) void {
        c.cairo_surface_flush(canvas.cairo_surface);
        @memset(canvas.memory, 0);
        c.cairo_surface_mark_dirty(canvas.cairo_surface);
    }

    /// Until `unclip`, draw only inside a box with round corners at the top.
    pub fn clip(canvas: *Canvas, x: i32, y: i32, w: i32, h: i32, radius: i32) void {
        const left: f64 = @floatFromInt(x);
        const top: f64 = @floatFromInt(y);
        const right: f64 = @floatFromInt(x + w);
        const bottom: f64 = @floatFromInt(y + h);
        const r: f64 = @floatFromInt(@max(0, @min(radius, @divTrunc(w, 2))));
        c.cairo_save(canvas.cr);
        c.cairo_new_path(canvas.cr);
        c.cairo_arc(canvas.cr, left + r, top + r, r, std.math.pi, 1.5 * std.math.pi);
        c.cairo_arc(canvas.cr, right - r, top + r, r, 1.5 * std.math.pi, 2 * std.math.pi);
        c.cairo_line_to(canvas.cr, right, bottom);
        c.cairo_line_to(canvas.cr, left, bottom);
        c.cairo_close_path(canvas.cr);
        c.cairo_clip(canvas.cr);
    }

    pub fn unclip(canvas: *Canvas) void {
        c.cairo_restore(canvas.cr);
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

    /// Draw one line of text, vertically centered and shortened to the width.
    pub fn text(canvas: *Canvas, string: []const u8, font: [:0]const u8, color: u32, x: i32, y: i32, w: i32, h: i32) void {
        if (w <= 0) return;
        const layout = c.pango_cairo_create_layout(canvas.cr) orelse return;
        defer c.g_object_unref(layout);
        const description = c.pango_font_description_from_string(font.ptr);
        defer c.pango_font_description_free(description);
        c.pango_layout_set_font_description(layout, description);
        c.pango_layout_set_single_paragraph_mode(layout, 1);
        c.pango_layout_set_ellipsize(layout, c.PANGO_ELLIPSIZE_END);
        c.pango_layout_set_width(layout, w * c.PANGO_SCALE);
        c.pango_layout_set_text(layout, string.ptr, @intCast(string.len));
        var text_h: c_int = 0;
        c.pango_layout_get_pixel_size(layout, null, &text_h);
        setColor(canvas.cr, color);
        c.cairo_move_to(canvas.cr, @floatFromInt(x), @floatFromInt(y + @divTrunc(h - text_h, 2)));
        c.pango_cairo_show_layout(canvas.cr, layout);
    }

    pub fn commit(canvas: *Canvas, surface: *wl.Surface) void {
        c.cairo_surface_flush(canvas.cairo_surface);
        surface.attach(canvas.buffer, 0, 0);
        surface.damageBuffer(0, 0, canvas.w, canvas.h);
        surface.commit();
    }
};

pub fn setColor(cr: *c.cairo_t, color: u32) void {
    c.cairo_set_source_rgb(cr, channel(color, 16), channel(color, 8), channel(color, 0));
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
