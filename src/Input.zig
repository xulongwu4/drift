//! Applies the configuration of keyboards, mice and touchpads.
const Input = @This();

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const cfg = @import("config.zig");
const wm = &@import("main.zig").wm;

const log = std.log.scoped(.input);

const Device = struct {
    obj: *river.InputDeviceV1,
    type: ?river.InputDeviceV1.Type = null,
    name: ?[]const u8 = null,
    libinput: ?*Libinput = null,

    fn apply(device: *Device) void {
        const name = device.name orelse return;
        const device_type = device.type orelse return;
        if (device_type == .keyboard) {
            const keyboard = wm.config().keyboard;
            device.obj.setRepeatInfo(keyboard.repeat_rate, keyboard.repeat_delay);
        }
        if (device_type != .pointer) return;
        for (wm.config().pointers) |*pointer| {
            if (!cfg.glob(pointer.name, name)) continue;
            if (pointer.scroll_factor) |factor| device.obj.setScrollFactor(.fromDouble(factor));
            if (device.libinput) |libinput| libinput.apply(pointer) catch |err| log.err("{s}: {t}", .{ name, err });
        }
    }
};

const Libinput = struct {
    obj: *river.LibinputDeviceV1,
    device: ?*Device = null,
    configured: bool = false,

    fn apply(l: *Libinput, pointer: *const cfg.Config.Pointer) !void {
        if (pointer.natural_scroll) |on| watch(try l.obj.setNaturalScroll(if (on) .enabled else .disabled));
        if (pointer.tap) |on| watch(try l.obj.setTap(if (on) .enabled else .disabled));
        if (pointer.accel_profile) |profile| watch(try l.obj.setAccelProfile(switch (profile) {
            .flat => .flat,
            .adaptive => .adaptive,
        }));
        if (pointer.accel_speed) |speed| {
            var value = speed;
            var array: wl.Array = .{ .size = @sizeOf(f64), .alloc = @sizeOf(f64), .data = &value };
            watch(try l.obj.setAccelSpeed(&array));
        }
    }
};

devices: std.ArrayList(*Device) = .empty,

pub fn init(input: *Input, manager: *river.InputManagerV1, libinput: ?*river.LibinputConfigV1) void {
    manager.setListener(*Input, handleManager, input);
    if (libinput) |l| l.setListener(*Input, handleLibinput, input);
}

pub fn apply(input: *Input) void {
    for (input.devices.items) |device| device.apply();
}

/// Results have to be received, although options which a device lacks are no error.
fn watch(result: *river.LibinputResultV1) void {
    result.setListener(?*anyopaque, handleResult, null);
}

fn handleResult(result: *river.LibinputResultV1, event: river.LibinputResultV1.Event, _: ?*anyopaque) void {
    if (event == .invalid) log.err("a pointer option is invalid", .{});
    _ = result;
}

fn handleManager(_: *river.InputManagerV1, event: river.InputManagerV1.Event, input: *Input) void {
    switch (event) {
        .input_device => |args| {
            const device = wm.gpa.create(Device) catch return;
            device.* = .{ .obj = args.id };
            args.id.setListener(*Device, handleDevice, device);
            input.devices.append(wm.gpa, device) catch return;
        },
        .finished => {},
    }
}

fn handleDevice(_: *river.InputDeviceV1, event: river.InputDeviceV1.Event, device: *Device) void {
    switch (event) {
        .type => |args| device.type = args.type,
        .name => |args| {
            device.name = wm.gpa.dupe(u8, std.mem.span(args.name)) catch null;
            log.info("found {t} \"{s}\"", .{ device.type orelse .keyboard, device.name orelse "" });
        },
        .done => device.apply(),
        .removed => {
            const devices = &wm.input.devices;
            if (std.mem.indexOfScalar(*Device, devices.items, device)) |i| _ = devices.swapRemove(i);
            if (device.libinput) |l| l.device = null;
            if (device.name) |name| wm.gpa.free(name);
            device.obj.destroy();
            wm.gpa.destroy(device);
        },
    }
}

fn handleLibinput(_: *river.LibinputConfigV1, event: river.LibinputConfigV1.Event, _: *Input) void {
    switch (event) {
        .libinput_device => |args| {
            const libinput = wm.gpa.create(Libinput) catch return;
            libinput.* = .{ .obj = args.id };
            args.id.setListener(*Libinput, handleLibinputDevice, libinput);
        },
        .finished => {},
    }
}

fn handleLibinputDevice(_: *river.LibinputDeviceV1, event: river.LibinputDeviceV1.Event, libinput: *Libinput) void {
    switch (event) {
        .input_device => |args| {
            const obj = args.device orelse return;
            const device: *Device = @ptrCast(@alignCast(obj.getUserData() orelse return));
            libinput.device = device;
            device.libinput = libinput;
        },
        .done => {
            // River sends this again after every change, including our own ones.
            if (libinput.configured) return;
            libinput.configured = true;
            if (libinput.device) |device| device.apply();
        },
        .removed => {
            if (libinput.device) |device| device.libinput = null;
            libinput.obj.destroy();
            wm.gpa.destroy(libinput);
        },
        else => {},
    }
}
