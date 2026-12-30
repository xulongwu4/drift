//! `zig-wm wallpaper`: shows the images of the configuration behind the windows.
//!
//! It is a process of its own, so that the wallpaper stays while the window manager starts
//! again, and so that the window manager does not have to wait for large images.
const Background = @This();

const std = @import("std");
const posix = std.posix;
const c = @import("c");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;

const cfg = @import("config.zig");
const draw = @import("draw.zig");
const images = @import("images.zig");
const main = @import("main.zig");

const log = std.log.scoped(.wallpaper);

const first_retry_ms = 1000;
const max_retry_ms = 30_000;

init: std.process.Init,
loaded: cfg.Loaded,

compositor: ?*wl.Compositor = null,
shm: ?*wl.Shm = null,
layer_shell: ?*zwlr.LayerShellV1 = null,
outputs: std.ArrayList(*Output) = .empty,

extern "c" fn malloc_trim(pad: usize) c_int;

const Picture = struct {
    path_hash: u64,
    /// In pixels.
    w: i32,
    h: i32,
    scale: i32,
};

const Output = struct {
    background: *Background,
    global: u32,
    obj: *wl.Output,
    name: []const u8 = "",
    scale: i32 = 1,
    /// Null if there is no image for this output, or if River has closed it.
    surface: ?*wl.Surface = null,
    layer_surface: *zwlr.LayerSurfaceV1 = undefined,
    /// 0 until River has told the size.
    w: i32 = 0,
    h: i32 = 0,
    /// The last one which was drawn, or which could not be drawn.
    picture: ?Picture = null,
    failed: bool = false,
    retry_at: i64 = 0,
    retry_ms: i64 = first_retry_ms,

    fn destroy(output: *Output) void {
        const gpa = output.background.init.gpa;
        output.hide();
        output.obj.release();
        gpa.free(output.name);
        gpa.destroy(output);
    }

    fn path(output: *const Output) ?[]const u8 {
        const config = &output.background.loaded.config;
        for (config.outputs) |*wanted| {
            if (std.mem.eql(u8, wanted.name, output.name)) return wanted.wallpaper orelse config.wallpaper;
        }
        return config.wallpaper;
    }

    /// Do what is missing to show the image of the configuration.
    fn update(output: *Output) !void {
        const file = output.path() orelse return output.hide();
        if (output.surface == null) {
            if (output.retryTimeout() == 0) try output.show();
            return;
        }
        if (output.w == 0 or output.h == 0) return;
        const picture: Picture = .{
            .path_hash = std.hash.Wyhash.hash(0, file),
            .w = output.w * output.scale,
            .h = output.h * output.scale,
            .scale = output.scale,
        };
        if (std.meta.eql(output.picture, @as(?Picture, picture))) return;
        output.picture = picture;
        output.failed = false;
        // The old image stays.
        output.paint(file, picture) catch |err| {
            output.failed = true;
            log.err("{s}: {t}", .{ file, err });
        };
        // glibc would keep the memory of the images, up to 40 MB, until River ends.
        _ = malloc_trim(0);
    }

    /// River tells the size, and only then there can be a picture.
    fn show(output: *Output) !void {
        const b = output.background;
        const surface = try b.compositor.?.createSurface();
        errdefer surface.destroy();
        // Clicks go through it.
        const region = try b.compositor.?.createRegion();
        defer region.destroy();
        surface.setInputRegion(region);
        const layer_surface = try b.layer_shell.?.getLayerSurface(surface, output.obj, .background, "wallpaper");
        layer_surface.setAnchor(.{ .top = true, .bottom = true, .left = true, .right = true });
        // Also behind bars.
        layer_surface.setExclusiveZone(-1);
        layer_surface.setListener(*Output, handleLayerSurface, output);
        surface.commit();
        output.surface = surface;
        output.layer_surface = layer_surface;
    }

    fn hide(output: *Output) void {
        const surface = output.surface orelse return;
        output.layer_surface.destroy();
        surface.destroy();
        output.surface = null;
        output.w = 0;
        output.h = 0;
        output.picture = null;
        output.failed = false;
    }

    fn paint(output: *Output, file: []const u8, picture: Picture) !void {
        const b = output.background;
        const image = try images.load(b.init, file, .refuse);
        defer c.cairo_surface_destroy(image);
        var canvas: draw.Canvas = try .create(b.shm.?, picture.w, picture.h);
        // River keeps the memory until it has read it. It is not used again here.
        defer canvas.destroy();
        try images.cover(b.init.gpa, &canvas, image);
        if (c.cairo_status(canvas.cr) != c.CAIRO_STATUS_SUCCESS) return error.DrawingFailed;
        output.surface.?.setBufferScale(picture.scale);
        canvas.commit(output.surface.?);
    }

    /// Milliseconds until the surface has to be made again, -1 if nothing is missing.
    fn retryTimeout(output: *const Output) i32 {
        if (output.surface != null or output.path() == null) return -1;
        return @intCast(std.math.clamp(output.retry_at - output.background.now(), 0, max_retry_ms));
    }

    fn handleEvent(_: *wl.Output, event: wl.Output.Event, output: *Output) void {
        const gpa = output.background.init.gpa;
        switch (event) {
            .name => |args| {
                const name = gpa.dupe(u8, std.mem.span(args.name)) catch return;
                gpa.free(output.name);
                output.name = name;
            },
            .scale => |args| output.scale = args.factor,
            else => {},
        }
    }

    fn handleLayerSurface(layer_surface: *zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event, output: *Output) void {
        switch (event) {
            .configure => |args| {
                layer_surface.ackConfigure(args.serial);
                output.w = @intCast(args.width);
                output.h = @intCast(args.height);
                output.retry_ms = first_retry_ms;
            },
            // The monitor disappears, or no window manager is running.
            .closed => {
                output.hide();
                output.retry_at = output.background.now() + output.retry_ms;
                output.retry_ms = @min(2 * output.retry_ms, max_retry_ms);
            },
        }
    }
};

