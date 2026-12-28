//! Redraws one pixel of an output for a while after it was chosen in the picker. The portal
//! sends a new picture only after a change on the output, so without this a program which is
//! not ready for the first picture gets nothing from a still output.
const Nudge = @This();

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const linux = std.os.linux;

const Output = @import("Output.zig");
const Seat = @import("Seat.zig");
const wm = &@import("main.zig").wm;

const interval_ms = 250;
const count = 40;

const Surface = struct {
    wl_surface: *wl.Surface,
    shell: *river.ShellSurfaceV1,
    node: *river.NodeV1,
    buffer: *wl.Buffer,

    fn draw(surface: Surface) void {
        surface.wl_surface.attach(surface.buffer, 0, 0);
        surface.wl_surface.damageBuffer(0, 0, 1, 1);
        surface.wl_surface.commit();
    }
};

timer: i32 = -1,
/// Null if there is nothing to do.
output: ?*Output = null,
left: u32 = 0,
surface: ?Surface = null,
mapped: bool = false,

pub fn init(n: *Nudge) !void {
    const timer = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
    if (linux.errno(timer) != .SUCCESS) return error.TimerFailed;
    n.timer = @intCast(timer);
}

fn setTimer(n: *Nudge, ms: i32) void {
    const time = Seat.timespec(ms);
    _ = linux.timerfd_settime(n.timer, .{}, &.{ .it_value = time, .it_interval = time }, null);
}

pub fn start(n: *Nudge, output: *Output) void {
    n.output = output;
    n.left = count;
    n.setTimer(interval_ms);
    wm.markDirty();
}

pub fn forget(n: *Nudge, output: *Output) void {
    if (n.output == output) n.stop();
}

fn stop(n: *Nudge) void {
    n.output = null;
    n.setTimer(0);
    if (!n.mapped) return;
    n.mapped = false;
    n.surface.?.wl_surface.attach(null, 0, 0);
    n.surface.?.wl_surface.commit();
}

pub fn handleTimer(n: *Nudge) void {
    var expirations: [8]u8 = undefined;
    _ = std.posix.read(n.timer, &expirations) catch return;
    if (n.output == null) return;
    if (n.left == 0) return n.stop();
    n.left -= 1;
    if (n.mapped) n.surface.?.draw();
}

fn create() !Surface {
    const wl_surface = try wm.compositor.createSurface();
    // Clicks go through it.
    const region = try wm.compositor.createRegion();
    defer region.destroy();
    wl_surface.setInputRegion(region);
    const shell = try wm.obj.getShellSurface(wl_surface);
    return .{
        .wl_surface = wl_surface,
        .shell = shell,
        .node = try shell.getNode(),
        // Too weak to be seen. A fully transparent pixel may not count as a change.
        .buffer = try wm.single_pixel.createU32RgbaBuffer(0, 0, 0, 0x01010101),
    };
}

/// Must be called during a render sequence, after the windows were stacked.
pub fn render(n: *Nudge) !void {
    const output = n.output orelse return;
    if (n.surface == null) n.surface = try create();
    const surface = n.surface.?;
    surface.node.setPosition(output.usable.right() - 1, output.usable.bottom() - 1);
    surface.node.placeTop();
    if (n.mapped) return;
    surface.shell.syncNextCommit();
    surface.draw();
    n.mapped = true;
}
