//! Loads JPEG and PNG files, and scales them to the size of a monitor.
const std = @import("std");
const c = @import("c");

const draw = @import("draw.zig");
const Rect = @import("geometry.zig").Rect;

const log = std.log.scoped(.images);

/// What to do with a JPEG file which is not complete, or has other mistakes.
pub const Damaged = enum { show, refuse };

/// The path can start with "~/".
pub fn load(init: std.process.Init, path: []const u8, damaged: Damaged) !*c.cairo_surface_t {
    const full = if (std.mem.cutPrefix(u8, path, "~/")) |rest|
        try std.fs.path.joinZ(init.gpa, &.{ init.environ_map.get("HOME") orelse return error.HomeNotSet, rest })
    else
        try init.gpa.dupeSentinel(u8, path, 0);
    defer init.gpa.free(full);
    const file = try std.Io.Dir.cwd().readFileAlloc(init.io, full, init.gpa, .limited(256 << 20));
    defer init.gpa.free(file);
    if (std.mem.startsWith(u8, file, "\xff\xd8")) return loadJpeg(file, damaged);
    const image = c.cairo_image_surface_create_from_png(full) orelse return error.OutOfMemory;
    errdefer c.cairo_surface_destroy(image);
    if (c.cairo_surface_status(image) != c.CAIRO_STATUS_SUCCESS) return error.NotJpegOrPng;
    return image;
}

/// libjpeg-turbo is loaded when it is needed, so that zig-wm also runs without it.
fn loadJpeg(file: []const u8, damaged: Damaged) !*c.cairo_surface_t {
    var library = std.DynLib.open("libturbojpeg.so.0") catch return error.LibjpegTurboMissing;
    defer library.close();
    const init = library.lookup(*const fn () callconv(.c) ?*anyopaque, "tjInitDecompress") orelse return error.LibjpegTurboTooOld;
    const destroy = library.lookup(*const fn (*anyopaque) callconv(.c) c_int, "tjDestroy") orelse return error.LibjpegTurboTooOld;
    const header = library.lookup(*const fn (*anyopaque, [*]const u8, c_ulong, *c_int, *c_int, *c_int, *c_int) callconv(.c) c_int, "tjDecompressHeader3") orelse
        return error.LibjpegTurboTooOld;
    const decompress = library.lookup(*const fn (*anyopaque, [*]const u8, c_ulong, [*]u8, c_int, c_int, c_int, c_int, c_int) callconv(.c) c_int, "tjDecompress2") orelse
        return error.LibjpegTurboTooOld;

    const handle = init() orelse return error.OutOfMemory;
    defer _ = destroy(handle);
    var w: c_int = 0;
    var h: c_int = 0;
    var sampling: c_int = 0;
    var colors: c_int = 0;
    if (header(handle, file.ptr, @intCast(file.len), &w, &h, &sampling, &colors) != 0) return error.InvalidJpeg;
    const image = c.cairo_image_surface_create(c.CAIRO_FORMAT_RGB24, w, h) orelse return error.OutOfMemory;
    errdefer c.cairo_surface_destroy(image);
    const pixels = c.cairo_image_surface_get_data(image) orelse return error.OutOfMemory;
    const bgrx = 3;
    // A damaged file gives an error, but there can still be a picture.
    if (decompress(handle, file.ptr, @intCast(file.len), pixels, w, c.cairo_image_surface_get_stride(image), h, bgrx, 0) != 0) switch (damaged) {
        .show => log.warn("the image is damaged", .{}),
        .refuse => return error.DamagedJpeg,
    };
    c.cairo_surface_mark_dirty(image);
    return image;
}

/// The smallest box with the shape of the image that covers the whole canvas.
fn coverBox(w: i32, h: i32, to_w: i32, to_h: i32) Rect {
    const wide = @as(i64, w) * to_h > @as(i64, h) * to_w;
    const box_width: i32 = if (wide) @intCast(@divFloor(@as(i64, w) * to_h + h - 1, h)) else to_w;
    const box_height: i32 = if (wide) to_h else @intCast(@divFloor(@as(i64, h) * to_w + w - 1, w));
    return .{ .x = @divFloor(to_w - box_width, 2), .y = @divFloor(to_h - box_height, 2), .w = box_width, .h = box_height };
}

/// Scale the image so that it covers the whole canvas. What does not fit is cut off on both sides.
pub fn cover(gpa: std.mem.Allocator, canvas: *draw.Canvas, image: *c.cairo_surface_t) !void {
    const w = c.cairo_image_surface_get_width(image);
    const h = c.cairo_image_surface_get_height(image);
    if (w == 0 or h == 0) return;
    const box = coverBox(w, h, canvas.w, canvas.h);
    const stride = c.cairo_image_surface_get_stride(image);
    if (box.w > w or box.h > h or stride != w * 4) return canvas.image(image, box, 0, 1);
    const pixels = c.cairo_image_surface_get_data(image)[0..@intCast(stride * h)];
    const opaque_image = c.cairo_image_surface_get_format(image) == c.CAIRO_FORMAT_RGB24;
    const whole: Rect = .{ .w = w, .h = h };
    const small = try draw.shrink(gpa, pixels, @intCast(stride), whole, box.w, box.h, if (opaque_image) .bgrx else .bgra);
    defer c.cairo_surface_destroy(small);
    c.cairo_set_source_surface(canvas.cr, small, @floatFromInt(box.x), @floatFromInt(box.y));
    c.cairo_paint(canvas.cr);
}

test coverBox {
    // The sides of a wide picture are cut off on an upright monitor.
    try std.testing.expectEqual(Rect{ .x = -907, .y = 0, .w = 2893, .h = 1920 }, coverBox(4320, 2868, 1080, 1920));
    try std.testing.expectEqual(Rect{ .x = 0, .y = -130, .w = 2560, .h = 1700 }, coverBox(4320, 2868, 2560, 1440));
    try std.testing.expectEqual(Rect{ .w = 1920, .h = 1080 }, coverBox(1920, 1080, 1920, 1080));
    try std.testing.expectEqual(Rect{ .w = 200, .h = 100 }, coverBox(20, 10, 200, 100));
}
