//! The window switcher (Alt+Tab). It shows a card with a picture for every
//! window. As a picker, it lets the user choose a window or an output for a
//! program which wants to share it.
//!
//! If it is opened by a key with modifiers, releasing them picks the window.
//! Otherwise it stays open until a window is picked with Return or the mouse.
const Switcher = @This();

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;
const xkb = @import("xkbcommon");

const linux = std.os.linux;

const c = @import("c");
const cfg = @import("config.zig");
const draw = @import("draw.zig");
const geometry = @import("geometry.zig");
const Rect = geometry.Rect;
const Icons = @import("Icons.zig");
const Ipc = @import("Ipc.zig");
const Output = @import("Output.zig");
const Seat = @import("Seat.zig");
const Window = @import("Window.zig");
const Wm = @import("Wm.zig");
const wm = &@import("main.zig").wm;

/// Between the edge of the panel and the cards.
const padding = 20;
const panel_radius = 20;
/// Between the cards, and between them and the heading.
const gap = 8;
const card_padding = 10;
const card_radius = 10;
const icon_size = 32;

/// Size of the text below the title.
const small = 0.9;

/// The same shadow as walker has.
const shadows = [_]struct { down: i32, sigma: i32, opacity: f64 }{
    .{ .down = 19, .sigma = 19, .opacity = 0.3 },
    .{ .down = 15, .sigma = 6, .opacity = 0.22 },
};
/// Room for the shadow around the panel.
const margin = draw.shadowReach(shadows[0].sigma);
const margin_top = margin - shadows[0].down;
const margin_bottom = margin + shadows[0].down;

/// The switcher appears after this time, so that a quick Alt+Tab does not flash
/// it. Later this is the time between two pictures of a window.
const interval_ms = 100;

const Command = enum { next, prev, up, down, accept, cancel };

const Key = struct {
    obj: ?*river.XkbBindingV1 = null,
    sym: xkb.Keysym,
    shift: bool = false,
    command: Command,
};

const key_list = [_]Key{
    .{ .sym = .Escape, .command = .cancel },
    .{ .sym = .Return, .command = .accept },
    .{ .sym = .Right, .command = .next },
    .{ .sym = .Left, .command = .prev },
    .{ .sym = .Down, .command = .down },
    .{ .sym = .Up, .command = .up },
    .{ .sym = .Tab, .command = .next },
    .{ .sym = .Tab, .shift = true, .command = .prev },
};

/// What a card stands for. The switcher itself has only windows.
pub const Item = union(enum) {
    window: *Window,
    output: *Output,

    fn picture(item: Item) ?*c.cairo_surface_t {
        return switch (item) {
            inline else => |owner| owner.picture,
        };
    }

    fn pictureWidth(item: Item) i32 {
        return switch (item) {
            .window => |window| pictureSize(window.w, window.h).w,
            .output => |output| pictureSize(output.rect.w, output.rect.h).w,
        };
    }
};

const Surface = struct {
    wl_surface: *wl.Surface,
    shell: *river.ShellSurfaceV1,
    node: *river.NodeV1,
    swapchain: draw.Swapchain = .{},
    mapped: bool = false,
};

open: bool = false,
/// The panel is on the screen, which is a moment after `open`.
shown: bool = false,
timer: i32 = -1,
/// Held modifiers, without shift. Empty if the switcher stays open.
mods: cfg.Modifiers = .{},
watched: cfg.Modifiers = .{},
scope: cfg.Action.SwitcherAction.Scope = .all,
/// The program which gets the choice. Without one, the chosen window gets the focus.
client: ?*Ipc.Client = null,
/// Where the panel is. It stays there if the pointer moves to another output.
output: ?*Output = null,
/// The outputs come first.
items: std.ArrayList(Item) = .empty,
selected: usize = 0,
/// Where the items were drawn. Rows which do not fit are outside of `list`.
cards: std.ArrayList(Rect) = .empty,
list: Rect = .{},
first_row: i32 = 0,
keys: [key_list.len]Key = key_list,
surface: ?Surface = null,
target: Seat.Target = .switcher,

