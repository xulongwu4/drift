//! `zig-wm lock`: locks the session with ext-session-lock-v1 and asks for the password.
//!
//! River keeps the session locked until this program says that the password was right, also
//! after a crash. These processes work together:
//! - The one that was started ends when the screen is locked, so that a script can go on.
//! - The keeper starts the lock screen again if it has crashed.
//! - The lock screen draws and reads the keyboard.
//! - Another one checks passwords with PAM, which can take a few seconds (waylock/auth.zig).
const Lock = @This();

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const c = @import("c");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const ext = wayland.client.ext;
const xkb = @import("xkbcommon");

const auth = @import("waylock/auth.zig");
const cfg = @import("config.zig");
const draw = @import("draw.zig");
const Idle = @import("Idle.zig");
const Ipc = @import("Ipc.zig");
const main = @import("main.zig");
const PasswordBuffer = @import("waylock/PasswordBuffer.zig");
const Rect = @import("geometry.zig").Rect;

const log = std.log.scoped(.lock);

const white = 0xffffff;

init: std.process.Init,
gpa: std.mem.Allocator,
config: *const cfg.Config.Lock,
start: *Start,

display: *wl.Display,
compositor: ?*wl.Compositor = null,
subcompositor: ?*wl.Subcompositor = null,
shm: ?*wl.Shm = null,
manager: ?*ext.SessionLockManagerV1 = null,
session: ?*ext.SessionLockV1 = null,
outputs: std.ArrayList(*Output) = .empty,
seats: std.ArrayList(*Seat) = .empty,

/// Only while it is needed, because it is large.
image: ?*c.cairo_surface_t = null,

xkb_context: *xkb.Context,
password: PasswordBuffer,
checker: auth.Connection,
checking: bool = false,
/// In milliseconds. After that, try it with a new process.
check_until: i64 = 0,
/// Return was pressed during the check, so the next password follows.
again: bool = false,
/// How long the computer had slept when somebody last looked, in milliseconds.
slept: i64,
/// When the password was right. See unlockAt().
passed: ?i64 = null,
last_key: i64 = 0,
/// Since when the compositor sends the keys to somebody else.
deaf_since: ?i64 = null,
deaf_tries: u32 = 0,
failed: bool = false,
user: []const u8,
layout: []const u8 = "",
clock: i32,

locked: bool = false,
done: bool = false,

/// How the lock screen has ended.
const End = enum(u8) {
    /// It was unlocked, or another lock screen is active.
    done = 0,
    /// The session may be locked, so it has to start again. std.process.fatal() uses this too.
    failed = 1,
    /// There is no session that could be locked.
    not_locked = 2,
    /// The computer sleeps or slept before the session was unlocked, so somebody has to type the
    /// password again.
    slept = 3,
};

/// Shared by all processes.
const Start = struct {
    /// Whether the compositor may have locked the session for one of the lock screens. It does
    /// that before it says so.
    asked: bool = false,
    /// The process which was started waits for one of the answers from this pipe.
    ready: i32,

    const Answer = enum(u8) { locked = 'y', not_locked = 'n' };

    fn answer(start: *Start, what: Answer) void {
        _ = linux.write(start.ready, &[_]u8{@backingInt(what)}, 1);
    }
};

/// Returns only in the process which was started, once the screen is locked.
pub fn run(init: std.process.Init, config_path: []const u8) !void {
    const service = auth.find_service(init.io) orelse {
        log.err("there is no PAM service zig-wm or su, so no password could unlock the screen", .{});
        return error.NotLocked;
    };
    // Without them, a message could end up in a pipe or in the connection to the compositor.
    while (true) {
        const fd = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        if (linux.errno(fd) != .SUCCESS) return error.NoDevNull;
        if (fd <= posix.STDERR_FILENO) continue;
        _ = linux.close(@intCast(fd));
        break;
    }
    var ready: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    const shared = try posix.mmap(null, @sizeOf(Start), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
    const start: *Start = @ptrCast(shared.ptr);
    start.* = .{ .ready = ready[1] };
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        _ = linux.close(ready[0]);
        keep(init, config_path, service, start);
    }
    _ = linux.close(ready[1]);
    var byte: [1]u8 = undefined;
    if (try posix.read(ready[0], &byte) == 0 or byte[0] != @backingInt(Start.Answer.locked)) return error.NotLocked;
}

fn keep(init: std.process.Init, config_path: []const u8, service: [:0]const u8, start: *Start) noreturn {
    _ = std.c.setsid();
    // A script that reads the output should not wait until the screen is unlocked.
    const null_fd = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY, .CLOEXEC = true });
    _ = std.c.dup2(null_fd, posix.STDOUT_FILENO);
    // Nobody waits for the answer of a lock screen which was started again.
    posix.sigaction(.PIPE, &.{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 }, null);
    // The program that started this one may ignore them, and then waitpid() and alarm() do not work.
    for ([_]posix.SIG{ .CHLD, .ALRM }) |signal|
        posix.sigaction(signal, &.{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 }, null);
    posix.sigprocmask(posix.SIG.SETMASK, &posix.sigemptyset(), null);
    // Other programs of the user must not read the password or answer in the place of PAM.
    // This also prevents core dumps.
    _ = linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
    // It would write every key to the log.
    _ = c.unsetenv("WAYLAND_DEBUG");
    // Every lock screen needs its own connection.
    _ = c.unsetenv("WAYLAND_SOCKET");

    var next: ?[]const u8 = config_path;
    var tries: u32 = 0;
    while (true) {
        const pid = std.c.fork();
        if (pid == 0) {
            const end = lock(init, next, service, start) catch |err| blk: {
                if (err == error.Slept) break :blk End.slept;
                log.err("{t}", .{err});
                break :blk End.failed;
            };
            std.process.exit(@backingInt(end));
        }
        const end: End = if (pid > 0) wait(pid) else .failed;
        if (end == .done) std.process.exit(0);
        if (end == .slept) continue;
        // Give up only if the screen is not locked.
        tries +|= 1;
        if (end == .not_locked or (!start.asked and tries >= 3)) {
            start.answer(.not_locked);
            std.process.exit(1);
        }
        log.err("the lock screen has failed and starts again", .{});
        // Use nothing that could be the reason for it.
        next = null;
        std.Io.sleep(init.io, .fromSeconds(1), .awake) catch {};
    }
}

