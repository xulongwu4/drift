//! `zig-wm idle`: locks the screen and turns the monitors off while the user is away,
//! and locks before the computer sleeps.
//!
//! It is a process of its own, so that a crash does not take the window manager down.
//! River tells how long there was no input, and leaves out the time in which a window
//! asks to stay awake. Other applications ask over D-Bus. The window manager tells
//! whether the screen is really locked, and until then logind has to wait with sleep.
const Idle = @This();

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const c = @import("c");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const ext = wayland.client.ext;
const zwlr = wayland.client.zwlr;

const cfg = @import("config.zig");
const Ipc = @import("Ipc.zig");
const main = @import("main.zig");

const log = std.log.scoped(.idle);

pub const logind = "org.freedesktop.login1";
pub const logind_path = "/org/freedesktop/login1";
pub const logind_manager = "org.freedesktop.login1.Manager";
const screen_saver = "org.freedesktop.ScreenSaver";

const first_retry_ms = 1000;
const max_retry_ms = 30_000;

/// How often the command for the lock screen runs before sleep, if the screen stays open.
const max_lock_tries = 10;
const lock_retry_ms = 1000;

gpa: std.mem.Allocator,
io: std.Io,
env: *const std.process.Environ.Map,
loaded: cfg.Loaded,

seat: ?*wl.Seat = null,
notifier: ?*ext.IdleNotifierV1 = null,
power: ?*zwlr.OutputPowerManagerV1 = null,
outputs: std.ArrayList(Output) = .empty,

lock_timer: Timer = .{ .step = .lock },
screens_timer: Timer = .{ .step = .screens_off },
/// Runs only while the screen is locked.
locked_timer: Timer = .{ .step = .locked_screens_off },

/// The connection to the window manager, whether it has answered, and what it said last.
wm: i32 = -1,
answered: bool = false,
locked: bool = false,

config_hash: ?u64 = null,

/// When to connect again to what is missing, and how long to wait after that.
retry_at: i64 = 0,
retry_ms: i64 = first_retry_ms,

system: ?*c.sd_bus = null,
/// logind has started or ended, so what was set up there is gone.
logind_changed: bool = false,
session: ?*c.sd_bus = null,
/// While this is open, logind waits a few seconds before the computer sleeps.
sleep_delay: i32 = -1,
sleep_coming: bool = false,
/// When to run the lock command before sleep, and how many times at most.
lock_at: i64 = 0,
lock_tries: u32 = 0,
/// A program like systemd-inhibit asks logind to stay awake.
logind_inhibited: bool = false,
inhibitors: Inhibitors = .{},

const Output = struct { name: u32, obj: *wl.Output };

const Timer = struct {
    step: enum { lock, screens_off, locked_screens_off },
    obj: ?*ext.IdleNotificationV1 = null,
    /// Whether the step ran since the last input.
    done: bool = false,
};

/// The requests of applications to stay awake.
const Inhibitors = struct {
    list: std.ArrayList(Inhibitor) = .empty,
    last_cookie: u32 = 0,

    const Inhibitor = struct { cookie: u32, sender: []const u8 };

    fn add(i: *Inhibitors, gpa: std.mem.Allocator, sender: []const u8) !u32 {
        try i.list.ensureUnusedCapacity(gpa, 1);
        i.last_cookie +%= 1;
        i.list.appendAssumeCapacity(.{ .cookie = i.last_cookie, .sender = try gpa.dupe(u8, sender) });
        return i.last_cookie;
    }

    /// Without a cookie, all requests of the application are removed, and without a sender those of all.
    fn remove(i: *Inhibitors, gpa: std.mem.Allocator, sender: ?[]const u8, cookie: ?u32) void {
        var n = i.list.items.len;
        while (n > 0) {
            n -= 1;
            const item = i.list.items[n];
            if (sender) |wanted| if (!std.mem.eql(u8, item.sender, wanted)) continue;
            if (cookie) |wanted| if (item.cookie != wanted) continue;
            gpa.free(item.sender);
            _ = i.list.swapRemove(n);
        }
    }
};

