//! Small pictures of the windows, taken while the switcher is open. The last
//! picture stays with the window, so that it can be shown at once next time.
const Previews = @This();

const std = @import("std");
const c = @import("c");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const ext = wayland.client.ext;

const draw = @import("draw.zig");
const Switcher = @import("Switcher.zig");
const Window = @import("Window.zig");
const Wm = @import("Wm.zig");
const wm = &@import("main.zig").wm;

const log = std.log.scoped(.previews);

sources: ?*ext.ForeignToplevelImageCaptureSourceManagerV1 = null,
copier: ?*ext.ImageCopyCaptureManagerV1 = null,
toplevels: std.ArrayList(*Toplevel) = .empty,
captures: std.ArrayList(*Capture) = .empty,

/// Another name of a window, which is needed to take pictures of it.
const Toplevel = struct {
    obj: *ext.ForeignToplevelHandleV1,
    identifier: ?[]const u8 = null,

    fn handleEvent(_: *ext.ForeignToplevelHandleV1, event: ext.ForeignToplevelHandleV1.Event, toplevel: *Toplevel) void {
        switch (event) {
            .identifier => |args| {
                if (toplevel.identifier) |old| wm.gpa.free(old);
                toplevel.identifier = wm.gpa.dupe(u8, std.mem.span(args.identifier)) catch Wm.oom();
            },
            .closed => {
                const list = &wm.previews.toplevels;
                _ = list.swapRemove(std.mem.indexOfScalar(*Toplevel, list.items, toplevel).?);
                if (toplevel.identifier) |identifier| wm.gpa.free(identifier);
                toplevel.obj.destroy();
                wm.gpa.destroy(toplevel);
            },
            else => {},
        }
    }
};

/// The compositor can lack these protocols, then there are only icons.
pub fn init(
    p: *Previews,
    list: ?*ext.ForeignToplevelListV1,
    sources: ?*ext.ForeignToplevelImageCaptureSourceManagerV1,
    copier: ?*ext.ImageCopyCaptureManagerV1,
) void {
    p.sources = sources;
    p.copier = copier;
    if (list) |obj| obj.setListener(*Previews, handleList, p);
}

fn handleList(_: *ext.ForeignToplevelListV1, event: ext.ForeignToplevelListV1.Event, p: *Previews) void {
    switch (event) {
        .toplevel => |args| {
            const toplevel = wm.gpa.create(Toplevel) catch Wm.oom();
            toplevel.* = .{ .obj = args.toplevel };
            args.toplevel.setListener(*Toplevel, Toplevel.handleEvent, toplevel);
            p.toplevels.append(wm.gpa, toplevel) catch Wm.oom();
        },
        .finished => {},
    }
}

pub fn start(p: *Previews, windows: []const *Window) void {
    for (windows) |window| {
        const capture = p.open(window) catch |err| {
            log.err("no preview: {t}", .{err});
            continue;
        } orelse continue;
        p.captures.append(wm.gpa, capture) catch Wm.oom();
    }
}

fn open(p: *Previews, window: *Window) !?*Capture {
    const sources = p.sources orelse return null;
    const copier = p.copier orelse return null;
    const identifier = window.identifier orelse return null;
    const toplevel = for (p.toplevels.items) |toplevel| {
        if (std.mem.eql(u8, toplevel.identifier orelse continue, identifier)) break toplevel;
    } else return null;

    const source = try sources.createSource(toplevel.obj);
    defer source.destroy();
    const new = try wm.gpa.create(Capture);
    errdefer wm.gpa.destroy(new);
    new.* = .{ .window = window, .session = try copier.createSession(source, .{}) };
    new.session.setListener(*Capture, Capture.handleSession, new);
    return new;
}

/// Ask for new pictures. They only arrive when a window has changed.
pub fn refresh(p: *Previews) void {
    for (p.captures.items) |item| item.request() catch |err| log.err("no preview: {t}", .{err});
}

pub fn forgetWindow(p: *Previews, window: *Window) void {
    for (p.captures.items, 0..) |item, i| if (item.window == window) {
        item.destroy();
        _ = p.captures.swapRemove(i);
        return;
    };
}