fn wait(pid: std.c.pid_t) End {
    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) != pid) if (std.c._errno().* != @backingInt(std.c.E.INTR)) return .failed;
    const code: u32 = @bitCast(status);
    if (!linux.W.IFEXITED(code)) return .failed;
    return switch (linux.W.EXITSTATUS(code)) {
        @backingInt(End.done) => .done,
        @backingInt(End.not_locked) => .not_locked,
        @backingInt(End.slept) => .slept,
        else => .failed,
    };
}

/// The keeper starts the lock screen again, with a new process for the passwords.
fn giveUp(err: anyerror) noreturn {
    log.err("{t}", .{err});
    std.process.exit(@backingInt(End.failed));
}

/// Without a path, the default settings are used.
fn lock(init: std.process.Init, config_path: ?[]const u8, service: [:0]const u8, start: *Start) !End {
    // Before the connection to the compositor. This process would keep it open after a crash, and
    // then no other lock screen could take over.
    const checker = auth.fork_child(init.io, service);
    // Lock only if PAM works. This process ends if there is no answer.
    _ = c.alarm(10);
    var byte: [1]u8 = undefined;
    if (try posix.read(checker.read_fd, &byte) == 0) return error.PamFailed;
    // The files may be on a server that does not answer.
    _ = c.alarm(3);
    const config: cfg.Config.Lock = if (config_path) |path| main.lockConfig(init, path) else .{};
    const user = try userName(init.gpa);
    _ = c.alarm(0);

    const display = wl.Display.connect(null) catch {
        const err: std.c.E = @fromBackingInt(@as(u16, @intCast(std.c._errno().*)));
        if (err != .NOENT and err != .CONNREFUSED) return error.ConnectFailed;
        log.err("no Wayland compositor is running", .{});
        return .not_locked;
    };
    var l: Lock = .{
        .init = init,
        .gpa = init.gpa,
        .config = &config,
        .start = start,
        .display = display,
        .xkb_context = xkb.Context.new(.no_flags) orelse return error.OutOfMemory,
        .password = .init(),
        .checker = checker,
        .clock = try startClock(),
        .slept = sleepTime(),
        .user = user,
    };
    const registry = try display.getRegistry();
    registry.setListener(*Lock, handleRegistry, &l);
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;
    if (l.compositor == null or l.subcompositor == null or l.shm == null or l.manager == null) {
        log.err("the compositor does not support ext-session-lock-v1", .{});
        return .not_locked;
    }
    // Before the session is locked, because River waits only 0.2 seconds for the picture.
    l.needImage();
    start.asked = true;
    l.session = try l.manager.?.lock();
    l.session.?.setListener(*Lock, handleSession, &l);
    for (l.outputs.items) |output| try output.cover();

    while (!l.done) {
        while (!display.prepareRead()) {
            if (display.dispatchPending() != .SUCCESS) return ended(display);
        }
        const blocked = display.flush() == .AGAIN;
        const out: i16 = if (blocked) posix.POLL.OUT else 0;
        var fds = [_]posix.pollfd{
            .{ .fd = display.getFd(), .events = posix.POLL.IN | out, .revents = 0 },
            .{ .fd = if (l.passed == null) l.checker.read_fd else -1, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = l.clock, .events = posix.POLL.IN, .revents = 0 },
        };
        _ = posix.poll(&fds, l.waitTime()) catch |err| {
            display.cancelRead();
            return err;
        };
        if (fds[0].revents & ~@as(i16, posix.POLL.OUT) != 0) {
            if (display.readEvents() != .SUCCESS) return ended(display);
        } else display.cancelRead();
        try l.checkSleep();
        if (display.dispatchPending() != .SUCCESS) return ended(display);
        if (l.locked) l.freeImage();

        if (l.checking and now() >= l.check_until) return error.PasswordCheckHangs;
        if (fds[1].revents != 0) try l.receiveAnswer();
        if (fds[2].revents != 0) {
            var ticks: [8]u8 = undefined;
            _ = posix.read(l.clock, &ticks) catch 0;
            try setClock(l.clock);
            for (l.outputs.items) |output| output.drawBar();
        }
        if (l.passed != null and now() >= l.unlockAt()) try l.unlock();
        try l.watchFocus();
    }
    // The connection must not close before the compositor has read the request to unlock.
    if (display.roundtrip() != .SUCCESS) return ended(display);
    if (!l.locked) {
        // The other lock screen may have started only just now.
        start.asked = false;
        try waitForOther(init.environ_map);
        start.answer(.locked);
    }
    if (l.passed != null) {
        // PAM may still renew a ticket for a server, and it ends together with this process.
        var fds = [_]posix.pollfd{.{ .fd = checker.read_fd, .events = 0, .revents = 0 }};
        _ = posix.poll(&fds, 5000) catch 0;
    }
    return .done;
}

