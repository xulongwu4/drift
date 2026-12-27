//! What the window manager draws around a window: the titlebar, the shadow and
//! an invisible surface around the window which can be dragged to resize it.
const Decoration = @This();

const std = @import("std");
const c = @import("c");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const river = wayland.client.river;

const draw = @import("draw.zig");
const geometry = @import("geometry.zig");
const Seat = @import("Seat.zig");
const Shadow = @import("Shadow.zig");
const Window = @import("Window.zig");
const wm = &@import("main.zig").wm;

pub const Button = enum { minimize, maximize, close };

const handle_size = 8;

window: *Window,

bar_target: Seat.Target,
bar_surface: *wl.Surface,
bar: *river.DecorationV1,
swapchain: draw.Swapchain = .{},
hover: ?Button = null,
drawn: ?Drawn = null,

handle_target: Seat.Target,
handle_surface: *wl.Surface,
handle: *river.DecorationV1,
handle_viewport: *wp.Viewport,
handle_buffer: *wl.Buffer,
handle_rect: ?geometry.Rect = null,

shadow: Shadow,

const Drawn = struct {
    w: i32,
    title: u64,
    focused: bool,
    maximized: bool,
    hover: ?Button,
    generation: u32,
};

pub fn create(window: *Window) !*Decoration {
    const d = try wm.gpa.create(Decoration);
    errdefer wm.gpa.destroy(d);
    const bar_surface = try wm.compositor.createSurface();
    const handle_surface = try wm.compositor.createSurface();
    d.* = .{
        .window = window,
        .bar_target = .{ .titlebar = window },
        .bar_surface = bar_surface,
        .bar = try window.obj.getDecorationAbove(bar_surface),
        .handle_target = .{ .handle = window },
        .handle_surface = handle_surface,
        .handle = try window.obj.getDecorationBelow(handle_surface),
        .handle_viewport = try wm.viewporter.getViewport(handle_surface),
        .handle_buffer = try wm.single_pixel.createU32RgbaBuffer(0, 0, 0, 0),
        .shadow = try Shadow.create(window),
    };
    Seat.setTarget(bar_surface, &d.bar_target);
    Seat.setTarget(handle_surface, &d.handle_target);
    return d;
}

pub fn destroy(d: *Decoration) void {
    d.bar.destroy();
    d.bar_surface.destroy();
    d.swapchain.deinit();
    d.handle_viewport.destroy();
    d.handle.destroy();
    d.handle_surface.destroy();
    d.handle_buffer.destroy();
    d.shadow.destroy();
    wm.gpa.destroy(d);
}

/// Must be called during a render sequence, after the window has its size.
pub fn render(d: *Decoration) !void {
    try d.renderBar();
    d.renderHandle();
    try d.shadow.render(d.window);
}

fn renderBar(d: *Decoration) !void {
    const window = d.window;
    const frame = window.frame();
    if (frame.title == 0) {
        if (d.drawn != null) {
            d.bar.syncNextCommit();
            d.bar_surface.attach(null, 0, 0);
            d.bar_surface.commit();
            d.drawn = null;
        }
        return;
    }
    const b = frame.border;
    const focused = window.isActive();
    const want: Drawn = .{
        .w = window.w + 2 * b,
        .title = std.hash.Wyhash.hash(0, window.title orelse ""),
        .focused = focused,
        .maximized = window.placement == .maximized,
        .hover = d.hover,
        .generation = wm.generation,
    };
    d.bar.setOffset(-b, -(frame.title + b));
    if (d.drawn) |drawn| if (std.meta.eql(drawn, want)) return;

    const config = &wm.config().titlebar;
    const bg = if (focused) config.active_bg else config.inactive_bg;
    const fg = if (focused) config.active_fg else config.inactive_fg;
    const canvas = try d.swapchain.next(wm.shm, want.w, frame.title + b);
    const radius = window.cornerRadius();
    canvas.clear();
    Shadow.drawCorners(canvas, radius, focused);
    canvas.clip(0, 0, canvas.w, canvas.h, radius);
    canvas.fill(wm.borderColor(focused));
    canvas.unclip();
    canvas.clip(b, b, window.w, frame.title, radius - b);
    defer canvas.unclip();
    canvas.fill(bg);
    const buttons_w = 3 * frame.title;
    canvas.text(window.title orelse window.app_id orelse "", config.font, fg, b + 10, b, window.w - buttons_w - 20, frame.title);
    for (std.enums.values(Button)) |button| {
        const x = d.buttonX(button);
        const hovered = d.hover == button;
        if (hovered) canvas.rect(if (button == .close) 0xbf616a else config.button_hover_bg, x, b, frame.title, frame.title);
        drawButton(canvas.cr, button, want.maximized, if (hovered) 0xffffff else fg, x, b, frame.title);
    }
    d.bar.syncNextCommit();
    canvas.commit(d.bar_surface);
    d.drawn = want;
}

