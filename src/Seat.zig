//! Keyboard and mouse: key bindings, clicks on decorations, moving and resizing.
const Seat = @This();

const std = @import("std");
const linux = std.os.linux;
const c = @import("c");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const river = wayland.client.river;

const cfg = @import("config.zig");
const geometry = @import("geometry.zig");
const Edges = geometry.Edges;
const Rect = geometry.Rect;
const Decoration = @import("Decoration.zig");
const Output = @import("Output.zig");
const Overview = @import("Overview.zig");
const Stage = @import("Stage.zig");
const Window = @import("Window.zig");
const Wm = @import("Wm.zig");
const wm = &@import("main.zig").wm;

const snap_threshold = 8;
const double_click_ms = 400;

/// What one of our own surfaces belongs to.
pub const Target = union(enum) {
    titlebar: *Window,
    handle: *Window,
    overview: *Overview.Screen,
    switcher,
    desktop,
};

const Binding = struct {
    obj: *river.XkbBindingV1,
    bind: *const cfg.Config.Bind,
    mods: cfg.Modifiers,
    mode: usize,
    enabled: bool = false,
};

const PointerBinding = struct {
    obj: *river.PointerBindingV1,
    enabled: bool = false,
};

const Op = struct {
    window: *Window,
    kind: union(enum) { move, resize: Edges },
    started: bool = false,
    moved: bool = false,
    released: bool = false,
    start: Rect = .{},
    start_x: i32 = 0,
    start_y: i32 = 0,
    dx: i32 = 0,
    dy: i32 = 0,
};

bound: bool = false,
obj: *river.SeatV1 = undefined,
xkb: *river.XkbBindingsSeatV1 = undefined,
layer_shell: *river.LayerShellSeatV1 = undefined,
/// A bar, launcher or similar has the keyboard focus.
layer_focus: bool = false,

pointer: ?*wl.Pointer = null,
cursor: ?*wp.CursorShapeDeviceV1 = null,
serial: u32 = 0,

x: i32 = 0,
y: i32 = 0,
hovered: ?*Window = null,
/// The pointer entered `hovered` in the current manage sequence.
entered: bool = false,
pointer_output: ?*Output = null,

target: ?*Target = null,
target_x: i32 = 0,
target_y: i32 = 0,
pressed_button: ?Decoration.Button = null,
last_press: ?struct { window: *Window, time: u32 } = null,

op: ?Op = null,
/// The window of a running operation was closed, the operation must still be ended.
orphaned_op: bool = false,

bindings: []Binding = &.{},
move_binding: ?PointerBinding = null,
resize_binding: ?PointerBinding = null,
/// Actions run at the start of the next manage sequence, when the position of
/// the pointer is known.
queue: std.ArrayList(struct { action: cfg.Action, mods: cfg.Modifiers }) = .empty,
repeating: ?*Binding = null,
timer: i32 = -1,

pub fn init(seat: *Seat, obj: *river.SeatV1) !void {
    if (seat.bound) return; // Only one seat is supported.
    seat.bound = true;
    seat.obj = obj;
    seat.xkb = try wm.xkb_bindings.getSeat(obj);
    seat.layer_shell = try wm.layer_shell.getSeat(obj);
    const timer = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
    if (linux.errno(timer) != .SUCCESS) return error.TimerFailed;
    seat.timer = @intCast(timer);
    obj.setListener(*Seat, handleEvent, seat);
    seat.xkb.setListener(*Seat, handleXkbEvent, seat);
    seat.layer_shell.setListener(*Seat, handleLayerShellEvent, seat);
    if (wm.env.get("XCURSOR_THEME")) |theme| {
        const size = std.fmt.parseInt(u32, wm.env.get("XCURSOR_SIZE") orelse "24", 10) catch 24;
        const theme_z = try wm.gpa.dupeSentinel(u8, theme, 0);
        defer wm.gpa.free(theme_z);
        obj.setXcursorTheme(theme_z, size);
    }
    try seat.createBindings();
}