/// For poll(): the time until something has to be done, or -1.
fn waitTime(l: *Lock) i32 {
    var until: i64 = std.math.maxInt(i64);
    if (l.checking) until = @min(until, l.check_until);
    if (l.passed != null) until = @min(until, l.unlockAt());
    if (l.deaf_since) |since| until = @min(until, since + l.deafTime());
    return if (until == std.math.maxInt(i64)) -1 else @intCast(std.math.clamp(until - now(), 0, 60_000));
}

/// If the session is over, the keeper finds no compositor any more.
fn ended(display: *wl.Display) !End {
    try main.disconnected(display);
    return error.Disconnected;
}

/// Wait until the session is locked. Only the window manager can tell that.
fn waitForOther(env: *const std.process.Environ.Map) !void {
    _ = c.alarm(3);
    defer _ = c.alarm(0);
    const fd = try Ipc.connect(env, 0);
    defer _ = linux.close(fd);
    const line = "watch lock\n";
    _ = linux.write(fd, line, line.len);
    var buf: [4096]u8 = undefined;
    while (true) {
        const len = try posix.read(fd, &buf);
        if (len == 0) return error.WindowManagerEnded;
        if (Idle.isLocked(buf[0..len]) orelse false) return;
    }
}

fn handleRegistry(registry: *wl.Registry, event: wl.Registry.Event, l: *Lock) void {
    l.registryEvent(registry, event) catch |err| giveUp(err);
}

fn registryEvent(l: *Lock, registry: *wl.Registry, event: wl.Registry.Event) !void {
    switch (event) {
        .global => |args| {
            inline for (.{ "compositor", "subcompositor", "shm", "manager" }) |global| {
                const T = @typeInfo(@typeInfo(@FieldType(Lock, global)).optional.child).pointer.child;
                if (std.mem.orderZ(u8, args.interface, T.interface.name) == .eq)
                    @field(l, global) = try registry.bind(args.name, T, @min(args.version, T.generated_version));
            }
            if (std.mem.orderZ(u8, args.interface, wl.Output.interface.name) == .eq) {
                const output = try l.gpa.create(Output);
                output.* = .{ .lock = l, .name = args.name, .obj = try registry.bind(args.name, wl.Output, @min(args.version, 4)) };
                try l.outputs.append(l.gpa, output);
                output.obj.setListener(*Output, Output.handleEvent, output);
                if (l.session != null) try output.cover();
            }
            if (std.mem.orderZ(u8, args.interface, wl.Seat.interface.name) == .eq) {
                const seat = try l.gpa.create(Seat);
                seat.* = .{ .lock = l, .name = args.name, .obj = try registry.bind(args.name, wl.Seat, @min(args.version, 5)) };
                try l.seats.append(l.gpa, seat);
                seat.obj.setListener(*Seat, Seat.handleEvent, seat);
            }
        },
        .global_remove => |args| {
            for (l.outputs.items, 0..) |output, i| if (output.name == args.name) {
                output.destroy();
                _ = l.outputs.swapRemove(i);
                break;
            };
            for (l.seats.items, 0..) |seat, i| if (seat.name == args.name) {
                seat.destroy();
                _ = l.seats.swapRemove(i);
                break;
            };
        },
    }
}

fn handleSession(_: *ext.SessionLockV1, event: ext.SessionLockV1.Event, l: *Lock) void {
    switch (event) {
        .locked => {
            l.locked = true;
            l.start.answer(.locked);
        },
        // The compositor allows only one lock screen, or it has unlocked the session by itself.
        .finished => {
            if (!l.locked) log.info("another lock screen is active", .{});
            l.done = true;
        },
    }
}

fn receiveAnswer(l: *Lock) !void {
    var byte: [1]u8 = undefined;
    if (try posix.read(l.checker.read_fd, &byte) == 0 or !l.checking) return error.PasswordCheckEnded;
    l.checking = false;
    if (byte[0] == @intFromBool(true)) {
        l.passed = now();
        return;
    }
    l.failed = true;
    if (l.again) try l.submit();
    l.drawBoxes();
}

/// A window gets the keys which are down when the screen is unlocked, and everything that is typed
/// after that. So wait until they are up, but at most a second, and until nobody types any more.
fn unlockAt(l: *Lock) i64 {
    var at = l.passed.?;
    for (l.seats.items) |seat| if (seat.down.count() > 0) {
        at = l.passed.? + 1000;
    };
    return if (l.password.buffer.len > 0) @max(at, l.last_key + 500) else at;
}

fn unlock(l: *Lock) !void {
    try l.checkSleep();
    // `zig-wm idle` lets the computer sleep because the screen is locked.
    if (goesToSleep()) return error.Slept;
    // The question takes some time.
    try l.checkSleep();
    l.password.clear();
    l.session.?.unlockAndDestroy();
    l.session = null;
    l.done = true;
}

/// What was typed before the computer slept must not unlock the screen after that, because
/// somebody else may have woken it up.
fn checkSleep(l: *Lock) !void {
    const slept = sleepTime();
    if (slept - l.slept < 100) return;
    l.slept = slept;
    // Keys from before may still wait in the connection.
    if (l.display.roundtrip() != .SUCCESS) return error.RoundtripFailed;
    // Only a new process has no answer to the old password.
    if (l.checking or l.passed != null) return error.Slept;
    l.password.clear();
    l.drawBoxes();
}