pub fn init(s: *Switcher) !void {
    const timer = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
    if (linux.errno(timer) != .SUCCESS) return error.TimerFailed;
    s.timer = @intCast(timer);
}

fn setTimer(s: *Switcher, ms: i32) void {
    const time = Seat.timespec(ms);
    _ = linux.timerfd_settime(s.timer, .{}, &.{ .it_value = time, .it_interval = time }, null);
}

pub fn handleTimer(s: *Switcher) void {
    var expirations: [8]u8 = undefined;
    _ = std.posix.read(s.timer, &expirations) catch return;
    if (!s.open) return;
    if (s.shown) return wm.previews.refresh();
    s.shown = true;
    wm.markDirty();
}

pub fn shellSurface(s: *const Switcher) ?*river.ShellSurfaceV1 {
    if (!s.open) return null;
    return if (s.surface) |surface| surface.shell else null;
}

pub fn step(s: *Switcher, action: cfg.Action.SwitcherAction, mods: cfg.Modifiers) void {
    if (s.open) return s.advance(action.step == .next);

    s.items.clearRetainingCapacity();
    for (wm.recent.items) |window| {
        const include = switch (action.scope) {
            .all => true,
            .workspace => window.workspace.number == wm.activeWorkspace().number,
            .app => if (wm.focused) |focused|
                std.mem.eql(u8, focused.app_id orelse "", window.app_id orelse "")
            else
                true,
        };
        if (include and !window.new) s.items.append(wm.gpa, .{ .window = window }) catch Wm.oom();
    }
    if (s.items.items.len == 0) return;
    s.scope = if (action.scope == .app and wm.focused == null) .all else action.scope;
    s.start(mods);
    // Start with the previous window, not with the current one.
    if (action.step == .prev or s.items.items[0].window == wm.focused) s.advance(action.step == .next);
}

/// Let the user choose what a program may share.
pub fn pick(s: *Switcher, client: *Ipc.Client, outputs: bool, windows: bool) void {
    s.finish(false);
    s.items.clearRetainingCapacity();
    if (outputs) for (wm.outputs.items) |output| {
        if (output.name != null) s.items.append(wm.gpa, .{ .output = output }) catch Wm.oom();
    };
    if (windows) for (wm.recent.items) |window| {
        if (!window.new and window.identifier != null) s.items.append(wm.gpa, .{ .window = window }) catch Wm.oom();
    };
    if (s.items.items.len == 0 or wm.locked or wm.active_output == null) {
        client.closed = true;
        return;
    }
    s.client = client;
    s.start(.{});
    for (s.items.items, 0..) |item, i| {
        if (item == .output and item.output == wm.active_output) s.selected = i;
    }
    wm.markDirty();
}

fn start(s: *Switcher, mods: cfg.Modifiers) void {
    wm.overview.finish();
    s.open = true;
    s.output = wm.active_output;
    s.mods = mods;
    s.mods.shift = false;
    s.selected = 0;
    s.first_row = 0;
    s.cards.clearRetainingCapacity();
    s.setTimer(interval_ms);
    wm.previews.start(s.items.items);
    wm.focus_dirty = true;
}

fn advance(s: *Switcher, forward: bool) void {
    const n = s.items.items.len;
    s.selected = (s.selected + (if (forward) 1 else n - 1)) % n;
}

/// Select the closest item in the row above or below.
fn moveRow(s: *Switcher, dir: geometry.Direction) void {
    if (s.selected >= s.cards.items.len) return;
    s.selected = geometry.nearest(s.cards.items[s.selected], s.cards.items, dir) orelse return;
}