/// Returns when River ends. After an error, it can be started again.
pub fn run(init: std.process.Init, path: []const u8, loaded: cfg.Loaded) !void {
    main.reapChildren();
    const display = wl.Display.connect(null) catch {
        log.err("no Wayland compositor is running", .{});
        return;
    };
    var d: Idle = .{ .gpa = init.gpa, .io = init.io, .env = init.environ_map, .loaded = loaded };

    const watcher = main.watchConfig(init, path) catch |err| blk: {
        log.err("changes of the configuration are not noticed: {t}", .{err});
        break :blk -1;
    };

    const registry = try display.getRegistry();
    registry.setListener(*Idle, handleRegistry, &d);
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;
    if (d.seat == null or d.notifier == null or d.power == null) return error.MissingProtocol;

    // They are still off if this program crashed after it had turned them off.
    d.setScreens(.on);
    d.startTimers();
    // The file may have changed before it was watched.
    d.reload(path);

    while (true) {
        // New requests to stay awake come before the timers.
        d.processBuses();
        if (display.dispatchPending() != .SUCCESS) return main.disconnected(display);
        d.lockBeforeSleep();
        // Turn the monitors on before something that can take longer.
        _ = display.flush();
        d.connectMissing();
        // The calls may have received other messages.
        d.processBuses();
        while (!display.prepareRead()) {
            if (display.dispatchPending() != .SUCCESS) return main.disconnected(display);
        }
        _ = display.flush();
        var fds = [_]posix.pollfd{
            .{ .fd = display.getFd(), .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = d.wm, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = watcher, .events = posix.POLL.IN, .revents = 0 },
            busPoll(d.system),
            busPoll(d.session),
        };
        _ = posix.poll(&fds, d.timeout()) catch |err| {
            display.cancelRead();
            return err;
        };
        if (fds[0].revents != 0) {
            if (display.readEvents() != .SUCCESS) return main.disconnected(display);
        } else display.cancelRead();

        if (fds[1].revents != 0) d.receiveLock();
        if (fds[2].revents != 0) {
            var buf: [4096]u8 align(8) = undefined;
            _ = posix.read(watcher, &buf) catch 0;
            d.reload(path);
        }
    }
}

fn isMissing(d: *const Idle) bool {
    return !d.answered or d.system == null or d.session == null or (d.sleep_delay < 0 and !d.sleep_coming);
}

/// Connect to everything at the start, and again to what was lost. The pauses get longer
/// while something is missing.
fn connectMissing(d: *Idle) void {
    if (d.retryTimeout() != 0) return;
    if (d.wm < 0) d.connectWm();
    if (d.system == null) d.connectSystem();
    if (d.session == null) d.connectSession();
    if (d.system != null and d.sleep_delay < 0 and !d.sleep_coming) d.delaySleep();
    d.retry_at = d.now() + d.retry_ms;
    d.retry_ms = if (d.isMissing()) @min(2 * d.retry_ms, max_retry_ms) else first_retry_ms;
}

/// Milliseconds until something has to be connected, -1 if nothing is missing.
fn retryTimeout(d: *const Idle) i32 {
    if (!d.isMissing()) return -1;
    return @intCast(std.math.clamp(d.retry_at - d.now(), 0, max_retry_ms));
}

/// Try it at once, and with short pauses after that.
fn connectNow(d: *Idle) void {
    d.retry_at = 0;
    d.retry_ms = first_retry_ms;
}

/// Milliseconds until there is something to do without a new message, or -1.
fn timeout(d: *const Idle) i32 {
    const retry = d.retryTimeout();
    if (!d.mustLock()) return retry;
    const lock_in: i32 = @intCast(std.math.clamp(d.lock_at - d.now(), 0, lock_retry_ms));
    return if (retry < 0) lock_in else @min(retry, lock_in);
}

fn now(d: *const Idle) i64 {
    return std.Io.Clock.awake.now(d.io).toMilliseconds();
}