/// Whether logind has announced that the computer will sleep. Without logind, nobody has.
fn goesToSleep() bool {
    var bus: ?*c.sd_bus = null;
    if (c.sd_bus_open_system(&bus) < 0) return false;
    defer _ = c.sd_bus_close_unref(bus);
    // The time limit of a call does not include the login to the bus, which may take 90 seconds.
    const until = now() + 500;
    while (c.sd_bus_is_ready(bus) == 0) {
        const rc = c.sd_bus_process(bus, null);
        if (rc > 0) continue;
        const left = until - now();
        if (rc < 0 or left <= 0) return false;
        _ = c.sd_bus_wait(bus, @intCast(left * std.time.us_per_ms));
    }
    _ = c.sd_bus_set_method_call_timeout(bus, 500 * std.time.us_per_ms);
    var answer: c_int = 0;
    const rc = c.sd_bus_get_property_trivial(bus, Idle.logind, Idle.logind_path, Idle.logind_manager, "PreparingForSleep", null, 'b', &answer);
    return rc >= 0 and answer != 0;
}

/// If somebody was dragging something when the screen was locked, River 0.5.2 goes on sending the
/// keys to that window, so the password would end up there. New surfaces get the keys.
fn watchFocus(l: *Lock) !void {
    var deaf = false;
    for (l.seats.items) |seat| deaf = deaf or (seat.keyboard != null and !seat.focused);
    // Without a monitor there is no surface that could get them.
    if (!deaf or !l.locked or l.passed != null or l.outputs.items.len == 0) {
        l.deaf_since = null;
        l.deaf_tries = 0;
        return;
    }
    const since = l.deaf_since orelse {
        l.deaf_since = now();
        return;
    };
    if (now() - since < l.deafTime()) return;
    log.warn("the keys go somewhere else, trying to get them back", .{});
    l.deaf_since = null;
    l.deaf_tries +|= 1;
    for (l.outputs.items) |output| output.uncover();
    for (l.outputs.items) |output| try output.cover();
}

/// If it does not help, do not draw everything twice a second the whole night.
fn deafTime(l: *Lock) i64 {
    return if (l.deaf_tries < 20) 500 else 10_000;
}

fn submit(l: *Lock) !void {
    if (l.passed != null) l.password.clear();
    // A key which only wakes the monitors up should not count as a wrong password.
    if (!l.locked or l.password.buffer.len == 0) return;
    l.again = l.checking;
    if (l.checking) return;
    defer l.password.clear();
    var writer = l.checker.writer(l.init.io);
    const len: [4]u8 = @bitCast(@as(u32, @intCast(l.password.buffer.len)));
    try writer.interface.writeAll(&len);
    try writer.interface.writeAll(l.password.buffer);
    l.checking = true;
    l.check_until = now() + 60_000;
}

fn drawBoxes(l: *Lock) void {
    for (l.outputs.items) |output| output.drawBox();
}

fn now() i64 {
    return milliseconds(.MONOTONIC);
}

/// How long the computer has slept since it was started.
fn sleepTime() i64 {
    return milliseconds(.BOOTTIME) - now();
}

fn milliseconds(id: std.c.clockid_t) i64 {
    var time: std.c.timespec = undefined;
    _ = std.c.clock_gettime(id, &time);
    return time.sec * 1000 + @divTrunc(time.nsec, std.time.ns_per_ms);
}

fn startClock() !i32 {
    const rc = linux.timerfd_create(.REALTIME, .{ .CLOEXEC = true, .NONBLOCK = true });
    if (linux.errno(rc) != .SUCCESS) return error.TimerFailed;
    const fd: i32 = @intCast(rc);
    try setClock(fd);
    return fd;
}

/// Wake up at the next full minute. This also works if the computer sleeps until then.
fn setClock(fd: i32) !void {
    const minute = @divFloor(c.time(null), 60) + 1;
    const time: linux.itimerspec = .{ .it_value = .{ .sec = minute * 60, .nsec = 0 }, .it_interval = .{ .sec = 0, .nsec = 0 } };
    if (linux.errno(linux.timerfd_settime(fd, .{ .ABSTIME = true }, &time, null)) != .SUCCESS) return error.TimerFailed;
}

// The keyboard