pub fn setTarget(surface: *wl.Surface, target: *Target) void {
    surface.setListener(*Target, ignoreSurfaceEvent, target);
}

fn ignoreSurfaceEvent(_: *wl.Surface, _: wl.Surface.Event, _: *Target) void {}

// Key bindings

pub fn createBindings(seat: *Seat) !void {
    const config = wm.config();
    var count = config.binds.len;
    for (config.modes) |mode| count += mode.binds.len;
    seat.bindings = try wm.gpa.alloc(Binding, count);
    var i: usize = 0;
    for (0..config.modes.len + 1) |mode| {
        const binds = if (mode == 0) config.binds else config.modes[mode - 1].binds;
        for (binds) |*bind| {
            const key = cfg.parseKey(bind.key) catch unreachable; // validated
            seat.bindings[i] = .{
                .obj = try wm.xkb_bindings.getXkbBinding(seat.obj, @backingInt(key.sym), key.mods),
                .bind = bind,
                .mods = key.mods,
                .mode = mode,
            };
            seat.bindings[i].obj.setListener(*Binding, handleBinding, &seat.bindings[i]);
            i += 1;
        }
    }
    seat.move_binding = try seat.pointerBinding(config.mouse.move, handleMoveBinding);
    seat.resize_binding = try seat.pointerBinding(config.mouse.resize, handleResizeBinding);
}

fn pointerBinding(
    seat: *Seat,
    combo: []const u8,
    comptime listener: fn (*river.PointerBindingV1, river.PointerBindingV1.Event, *Seat) void,
) !PointerBinding {
    const parsed = cfg.parseButton(combo) catch unreachable; // validated
    const button: u32 = switch (parsed.button) {
        .left => c.BTN_LEFT,
        .right => c.BTN_RIGHT,
        .middle => c.BTN_MIDDLE,
    };
    const obj = try seat.obj.getPointerBinding(button, parsed.mods);
    obj.setListener(*Seat, listener, seat);
    return .{ .obj = obj };
}

pub fn dropBindings(seat: *Seat) void {
    seat.stopRepeat();
    seat.queue.clearRetainingCapacity();
    for (seat.bindings) |binding| binding.obj.destroy();
    wm.gpa.free(seat.bindings);
    seat.bindings = &.{};
    for ([_]*?PointerBinding{ &seat.move_binding, &seat.resize_binding }) |binding| {
        if (binding.*) |b| b.obj.destroy();
        binding.* = null;
    }
}

/// Enable the bindings which are available now. Must be called during a manage sequence.
pub fn manageBindings(seat: *Seat) void {
    for (seat.bindings) |*binding| {
        const enable = binding.mode == wm.mode and
            (!wm.locked or binding.bind.locked) and
            (!wm.switcher.open or binding.bind.do == .switcher) and
            (!wm.overview.open or binding.bind.locked or Overview.accepts(binding.bind.do));
        if (enable == binding.enabled) continue;
        if (enable) binding.obj.enable() else binding.obj.disable();
        binding.enabled = enable;
    }
    for ([_]*?PointerBinding{ &seat.move_binding, &seat.resize_binding }) |optional| {
        const binding = &(optional.* orelse continue);
        const enable = !wm.locked and !wm.switcher.open and !wm.overview.open;
        if (enable == binding.enabled) continue;
        if (enable) binding.obj.enable() else binding.obj.disable();
        binding.enabled = enable;
    }
}

pub fn runQueue(seat: *Seat) void {
    for (seat.queue.items) |item| wm.run(item.action, item.mods);
    seat.queue.clearRetainingCapacity();
}

fn enqueue(seat: *Seat, binding: *Binding) void {
    seat.queue.append(wm.gpa, .{ .action = binding.bind.do, .mods = binding.mods }) catch Wm.oom();
}