fn drawButton(cr: *c.cairo_t, button: Button, maximized: bool, color: u32, x: i32, y: i32, size: i32) void {
    const s: f64 = @floatFromInt(size);
    const r = @round(s * 0.17);
    const cx = @as(f64, @floatFromInt(x)) + @floor(s / 2) + 0.5;
    const cy = @as(f64, @floatFromInt(y)) + @floor(s / 2) + 0.5;
    draw.setColor(cr, color);
    c.cairo_set_line_width(cr, 1.4);
    switch (button) {
        .minimize => {
            c.cairo_move_to(cr, cx - r, cy + r);
            c.cairo_line_to(cr, cx + r, cy + r);
        },
        .maximize => if (maximized) {
            c.cairo_rectangle(cr, cx - r, cy - r + 2, 2 * r - 2, 2 * r - 2);
            c.cairo_move_to(cr, cx - r + 2, cy - r);
            c.cairo_line_to(cr, cx + r, cy - r);
            c.cairo_line_to(cr, cx + r, cy + r - 2);
        } else {
            c.cairo_rectangle(cr, cx - r, cy - r, 2 * r, 2 * r);
        },
        .close => {
            c.cairo_move_to(cr, cx - r, cy - r);
            c.cairo_line_to(cr, cx + r, cy + r);
            c.cairo_move_to(cr, cx + r, cy - r);
            c.cairo_line_to(cr, cx - r, cy + r);
        },
    }
    c.cairo_stroke(cr);
}

/// Position of a button in the titlebar surface.
fn buttonX(d: *const Decoration, button: Button) i32 {
    const frame = d.window.frame();
    return frame.border + d.window.w - (3 - @as(i32, @backingInt(button))) * frame.title;
}

pub fn buttonAt(d: *const Decoration, x: i32) ?Button {
    const size = d.window.frame().title;
    for (std.enums.values(Button)) |button| {
        const start = d.buttonX(button);
        if (x >= start and x < start + size) return button;
    }
    return null;
}

fn renderHandle(d: *Decoration) void {
    const window = d.window;
    const frame = window.frame();
    const m = frame.border + handle_size;
    // While the window cannot be resized, the handle is hidden behind it.
    const rect: geometry.Rect = if (window.resizable()) .{
        .x = -m,
        .y = -(frame.title + m),
        .w = window.w + 2 * m,
        .h = window.h + frame.title + 2 * m,
    } else .{ .w = 1, .h = 1 };
    if (d.handle_rect) |old| if (std.meta.eql(old, rect)) return;
    d.handle.setOffset(rect.x, rect.y);
    d.handle_viewport.setDestination(rect.w, rect.h);
    d.handle.syncNextCommit();
    d.handle_surface.attach(d.handle_buffer, 0, 0);
    d.handle_surface.damageBuffer(0, 0, 1, 1);
    d.handle_surface.commit();
    d.handle_rect = rect;
}

/// The edges to resize when the handle is pressed at this position.
pub fn edgesAt(d: *const Decoration, x: i32, y: i32) geometry.Edges {
    const rect = d.handle_rect orelse return .{};
    const corner = 24;
    var edges: geometry.Edges = .{
        .left = x < handle_size,
        .right = x >= rect.w - handle_size,
        .top = y < handle_size,
        .bottom = y >= rect.h - handle_size,
    };
    if (edges.left or edges.right) {
        edges.top = y < corner;
        edges.bottom = y >= rect.h - corner;
    } else if (edges.top or edges.bottom) {
        edges.left = x < corner;
        edges.right = x >= rect.w - corner;
    }
    return edges;
}