const Seat = struct {
    lock: *Lock,
    name: u32,
    obj: *wl.Seat,
    pointer: ?*wl.Pointer = null,
    keyboard: ?*wl.Keyboard = null,
    xkb_state: ?*xkb.State = null,
    /// Whether the compositor sends the keys to this program.
    focused: bool = false,
    down: std.StaticBitSet(768) = .empty,

    fn destroy(seat: *Seat) void {
        if (seat.pointer) |pointer| pointer.release();
        if (seat.keyboard) |keyboard| keyboard.release();
        if (seat.xkb_state) |state| state.unref();
        seat.obj.release();
        seat.lock.gpa.destroy(seat);
    }

    fn handleEvent(_: *wl.Seat, event: wl.Seat.Event, seat: *Seat) void {
        const has = switch (event) {
            .capabilities => |args| args.capabilities,
            .name => return,
        };
        if (has.pointer and seat.pointer == null) {
            seat.pointer = seat.obj.getPointer() catch |err| giveUp(err);
            seat.pointer.?.setListener(*Seat, handlePointer, seat);
        } else if (!has.pointer) if (seat.pointer) |pointer| {
            pointer.release();
            seat.pointer = null;
        };
        if (has.keyboard and seat.keyboard == null) {
            seat.keyboard = seat.obj.getKeyboard() catch |err| giveUp(err);
            seat.keyboard.?.setListener(*Seat, handleKeyboard, seat);
        } else if (!has.keyboard) if (seat.keyboard) |keyboard| {
            keyboard.release();
            seat.keyboard = null;
            seat.focused = false;
            seat.down = .empty;
        };
    }

    fn handlePointer(pointer: *wl.Pointer, event: wl.Pointer.Event, _: *Seat) void {
        // There is nothing to click on.
        if (event == .enter) pointer.setCursor(event.enter.serial, null, 0, 0);
    }

    fn handleKeyboard(_: *wl.Keyboard, event: wl.Keyboard.Event, seat: *Seat) void {
        switch (event) {
            .keymap => |args| {
                defer _ = linux.close(args.fd);
                seat.useKeymap(args.format, args.fd, args.size) catch |err| log.err("keymap: {t}", .{err});
            },
            .modifiers => |args| if (seat.xkb_state) |state| {
                _ = state.updateMask(args.mods_depressed, args.mods_latched, args.mods_locked, 0, 0, args.group);
                seat.showLayout();
            },
            .enter => |args| {
                seat.focused = true;
                for (args.keys.slice(u32)) |key| seat.setDown(key, true);
            },
            .leave => {
                seat.focused = false;
                seat.down = .empty;
            },
            .key => |args| {
                seat.setDown(args.key, args.state == .pressed);
                if (args.state == .pressed) seat.press(args.key + 8) catch |err| giveUp(err);
            },
            else => {},
        }
    }

    fn setDown(seat: *Seat, key: u32, down: bool) void {
        if (key < @TypeOf(seat.down).bit_length) seat.down.setValue(key, down);
    }

    fn useKeymap(seat: *Seat, format: wl.Keyboard.KeymapFormat, fd: i32, size: u32) !void {
        if (format != .xkb_v1 or size == 0) return error.UnknownFormat;
        const file = try posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
        defer posix.munmap(file);
        // It ends with a zero.
        const keymap = xkb.Keymap.newFromBuffer(seat.lock.xkb_context, file.ptr, file.len - 1, .text_v1, .no_flags) orelse
            return error.InvalidKeymap;
        defer keymap.unref();
        const state = xkb.State.new(keymap) orelse return error.OutOfMemory;
        if (seat.xkb_state) |old| old.unref();
        seat.xkb_state = state;
        seat.showLayout();
    }

    fn showLayout(seat: *Seat) void {
        const l = seat.lock;
        const state = seat.xkb_state orelse return;
        const name = state.getKeymap().layoutGetName(state.serializeLayout(@fromBackingInt(xkb.State.Component.layout_effective))) orelse return;
        const label = shortLayout(std.mem.span(name));
        if (std.mem.eql(u8, label, l.layout)) return;
        l.gpa.free(l.layout);
        l.layout = l.gpa.dupe(u8, label) catch "";
        for (l.outputs.items) |output| output.drawBar();
    }

    fn press(seat: *Seat, key: u32) !void {
        const l = seat.lock;
        const state = seat.xkb_state orelse return;
        if (l.done) return;
        l.last_key = now();
        const len = l.password.buffer.len;
        const ctrl = state.modNameIsActive(xkb.names.mod.ctrl, @fromBackingInt(xkb.State.Component.mods_effective)) == 1;
        switch (state.keyGetOneSym(key)) {
            .Return, .KP_Enter => {
                try l.submit();
                l.failed = false;
            },
            .Escape => l.password.clear(),
            .BackSpace => if (ctrl) l.password.clear() else l.password.pop_codepoint(),
            .u, .U => if (ctrl) l.password.clear() else l.typeText(state, key),
            else => l.typeText(state, key),
        }
        // Only what was in the field when Return was pressed may follow.
        if (l.password.buffer.len != len) l.again = false;
        l.drawBoxes();
    }
};

fn typeText(l: *Lock, state: *xkb.State, key: u32) void {
    var buf: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const len = state.keyGetUtf8(key, &buf);
    if (len == 0 or len >= buf.len) return;
    // Keys like Tab and Delete, and shortcuts with Ctrl.
    for (buf[0..len]) |byte| if (std.ascii.isControl(byte)) return;
    const free = l.password.unused_slice();
    if (len > free.len) return;
    @memcpy(free[0..len], buf[0..len]);
    l.password.grow(len) catch unreachable;
    l.failed = false;
}

/// "us" for "English (US)". Other names stay as they are.
fn shortLayout(name: []const u8) []const u8 {
    const start = std.mem.lastIndexOfScalar(u8, name, '(') orelse return name;
    const code = std.mem.cutSuffix(u8, name[start + 1 ..], ")") orelse return name;
    for (known_layouts) |known| if (std.ascii.eqlIgnoreCase(known, code)) return known;
    return name;
}
const known_layouts = [_][]const u8{ "us", "uk" };

// The picture

const bar_height = 24;
/// The login box is on the left, in the middle of the height.
const box_x = 84;
const box_w = 352;
const box_h = 112;
const field: Rect = .{ .x = 12, .y = 68, .w = 328, .h = 36 };