fn handleBinding(_: *river.XkbBindingV1, event: river.XkbBindingV1.Event, binding: *Binding) void {
    const seat = &wm.seat;
    switch (event) {
        .pressed => {
            // River tells first that the session is locked, and then which keys were pressed before.
            if (wm.locked and !binding.bind.locked) return;
            seat.enqueue(binding);
            if (binding.bind.repeat) {
                seat.repeating = binding;
                const keyboard = wm.config().keyboard;
                seat.setTimer(keyboard.repeat_delay, @divTrunc(1000, @max(1, keyboard.repeat_rate)));
            }
        },
        .released => if (seat.repeating == binding) seat.stopRepeat(),
        else => {},
    }
}

pub fn stopRepeat(seat: *Seat) void {
    if (seat.repeating == null) return;
    seat.repeating = null;
    seat.setTimer(0, 0);
}

fn setTimer(seat: *Seat, delay_ms: i32, interval_ms: i32) void {
    const spec: linux.itimerspec = .{ .it_value = timespec(delay_ms), .it_interval = timespec(interval_ms) };
    _ = linux.timerfd_settime(seat.timer, .{}, &spec, null);
}

pub fn timespec(ms: i32) linux.timespec {
    return .{ .sec = @divTrunc(ms, 1000), .nsec = @as(isize, @rem(ms, 1000)) * std.time.ns_per_ms };
}

pub fn handleTimer(seat: *Seat) void {
    var expirations: [8]u8 = undefined;
    _ = std.posix.read(seat.timer, &expirations) catch return;
    const binding = seat.repeating orelse return;
    if (seat.queue.items.len > 0) return; // River has not caught up yet.
    seat.enqueue(binding);
    wm.markDirty();
}

fn handleXkbEvent(_: *river.XkbBindingsSeatV1, event: river.XkbBindingsSeatV1.Event, _: *Seat) void {
    switch (event) {
        .modifiers_update => |args| wm.switcher.modifiersChanged(args.new),
        else => {},
    }
}

// Seat events

fn handleEvent(_: *river.SeatV1, event: river.SeatV1.Event, seat: *Seat) void {
    switch (event) {
        .wl_seat => |args| seat.bindPointer(args.name) catch |err| std.process.fatal("wl_seat: {t}", .{err}),
        .pointer_enter => |args| {
            seat.hovered = Window.from(args.window);
            seat.entered = !wm.overview.closed;
        },
        .pointer_leave => seat.hovered = null,
        .pointer_position => |args| seat.pointerMoved(args.x, args.y),
        .window_interaction => |args| if (Window.from(args.window)) |window| {
            if (wm.switcher.open) wm.switcher.finish(false);
            if (window.visible()) wm.focusAndRaise(window);
        },
        .shell_surface_interaction => |args| for (wm.outputs.items) |output| {
            if (output.desktop.shell != args.shell_surface) continue;
            if (wm.switcher.open) wm.switcher.finish(false);
            wm.focusDesktop(output);
        },
        .op_delta => |args| if (seat.op) |*op| {
            op.dx = args.dx;
            op.dy = args.dy;
        },
        .op_release => if (seat.op) |*op| {
            op.released = true;
        },
        else => {},
    }
}

fn pointerMoved(seat: *Seat, x: i32, y: i32) void {
    seat.x = x;
    seat.y = y;
    if (wm.outputAt(x, y)) |output| if (output != seat.pointer_output) {
        seat.pointer_output = output;
        wm.active_output = output;
    };
    // Windows which appear under a resting pointer do not take the focus, because
    // this event is only sent if the pointer moved. Motion inside of a window does
    // not take it either: River reports it late, with the next change of any kind.
    const busy = seat.op != null or seat.layer_focus or wm.switcher.open or wm.overview.open or Stage.anythingMoves();
    if (wm.config().focus_follows_mouse and seat.entered and !busy) {
        if (seat.hovered) |window| if (window != wm.focused and window.visible()) wm.focus(window);
    }
}

