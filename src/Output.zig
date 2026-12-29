//! A monitor as seen by window management. Modes and positions are set in displays.zig.
const Output = @This();

const std = @import("std");
const c = @import("c");
const wl = @import("wayland").client.wl;
const river = @import("wayland").client.river;

const workspace_count = @import("config.zig").workspace_count;
const Desktop = @import("Desktop.zig");
const Rect = @import("geometry.zig").Rect;
const Stage = @import("Stage.zig");
const Wm = @import("Wm.zig");
const wm = &@import("main.zig").wm;

obj: *river.OutputV1,
layer_shell: *river.LayerShellOutputV1,
desktop: Desktop,
wl_output: ?*wl.Output = null,
/// For example "DP-1".
name: ?[]const u8 = null,
workspace: ?*Wm.Workspace = null,
/// Only while something moves.
stage: ?*Stage = null,
/// The parts of the shared workspaces on this output.
parts: [workspace_count]Wm.Workspace = undefined,
rect: Rect = .{},
/// The part of the output which is not covered by bars.
usable: Rect = .{},
/// A small picture of the content for the picker, from the last time it was open.
picture: ?*c.cairo_surface_t = null,
/// The same without windows, for the overview.
wallpaper: ?*c.cairo_surface_t = null,

pub fn create(obj: *river.OutputV1) !*Output {
    const output = try wm.gpa.create(Output);
    errdefer wm.gpa.destroy(output);
    output.* = .{ .obj = obj, .layer_shell = try wm.layer_shell.getOutput(obj), .desktop = try .create() };
    output.initParts();
    obj.setListener(*Output, handleEvent, output);
    output.layer_shell.setListener(*Output, handleLayerShellEvent, output);
    return output;
}

pub fn initParts(output: *Output) void {
    for (&output.parts, 1..) |*part, number| part.* = .{ .number = @intCast(number), .part_of = output };
}

pub fn destroy(output: *Output) void {
    if (output.stage) |stage| stage.destroy();
    output.desktop.destroy();
    output.layer_shell.destroy();
    output.obj.destroy();
    if (output.wl_output) |wl_output| wl_output.release();
    if (output.name) |name| wm.gpa.free(name);
    if (output.picture) |picture| c.cairo_surface_destroy(picture);
    output.dropWallpaper();
    wm.gpa.destroy(output);
}

/// The wallpaper can be different from now on.
pub fn dropWallpaper(output: *Output) void {
    if (output.wallpaper) |wallpaper| c.cairo_surface_destroy(wallpaper);
    output.wallpaper = null;
}

fn handleEvent(_: *river.OutputV1, event: river.OutputV1.Event, output: *Output) void {
    switch (event) {
        .removed => wm.removeOutput(output),
        .wl_output => |args| {
            const wl_output = wm.registry.bind(args.name, wl.Output, 4) catch return;
            wl_output.setListener(*Output, handleWlOutput, output);
            output.wl_output = wl_output;
        },
        .position => |args| {
            output.rect.x = args.x;
            output.rect.y = args.y;
            output.usable = output.rect;
        },
        .dimensions => |args| {
            output.rect.w = args.width;
            output.rect.h = args.height;
            output.usable = output.rect;
            output.dropWallpaper();
        },
    }
}

fn handleWlOutput(_: *wl.Output, event: wl.Output.Event, output: *Output) void {
    switch (event) {
        .name => |args| if (output.name == null) {
            output.name = wm.gpa.dupe(u8, std.mem.span(args.name)) catch Wm.oom();
            wm.markDirty(); // The output can get a workspace now.
        },
        else => {},
    }
}

fn handleLayerShellEvent(_: *river.LayerShellOutputV1, event: river.LayerShellOutputV1.Event, output: *Output) void {
    switch (event) {
        .non_exclusive_area => |args| output.usable = .{ .x = args.x, .y = args.y, .w = args.width, .h = args.height },
    }
}