/// A small surface above the background, so that a key press changes only a few pixels.
const Part = struct {
    surface: *wl.Surface,
    position: *wl.Subsurface,
    buffers: draw.Swapchain = .{},

    fn create(l: *Lock, parent: *wl.Surface) !Part {
        const surface = try l.compositor.?.createSurface();
        errdefer surface.destroy();
        const position = try l.subcompositor.?.getSubsurface(surface, parent);
        position.setDesync();
        return .{ .surface = surface, .position = position };
    }

    fn destroy(part: *Part) void {
        part.position.destroy();
        part.surface.destroy();
        part.buffers.deinit();
    }
};

const Output = struct {
    lock: *Lock,
    name: u32,
    obj: *wl.Output,
    scale: i32 = 1,
    mode: [2]i32 = .{ 0, 0 },
    transform: wl.Output.Transform = .normal,
    /// Whether one of these is new since the last done event.
    changed: bool = false,
    surface: ?*wl.Surface = null,
    lock_surface: *ext.SessionLockSurfaceV1 = undefined,
    bar: Part = undefined,
    box: Part = undefined,
    /// Until the compositor has read it.
    background: ?draw.Canvas = null,
    /// 0 until the compositor has told the size.
    w: i32 = 0,
    h: i32 = 0,

    /// Show the lock screen on this output.
    fn cover(output: *Output) !void {
        const l = output.lock;
        const surface = try l.compositor.?.createSurface();
        output.bar = try .create(l, surface);
        output.box = try .create(l, surface);
        output.lock_surface = try l.session.?.getLockSurface(surface, output.obj);
        output.lock_surface.setListener(*Output, handleConfigure, output);
        output.surface = surface;
    }

    fn destroy(output: *Output) void {
        output.uncover();
        output.obj.release();
        output.lock.gpa.destroy(output);
    }

    fn uncover(output: *Output) void {
        if (output.surface) |surface| {
            output.lock_surface.destroy();
            output.bar.destroy();
            output.box.destroy();
            surface.destroy();
        }
        if (output.background) |*canvas| canvas.destroy();
        output.surface = null;
        output.background = null;
        output.w = 0;
        output.h = 0;
    }

    fn handleEvent(_: *wl.Output, event: wl.Output.Event, output: *Output) void {
        switch (event) {
            .geometry => |args| {
                output.changed = output.changed or args.transform != output.transform;
                output.transform = args.transform;
            },
            .mode => |args| if (args.flags.current) {
                const mode = .{ args.width, args.height };
                output.changed = output.changed or !std.meta.eql(output.mode, mode);
                output.mode = mode;
            },
            .scale => |args| {
                // It is sent only for a new scale, but 1.25 and 1.5 are both 2 here.
                output.changed = true;
                output.scale = args.factor;
            },
            .done => {
                // River tells the size only to a new surface.
                if (output.changed and output.w != 0 and output.lock.session != null) {
                    output.uncover();
                    output.cover() catch |err| giveUp(err);
                }
                output.changed = false;
            },
            else => {},
        }
    }

    fn handleConfigure(lock_surface: *ext.SessionLockSurfaceV1, event: ext.SessionLockSurfaceV1.Event, output: *Output) void {
        const args = event.configure;
        lock_surface.ackConfigure(args.serial);
        output.w = @intCast(args.width);
        output.h = @intCast(args.height);
        output.drawAll();
        // Only now can this surface get the keys, and a large image takes some time.
        output.lock.deaf_since = null;
    }

    fn drawAll(output: *Output) void {
        if (output.w == 0 or output.h == 0) return;
        output.box.position.setPosition(box_x, @divTrunc(output.h - box_h, 2));
        output.drawBar();
        output.drawBox();
        // Without a picture, the compositor sends no keys.
        output.drawBackground() catch |err| giveUp(err);
    }

    /// Last, because the commit also places the other parts.
    fn drawBackground(output: *Output) !void {
        const l = output.lock;
        const surface = output.surface.?;
        var old = output.background;
        var canvas: draw.Canvas = try .create(l.shm.?, output.w * output.scale, output.h * output.scale);
        canvas.fill(l.config.background);
        l.needImage();
        if (l.image) |image| drawCover(l.gpa, &canvas, image) catch |err| log.err("{t}", .{err});
        // It must not be transparent.
        if (c.cairo_status(canvas.cr) != c.CAIRO_STATUS_SUCCESS) return error.DrawingFailed;
        surface.setBufferScale(output.scale);
        canvas.commit(surface);
        output.background = canvas;
        canvas.buffer.setListener(*Output, handleRelease, output);
        if (old) |*unused| unused.destroy();
    }

    fn handleRelease(_: *wl.Buffer, _: wl.Buffer.Event, output: *Output) void {
        if (output.background) |*canvas| canvas.destroy();
        output.background = null;
    }

    /// Returns null if there is no memory. The user can still type the password.
    fn begin(output: *Output, part: *Part, w: i32, h: i32) ?*draw.Canvas {
        const canvas = part.buffers.next(output.lock.shm.?, w * output.scale, h * output.scale) catch return null;
        canvas.clear();
        c.cairo_save(canvas.cr);
        c.cairo_scale(canvas.cr, @floatFromInt(output.scale), @floatFromInt(output.scale));
        return canvas;
    }

    fn end(output: *Output, part: *Part, canvas: *draw.Canvas) void {
        c.cairo_restore(canvas.cr);
        part.surface.setBufferScale(output.scale);
        canvas.commit(part.surface);
    }

    fn drawBar(output: *Output) void {
        if (output.w == 0) return;
        const l = output.lock;
        const canvas = output.begin(&output.bar, output.w, bar_height) orelse return;
        defer output.end(&output.bar, canvas);
        draw.setColorAlpha(canvas.cr, 0x191919, 0.55);
        c.cairo_paint(canvas.cr);

        var host: [256]u8 = undefined;
        if (std.c.gethostname(&host, host.len) == 0)
            l.text(canvas, std.mem.sliceTo(&host, 0), "10", white, .{ .x = 8, .w = @divTrunc(output.w, 2), .h = bar_height }, .left);
        var buf: [128]u8 = undefined;
        var time: [16]u8 = undefined;
        const status = std.fmt.bufPrint(&buf, "\u{2328} {s}  {s}", .{ l.layout, clockText(&time) }) catch return;
        const half = @divTrunc(output.w, 2);
        l.text(canvas, status, "10", white, .{ .x = half, .w = output.w - half - 8, .h = bar_height }, .right);
    }

    fn drawBox(output: *Output) void {
        if (output.w == 0) return;
        const l = output.lock;
        const canvas = output.begin(&output.box, box_w, box_h) orelse return;
        defer output.end(&output.box, canvas);
        const cr = canvas.cr;
        const box: Rect = .{ .w = box_w, .h = box_h };
        draw.setColorAlpha(cr, 0x1a1a1a, 0.9);
        draw.roundPath(cr, box, 12, 0);
        c.cairo_fill(cr);
        canvas.outline(0x666666, 0.6, box, 12, 1);

        l.text(canvas, l.user, "13", white, .{ .x = 14, .y = 12, .w = box_w - 28, .h = 24 }, .left);
        if (l.failed) l.text(canvas, "Incorrect password, please try again", "Bold 10", 0xffd64d, .{ .x = 14, .y = 42, .w = box_w - 28, .h = 20 }, .left);

        draw.setColorAlpha(cr, white, 0.05);
        draw.roundPath(cr, field, 3, 0);
        c.cairo_fill(cr);
        draw.setColorAlpha(cr, white, 0.24);
        c.cairo_rectangle(cr, field.x, field.y + field.h - 1, field.w, 1);
        c.cairo_fill(cr);

        const count = std.unicode.utf8CountCodepoints(l.password.buffer) catch 0;
        if (count == 0) {
            const hint = if (l.checking) "Checking\u{2026}" else "Password";
            return l.text(canvas, hint, "13", 0x8c8c8c, .{ .x = field.x + 10, .y = field.y, .w = field.w - 20, .h = field.h }, .left);
        }
        draw.setColor(cr, white);
        const room = @divTrunc(field.w - 20, dot_step);
        for (0..@min(count, room)) |i| {
            const x: f64 = @floatFromInt(field.x + 10 + dot_step * @as(i32, @intCast(i)));
            c.cairo_new_path(cr);
            c.cairo_arc(cr, x + 3, @floatFromInt(field.centerY()), 3, 0, 2 * std.math.pi);
            c.cairo_fill(cr);
        }
    }
};
const dot_step = 8;