fn handleLayerShellEvent(_: *river.LayerShellSeatV1, event: river.LayerShellSeatV1.Event, seat: *Seat) void {
    seat.layer_focus = event != .focus_none;
    if (event == .focus_none) wm.focus_dirty = true;
}

pub fn forgetWindow(seat: *Seat, window: *Window) void {
    if (seat.hovered == window) seat.hovered = null;
    if (seat.last_press) |last| if (last.window == window) {
        seat.last_press = null;
    };
    if (seat.target) |target| switch (target.*) {
        .titlebar, .handle => |w| if (w == window) {
            seat.target = null;
        },
        .overview, .switcher, .desktop => {},
    };
    if (seat.op) |*op| if (op.window == window) {
        op.released = true;
        seat.orphaned_op = op.started;
        seat.op = null;
    };
}

pub fn forgetOutput(seat: *Seat, output: *Output) void {
    if (seat.pointer_output == output) seat.pointer_output = null;
}

// Moving and resizing

pub fn beginMove(seat: *Seat, window: *Window) void {
    if (seat.op != null or window.fullscreen) return;
    seat.op = .{ .window = window, .kind = .move };
    wm.markDirty();
}

/// Without edges, the corner next to the pointer is used.
pub fn beginResize(seat: *Seat, window: *Window, edges: Edges) void {
    if (seat.op != null or !window.resizable()) return;
    seat.op = .{ .window = window, .kind = .{ .resize = edges } };
    wm.markDirty();
}

pub fn isMoving(seat: *const Seat, window: *const Window) bool {
    const op = seat.op orelse return false;
    return op.window == window;
}

pub fn isResizing(seat: *const Seat, window: *const Window) bool {
    const op = seat.op orelse return false;
    return op.window == window and op.kind == .resize;
}

/// Must be called during a manage sequence.
pub fn updateOp(seat: *Seat) void {
    if (seat.orphaned_op) {
        seat.obj.opEnd();
        seat.orphaned_op = false;
    }
    const op = &(seat.op orelse return);
    const window = op.window;
    if (!op.started) {
        op.started = true;
        op.start_x = seat.x;
        op.start_y = seat.y;
        op.start = window.currentRect();
        switch (op.kind) {
            .move => window.anchor = .{},
            .resize => |*edges| {
                if (std.meta.eql(edges.*, Edges{})) edges.* = .{
                    .left = seat.x < op.start.centerX(),
                    .right = seat.x >= op.start.centerX(),
                    .top = seat.y < op.start.centerY(),
                    .bottom = seat.y >= op.start.centerY(),
                };
                window.placement = .floating;
                window.float = op.start;
                window.anchor = edges.*;
                window.obj.informResizeStart();
                seat.setCursor(edgeCursor(edges.*));
            },
        }
        seat.obj.opStartPointer();
        // The button may have been released before River got the request.
        if (!op.released) return;
    }
    switch (op.kind) {
        .move => seat.updateMove(op),
        .resize => |edges| window.float = geometry.resize(op.start, edges, op.dx, op.dy, window.limits),
    }
    if (!op.released) return;

    seat.obj.opEnd();
    seat.setCursor(.default);
    switch (op.kind) {
        .move => if (op.moved) seat.drop(op),
        .resize => {
            window.obj.informResizeEnd();
            if (!window.awaiting) window.settle(window.w, window.h);
        },
    }
    seat.op = null;
}