pub fn finish(s: *Switcher, accept: bool) void {
    if (!s.open) return;
    s.open = false;
    s.shown = false;
    s.setTimer(0);
    wm.previews.stop();
    wm.focus_dirty = true;
    for (&s.keys) |*key| {
        if (key.obj) |obj| obj.destroy();
        key.obj = null;
    }
    if (s.client) |client| {
        s.client = null;
        if (accept) {
            const item = s.items.items[s.selected];
            client.sendChoice(item);
            if (item == .output) wm.nudge.start(item.output);
        }
        client.closed = true;
    } else if (accept) wm.activate(s.items.items[s.selected].window);
}

pub fn forget(s: *Switcher, item: Item) void {
    if (!s.open) return;
    if (item == .output and item.output == s.output) return s.finish(false);
    wm.previews.forget(item);
    const i = for (s.items.items, 0..) |other, i| {
        if (std.meta.eql(other, item)) break i;
    } else return;
    _ = s.items.orderedRemove(i);
    if (i < s.cards.items.len) _ = s.cards.orderedRemove(i);
    if (s.items.items.len == 0) return s.finish(false);
    if (s.selected > i or s.selected == s.items.items.len) s.selected -= 1;
}

pub fn modifiersChanged(s: *Switcher, held: cfg.Modifiers) void {
    if (!s.open or none(s.mods)) return;
    const all: u32 = @bitCast(s.mods);
    if (@as(u32, @bitCast(held)) & all != all) s.finish(true);
}

fn none(mods: cfg.Modifiers) bool {
    return @as(u32, @bitCast(mods)) == 0;
}

/// Must be called during a manage sequence.
pub fn manage(s: *Switcher) void {
    const watch: cfg.Modifiers = if (s.open) s.mods else .{};
    if (wm.seat.bound and !std.meta.eql(watch, s.watched)) {
        wm.seat.xkb.modifiersWatch(watch);
        s.watched = watch;
    }
    if (s.open) s.setup() catch |err| {
        std.log.err("failed to open the switcher: {t}", .{err});
        s.finish(false);
    };
}

fn setup(s: *Switcher) !void {
    if (s.surface == null) {
        const wl_surface = try wm.compositor.createSurface();
        const shell = try wm.obj.getShellSurface(wl_surface);
        s.surface = .{ .wl_surface = wl_surface, .shell = shell, .node = try shell.getNode() };
        Seat.setTarget(wl_surface, &s.target);
    }
    for (&s.keys) |*key| {
        if (key.obj != null) continue;
        var mods = s.mods;
        mods.shift = key.shift;
        const obj = try wm.xkb_bindings.getXkbBinding(wm.seat.obj, @backingInt(key.sym), mods);
        obj.setListener(*Key, handleKey, key);
        obj.enable();
        key.obj = obj;
    }
}

fn handleKey(_: *river.XkbBindingV1, event: river.XkbBindingV1.Event, key: *Key) void {
    if (event != .pressed) return;
    const s = &wm.switcher;
    if (!s.open) return;
    switch (key.command) {
        .next => s.advance(true),
        .prev => s.advance(false),
        .up => s.moveRow(.up),
        .down => s.moveRow(.down),
        .accept => s.finish(true),
        .cancel => s.finish(false),
    }
}

fn cardAt(s: *const Switcher, x: i32, y: i32) ?usize {
    if (!s.list.contains(x, y)) return null;
    for (s.cards.items, 0..) |card, i| if (card.contains(x, y)) return i;
    return null;
}

pub fn hover(s: *Switcher, x: i32, y: i32) void {
    if (!s.open) return;
    const i = s.cardAt(x, y) orelse return;
    if (i == s.selected) return;
    s.selected = i;
    wm.markDirty();
}

pub fn click(s: *Switcher, x: i32, y: i32) void {
    if (!s.open) return;
    s.selected = s.cardAt(x, y) orelse return;
    s.finish(true);
}