/// Returns when River ends. After an error, it can be started again.
pub fn run(init: std.process.Init, path: []const u8, loaded: cfg.Loaded) !void {
    const display = wl.Display.connect(null) catch {
        log.err("no Wayland compositor is running", .{});
        return;
    };
    var b: Background = .{ .init = init, .loaded = loaded };
    const watcher = main.watchConfig(init, path) catch |err| blk: {
        log.err("changes of the configuration are not noticed: {t}", .{err});
        break :blk -1;
    };
    // The file may have changed before it was watched.
    b.reload(path);

    const registry = try display.getRegistry();
    registry.setListener(*Background, handleRegistry, &b);
    // The second one is for the names of the monitors.
    for (0..2) |_| if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;
    if (b.compositor == null or b.shm == null or b.layer_shell == null) return error.MissingProtocol;

    while (true) {
        if (display.dispatchPending() != .SUCCESS) return main.disconnected(display);
        for (b.outputs.items) |output| try output.update();
        while (!display.prepareRead()) {
            if (display.dispatchPending() != .SUCCESS) return main.disconnected(display);
        }
        _ = display.flush();
        var fds = [_]posix.pollfd{
            .{ .fd = display.getFd(), .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = watcher, .events = posix.POLL.IN, .revents = 0 },
        };
        _ = posix.poll(&fds, b.timeout()) catch |err| {
            display.cancelRead();
            return err;
        };
        if (fds[0].revents != 0) {
            if (display.readEvents() != .SUCCESS) return main.disconnected(display);
        } else display.cancelRead();
        if (fds[1].revents != 0) {
            var buf: [4096]u8 align(8) = undefined;
            _ = posix.read(watcher, &buf) catch 0;
            b.reload(path);
        }
    }
}

/// Milliseconds until there is something to do without a new message, or -1.
fn timeout(b: *const Background) i32 {
    var next: i32 = -1;
    for (b.outputs.items) |output| {
        const retry = output.retryTimeout();
        if (retry >= 0) next = if (next < 0) retry else @min(next, retry);
    }
    return next;
}

fn now(b: *const Background) i64 {
    return std.Io.Clock.awake.now(b.init.io).toMilliseconds();
}

fn reload(b: *Background, path: []const u8) void {
    // The file is missing or empty while it is being written.
    const text = main.readConfig(b.init.gpa, b.init.io, path) catch return;
    defer b.init.gpa.free(text);
    if (text.len == 0) return;
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    // The window manager reads the same file and shows the mistakes.
    const loaded = cfg.parse(b.init.gpa, text, path, &discarding.writer) catch return;
    b.loaded.deinit();
    b.loaded = loaded;
    // The image may have been repaired.
    for (b.outputs.items) |output| if (output.failed) {
        output.picture = null;
    };
}

fn handleRegistry(registry: *wl.Registry, event: wl.Registry.Event, b: *Background) void {
    switch (event) {
        .global => |global| {
            if (std.mem.orderZ(u8, global.interface, wl.Compositor.interface.name) == .eq) {
                b.compositor = registry.bind(global.name, wl.Compositor, 4) catch null;
            } else if (std.mem.orderZ(u8, global.interface, wl.Shm.interface.name) == .eq) {
                b.shm = registry.bind(global.name, wl.Shm, 1) catch null;
            } else if (std.mem.orderZ(u8, global.interface, zwlr.LayerShellV1.interface.name) == .eq) {
                b.layer_shell = registry.bind(global.name, zwlr.LayerShellV1, 1) catch null;
            } else if (std.mem.orderZ(u8, global.interface, wl.Output.interface.name) == .eq) {
                b.addOutput(registry, global.name) catch |err| log.err("no wallpaper on a new monitor: {t}", .{err});
            }
        },
        .global_remove => |global| for (b.outputs.items, 0..) |output, i| {
            if (output.global != global.name) continue;
            _ = b.outputs.swapRemove(i);
            output.destroy();
            return;
        },
    }
}

fn addOutput(b: *Background, registry: *wl.Registry, global: u32) !void {
    const gpa = b.init.gpa;
    const output = try gpa.create(Output);
    errdefer gpa.destroy(output);
    try b.outputs.ensureUnusedCapacity(gpa, 1);
    output.* = .{ .background = b, .global = global, .obj = try registry.bind(global, wl.Output, 4) };
    output.obj.setListener(*Output, Output.handleEvent, output);
    b.outputs.appendAssumeCapacity(output);
}
