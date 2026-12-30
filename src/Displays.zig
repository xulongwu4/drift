//! Applies the mode, position, scale and rotation of monitors.
const Displays = @This();

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;

const cfg = @import("config.zig");
const geometry = @import("geometry.zig");
const Rect = geometry.Rect;
const wm = &@import("main.zig").wm;

const log = std.log.scoped(.displays);

const Head = struct {
    obj: *zwlr.OutputHeadV1,
    name: ?[]const u8 = null,
    enabled: bool = false,
    modes: std.ArrayList(*Mode) = .empty,
    current: ?*Mode = null,
    x: i32 = 0,
    y: i32 = 0,
    scale: wl.Fixed = .fromInt(1),
    transform: i32 = 0,

    fn wanted(head: *const Head) ?*const cfg.Config.Output {
        for (wm.config().outputs) |*output| {
            if (std.mem.eql(u8, output.name, head.name orelse "")) return output;
        }
        return null;
    }

    /// The part of the desktop which it will show, calculated like in River.
    fn rect(head: *const Head) Rect {
        var r: Rect = .{ .x = head.x, .y = head.y };
        if (head.current) |mode| {
            r.w = mode.w;
            r.h = mode.h;
        }
        var scale = head.scale;
        var transform = head.transform;
        if (head.wanted()) |output| {
            if (output.mode) |mode| {
                r.w = mode.w;
                r.h = mode.h;
            }
            if (output.position) |p| {
                r.x = p[0];
                r.y = p[1];
            }
            if (output.scale) |s| scale = .fromDouble(s);
            if (output.transform) |t| transform = @backingInt(t);
        }
        if (@mod(transform, 2) != 0) std.mem.swap(i32, &r.w, &r.h);
        const factor = @round(@as(f32, @floatCast(scale.toDouble())) * 120) / 120;
        r.w = @intFromFloat(@as(f32, @floatFromInt(r.w)) / factor);
        r.h = @intFromFloat(@as(f32, @floatFromInt(r.h)) / factor);
        return r;
    }
};

const Mode = struct {
    obj: *zwlr.OutputModeV1,
    head: *Head,
    w: i32 = 0,
    h: i32 = 0,
    /// In mHz.
    refresh: i32 = 0,
};

manager: ?*zwlr.OutputManagerV1 = null,
heads: std.ArrayList(*Head) = .empty,
serial: ?u32 = null,
/// The configuration has to be applied when River has sent all state.
pending: bool = true,

pub fn init(d: *Displays, manager: *zwlr.OutputManagerV1) void {
    d.manager = manager;
    manager.setListener(*Displays, handleEvent, d);
}

/// Apply the configuration again, for example because it has changed.
pub fn apply(d: *Displays) void {
    d.pending = true;
    if (d.serial != null) d.send() catch |err| log.err("failed to configure outputs: {t}", .{err});
}

fn send(d: *Displays) !void {
    const outputs = wm.config().outputs;
    d.pending = false;
    if (outputs.len == 0) return;
    // Outputs which have a position in the configuration come first, the others must not overlap them.
    var placed: std.ArrayList(Rect) = .empty;
    defer placed.deinit(wm.gpa);
    try placed.ensureTotalCapacity(wm.gpa, d.heads.items.len);
    for (d.heads.items) |head| if (head.wanted()) |output| {
        if (output.enabled and output.position != null) placed.appendAssumeCapacity(head.rect());
    };
    const configuration = try d.manager.?.createConfiguration(d.serial.?);
    configuration.setListener(*Displays, handleResult, d);
    for (d.heads.items) |head| {
        const wanted = head.wanted();
        if (!(if (wanted) |w| w.enabled else head.enabled)) {
            configuration.disableHead(head.obj);
            continue;
        }
        const config_head = try configuration.enableHead(head.obj);
        defer config_head.destroy();
        if (wanted == null or wanted.?.position == null) {
            const place = geometry.besideOthers(head.rect(), placed.items);
            placed.appendAssumeCapacity(place);
            config_head.setPosition(place.x, place.y);
        }
        const output = wanted orelse continue;
        if (output.mode) |mode| {
            if (findMode(head, mode.w, mode.h, mode.hz)) |m| {
                config_head.setMode(m.obj);
            } else {
                config_head.setCustomMode(mode.w, mode.h, @intFromFloat(mode.hz * 1000));
            }
        }
        if (output.position) |p| config_head.setPosition(p[0], p[1]);
        if (output.scale) |scale| config_head.setScale(.fromDouble(scale));
        if (output.transform) |t| config_head.setTransform(@fromBackingInt(@intCast(@backingInt(t))));
    }
    configuration.apply();
}

