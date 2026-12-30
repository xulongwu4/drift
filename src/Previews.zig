//! Small pictures of windows and outputs, taken while the switcher or the overview is open. The
//! last picture stays with the window, so that it can be shown at once next time.
const Previews = @This();

const std = @import("std");
const c = @import("c");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const ext = wayland.client.ext;

const draw = @import("draw.zig");
const Rect = @import("geometry.zig").Rect;
const Output = @import("Output.zig");
const Stage = @import("Stage.zig");
const Switcher = @import("Switcher.zig");
const Wallpaper = @import("Wallpaper.zig");
const Window = @import("Window.zig");
const Wm = @import("Wm.zig");
const wm = &@import("main.zig").wm;

const log = std.log.scoped(.previews);

window_sources: ?*ext.ForeignToplevelImageCaptureSourceManagerV1 = null,
output_sources: ?*ext.OutputImageCaptureSourceManagerV1 = null,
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
    window_sources: ?*ext.ForeignToplevelImageCaptureSourceManagerV1,
    output_sources: ?*ext.OutputImageCaptureSourceManagerV1,
    copier: ?*ext.ImageCopyCaptureManagerV1,
) void {
    p.window_sources = window_sources;
    p.output_sources = output_sources;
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

pub fn start(p: *Previews, items: []const Switcher.Item) void {
    for (items) |item| p.include(item);
}

/// Take pictures of this one as well.
pub fn include(p: *Previews, item: Switcher.Item) void {
    if (p.captureOf(item) != null) return;
    const capture = p.open(item) catch |err| {
        log.err("no preview: {t}", .{err});
        return;
    } orelse return;
    p.captures.append(wm.gpa, capture) catch Wm.oom();
}

fn captureOf(p: *Previews, item: Switcher.Item) ?*Capture {
    for (p.captures.items) |capture| if (std.meta.eql(capture.item, item)) return capture;
    return null;
}

/// Pictures have the size of those in the switcher until this is called.
pub fn setSize(p: *Previews, item: Switcher.Item, w: i32, h: i32) void {
    const capture = p.captureOf(item) orelse return;
    const size: [2]i32 = .{ w, h };
    if (capture.size) |old| if (std.meta.eql(old, size)) return;
    capture.size = size;
    // A window that does not change gives no new picture.
    if (capture.taken) capture.keep() catch |err| log.err("no preview: {t}", .{err});
}

/// The last picture of a window in full size.
pub fn large(p: *Previews, window: *Window) ?Capture.Result {
    return (p.captureOf(.{ .window = window }) orelse return null).result();
}

/// Take one picture for an animation, which has to destroy it. Null if that is not possible.
pub fn takeOne(p: *Previews, window: *Window, effect: *Stage.Effect) ?*Capture {
    const new = p.open(.{ .window = window }) catch |err| {
        log.err("no picture: {t}", .{err});
        return null;
    } orelse return null;
    new.effect = effect;
    return new;
}

/// Take pictures for an animation for as long as the window changes.
pub fn takeAll(p: *Previews, window: *Window, effect: *Stage.Effect) ?*Capture {
    const new = p.takeOne(window, effect) orelse return null;
    new.live = true;
    return new;
}

/// Take one picture of an output for the overview. The caller has to destroy it. Null if that is not possible.
pub fn takeWallpaper(p: *Previews, output: *Output) ?*Capture {
    const new = p.open(.{ .output = output }) catch |err| {
        log.err("no wallpaper: {t}", .{err});
        return null;
    } orelse return null;
    new.wallpaper = true;
    return new;
}

/// There was a picture since `start`, or there will be none.
pub fn isTaken(p: *Previews, item: Switcher.Item) bool {
    return if (p.captureOf(item)) |capture| capture.taken else true;
}

fn open(p: *Previews, item: Switcher.Item) !?*Capture {
    const copier = p.copier orelse return null;
    const source = switch (item) {
        .window => |window| try p.windowSource(window),
        .output => |output| try p.outputSource(output),
    } orelse return null;
    defer source.destroy();
    const new = try wm.gpa.create(Capture);
    errdefer wm.gpa.destroy(new);
    new.* = .{ .item = item, .session = try copier.createSession(source, .{}) };
    new.session.setListener(*Capture, Capture.handleSession, new);
    return new;
}

fn windowSource(p: *Previews, window: *const Window) !?*ext.ImageCaptureSourceV1 {
    const sources = p.window_sources orelse return null;
    const identifier = window.identifier orelse return null;
    for (p.toplevels.items) |toplevel| {
        if (std.mem.eql(u8, toplevel.identifier orelse continue, identifier)) return try sources.createSource(toplevel.obj);
    }
    return null;
}

fn outputSource(p: *Previews, output: *const Output) !?*ext.ImageCaptureSourceV1 {
    const sources = p.output_sources orelse return null;
    return try sources.createSource(output.wl_output orelse return null);
}

/// Ask for new pictures. They only arrive when a window has changed.
pub fn refresh(p: *Previews) void {
    for (p.captures.items) |capture| {
        // By now, a picture of an output would show the picker.
        if (capture.item == .output and capture.taken) continue;
        capture.request() catch |err| log.err("no preview: {t}", .{err});
    }
}

pub fn forget(p: *Previews, item: Switcher.Item) void {
    for (p.captures.items, 0..) |capture, i| if (std.meta.eql(capture.item, item)) {
        capture.destroy();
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

pub const Capture = struct {
    item: Switcher.Item,
    /// The animation which the picture is for. It uses only the first one, in full size, except if it is `live`.
    effect: ?*Stage.Effect = null,
    live: bool = false,
    /// It is for `Wallpaper`.
    wallpaper: bool = false,
    session: *ext.ImageCopyCaptureSessionV1,
    frame: ?*ext.ImageCopyCaptureFrameV1 = null,
    w: i32 = 0,
    h: i32 = 0,
    /// Null if pictures are not possible yet, or not anymore.
    format: ?wl.Shm.Format = null,
    buffer: ?Buffer = null,
    /// The part of the buffer which is shown, null if there is no picture in it.
    part: ?Rect = null,
    /// How the output is turned, its pictures are not.
    transform: wl.Output.Transform = .normal,
    /// There was a picture since the switcher was opened.
    taken: bool = false,
    /// Largest width and height of the picture, if it is not for the switcher.
    size: ?[2]i32 = null,

    /// `row` is the distance between two rows in pixels.
    const Buffer = struct { obj: *wl.Buffer, shared: draw.Shared, w: i32, h: i32, row: i32 };

    /// The part of the buffer which shows the window.
    pub const Result = struct { buffer: *wl.Buffer, part: Rect };

    pub fn result(self: *const Capture) ?Result {
        return .{ .buffer = (self.buffer orelse return null).obj, .part = self.part orelse return null };
    }

    pub fn destroy(self: *Capture) void {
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
        self.part = null;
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
        // River shows a picture with three bytes per pixel only correctly if every row begins at a multiple of four.
        const row = std.mem.alignForward(i32, self.w, 4);
        const stride = row * @as(i32, @intCast(byteOrder(format).?.bytes()));
        if (self.frame != null or self.w == 0 or self.h == 0) return;
        if (self.effect != null and self.taken and !self.live) return;
        if (self.buffer) |buffer| if (buffer.w != self.w or buffer.h != self.h) self.dropBuffer();
        if (self.buffer == null) {
            const shared = try draw.allocateShared(@intCast(stride * self.h));
            errdefer shared.close();
            const pool = try wm.shm.createPool(shared.fd, @intCast(shared.memory.len));
            defer pool.destroy();
            const obj = try pool.createBuffer(0, self.w, self.h, stride, format);
            self.buffer = .{ .obj = obj, .shared = shared, .w = self.w, .h = self.h, .row = row };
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
            .transform => |args| {
                self.transform = args.transform;
                return;
            },
            .ready => self.keep() catch |err| log.err("no preview: {t}", .{err}),
            // The next refresh tries again, for example with the new size.
            .failed => {},
            else => return,
        }
        frame.destroy();
        self.frame = null;
        // A picture fails if the window got another size meanwhile.
        const resized = if (self.buffer) |buffer| buffer.w != self.w or buffer.h != self.h else false;
        if (self.live and (event == .ready or resized)) self.request() catch |err| log.err("no picture: {t}", .{err});
    }

    /// The picture is larger than the window if the program has surfaces outside of it. Firefox always has
    /// an invisible one.
    fn visiblePart(self: *const Capture, buffer: Buffer, order: draw.Order) Rect {
        const whole: Rect = .{ .w = buffer.w, .h = buffer.h };
        if (self.item != .window) return whole;
        const window = self.item.window;
        const w = if (window.w > 0) @min(buffer.w, window.w) else buffer.w;
        const h = if (window.h > 0) @min(buffer.h, window.h) else buffer.h;
        if (w == buffer.w and h == buffer.h) return whole;
        const margin = draw.emptyMargin(buffer.shared.memory, buffer.row, .{ buffer.w - w, buffer.h - h }, order);
        return .{ .x = margin[0], .y = margin[1], .w = w, .h = h };
    }

    fn keep(self: *Capture) !void {
        const buffer = self.buffer orelse return;
        if (self.wallpaper and !Wallpaper.isFree(self.item.output)) return;
        const sideways = draw.isSideways(self.transform);
        const order = byteOrder(self.format orelse return).?;
        const part = self.visiblePart(buffer, order);
        self.part = part;
        if (self.effect) |effect| {
            self.taken = true;
            return if (self.live) effect.renewed() else effect.captured();
        }
        const part_w, const part_h = if (sideways) .{ part.h, part.w } else .{ part.w, part.h };
        const box = if (self.size) |size|
            Switcher.shrinkInto(part_w, part_h, size[0], size[1])
        else
            Switcher.pictureSize(part_w, part_h);
        const w, const h = if (sideways) .{ box.h, box.w } else .{ box.w, box.h };
        const stride = @as(usize, @intCast(buffer.row)) * order.bytes();
        const small = try draw.shrink(wm.gpa, buffer.shared.memory, stride, part, w, h, order);
        defer c.cairo_surface_destroy(small);
        const picture = try draw.upright(small, self.transform);
        const place = switch (self.item) {
            .window => |window| &window.picture,
            .output => |output| if (self.wallpaper or wm.overview.open) &output.wallpaper.picture else &output.picture,
        };
        if (place.*) |old| c.cairo_surface_destroy(old);
        place.* = picture;
        self.taken = true;
        if (wm.switcher.shown) wm.markDirty();
        switch (self.item) {
            .window => |window| wm.overview.pictureChanged(window),
            .output => if (wm.overview.open) wm.markDirty(),
        }
    }
};