pub fn stop(p: *Previews) void {
    for (p.captures.items) |item| item.destroy();
    p.captures.clearRetainingCapacity();
}

/// The names of the formats begin with the highest byte, which is the last one
/// in memory. Null if the format is not supported.
fn byteOrder(format: wl.Shm.Format) ?draw.Order {
    return switch (format) {
        .argb8888 => .bgra,
        .xrgb8888 => .bgrx,
        .rgb888 => .bgr,
        .abgr8888 => .rgba,
        .xbgr8888 => .rgbx,
        .bgr888 => .rgb,
        else => null,
    };
}

const Capture = struct {
    window: *Window,
    session: *ext.ImageCopyCaptureSessionV1,
    frame: ?*ext.ImageCopyCaptureFrameV1 = null,
    w: i32 = 0,
    h: i32 = 0,
    /// Null if pictures are not possible yet, or not anymore.
    format: ?wl.Shm.Format = null,
    buffer: ?Buffer = null,

    const Buffer = struct { obj: *wl.Buffer, shared: draw.Shared, w: i32, h: i32 };

    fn destroy(self: *Capture) void {
        if (self.frame) |frame| frame.destroy();
        self.session.destroy();
        self.dropBuffer();
        wm.gpa.destroy(self);
    }

    fn dropBuffer(self: *Capture) void {
        const buffer = self.buffer orelse return;
        buffer.obj.destroy();
        buffer.shared.close();
        self.buffer = null;
    }

    fn handleSession(_: *ext.ImageCopyCaptureSessionV1, event: ext.ImageCopyCaptureSessionV1.Event, self: *Capture) void {
        switch (event) {
            .buffer_size => |args| {
                self.w = @intCast(args.width);
                self.h = @intCast(args.height);
            },
            .shm_format => |args| if (self.format == null and byteOrder(args.format) != null) {
                self.format = args.format;
            },
            .done => self.request() catch |err| log.err("no preview: {t}", .{err}),
            .stopped => self.format = null,
            else => {},
        }
    }

    fn request(self: *Capture) !void {
        const format = self.format orelse return;
        const stride = self.w * @as(i32, @intCast(byteOrder(format).?.bytes()));
        if (self.frame != null or self.w == 0 or self.h == 0) return;
        if (self.buffer) |buffer| if (buffer.w != self.w or buffer.h != self.h) self.dropBuffer();
        if (self.buffer == null) {
            const shared = try draw.allocateShared(@intCast(stride * self.h));
            errdefer shared.close();
            const pool = try wm.shm.createPool(shared.fd, @intCast(shared.memory.len));
            defer pool.destroy();
            const obj = try pool.createBuffer(0, self.w, self.h, stride, format);
            self.buffer = .{ .obj = obj, .shared = shared, .w = self.w, .h = self.h };
        }
        const frame = try self.session.createFrame();
        frame.setListener(*Capture, handleFrame, self);
        frame.attachBuffer(self.buffer.?.obj);
        frame.damageBuffer(0, 0, self.w, self.h);
        frame.capture();
        self.frame = frame;
    }

    fn handleFrame(frame: *ext.ImageCopyCaptureFrameV1, event: ext.ImageCopyCaptureFrameV1.Event, self: *Capture) void {
        switch (event) {
            .ready => self.keep() catch |err| log.err("no preview: {t}", .{err}),
            // The next refresh tries again, for example with the new size.
            .failed => {},
            else => return,
        }
        frame.destroy();
        self.frame = null;
    }

    fn keep(self: *Capture) !void {
        const buffer = self.buffer.?;
        const box = Switcher.pictureSize(buffer.w, buffer.h);
        const order = byteOrder(self.format orelse return).?;
        const picture = try draw.shrink(wm.gpa, buffer.shared.memory, buffer.w, buffer.h, box.w, box.h, order);
        if (self.window.picture) |old| c.cairo_surface_destroy(old);
        self.window.picture = picture;
        if (wm.switcher.shown) wm.markDirty();
    }
};
