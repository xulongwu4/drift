//! The animations of the windows on an output. The surface is invisible and above all windows: River tells there
//! when it draws. Pictures of windows are subsurfaces below it, because River does not tell surfaces which are covered.
//!
//! Workspaces slide with the real windows. River cannot scale windows or make them transparent, so a window that
//! appears or disappears is hidden while a picture of it moves. A window that changes its size gets the new one at
//! once and is cut off where its edges are at the moment. Pictures of its old and its new content cover it. Both fill
//! the window at every moment, so that what is in its middle stays there, and the old one fades. The text of a
//! terminal is at the top left and would look too large, so there only the old content fades, in its own size.
const Stage = @This();

const std = @import("std");
const linux = std.os.linux;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const river = wayland.client.river;

const workspace_count = @import("config.zig").workspace_count;
const Output = @import("Output.zig");
const Picture = @import("Picture.zig");
const Previews = @import("Previews.zig");
const geometry = @import("geometry.zig");
const Seat = @import("Seat.zig");
const Window = @import("Window.zig");
const Wm = @import("Wm.zig");
const wm = &@import("main.zig").wm;

const log = std.log.scoped(.stage);
const round = Picture.round;

/// The window comes back below its picture after this part of the time. The picture then fades.
const reveal_at = 0.8;
/// Workspaces have a longer way than a window which changes, so they take more time.
const slide_ms = 400;
const resize_ms = 220;
/// The old content of a window that changes its size fades between these parts of the time. Firefox needs 150 ms to
/// draw the new one, terminals are ready at once.
const Fade = struct { from: f64, to: f64 };
const program_fade: Fade = .{ .from = 0.62, .to = 0.92 };
const terminal_fade: Fade = .{ .from = 0, .to = 0.35 };
/// The new content is smaller than the window until the end.
const smaller_terminal_fade: Fade = .{ .from = 0.75, .to = 1 };
/// The pictures are only as good as opaque. River asks a program to draw only if its window is not covered completely.
const covering = 0.995;
const fade_ms = 80;
/// Nothing waits forever, for example if the output is off. In units of the timer.
const tick_ms = 50;
const Ticks = struct {
    const picture = 3;
    const movement = 12;
    const app = 40;
};

output: *Output,
surface: *wl.Surface,
shell: *river.ShellSurfaceV1,
node: *river.NodeV1,
viewport: *wp.Viewport,
buffer: *wl.Buffer,
callback: ?*wl.Callback = null,
mapped: bool = false,
effects: std.ArrayList(*Effect) = .empty,
slide: ?Slide = null,

/// The workspaces lie side by side, and the output looks at one of them.
const Slide = struct {
    /// The position of each workspace that takes part.
    slots: [workspace_count]?i32 = @splat(null),
    camera: f64 = 0,
    from: f64 = 0,
    to: i32 = 0,
    start: ?u32 = null,
    ticks: u8 = Ticks.movement,
};