/// Size of the picture of a window with this size.
pub fn pictureSize(w: i32, h: i32) Rect {
    const height = wm.config().switcher.preview_height;
    return shrinkInto(w, h, 2 * height, height);
}

/// The largest size with the same proportions, but never more than the original.
pub fn shrinkInto(w: i32, h: i32, max_w: i32, max_h: i32) Rect {
    if (w <= 0 or h <= 0) return .{};
    const width: f64 = @floatFromInt(w);
    const height: f64 = @floatFromInt(h);
    const scale = @min(1, @as(f64, @floatFromInt(max_w)) / width, @as(f64, @floatFromInt(max_h)) / height);
    return .{
        .w = @max(1, @as(i32, @intFromFloat(@round(width * scale)))),
        .h = @max(1, @as(i32, @intFromFloat(@round(height * scale)))),
    };
}

/// Place the cards, which already have a size, in centred rows. The card with the
/// index `new_row` starts one. Returns the size of the visible rows. `first_row`
/// changes if the selected card is not in them.
fn arrange(cards: []Rect, new_row: usize, selected: usize, first_row: *i32, max_w: i32, max_h: i32) Rect {
    const row_height = cards[0].h + gap;
    var row: i32 = 0;
    var x: i32 = 0;
    var widest: i32 = 0;
    for (cards, 0..) |*card, i| {
        if (x > 0 and (i == new_row or x + card.w > max_w)) {
            row += 1;
            x = 0;
        }
        card.x = x;
        card.y = row;
        widest = @max(widest, card.right());
        x = card.right() + gap;
    }
    const fit = std.math.clamp(@divTrunc(max_h + gap, row_height), 1, row + 1);
    first_row.* = std.math.clamp(first_row.*, cards[selected].y + 1 - fit, cards[selected].y);
    first_row.* = std.math.clamp(first_row.*, 0, row + 1 - fit);

    var rest = cards;
    while (rest.len > 0) {
        const end = for (rest, 0..) |card, i| {
            if (card.y != rest[0].y) break i;
        } else rest.len;
        const left = @divTrunc(widest - rest[end - 1].right(), 2);
        for (rest[0..end]) |*card| {
            card.x += left;
            card.y = (card.y - first_row.*) * row_height;
        }
        rest = rest[end..];
    }
    return .{ .w = widest, .h = fit * row_height - gap };
}

