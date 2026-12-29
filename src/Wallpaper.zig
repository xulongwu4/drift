//! The picture of an output without windows, for the overview. It is taken as soon as there are no windows, so that the
//! overview does not have to hide them for it.
const Wallpaper = @This();

const std = @import("std");
const linux = std.os.linux;
const c = @import("c");

const draw = @import("draw.zig");
const Output = @import("Output.zig");
const Previews = @import("Previews.zig");
const Seat = @import("Seat.zig");
const wm = &@import("main.zig").wm;

const delay_ms = 1000;

picture: ?*c.cairo_surface_t = null,
step: enum { covered, waiting, done } = .covered,
capture: ?*Previews.Capture = null,
/// The program that shows the wallpaper needs a moment at the start of the session. The output is black until then.
tries_left: u8 = 10,

pub fn initTimer() !void {
    const fd = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
    if (linux.errno(fd) != .SUCCESS) return error.TimerFailed;
    wm.wallpaper_timer = @intCast(fd);
}

fn setTimer() void {
    _ = linux.timerfd_settime(wm.wallpaper_timer, .{}, &.{ .it_value = Seat.timespec(delay_ms), .it_interval = .{ .sec = 0, .nsec = 0 } }, null);
}

/// The picture does not fit anymore.
pub fn drop(w: *Wallpaper) void {
    w.stop();
    w.step = .covered;
    w.dropPicture();
}

fn dropPicture(w: *Wallpaper) void {
    if (w.picture) |picture| c.cairo_surface_destroy(picture);
    w.picture = null;
}

fn stop(w: *Wallpaper) void {
    if (w.capture) |capture| capture.destroy();
    w.capture = null;
}

/// Windows have appeared or disappeared.
pub fn update(w: *Wallpaper, output: *const Output) void {
    if (wm.locked or output.hasWindows()) {
        w.stop();
        w.step = .covered;
    } else if (w.step == .covered) {
        w.step = .waiting;
        setTimer();
    }
}

/// Nothing else covers the wallpaper, for example a launcher.
pub fn isFree(output: *const Output) bool {
    return !wm.locked and !wm.seat.layer_focus and !wm.switcher.open and !wm.overview.shown and
        output.stage == null and !output.hasWindows();
}

pub fn handleTimer() void {
    var expirations: [8]u8 = undefined;
    _ = std.posix.read(wm.wallpaper_timer, &expirations) catch return;
    var again = false;
    for (wm.outputs.items) |output| {
        output.wallpaper.advance(output);
        if (output.wallpaper.step == .waiting) again = true;
    }
    if (again) setTimer();
}

fn advance(w: *Wallpaper, output: *Output) void {
    if (w.step != .waiting) return;
    if (w.capture) |capture| {
        const taken = capture.taken;
        w.stop();
        if (w.tries_left == 0 or (taken and !draw.isBlack(w.picture.?))) {
            w.step = .done;
            return;
        }
        w.tries_left -= 1;
        if (taken) w.dropPicture();
    }
    if (!isFree(output)) return;
    w.capture = wm.previews.takeWallpaper(output);
    if (w.capture == null) w.step = .done;
}