/// Do not repeat this for every new try.
fn complain(d: *const Idle, comptime text: []const u8) void {
    if (d.retry_ms == first_retry_ms) log.err(text, .{});
}

fn config(d: *const Idle) *const cfg.Config.Idle {
    return &d.loaded.config.idle;
}

fn reload(d: *Idle, path: []const u8) void {
    // The file is missing or empty while it is being written.
    const text = main.readConfig(d.gpa, d.io, path) catch return;
    defer d.gpa.free(text);
    const hash = std.hash.Wyhash.hash(0, text);
    if (text.len == 0 or hash == d.config_hash) return;
    d.config_hash = hash;
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    // The window manager reads the same file and shows the mistakes.
    const loaded = cfg.parse(d.gpa, text, path, &discarding.writer) catch return;
    d.loaded.deinit();
    d.loaded = loaded;
    d.startTimers();
}

fn handleRegistry(registry: *wl.Registry, event: wl.Registry.Event, d: *Idle) void {
    switch (event) {
        .global => |global| {
            if (std.mem.orderZ(u8, global.interface, wl.Seat.interface.name) == .eq) {
                if (d.seat == null) d.seat = registry.bind(global.name, wl.Seat, 1) catch null;
            } else if (std.mem.orderZ(u8, global.interface, ext.IdleNotifierV1.interface.name) == .eq) {
                if (global.version >= 2) d.notifier = registry.bind(global.name, ext.IdleNotifierV1, 2) catch null;
            } else if (std.mem.orderZ(u8, global.interface, zwlr.OutputPowerManagerV1.interface.name) == .eq) {
                d.power = registry.bind(global.name, zwlr.OutputPowerManagerV1, 1) catch null;
            } else if (std.mem.orderZ(u8, global.interface, wl.Output.interface.name) == .eq) {
                // A new monitor stays on even if the others are off. Some disconnect when they are
                // turned off and come back as a new one, which would never end.
                const obj = registry.bind(global.name, wl.Output, 3) catch return;
                d.outputs.append(d.gpa, .{ .name = global.name, .obj = obj }) catch obj.release();
            }
        },
        .global_remove => |global| for (d.outputs.items, 0..) |output, i| {
            if (output.name != global.name) continue;
            output.obj.release();
            _ = d.outputs.swapRemove(i);
            return;
        },
    }
}

fn setScreens(d: *Idle, mode: zwlr.OutputPowerV1.Mode) void {
    for (d.outputs.items) |output| {
        const power = d.power.?.getOutputPower(output.obj) catch continue;
        power.setMode(mode);
        // Other programs cannot use or read the power of a monitor while this object exists.
        power.destroy();
    }
}

fn startTimers(d: *Idle) void {
    d.startTimer(&d.lock_timer);
    d.startTimer(&d.screens_timer);
    d.startTimer(&d.locked_timer);
}

/// Count from now on.
fn startTimer(d: *Idle, timer: *Timer) void {
    // The old timer would have turned them on at the next input.
    d.undo(timer);
    if (timer.obj) |obj| obj.destroy();
    timer.* = .{ .step = timer.step };
    const after = switch (timer.step) {
        .lock => (d.config().lock orelse return).after,
        .screens_off => (d.config().screens_off orelse return).after,
        .locked_screens_off => blk: {
            if (!d.locked) return;
            break :blk (d.config().screens_off orelse return).after_lock orelse return;
        },
    };
    const ms = after * std.time.ms_per_s;
    timer.obj = switch (timer.step) {
        .lock, .screens_off => d.notifier.?.getIdleNotification(ms, d.seat.?),
        // Nobody sees the video behind the lock screen.
        .locked_screens_off => d.notifier.?.getInputIdleNotification(ms, d.seat.?),
    } catch return;
    timer.obj.?.setListener(*Idle, handleTimer, d);
}