/// Must be called during a render sequence.
pub fn render(s: *Switcher) !void {
    const surface = &(s.surface orelse return);
    if (!s.shown) {
        if (surface.mapped) {
            surface.shell.syncNextCommit();
            surface.wl_surface.attach(null, 0, 0);
            surface.wl_surface.commit();
            surface.mapped = false;
        }
        return;
    }

    const output = s.output orelse return;
    const config = &wm.config().switcher;
    const line = draw.lineHeight(config.font);
    const label_height = @max(icon_size, 2 * line);
    const max_w = output.usable.w - 2 * (margin + padding);
    s.cards.clearRetainingCapacity();
    var outputs: usize = 0;
    for (s.items.items) |item| {
        if (item == .output) outputs += 1;
        const w = @max(item.pictureWidth(), @divTrunc(config.preview_height * 3, 2)) + 2 * card_padding;
        try s.cards.append(wm.gpa, .{
            .w = @min(w, max_w),
            .h = config.preview_height + label_height + 3 * card_padding,
        });
    }
    const heading_height = line + gap;
    const max_h = output.usable.h - 2 * (margin_bottom + padding) - heading_height;
    s.list = arrange(s.cards.items, outputs, s.selected, &s.first_row, max_w, max_h);
    s.list.x = margin + padding;
    s.list.y = margin_top + padding + heading_height;
    for (s.cards.items) |*card| {
        card.x += s.list.x;
        card.y += s.list.y;
    }
    const panel: Rect = .{
        .x = margin,
        .y = margin_top,
        .w = s.list.w + 2 * padding,
        .h = s.list.h + heading_height + 2 * padding,
    };

    const canvas = try surface.swapchain.next(wm.shm, panel.right() + margin, panel.bottom() + margin_bottom);
    canvas.clear();
    if (wm.config().shadow.size > 0) for (shadows) |shadow| {
        var box = panel;
        box.y += shadow.down;
        canvas.shadow(box, panel_radius, shadow.sigma, shadow.opacity);
    };
    canvas.roundRect(config.bg, panel, panel_radius);
    canvas.outline(config.selected_bg, 1, panel, panel_radius, 1);
    var buffer: [32]u8 = undefined;
    const heading = if (s.client != null) "Choose what to share" else switch (s.scope) {
        .all => "All windows",
        .workspace => try std.fmt.bufPrint(&buffer, "Workspace {d}", .{wm.activeWorkspace().number}),
        .app => (try wm.icons.get(s.items.items[0].window.app_id orelse "")).name,
    };
    canvas.text(heading, config.font, 1, config.dim, s.list.x + card_padding, panel.y + padding, s.list.w - 2 * card_padding, line);
    for (s.items.items, s.cards.items, 0..) |item, card, i| {
        if (!s.list.contains(card.x, card.y)) continue;
        if (i == s.selected) canvas.roundRect(config.selected_bg, card, card_radius);
        try drawCard(canvas, item, card, label_height);
    }
    // Clicks go through the shadow.
    const region = try wm.compositor.createRegion();
    defer region.destroy();
    region.add(panel.x, panel.y, panel.w, panel.h);
    surface.wl_surface.setInputRegion(region);
    const position = panel.centeredIn(output.usable);
    surface.node.setPosition(position.x - panel.x, position.y - panel.y);
    surface.node.placeTop();
    surface.shell.syncNextCommit();
    canvas.commit(surface.wl_surface);
    surface.mapped = true;
}

fn drawCard(canvas: *draw.Canvas, item: Item, card: Rect, label_height: i32) !void {
    const config = &wm.config().switcher;
    const app = try wm.icons.get(switch (item) {
        .window => |window| window.app_id orelse "",
        .output => "video-display",
    });
    var details: std.ArrayList(u8) = .empty;
    defer details.deinit(wm.gpa);
    var title: []const u8 = "";
    var minimized = false;
    switch (item) {
        .window => |window| {
            title = window.title orelse "";
            if (title.len == 0) title = app.name;
            minimized = window.minimized;
            try details.appendSlice(wm.gpa, app.name);
            if (window.workspace.number != wm.activeWorkspace().number) try details.print(wm.gpa, " · Workspace {d}", .{window.workspace.number});
            if (minimized) try details.appendSlice(wm.gpa, " · Minimized");
        },
        .output => |output| {
            title = output.name orelse "";
            try details.print(wm.gpa, "Screen · {d} × {d}", .{ output.rect.w, output.rect.h });
        },
    }
    const opacity: f64 = if (minimized) 0.5 else 1;
    const area: Rect = .{
        .x = card.x + card_padding,
        .y = card.y + card_padding,
        .w = card.w - 2 * card_padding,
        .h = config.preview_height,
    };
    if (item.picture()) |picture| {
        const w = c.cairo_image_surface_get_width(picture);
        const h = c.cairo_image_surface_get_height(picture);
        const box = shrinkInto(w, h, area.w, area.h).centeredIn(area);
        canvas.image(picture, box, 6, opacity);
        // Many windows have the same colour as the panel.
        canvas.outline(config.fg, 0.15, box, 6, 1);
    } else if (app.icon) |icon| {
        const size: Rect = .{ .w = Icons.size, .h = Icons.size };
        canvas.image(icon, size.centeredIn(area), 0, opacity);
    }

    const label: Rect = .{ .x = area.x, .y = area.bottom() + card_padding, .w = area.w, .h = label_height };
    var x = label.x;
    if (app.icon) |icon| {
        const top = label.y + @divTrunc(label.h - icon_size, 2);
        canvas.image(icon, .{ .x = x, .y = top, .w = icon_size, .h = icon_size }, 0, opacity);
        x += icon_size + 8;
    }
    const line = @divTrunc(label.h, 2);
    canvas.text(title, config.font, 1, if (minimized) config.dim else config.fg, x, label.y, label.right() - x, line);
    canvas.text(details.items, config.font, small, config.dim, x, label.y + line, label.right() - x, line);
}