pub const Effect = struct {
    stage: *Stage,
    /// Null after it was closed.
    window: ?*Window,
    kind: Kind,
    state: State = .waiting,
    capture: *Previews.Capture,
    picture: ?*Picture = null,
    /// The new content of a window that changes its size.
    fresh_capture: ?*Previews.Capture = null,
    fresh: ?*Picture = null,
    /// When the movement and the fading began, in the time of River.
    start: ?u32 = null,
    fade: ?u32 = null,
    ticks: u8 = Ticks.picture,
    /// Where the picture starts. This is known before if another movement was interrupted.
    origin: ?Picture.Place = null,

    pub const Kind = enum { open, close, minimize, restore, resize };

    const State = enum {
        /// For the picture. Until there is one, nothing changes on the screen.
        waiting,
        /// There is a picture for the case that the window closes.
        armed,
        /// The picture appears in the next render sequence.
        ready,
        /// For River to hear of the new size, and for the window to have it.
        asking,
        asked,
        moving,
        /// The window comes back in the next render sequence.
        revealing,
        fading,
    };

    /// River must not hear of the change yet.
    pub fn holds(effect: *const Effect) bool {
        return effect.state == .waiting or effect.state == .ready;
    }

    pub fn showsWindow(effect: *const Effect) bool {
        const window = effect.window orelse return false;
        if (effect.kind == .resize) return window.visible();
        return switch (effect.state) {
            .waiting => effect.kind != .open and effect.kind != .restore,
            .armed, .revealing, .fading => window.visible(),
            .ready, .asking, .asked, .moving => false,
        };
    }

    /// Where the edges of a window are which changes its size.
    pub fn edges(effect: *const Effect) ?Picture.Place {
        if (effect.kind != .resize) return null;
        return (effect.picture orelse return null).now;
    }

    /// River has heard of the change.
    pub fn sent(effect: *Effect) void {
        if (effect.state != .asking) return;
        // It can have changed again since the picture was made.
        effect.picture.?.to = effect.goal();
        effect.enter(.asked);
    }

    /// There is a picture now.
    pub fn captured(effect: *Effect) void {
        if (effect.state != .waiting) return;
        effect.enter(if (effect.kind == .close) .armed else .ready);
        wm.markDirty();
    }

    /// There is a new picture of the new content.
    pub fn renewed(effect: *Effect) void {
        const large = effect.fresh_capture.?.result() orelse return;
        const picture = effect.fresh orelse Picture.create(null, effect.stage.surface, effect.picture.?.surface, effect.picture.?.now) catch |err| {
            return log.err("{t}", .{err});
        };
        effect.fresh = picture;
        picture.fade = covering;
        picture.useBuffer(large.buffer, large.part);
    }

    /// Show the pictures of a window that changes its size. Must be called during a render sequence.
    fn commitBoth(effect: *Effect) void {
        const picture = effect.picture.?;
        const area = effect.stage.output.rect;
        if (effect.fresh) |fresh| {
            const window = effect.window.?;
            fresh.now = picture.now;
            // The program can choose another size, for example a terminal.
            fresh.now.w *= @as(f64, @floatFromInt(window.w)) / picture.to.w;
            fresh.now.h *= @as(f64, @floatFromInt(window.h)) / picture.to.h;
            fresh.commit(area);
        }
        picture.commit(area);
    }

    /// The window is gone. If there is a picture of it, let that disappear.
    pub fn windowClosed(effect: *Effect) void {
        const window = effect.window.?;
        if (window.workspace.output == null or effect.state == .waiting or effect.kind == .resize) return effect.drop();
        effect.kind = .close;
        if (effect.picture) |picture| {
            effect.move(picture.now.gone());
        } else effect.begin() catch |err| {
            log.err("{t}", .{err});
            return effect.drop();
        };
        window.effect = null;
        effect.window = null;
        effect.picture.?.window = null;
    }

    pub fn drop(effect: *Effect) void {
        const effects = &effect.stage.effects;
        _ = effects.swapRemove(std.mem.indexOfScalar(*Effect, effects.items, effect).?);
        if (effect.window) |window| window.effect = null;
        if (effect.picture) |picture| picture.destroy();
        effect.capture.destroy();
        if (effect.fresh) |picture| picture.destroy();
        if (effect.fresh_capture) |capture| capture.destroy();
        wm.gpa.destroy(effect);
        wm.markDirty();
    }

    /// Make the change without an animation.
    fn giveUp(effect: *Effect) void {
        if (effect.window) |window| window.unanimated = true;
        effect.drop();
    }

    fn enter(effect: *Effect, state: State) void {
        effect.state = state;
        effect.ticks = switch (state) {
            .waiting => Ticks.picture,
            .armed, .revealing => Ticks.app,
            else => Ticks.movement,
        };
    }

    fn goal(effect: *const Effect) Picture.Place {
        const window = effect.window.?;
        return switch (effect.kind) {
            .minimize => effect.stage.hidden(present(window)),
            .close => present(window).gone(),
            .open, .restore, .resize => placeOf(window.target(), window.frame()),
        };
    }

    /// Put the picture in the place of the window. It appears with the next commit of the stage.
    fn begin(effect: *Effect) !void {
        const large = effect.capture.result() orelse return error.NoPicture;
        const window = effect.window.?;
        const to = effect.goal();
        const from = effect.origin orelse switch (effect.kind) {
            .minimize, .resize, .close => present(window),
            .restore => effect.stage.hidden(to),
            .open => to.gone(),
        };
        const picture = try Picture.create(window, effect.stage.surface, effect.stage.surface, from);
        effect.picture = picture;
        picture.useBuffer(large.buffer, large.part);
        if (from.bar > 0 or to.bar > 0) try picture.addBar(effect.stage.surface);
        effect.move(to);
        if (effect.kind == .resize) {
            picture.fade = covering;
            const app = try wm.icons.get(window.app_id orelse "");
            if (app.terminal) picture.crop = large.part;
            effect.enter(.asking);
        }
        picture.commit(effect.stage.output.rect);
        // Now River can hear of the change.
        wm.markDirty();
    }

    /// Start at the place where the picture is.
    fn move(effect: *Effect, to: Picture.Place) void {
        const picture = effect.picture.?;
        picture.from = picture.now;
        picture.to = to;
        effect.start = null;
        effect.fade = null;
        effect.enter(.moving);
    }

    /// Show another moment.
    fn advance(effect: *Effect, time: u32) void {
        const picture = effect.picture orelse return;
        if (effect.state == .asking or effect.state == .asked) return;
        if (effect.start == null) effect.start = time;
        const resizes = effect.kind == .resize;
        const part = @min(1, elapsed(effect.start.?, time) / @as(f64, if (resizes) resize_ms else Picture.glide_ms));
        picture.advance(if (resizes) easeBoth(part) else Picture.ease(part));
        if (resizes) {
            const smaller = picture.to.w < picture.from.w or picture.to.h < picture.from.h;
            const fade = if (picture.crop == null) program_fade else if (smaller) smaller_terminal_fade else terminal_fade;
            picture.fade = std.math.clamp((fade.to - part) / (fade.to - fade.from), 0, covering);
            // The picture moves in the next render sequence, together with the window.
            wm.markDirty();
            if (part == 1) effect.drop();
            return;
        }
        const returns = effect.kind != .minimize and effect.kind != .close;
        if (effect.state == .moving) {
            if (returns and part >= reveal_at) {
                effect.enter(.revealing);
                wm.markDirty();
            } else if (!returns and part == 1) return effect.drop();
        }
        if (effect.state == .fading) {
            if (effect.fade == null) effect.fade = time;
            const faded = elapsed(effect.fade.?, time) / fade_ms;
            if (faded >= 1) return effect.drop();
            picture.now.opacity *= 1 - faded;
        }
        picture.commit(effect.stage.output.rect);
    }
};

