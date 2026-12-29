//! What the window manager draws around a window: the titlebar, the shadow, the badge of pinned
//! windows and an invisible surface around the window which can be dragged to resize it.
const Decoration = @This();

const std = @import("std");
const c = @import("c");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const river = wayland.client.river;

const Badge = @import("Badge.zig");
const ButtonLayout = @import("ButtonLayout.zig");
const cfg = @import("config.zig");
const draw = @import("draw.zig");
const geometry = @import("geometry.zig");
const Seat = @import("Seat.zig");
const Shadow = @import("Shadow.zig");
const Window = @import("Window.zig");
const wm = &@import("main.zig").wm;

pub const Button = ButtonLayout.Button;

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
/// Made when the window is pinned first.
badge: ?Badge = null,

const Drawn = struct {
    w: i32,
    title: u64,
    focused: bool,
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
    if (d.badge) |*badge| badge.destroy();
    wm.gpa.destroy(d);
}

/// Must be called during a render sequence, after the window has its size.
pub fn render(d: *Decoration) !void {
    try d.renderBar();
    d.renderHandle();
    try d.shadow.render(d.window);
    if (d.badge == null and d.window.pinned() != .none) d.badge = try Badge.create(d.window);
    if (d.badge) |*badge| try badge.render(d.window);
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
        .hover = d.hover,
        .generation = wm.generation,
    };
    d.bar.setOffset(-b, -(frame.title + b));
    if (d.drawn) |drawn| if (std.meta.eql(drawn, want)) return;

    const canvas = try d.swapchain.next(wm.shm, want.w, frame.title + b);
    drawBar(canvas, window, window.w, frame, focused, d.hover);
    d.bar.syncNextCommit();
    canvas.commit(d.bar_surface);
    d.drawn = want;
}

/// Draw the titlebar of a window with this width, and the border above and beside it.
pub fn drawBar(canvas: *draw.Canvas, window: *const Window, width: i32, frame: geometry.Frame, focused: bool, hover: ?Button) void {
    const b = frame.border;
    const config = &wm.config().titlebar;
    const bg = if (focused) config.active_bg else config.inactive_bg;
    const fg = if (focused) config.active_fg else config.inactive_fg;
    canvas.fill(wm.borderColor(focused));
    canvas.rect(bg, b, b, width, frame.title);

    const layout = &wm.button_layout;
    const space = layout.title(width);
    canvas.textAt(b + @divTrunc(width, 2), window.title orelse window.app_id orelse "", config.font, 1, fg, b + space.start, b, space.end - space.start, frame.title);
    for (layout.shown(), 0..) |button, i| {
        const hovered = hover == button;
        const x: f64 = @floatFromInt(b + layout.center(width, i));
        const y: f64 = @floatFromInt(b + @divTrunc(frame.title, 2));
        switch (config.button_style) {
            .colorful => {
                const color = if (!focused and !hovered) config.inactive_button else switch (button) {
                    .minimize => config.minimize,
                    .maximize => config.maximize,
                    .close => config.close,
                };
                drawCircle(canvas.cr, x, y, 7.5, 0x000000, 0.17);
                drawCircle(canvas.cr, x, y, 6.5, color, 1);
                if (hovered) drawSymbol(canvas.cr, button, .colorful, x, y, 0x242832);
            },
            .plain => {
                if (hovered) drawCircle(canvas.cr, x, y, 10, fg, 0.15);
                drawSymbol(canvas.cr, button, .plain, x, y, fg);
            },
        }
    }
}

pub fn drawCircle(cr: *c.cairo_t, x: f64, y: f64, radius: f64, color: u32, opacity: f64) void {
    c.cairo_new_path(cr);
    c.cairo_arc(cr, x, y, radius, 0, 2 * std.math.pi);
    draw.setColorAlpha(cr, color, opacity);
    c.cairo_fill(cr);
}

fn drawSymbol(cr: *c.cairo_t, button: Button, style: cfg.Config.ButtonStyle, x: f64, y: f64, color: u32) void {
    c.cairo_new_path(cr);
    draw.setColor(cr, color);
    switch (button) {
        .minimize => c.cairo_rectangle(cr, x - 4, y - 1, 8, 2),
        .maximize => if (style == .plain) {
            c.cairo_rectangle(cr, x - 3, y - 3, 6, 6);
            c.cairo_set_line_width(cr, 2);
            c.cairo_stroke(cr);
        } else {
            // The corners at the top right and at the bottom left.
            for ([_]f64{ 1, -1 }) |side| {
                c.cairo_move_to(cr, x + side * 3.5, y - side * 3.5);
                c.cairo_line_to(cr, x - side * 1.5, y - side * 3.5);
                c.cairo_line_to(cr, x + side * 3.5, y + side * 1.5);
                c.cairo_close_path(cr);
            }
        },
        .close => {
            c.cairo_move_to(cr, x - 3, y - 3);
            c.cairo_line_to(cr, x + 3, y + 3);
            c.cairo_move_to(cr, x + 3, y - 3);
            c.cairo_line_to(cr, x - 3, y + 3);
            c.cairo_set_line_width(cr, 1.5);
            c.cairo_stroke(cr);
        },
    }
    c.cairo_fill(cr);
}

pub fn buttonAt(d: *const Decoration, x: i32) ?Button {
    return wm.button_layout.at(d.window.w, x - d.window.frame().border);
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