/// A mistake in a name looks like a monitor which is not plugged in.
fn reportMissing(d: *const Displays) void {
    var buf: [256]u8 = undefined;
    var names: std.Io.Writer = .fixed(&buf);
    for (d.heads.items) |head| names.print(" {s}", .{head.name orelse "?"}) catch break;
    for (wm.config().outputs) |*output| {
        for (d.heads.items) |head| {
            if (std.mem.eql(u8, output.name, head.name orelse "")) break;
        } else log.warn("{s} is not connected, only{s}", .{ output.name, names.buffered() });
    }
}

/// The mode with the closest refresh rate, or the highest one if hz is 0.
fn findMode(head: *const Head, w: i32, h: i32, hz: f64) ?*Mode {
    var best: ?*Mode = null;
    for (head.modes.items) |mode| {
        if (mode.w != w or mode.h != h) continue;
        const current = best orelse {
            best = mode;
            continue;
        };
        if (hz == 0) {
            if (mode.refresh > current.refresh) best = mode;
        } else if (distance(mode, hz) < distance(current, hz)) best = mode;
    }
    if (best) |mode| if (hz != 0 and distance(mode, hz) > 1000) return null;
    return best;
}

fn distance(mode: *const Mode, hz: f64) f64 {
    return @abs(@as(f64, @floatFromInt(mode.refresh)) - hz * 1000);
}

fn handleEvent(_: *zwlr.OutputManagerV1, event: zwlr.OutputManagerV1.Event, d: *Displays) void {
    switch (event) {
        .head => |args| {
            const head = wm.gpa.create(Head) catch return;
            head.* = .{ .obj = args.head };
            args.head.setListener(*Head, handleHead, head);
            d.heads.append(wm.gpa, head) catch return;
            d.pending = true;
        },
        .done => |args| {
            d.serial = args.serial;
            if (d.pending) d.apply();
        },
        .finished => d.serial = null,
    }
}

fn handleHead(_: *zwlr.OutputHeadV1, event: zwlr.OutputHeadV1.Event, head: *Head) void {
    switch (event) {
        .name => |args| head.name = wm.gpa.dupe(u8, std.mem.span(args.name)) catch null,
        .enabled => |args| head.enabled = args.enabled != 0,
        .mode => |args| {
            const mode = wm.gpa.create(Mode) catch return;
            mode.* = .{ .obj = args.mode, .head = head };
            args.mode.setListener(*Mode, handleMode, mode);
            head.modes.append(wm.gpa, mode) catch return;
        },
        .current_mode => |args| head.current = for (head.modes.items) |mode| {
            if (mode.obj == args.mode) break mode;
        } else null,
        .position => |args| {
            head.x = args.x;
            head.y = args.y;
        },
        .scale => |args| head.scale = args.scale,
        .transform => |args| head.transform = @intCast(@backingInt(args.transform)),
        .finished => {
            const heads = &wm.displays.heads;
            if (std.mem.indexOfScalar(*Head, heads.items, head)) |i| _ = heads.swapRemove(i);
            for (head.modes.items) |mode| {
                mode.obj.release();
                wm.gpa.destroy(mode);
            }
            head.modes.deinit(wm.gpa);
            if (head.name) |name| wm.gpa.free(name);
            head.obj.release();
            wm.gpa.destroy(head);
        },
        else => {},
    }
}

fn handleMode(_: *zwlr.OutputModeV1, event: zwlr.OutputModeV1.Event, mode: *Mode) void {
    switch (event) {
        .size => |args| {
            mode.w = args.width;
            mode.h = args.height;
        },
        .refresh => |args| mode.refresh = args.refresh,
        .preferred => {},
        .finished => {
            if (mode.head.current == mode) mode.head.current = null;
            const modes = &mode.head.modes;
            if (std.mem.indexOfScalar(*Mode, modes.items, mode)) |i| _ = modes.swapRemove(i);
            mode.obj.release();
            wm.gpa.destroy(mode);
        },
    }
}

fn handleResult(obj: *zwlr.OutputConfigurationV1, event: zwlr.OutputConfigurationV1.Event, d: *Displays) void {
    switch (event) {
        .succeeded => d.reportMissing(),
        .failed => log.err("the output configuration was rejected", .{}),
        .cancelled => d.pending = true, // A new done event follows.
    }
    obj.destroy();
}