fn placeOf(box: geometry.Rect, frame: geometry.Frame) Picture.Place {
    var place: Picture.Place = .init(box, 1);
    if (frame.title > 0) place.bar = @floatFromInt(frame.title + frame.border);
    return place;
}

/// Where the window was drawn the last time.
fn present(window: *const Window) Picture.Place {
    return placeOf(window.currentRect(), window.sent.frame);
}

/// Slow at both ends. While the old content is there, its window has almost its old size.
fn easeBoth(part: f64) f64 {
    return part * part * (3 - 2 * part);
}

fn elapsed(start: u32, time: u32) f64 {
    return @floatFromInt(time -% start);
}

fn get(output: *Output) !*Stage {
    if (output.stage) |stage| return stage;
    const surface = try wm.compositor.createSurface();
    const nowhere = try wm.compositor.createRegion();
    defer nowhere.destroy();
    surface.setInputRegion(nowhere);
    const shell = try wm.obj.getShellSurface(surface);
    const stage = try wm.gpa.create(Stage);
    stage.* = .{
        .output = output,
        .surface = surface,
        .shell = shell,
        .node = try shell.getNode(),
        .viewport = try wm.viewporter.getViewport(surface),
        .buffer = try wm.single_pixel.createU32RgbaBuffer(0, 0, 0, 0),
    };
    output.stage = stage;
    setTimer(tick_ms);
    return stage;
}

pub fn destroy(stage: *Stage) void {
    stage.finish();
    if (stage.callback) |callback| callback.destroy();
    stage.viewport.destroy();
    stage.node.destroy();
    stage.shell.destroy();
    stage.surface.destroy();
    stage.buffer.destroy();
    stage.effects.deinit(wm.gpa);
    stage.output.stage = null;
    wm.gpa.destroy(stage);
}

/// Show everything where it belongs.
fn finish(stage: *Stage) void {
    while (stage.effects.items.len > 0) stage.effects.items[0].drop();
    if (stage.slide != null) wm.markDirty();
    stage.slide = null;
}