fn handleTimer(obj: *ext.IdleNotificationV1, event: ext.IdleNotificationV1.Event, d: *Idle) void {
    const timer = for ([_]*Timer{ &d.lock_timer, &d.screens_timer, &d.locked_timer }) |timer| {
        if (obj == timer.obj) break timer;
    } else return;
    switch (event) {
        .idled => {
            // The timer starts again after the last request to stay awake.
            if (timer.step != .locked_screens_off and d.inhibited()) return;
            timer.done = true;
            switch (timer.step) {
                .lock => d.lock(),
                .screens_off, .locked_screens_off => d.setScreens(.off),
            }
        },
        .resumed => d.undo(timer),
    }
}

/// Turn the monitors on if this timer has turned them off.
fn undo(d: *Idle, timer: *Timer) void {
    const off = timer.done and switch (timer.step) {
        .lock => false,
        // This is no input if a video starts behind the lock screen. The other timer knows.
        .screens_off => !d.locked_timer.done,
        .locked_screens_off => true,
    };
    timer.done = false;
    if (off) d.setScreens(.on);
}

fn inhibited(d: *const Idle) bool {
    return d.logind_inhibited or d.inhibitors.list.items.len > 0;
}

/// Call this after a request to stay awake has ended.
fn released(d: *Idle) void {
    if (d.inhibited()) return;
    // A timer which is done waits for input, for example to turn the monitors on.
    for ([_]*Timer{ &d.lock_timer, &d.screens_timer }) |timer| if (!timer.done) d.startTimer(timer);
}

/// The window manager may not know that the screen was unlocked, so do not ask it here.
fn lock(d: *Idle) void {
    if (d.config().lock) |settings| d.spawn(settings.run);
}

fn mustLock(d: *const Idle) bool {
    return d.sleep_coming and !d.locked and d.lock_tries > 0 and d.config().lock != null;
}

/// If the screen is just being unlocked, the lock command can come too early.
/// Repeat it until the screen is locked.
fn lockBeforeSleep(d: *Idle) void {
    if (!d.mustLock() or d.now() < d.lock_at) return;
    d.lock();
    d.lock_tries -= 1;
    d.lock_at = d.now() + lock_retry_ms;
}

fn spawn(d: *Idle, command: []const u8) void {
    _ = std.process.spawn(d.io, .{
        .argv = &.{ "/bin/sh", "-c", command },
        .environ_map = d.env,
        .stdin = .ignore,
    }) catch |err| log.err("failed to run {s}: {t}", .{ command, err });
}

fn connectWm(d: *Idle) void {
    // Do not wait here if the window manager hangs.
    d.wm = Ipc.connect(d.env, linux.SOCK.NONBLOCK) catch return;
    const line = "watch lock\n";
    _ = linux.sendto(d.wm, line, line.len, linux.MSG.NOSIGNAL, null, 0);
}

fn disconnectWm(d: *Idle) void {
    _ = linux.close(d.wm);
    d.wm = -1;
    d.answered = false;
    d.locked = false;
}

fn receiveLock(d: *Idle) void {
    var buf: [4096]u8 = undefined;
    const n = posix.read(d.wm, &buf) catch 0;
    if (n == 0) return d.disconnectWm();
    d.locked = isLocked(buf[0..n]) orelse return;
    d.answered = true;
    if (!d.isMissing()) d.retry_ms = first_retry_ms;
    // A fingerprint can unlock it without input, which the timers would wait for.
    if (!d.locked and !d.sleep_coming and d.lock_timer.done) d.startTimers();
    // It goes on while the window manager starts again.
    if (d.locked != (d.locked_timer.obj != null)) d.startTimer(&d.locked_timer);
    d.allowSleep();
}

/// What the last line of the window manager says.
pub fn isLocked(text: []const u8) ?bool {
    const locked = std.mem.lastIndexOf(u8, text, "\"locked\"");
    const unlocked = std.mem.lastIndexOf(u8, text, "\"unlocked\"");
    if (locked == null and unlocked == null) return null;
    return unlocked == null or (locked != null and locked.? > unlocked.?);
}

/// Let the computer sleep as soon as the screen is locked. If that takes too long,
/// logind stops waiting on its own.
fn allowSleep(d: *Idle) void {
    if (!d.sleep_coming or d.sleep_delay < 0) return;
    if (d.config().lock != null and !d.locked) return;
    _ = linux.close(d.sleep_delay);
    d.sleep_delay = -1;
}