test "pictures keep their proportions and are never enlarged" {
    try std.testing.expectEqual(Rect{ .w = 284, .h = 160 }, shrinkInto(2560, 1440, 320, 160));
    try std.testing.expectEqual(Rect{ .w = 320, .h = 80 }, shrinkInto(2560, 640, 320, 160));
    try std.testing.expectEqual(Rect{ .w = 90, .h = 160 }, shrinkInto(1080, 1920, 320, 160));
    try std.testing.expectEqual(Rect{ .w = 100, .h = 50 }, shrinkInto(100, 50, 320, 160));
    try std.testing.expectEqual(Rect{ .w = 1, .h = 160 }, shrinkInto(1, 4000, 320, 160));
}

test "cards are in centred rows" {
    var cards: [3]Rect = @splat(.{ .w = 100, .h = 50 });
    var first_row: i32 = 0;
    // Exactly as wide as two cards.
    const list = arrange(&cards, 0, 0, &first_row, 200 + gap, 1000);
    try std.testing.expectEqual(Rect{ .w = 200 + gap, .h = 100 + gap }, list);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 100, .h = 50 }, cards[0]);
    try std.testing.expectEqual(Rect{ .x = 100 + gap, .y = 0, .w = 100, .h = 50 }, cards[1]);
    try std.testing.expectEqual(Rect{ .x = (100 + gap) / 2, .y = 50 + gap, .w = 100, .h = 50 }, cards[2]);
}

test "windows start below the outputs" {
    var cards: [3]Rect = @splat(.{ .w = 100, .h = 50 });
    var first_row: i32 = 0;
    const list = arrange(&cards, 1, 0, &first_row, 1000, 1000);
    try std.testing.expectEqual(Rect{ .w = 200 + gap, .h = 100 + gap }, list);
    try std.testing.expectEqual(Rect{ .x = (100 + gap) / 2, .y = 0, .w = 100, .h = 50 }, cards[0]);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 50 + gap, .w = 100, .h = 50 }, cards[1]);
}

test "rows scroll only as far as necessary" {
    const size: Rect = .{ .w = 100, .h = 50 };
    var cards: [5]Rect = undefined;
    var first_row: i32 = 0;
    // One column with room for two rows. The selection goes down and up again.
    for ([_]usize{ 1, 2, 4, 3, 2, 0 }, [_]i32{ 0, 1, 3, 3, 2, 0 }) |selected, expected| {
        cards = @splat(size);
        const list = arrange(&cards, 0, selected, &first_row, 150, 100 + gap);
        try std.testing.expectEqual(expected, first_row);
        try std.testing.expectEqual(100 + gap, list.h);
        for (cards, 0..) |card, i| {
            const visible = i >= expected and i < expected + 2;
            try std.testing.expectEqual(visible, card.bottom() > 0 and card.y < list.h);
        }
    }
}

test "a row which is scrolled away below the heading cannot be hit" {
    var cards = [_]Rect{ .{ .x = 10, .y = 40, .w = 100, .h = 50 }, .{ .x = 10, .y = 100, .w = 100, .h = 50 } };
    const s: Switcher = .{ .cards = .fromOwnedSlice(&cards), .list = .{ .x = 10, .y = 100, .w = 100, .h = 50 } };
    try std.testing.expectEqual(null, s.cardAt(20, 80));
    try std.testing.expectEqual(1, s.cardAt(20, 120));
}