fn updateMove(seat: *Seat, op: *Op) void {
    const window = op.window;
    if (!op.moved) {
        const threshold: u32 = if (window.placement == .floating) 3 else 12;
        if (@max(@abs(op.dx), @abs(op.dy)) < threshold) return;
        op.moved = true;
        seat.setCursor(.grabbing);
        if (window.placement != .floating) {
            // Take the window out of its place, with the titlebar under the pointer.
            window.placement = .floating;
            const grab = @divTrunc((op.start_x - op.start.x) * window.float.w, @max(1, op.start.w));
            window.float.x = op.start_x - grab;
            window.float.y = op.start.y;
            window.positioned = true;
            op.start = window.float;
        }
    }
    window.float.x = op.start.x + op.dx;
    window.float.y = op.start.y + op.dy;
    const output = wm.outputAt(op.start_x + op.dx, op.start_y + op.dy) orelse return;
    const ws = output.workspace orelse return;
    if (window.workspace != ws) {
        window.workspace = ws;
        window.home = null;
        wm.active_output = output;
    }
}

fn drop(seat: *Seat, op: *Op) void {
    _ = seat;
    const window = op.window;
    const output = window.workspace.output orelse return;
    if (wm.config().edge_snap) {
        if (geometry.dropPlacement(output.rect, op.start_x + op.dx, op.start_y + op.dy, snap_threshold)) |placement| {
            window.placement = placement;
            return;
        }
    }
    // Do not lose the titlebar behind a bar or below the output.
    const f = window.frame();
    const top = output.usable.y + f.border + f.title;
    window.float.y = std.math.clamp(window.float.y, top, @max(top, output.usable.bottom()));
}

fn handleMoveBinding(_: *river.PointerBindingV1, event: river.PointerBindingV1.Event, seat: *Seat) void {
    if (event != .pressed) return;
    const window = seat.hovered orelse return;
    wm.focusAndRaise(window);
    seat.beginMove(window);
}

fn handleResizeBinding(_: *river.PointerBindingV1, event: river.PointerBindingV1.Event, seat: *Seat) void {
    if (event != .pressed) return;
    const window = seat.hovered orelse return;
    wm.focusAndRaise(window);
    seat.beginResize(window, .{});
}

// Our own surfaces

fn bindPointer(seat: *Seat, name: u32) !void {
    const wl_seat = try wm.registry.bind(name, wl.Seat, 5);
    wl_seat.setListener(*Seat, handleWlSeat, seat);
}

fn handleWlSeat(wl_seat: *wl.Seat, event: wl.Seat.Event, seat: *Seat) void {
    const capabilities = switch (event) {
        .capabilities => |args| args.capabilities,
        .name => return,
    };
    wm.overview.setKeyboard(if (capabilities.keyboard) wl_seat else null);
    if (capabilities.pointer == (seat.pointer != null)) return;
    if (capabilities.pointer) {
        const pointer = wl_seat.getPointer() catch Wm.oom();
        pointer.setListener(*Seat, handlePointerEvent, seat);
        seat.pointer = pointer;
        if (wm.cursor_shape) |manager| seat.cursor = manager.getPointer(pointer) catch Wm.oom();
    } else {
        // The last mouse was unplugged.
        if (seat.cursor) |cursor| cursor.destroy();
        seat.cursor = null;
        seat.pointer.?.release();
        seat.pointer = null;
        seat.setHover(null);
        seat.target = null;
        seat.pressed_button = null;
    }
}

fn setCursor(seat: *Seat, shape: wp.CursorShapeDeviceV1.Shape) void {
    if (seat.cursor) |cursor| cursor.setShape(seat.serial, shape);
}

fn edgeCursor(edges: Edges) wp.CursorShapeDeviceV1.Shape {
    if (edges.top) return if (edges.left) .nw_resize else if (edges.right) .ne_resize else .n_resize;
    if (edges.bottom) return if (edges.left) .sw_resize else if (edges.right) .se_resize else .s_resize;
    if (edges.left) return .w_resize;
    if (edges.right) return .e_resize;
    return .default;
}