fn delaySleep(d: *Idle) void {
    var reply: ?*c.sd_bus_message = null;
    defer _ = c.sd_bus_message_unref(reply);
    var fd: c_int = -1;
    if (c.sd_bus_call_method(d.system, logind, logind_path, logind_manager, "Inhibit", null, &reply, "ssss", "sleep", "zig-wm", "Lock the screen first", "delay") >= 0 and
        c.sd_bus_message_read(reply, "h", &fd) >= 0)
    {
        // The message closes its own descriptor.
        const copy = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 0);
        if (linux.errno(copy) == .SUCCESS) d.sleep_delay = @intCast(copy);
    }
    if (d.sleep_delay < 0) d.complain("logind does not wait before sleep, the screen may be locked too late");
}

fn connectSystem(d: *Idle) void {
    if (c.sd_bus_open_system(&d.system) < 0) {
        d.complain("there is no system bus, so the screen is not locked before sleep");
        return;
    }
    const bus = d.system;
    // After sleep, logind can be slow.
    _ = c.sd_bus_set_method_call_timeout(bus, 5 * std.time.us_per_s);
    if (c.sd_bus_match_signal(bus, null, logind, logind_path, logind_manager, "PrepareForSleep", handleSleep, d) < 0 or
        c.sd_bus_match_signal(bus, null, logind, logind_path, "org.freedesktop.DBus.Properties", "PropertiesChanged", handleLogindProperties, d) < 0 or
        c.sd_bus_add_match(bus, null, "type='signal',sender='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ logind ++ "'", handleLogindChanged, d) < 0)
    {
        d.complain("sleep is not noticed, so the screen is not locked before it");
        d.system = c.sd_bus_close_unref(bus);
        return;
    }
    d.watchLockRequests();
    var value: [*c]u8 = null;
    if (c.sd_bus_get_property_string(bus, logind, logind_path, logind_manager, "BlockInhibited", null, &value) >= 0) {
        defer std.c.free(value);
        d.setLogindInhibited(value);
    } else d.complain("systemd-inhibit may not keep the screen on");
}

/// The signal of `loginctl lock-session`.
fn watchLockRequests(d: *Idle) void {
    const id = d.gpa.dupeSentinel(u8, d.env.get("XDG_SESSION_ID") orelse "auto", 0) catch return;
    defer d.gpa.free(id);
    var reply: ?*c.sd_bus_message = null;
    defer _ = c.sd_bus_message_unref(reply);
    var path: [*c]const u8 = null;
    if (c.sd_bus_call_method(d.system, logind, logind_path, logind_manager, "GetSession", null, &reply, "s", id.ptr) < 0 or
        c.sd_bus_message_read(reply, "o", &path) < 0 or
        c.sd_bus_match_signal(d.system, null, logind, path, "org.freedesktop.login1.Session", "Lock", handleLockRequest, d) < 0)
        d.complain("loginctl lock-session does not lock the screen");
}

fn handleLogindChanged(_: ?*c.sd_bus_message, data: ?*anyopaque, _: [*c]c.sd_bus_error) callconv(.c) c_int {
    from(data).logind_changed = true;
    return 0;
}

fn handleLockRequest(_: ?*c.sd_bus_message, data: ?*anyopaque, _: [*c]c.sd_bus_error) callconv(.c) c_int {
    from(data).lock();
    return 0;
}

fn handleSleep(message: ?*c.sd_bus_message, data: ?*anyopaque, _: [*c]c.sd_bus_error) callconv(.c) c_int {
    const d = from(data);
    var begins: c_int = 0;
    if (c.sd_bus_message_read(message, "b", &begins) < 0) return 0;
    d.sleep_coming = begins != 0;
    if (d.sleep_coming) {
        // The screen may have been unlocked a moment ago. The first answer to a new connection is up to
        // date. The lock command does not wait for it, because the window manager may not answer in time.
        if (d.wm >= 0) d.disconnectWm();
        d.connectWm();
        d.lock_at = 0;
        d.lock_tries = max_lock_tries;
        d.allowSleep();
        return 0;
    }
    if (d.config().lock != null and !d.locked) log.err("the computer slept before the screen was locked", .{});
    d.setScreens(.on);
    d.startTimers();
    if (d.config().after_sleep) |command| d.spawn(command);
    // Ask logind right away to wait next time too. The main loop does it, because it can be slow.
    d.connectNow();
    return 0;
}

fn handleLogindProperties(message: ?*c.sd_bus_message, data: ?*anyopaque, _: [*c]c.sd_bus_error) callconv(.c) c_int {
    if (c.sd_bus_message_skip(message, "s") < 0 or c.sd_bus_message_enter_container(message, 'a', "{sv}") < 0) return 0;
    while (c.sd_bus_message_enter_container(message, 'e', "sv") > 0) {
        var name: [*c]const u8 = null;
        if (c.sd_bus_message_read(message, "s", &name) < 0) return 0;
        if (std.mem.eql(u8, std.mem.span(name), "BlockInhibited")) {
            var value: [*c]const u8 = null;
            if (c.sd_bus_message_read(message, "v", "s", &value) >= 0) from(data).setLogindInhibited(value);
            return 0;
        }
        if (c.sd_bus_message_skip(message, "v") < 0 or c.sd_bus_message_exit_container(message) < 0) return 0;
    }
    return 0;
}

/// `blocked` is a list like shutdown:idle.
fn setLogindInhibited(d: *Idle, blocked: [*:0]const u8) void {
    const before = d.logind_inhibited;
    d.logind_inhibited = false;
    var words = std.mem.tokenizeScalar(u8, std.mem.span(blocked), ':');
    while (words.next()) |word| {
        if (std.mem.eql(u8, word, "idle")) d.logind_inhibited = true;
    }
    if (before) d.released();
}

fn connectSession(d: *Idle) void {
    if (c.sd_bus_open_user(&d.session) < 0) {
        d.complain("there is no session bus, so calls and some videos do not keep the screen on");
        return;
    }
    const bus = d.session;
    _ = c.sd_bus_set_method_call_timeout(bus, std.time.us_per_s);
    var rc: c_int = 0;
    // Applications use both paths.
    for ([_][*:0]const u8{ "/org/freedesktop/ScreenSaver", "/ScreenSaver" }) |path| {
        if (rc >= 0) rc = c.sd_bus_add_object(bus, null, path, handleScreenSaver, d);
    }
    // Without the signal, the requests of an application which has crashed would never end.
    if (rc >= 0) rc = c.sd_bus_add_match(bus, null, "type='signal',sender='org.freedesktop.DBus',member='NameOwnerChanged',arg2=''", handleGone, d);
    if (rc >= 0) rc = c.sd_bus_request_name(bus, screen_saver, c.SD_BUS_NAME_QUEUE);
    if (rc < 0) {
        d.complain("applications cannot ask to stay awake: no name on the session bus");
        d.session = c.sd_bus_close_unref(bus);
    } else if (rc == 0) {
        log.warn("applications ask another program to stay awake until that one ends", .{});
    }
}

fn handleScreenSaver(message: ?*c.sd_bus_message, data: ?*anyopaque, _: [*c]c.sd_bus_error) callconv(.c) c_int {
    const d = from(data);
    const sender = std.mem.span(c.sd_bus_message_get_sender(message) orelse return 0);
    if (c.sd_bus_message_is_method_call(message, screen_saver, "Inhibit") > 0) {
        var application: [*c]const u8 = null;
        var reason: [*c]const u8 = null;
        if (c.sd_bus_message_read(message, "ss", &application, &reason) < 0) return -@as(c_int, @backingInt(linux.E.INVAL));
        const cookie = d.inhibitors.add(d.gpa, sender) catch return -@as(c_int, @backingInt(linux.E.NOMEM));
        log.info("{s} asks to stay awake: {s}", .{ application, reason });
        _ = c.sd_bus_reply_method_return(message, "u", cookie);
        return 1;
    }
    if (c.sd_bus_message_is_method_call(message, screen_saver, "UnInhibit") > 0) {
        var cookie: u32 = 0;
        if (c.sd_bus_message_read(message, "u", &cookie) < 0) return -@as(c_int, @backingInt(linux.E.INVAL));
        d.forget(sender, cookie);
        _ = c.sd_bus_reply_method_return(message, "");
        return 1;
    }
    return 0;
}

/// An application has left the session bus.
fn handleGone(message: ?*c.sd_bus_message, data: ?*anyopaque, _: [*c]c.sd_bus_error) callconv(.c) c_int {
    var name: [*c]const u8 = null;
    if (c.sd_bus_message_read(message, "s", &name) >= 0) from(data).forget(std.mem.span(name), null);
    return 0;
}

fn forget(d: *Idle, sender: ?[]const u8, cookie: ?u32) void {
    const before = d.inhibitors.list.items.len;
    d.inhibitors.remove(d.gpa, sender, cookie);
    if (d.inhibitors.list.items.len != before) d.released();
}

fn from(data: ?*anyopaque) *Idle {
    return @ptrCast(@alignCast(data.?));
}

fn processBuses(d: *Idle) void {
    if (isLost(&d.system) or d.logind_changed) {
        // Connect again, which sets up everything.
        d.logind_changed = false;
        d.system = c.sd_bus_close_unref(d.system);
        if (d.sleep_delay >= 0) _ = linux.close(d.sleep_delay);
        d.sleep_delay = -1;
        d.sleep_coming = false;
        d.setLogindInhibited("");
        d.connectNow();
    }
    if (isLost(&d.session)) d.forget(null, null);
}

/// Handle all messages, and tell whether the connection has ended.
fn isLost(bus: *?*c.sd_bus) bool {
    const b = bus.* orelse return false;
    while (true) {
        const rc = c.sd_bus_process(b, null);
        if (rc == 0) return false;
        if (rc > 0) continue;
        log.err("a connection to D-Bus was lost", .{});
        bus.* = c.sd_bus_close_unref(b);
        return true;
    }
}

fn busPoll(bus: ?*c.sd_bus) posix.pollfd {
    const b = bus orelse return .{ .fd = -1, .events = 0, .revents = 0 };
    return .{ .fd = c.sd_bus_get_fd(b), .events = @intCast(c.sd_bus_get_events(b)), .revents = 0 };
}

test Inhibitors {
    const gpa = std.testing.allocator;
    var i: Inhibitors = .{};
    defer i.list.deinit(gpa);
    const call = try i.add(gpa, ":1.1");
    const video = try i.add(gpa, ":1.1");
    const other = try i.add(gpa, ":1.2");
    try std.testing.expect(call != video);
    // An application cannot end the request of another one.
    i.remove(gpa, ":1.2", call);
    try std.testing.expectEqual(3, i.list.items.len);
    i.remove(gpa, ":1.1", call);
    try std.testing.expectEqual(2, i.list.items.len);
    i.remove(gpa, ":1.1", null);
    try std.testing.expectEqual(1, i.list.items.len);
    try std.testing.expectEqual(other, i.list.items[0].cookie);
    i.remove(gpa, null, null);
    try std.testing.expectEqual(0, i.list.items.len);
}

test isLocked {
    try std.testing.expectEqual(true, isLocked("{\"text\":\"\",\"class\":\"locked\"}\n"));
    try std.testing.expectEqual(false, isLocked("{\"text\":\"\",\"class\":\"unlocked\"}\n"));
    try std.testing.expectEqual(false, isLocked("{\"class\":\"locked\"}\n{\"class\":\"unlocked\"}\n"));
    try std.testing.expectEqual(true, isLocked("{\"class\":\"unlocked\"}\n{\"class\":\"locked\"}\n"));
    try std.testing.expectEqual(true, isLocked("\"locked\""));
    try std.testing.expectEqual(null, isLocked("error: unknown command\n"));
}