pub fn finishAll() void {
    for (wm.outputs.items) |output| if (output.stage) |stage| stage.finish();
}

/// Something is on its way, so what is below the pointer says nothing.
pub fn anythingMoves() bool {
    for (wm.outputs.items) |output| if (output.stage) |stage| if (stage.moves()) return true;
    return false;
}

fn moves(stage: *const Stage) bool {
    for (stage.effects.items) |effect| if (effect.picture != null) return true;
    return stage.slide != null;
}

/// Nothing moves while something else covers the windows.
fn possible() bool {
    return !wm.locked and !wm.overview.shown;
}

/// Where a window goes to when it is minimized.
fn hidden(stage: *const Stage, window: Picture.Place) Picture.Place {
    const area = stage.output.usable;
    const w = @divTrunc(area.w, 6);
    const h = @divTrunc(area.h, 6);
    var place: Picture.Place = .init(.{ .x = area.centerX() - @divTrunc(w, 2), .y = area.bottom() - h, .w = w, .h = h }, 0);
    place.zoom = place.w / window.w;
    place.bar = window.bar * place.h / window.h;
    return place;
}

// Workspaces

/// Let the windows of a workspace come in and those of the previous one go out.
pub fn slideTo(output: *Output, old: *const Wm.Workspace, new: *Wm.Workspace) void {
    if (!wm.config().animations.workspaces or old == new) return;
    // River shows a fullscreen window always at the same place.
    const fullscreen = if (wm.topWindow(new)) |window| window.fullscreen else false;
    if (!possible() or fullscreen or !(hasWindows(old) or hasWindows(new))) {
        if (output.stage) |stage| stage.finish();
        return;
    }
    const stage = get(output) catch |err| return log.err("{t}", .{err});
    while (stage.effects.items.len > 0) stage.effects.items[0].drop();
    if (stage.slide == null) {
        stage.slide = .{};
        stage.slide.?.slots[old.number - 1] = 0;
    }
    const slide = &stage.slide.?;
    slide.to = slide.slots[new.number - 1] orelse blk: {
        const next = if (new.number > old.number) slide.to + 1 else slide.to - 1;
        for (&slide.slots) |*slot| if (slot.* == next) {
            slot.* = null;
        };
        slide.slots[new.number - 1] = next;
        break :blk next;
    };
    slide.from = slide.camera;
    slide.start = null;
    slide.ticks = Ticks.movement;
}

fn hasWindows(ws: *const Wm.Workspace) bool {
    for (wm.windows.items) |window| {
        if (window.workspace == ws and !window.minimized and window.w > 0 and window.pinned() != .everywhere) return true;
    }
    return false;
}

pub const Offset = struct {
    output: *const Output,
    /// How far the window is from its place, as a part of the area in which it slides.
    distance: f64,

    /// The window at this place slides here, and is not visible on other outputs meanwhile.
    pub fn area(offset: Offset, window: geometry.Rect) geometry.Rect {
        var result = offset.output.rect;
        for (wm.outputs.items) |output| result = geometry.growSlide(result, window, output.rect);
        return result;
    }
};

/// Null if the workspace of the window does not slide.
pub fn offsetOf(window: *const Window) ?Offset {
    if (window.fullscreen or window.pinned() == .everywhere) return null;
    const ws = window.workspace;
    for (wm.outputs.items) |output| {
        if (output != ws.part_of orelse ws.output orelse output) continue;
        const slide = (output.stage orelse continue).slide orelse continue;
        const slot = slide.slots[ws.number - 1] orelse continue;
        return .{ .output = output, .distance = @as(f64, @floatFromInt(slot)) - slide.camera };
    }
    return null;
}

// Windows