fn handlePointerEvent(_: *wl.Pointer, event: wl.Pointer.Event, seat: *Seat) void {
    switch (event) {
        .enter => |args| {
            seat.serial = args.serial;
            const surface = args.surface orelse return;
            seat.target = @ptrCast(@alignCast(surface.getUserData()));
            seat.target_x = args.surface_x.toInt();
            seat.target_y = args.surface_y.toInt();
            seat.updateHover(false);
        },
        .leave => {
            seat.setHover(null);
            seat.target = null;
        },
        .motion => |args| {
            seat.target_x = args.surface_x.toInt();
            seat.target_y = args.surface_y.toInt();
            seat.updateHover(true);
        },
        .button => |args| {
            seat.serial = args.serial;
            if (args.state == .pressed) {
                if (args.button == c.BTN_LEFT) seat.press(args.time);
                if (args.button == c.BTN_MIDDLE) if (seat.target) |target| switch (target.*) {
                    .overview => |screen| wm.overview.pressMiddle(screen, seat.target_x, seat.target_y),
                    else => {},
                };
            } else {
                seat.release(args.button);
            }
        },
        else => {},
    }
}

fn setHover(seat: *Seat, button: ?Decoration.Button) void {
    const target = seat.target orelse return;
    if (target.* != .titlebar) return;
    const decoration = target.titlebar.decoration orelse return;
    if (decoration.hover == button) return;
    decoration.hover = button;
    wm.markDirty();
}

fn updateHover(seat: *Seat, moved: bool) void {
    const target = seat.target orelse return;
    switch (target.*) {
        .titlebar => |window| {
            seat.setCursor(.default);
            if (window.decoration) |d| seat.setHover(d.buttonAt(seat.target_x));
        },
        .handle => |window| if (window.decoration) |d| {
            seat.setCursor(edgeCursor(d.edgesAt(seat.target_x, seat.target_y)));
        },
        .overview => |screen| {
            wm.overview.motion(screen, seat.target_x, seat.target_y, moved);
            seat.setCursor(if (wm.overview.drag != null) .grabbing else .default);
        },
        .switcher => {
            seat.setCursor(.default);
            // The switcher may open below the pointer, that is not a choice.
            if (moved) wm.switcher.hover(seat.target_x, seat.target_y);
        },
        .desktop => seat.setCursor(.default),
    }
}

fn press(seat: *Seat, time: u32) void {
    const target = seat.target orelse return;
    switch (target.*) {
        .titlebar => |window| {
            const decoration = window.decoration orelse return;
            seat.pressed_button = decoration.buttonAt(seat.target_x);
            if (seat.pressed_button != null) return;
            if (seat.last_press) |last| if (last.window == window and time -% last.time < double_click_ms) {
                seat.last_press = null;
                window.toggleMaximized();
                wm.markDirty();
                return;
            };
            seat.last_press = .{ .window = window, .time = time };
            seat.beginMove(window);
        },
        .handle => |window| if (window.decoration) |d| {
            wm.focusAndRaise(window);
            seat.beginResize(window, d.edgesAt(seat.target_x, seat.target_y));
        },
        .overview => |screen| wm.overview.press(screen, seat.target_x, seat.target_y),
        .switcher => {
            wm.switcher.click(seat.target_x, seat.target_y);
            wm.markDirty();
        },
        .desktop => {}, // see shell_surface_interaction
    }
}

fn release(seat: *Seat, button: u32) void {
    if (seat.op) |*op| {
        op.released = true;
        wm.markDirty();
    }
    if (button != c.BTN_LEFT) return;
    wm.overview.release();
    const pressed = seat.pressed_button orelse return;
    seat.pressed_button = null;
    const target = seat.target orelse return;
    if (target.* != .titlebar) return;
    const window = target.titlebar;
    const decoration = window.decoration orelse return;
    if (decoration.buttonAt(seat.target_x) != pressed) return;
    switch (pressed) {
        .minimize => window.setMinimized(true),
        .maximize => window.toggleMaximized(),
        .close => window.want_close = true,
    }
    wm.markDirty();
}