/// `size` is the end of a description for pango, for example "Bold 10".
fn text(l: *Lock, canvas: *draw.Canvas, string: []const u8, comptime size: []const u8, color: u32, box: Rect, side: enum { left, right }) void {
    var buf: [128]u8 = undefined;
    const font = std.fmt.bufPrintSentinel(&buf, "{s} " ++ size, .{l.config.font}, 0) catch "Sans " ++ size;
    canvas.textAt(if (side == .right) box.right() else null, string, font, 1, color, box.x, box.y, box.w, box.h);
}

fn clockText(buf: []u8) []const u8 {
    var seconds = c.time(null);
    var local: c.struct_tm = undefined;
    if (c.localtime_r(&seconds, &local) == null) return "";
    return buf[0..c.strftime(buf.ptr, buf.len, "%H:%M", &local)];
}

/// The full name if there is one.
fn userName(gpa: std.mem.Allocator) ![]const u8 {
    const user: *c.struct_passwd = c.getpwuid(c.getuid()) orelse return "";
    const full = if (user.pw_gecos) |gecos| std.mem.sliceTo(std.mem.span(gecos), ',') else "";
    // The next call of getpwuid() would write over it.
    return gpa.dupe(u8, if (full.len > 0) full else std.mem.span(user.pw_name));
}

/// It is loaded again for a monitor that appears later.
fn needImage(l: *Lock) void {
    const path = l.config.image orelse return;
    if (l.image != null) return;
    // This process ends if the file cannot be read in time. The next one starts without the image.
    _ = c.alarm(3);
    defer _ = c.alarm(0);
    l.image = loadImage(l.init, path) catch |err| return log.err("{s}: {t}", .{ path, err });
}

fn freeImage(l: *Lock) void {
    if (l.image) |image| c.cairo_surface_destroy(image);
    l.image = null;
}

fn loadImage(init: std.process.Init, path: []const u8) !*c.cairo_surface_t {
    const full = if (std.mem.cutPrefix(u8, path, "~/")) |rest|
        try std.fs.path.joinZ(init.gpa, &.{ init.environ_map.get("HOME") orelse return error.HomeNotSet, rest })
    else
        try init.gpa.dupeSentinel(u8, path, 0);
    defer init.gpa.free(full);
    const file = try std.Io.Dir.cwd().readFileAlloc(init.io, full, init.gpa, .limited(256 << 20));
    defer init.gpa.free(file);
    if (std.mem.startsWith(u8, file, "\xff\xd8")) return loadJpeg(file);
    const image = c.cairo_image_surface_create_from_png(full) orelse return error.OutOfMemory;
    errdefer c.cairo_surface_destroy(image);
    if (c.cairo_surface_status(image) != c.CAIRO_STATUS_SUCCESS) return error.NotJpegOrPng;
    return image;
}