/// Animate a change of a window which River does not know yet.
pub fn change(window: *Window, kind: Effect.Kind) void {
    var origin: ?Picture.Place = null;
    if (window.effect) |effect| {
        const picture = effect.picture orelse return effect.drop();
        // The window closes later, or not at all.
        if (kind == .close) return;
        if (effect.kind != .resize) {
            if (kind == .resize) return effect.drop();
            effect.kind = kind;
            return effect.move(effect.goal());
        }
        // This needs a picture of the new content.
        origin = picture.now;
        effect.drop();
    }
    if (!possible() or wm.alpha_modifier == null) return;
    const output = window.workspace.output orelse return;
    if (output.stage) |stage| if (stage.slide != null) return;
    const stage = get(output) catch |err| return log.err("{t}", .{err});
    const effect = wm.gpa.create(Effect) catch Wm.oom();
    const capture = wm.previews.takeOne(window, effect) orelse return wm.gpa.destroy(effect);
    effect.* = .{ .stage = stage, .window = window, .kind = kind, .capture = capture, .origin = origin };
    stage.effects.append(wm.gpa, effect) catch Wm.oom();
    window.effect = effect;
}

// Drawing

/// Must be called during a render sequence, after the windows.
pub fn render(stage: *Stage) void {
    var i = stage.effects.items.len;
    while (i > 0) {
        i -= 1;
        const effect = stage.effects.items[i];
        switch (effect.state) {
            .ready => if (effect.window.?.workspace.output != stage.output) effect.drop() else effect.begin() catch |err| {
                log.err("{t}", .{err});
                effect.giveUp();
            },
            .revealing => effect.enter(.fading),
            // River does not wait long for a slow program.
            .asked => if (!effect.window.?.awaiting) {
                effect.enter(.moving);
                if (effect.picture.?.crop == null) effect.fresh_capture = wm.previews.takeAll(effect.window.?, effect);
            },
            .moving => if (effect.kind == .resize) effect.commitBoth(),
            else => {},
        }
    }
    if (stage.effects.items.len == 0 and stage.slide == null) return stage.destroy();

    const area = stage.output.rect;
    stage.node.placeTop();
    if (!stage.mapped) {
        stage.node.setPosition(area.x, area.y);
        stage.viewport.setDestination(area.w, area.h);
        stage.surface.attach(stage.buffer, 0, 0);
        stage.surface.damageBuffer(0, 0, 1, 1);
        stage.mapped = true;
    }
    stage.askForFrame();
    // The pictures appear together with the changes of the windows.
    stage.shell.syncNextCommit();
    stage.surface.commit();
}

fn askForFrame(stage: *Stage) void {
    if (stage.callback != null) return;
    const callback = stage.surface.frame() catch return;
    callback.setListener(*Stage, handleFrame, stage);
    stage.callback = callback;
}

fn handleFrame(callback: *wl.Callback, event: wl.Callback.Event, stage: *Stage) void {
    callback.destroy();
    stage.callback = null;
    const time = event.done.callback_data;
    if (stage.slide) |*slide| {
        if (slide.start == null) slide.start = time;
        const part = elapsed(slide.start.?, time) / slide_ms;
        if (part >= 1) {
            stage.slide = null;
        } else slide.camera = std.math.lerp(slide.from, @as(f64, @floatFromInt(slide.to)), Picture.ease(part));
        wm.markDirty();
    }
    var i = stage.effects.items.len;
    while (i > 0) {
        i -= 1;
        stage.effects.items[i].advance(time);
    }
    if (stage.moves()) stage.askForFrame();
    stage.surface.commit();
}

// The timer is only for what does not come: a picture, a window, or the next frame.

pub fn initTimer() !void {
    const timer = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
    if (linux.errno(timer) != .SUCCESS) return error.TimerFailed;
    wm.stage_timer = @intCast(timer);
}

fn setTimer(ms: i32) void {
    const time = Seat.timespec(ms);
    _ = linux.timerfd_settime(wm.stage_timer, .{}, &.{ .it_value = time, .it_interval = time }, null);
}

pub fn handleTimer() void {
    var expirations: [8]u8 = undefined;
    _ = std.posix.read(wm.stage_timer, &expirations) catch return;
    var active = false;
    defer if (!active) setTimer(0);
    for (wm.outputs.items) |output| {
        const stage = output.stage orelse continue;
        active = true;
        if (stage.slide) |*slide| {
            slide.ticks -|= 1;
            if (slide.ticks == 0) {
                stage.slide = null;
                wm.markDirty();
            }
        }
        var i = stage.effects.items.len;
        while (i > 0) {
            i -= 1;
            const effect = stage.effects.items[i];
            effect.ticks -|= 1;
            if (effect.ticks == 0) effect.giveUp();
        }
    }
}