/// libjpeg-turbo is loaded when it is needed, so that zig-wm also runs without it.
fn loadJpeg(file: []const u8) !*c.cairo_surface_t {
    var library = std.DynLib.open("libturbojpeg.so.0") catch return error.LibjpegTurboMissing;
    defer library.close();
    const init = library.lookup(*const fn () callconv(.c) ?*anyopaque, "tjInitDecompress") orelse return error.LibjpegTurboTooOld;
    const destroy = library.lookup(*const fn (*anyopaque) callconv(.c) c_int, "tjDestroy") orelse return error.LibjpegTurboTooOld;
    const header = library.lookup(*const fn (*anyopaque, [*]const u8, c_ulong, *c_int, *c_int, *c_int, *c_int) callconv(.c) c_int, "tjDecompressHeader3") orelse
        return error.LibjpegTurboTooOld;
    const decompress = library.lookup(*const fn (*anyopaque, [*]const u8, c_ulong, [*]u8, c_int, c_int, c_int, c_int, c_int) callconv(.c) c_int, "tjDecompress2") orelse
        return error.LibjpegTurboTooOld;

    const handle = init() orelse return error.OutOfMemory;
    defer _ = destroy(handle);
    var w: c_int = 0;
    var h: c_int = 0;
    var sampling: c_int = 0;
    var colors: c_int = 0;
    if (header(handle, file.ptr, @intCast(file.len), &w, &h, &sampling, &colors) != 0) return error.InvalidJpeg;
    const image = c.cairo_image_surface_create(c.CAIRO_FORMAT_RGB24, w, h) orelse return error.OutOfMemory;
    errdefer c.cairo_surface_destroy(image);
    const pixels = c.cairo_image_surface_get_data(image) orelse return error.OutOfMemory;
    const bgrx = 3;
    // A damaged file gives an error, but there can still be a picture.
    if (decompress(handle, file.ptr, @intCast(file.len), pixels, w, c.cairo_image_surface_get_stride(image), h, bgrx, 0) != 0)
        log.warn("the image is damaged", .{});
    c.cairo_surface_mark_dirty(image);
    return image;
}

/// The smallest box with the shape of the image that covers the whole canvas.
fn coverBox(w: i32, h: i32, to_w: i32, to_h: i32) Rect {
    const wide = @as(i64, w) * to_h > @as(i64, h) * to_w;
    const box_width: i32 = if (wide) @intCast(@divFloor(@as(i64, w) * to_h + h - 1, h)) else to_w;
    const box_height: i32 = if (wide) to_h else @intCast(@divFloor(@as(i64, h) * to_w + w - 1, w));
    return .{ .x = @divFloor(to_w - box_width, 2), .y = @divFloor(to_h - box_height, 2), .w = box_width, .h = box_height };
}

fn drawCover(gpa: std.mem.Allocator, canvas: *draw.Canvas, image: *c.cairo_surface_t) !void {
    const w = c.cairo_image_surface_get_width(image);
    const h = c.cairo_image_surface_get_height(image);
    if (w == 0 or h == 0) return;
    const box = coverBox(w, h, canvas.w, canvas.h);
    const stride = c.cairo_image_surface_get_stride(image);
    if (box.w > w or box.h > h or stride != w * 4) return canvas.image(image, box, 0, 1);
    const pixels = c.cairo_image_surface_get_data(image)[0..@intCast(stride * h)];
    const opaque_image = c.cairo_image_surface_get_format(image) == c.CAIRO_FORMAT_RGB24;
    const whole: Rect = .{ .w = w, .h = h };
    const small = try draw.shrink(gpa, pixels, @intCast(stride), whole, box.w, box.h, if (opaque_image) .bgrx else .bgra);
    defer c.cairo_surface_destroy(small);
    c.cairo_set_source_surface(canvas.cr, small, @floatFromInt(box.x), @floatFromInt(box.y));
    c.cairo_paint(canvas.cr);
}

test coverBox {
    // The sides of a wide picture are cut off on an upright monitor.
    try std.testing.expectEqual(Rect{ .x = -907, .y = 0, .w = 2893, .h = 1920 }, coverBox(4320, 2868, 1080, 1920));
    try std.testing.expectEqual(Rect{ .x = 0, .y = -130, .w = 2560, .h = 1700 }, coverBox(4320, 2868, 2560, 1440));
    try std.testing.expectEqual(Rect{ .w = 1920, .h = 1080 }, coverBox(1920, 1080, 1920, 1080));
    try std.testing.expectEqual(Rect{ .w = 200, .h = 100 }, coverBox(20, 10, 200, 100));
}

test shortLayout {
    try std.testing.expectEqualStrings("us", shortLayout("English (US)"));
    try std.testing.expectEqualStrings("uk", shortLayout("English (UK)"));
    try std.testing.expectEqualStrings("German", shortLayout("German"));
    try std.testing.expectEqualStrings("German (Austria)", shortLayout("German (Austria)"));
    try std.testing.expectEqualStrings("Broken (US", shortLayout("Broken (US"));
}
