//! A socket for bars and scripts.
//!
//! A client sends one line: "msg <action>" runs an action which is written like in
//! the configuration, "watch <topic> <output>" prints a line whenever it changes,
//! "windows" lists the windows and "activate <id>" switches to one of them. "pick"
//! lets the user choose something to share, "pick outputs" and "pick windows" offer
//! only one kind.
const Ipc = @This();

const std = @import("std");
const wl = @import("wayland").client.wl;
const linux = std.os.linux;

const cfg = @import("config.zig");
const Switcher = @import("Switcher.zig");
const Wm = @import("Wm.zig");
const wm = &@import("main.zig").wm;

const log = std.log.scoped(.ipc);

pub const Topic = enum { workspaces, title, mode, lock };

pub const Client = struct {
    fd: i32,
    buf: [4096]u8 = undefined,
    len: usize = 0,
    topic: ?Topic = null,
    /// Nothing is sent until River has answered this.
    sync: ?*wl.Callback = null,
    output: []const u8 = "",
    last: u64 = 0,
    closed: bool = false,

    /// The form which xdg-desktop-portal-wlr expects. Nothing is sent if the user cancels.
    pub fn sendChoice(client: *Client, item: Switcher.Item) void {
        var buf: [256]u8 = undefined;
        reply(client, switch (item) {
            .output => |output| std.fmt.bufPrint(&buf, "Monitor: {s}\n", .{output.name.?}),
            .window => |window| std.fmt.bufPrint(&buf, "Window: {s}\n", .{window.identifier.?}),
        } catch return);
    }
};

fd: i32 = -1,
clients: std.ArrayList(*Client) = .empty,

pub fn socketPath(buf: []u8, env: *const std.process.Environ.Map) ![:0]const u8 {
    const dir = env.get("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
    const display = env.get("WAYLAND_DISPLAY") orelse return error.NoWaylandDisplay;
    return std.fmt.bufPrintSentinel(buf, "{s}/zig-wm-{s}.sock", .{ dir, std.fs.path.basename(display) }, 0);
}

pub fn address(path: []const u8) !linux.sockaddr.un {
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

fn check(rc: usize) !i32 {
    return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else error.SocketFailed;
}

/// For the other end: connect to the running window manager.
pub fn connect(env: *const std.process.Environ.Map, flags: u32) !i32 {
    var buf: [256]u8 = undefined;
    const addr = try address(try socketPath(&buf, env));
    const fd = try check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | flags, 0));
    errdefer _ = linux.close(fd);
    _ = try check(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un)));
    return fd;
}

pub fn listen(ipc: *Ipc) !void {
    var buf: [256]u8 = undefined;
    const path = try socketPath(&buf, wm.env);
    const addr = try address(path);
    _ = linux.unlink(path);
    const fd = try check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0));
    _ = try check(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)));
    _ = try check(linux.listen(fd, 16));
    ipc.fd = fd;
}

pub fn accept(ipc: *Ipc) void {
    const fd = check(linux.accept4(ipc.fd, null, null, linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK)) catch return;
    const client = wm.gpa.create(Client) catch return;
    client.* = .{ .fd = fd };
    ipc.clients.append(wm.gpa, client) catch return;
}

pub fn receive(client: *Client) void {
    const n = std.posix.read(client.fd, client.buf[client.len..]) catch 0;
    if (n == 0) {
        client.closed = true;
        return;
    }
    client.len += n;
    if (client.topic != null) return;
    const end = std.mem.indexOfScalar(u8, client.buf[0..client.len], '\n') orelse return;
    handleLine(client, client.buf[0..end]);
}

/// Forget clients which have disconnected.
pub fn prune(ipc: *Ipc) void {
    var i: usize = 0;
    while (i < ipc.clients.items.len) {
        const client = ipc.clients.items[i];
        if (!client.closed) {
            i += 1;
            continue;
        }
        if (wm.switcher.client == client) {
            wm.switcher.finish(false);
            wm.markDirty();
        }
        _ = linux.close(client.fd);
        wm.gpa.destroy(client);
        _ = ipc.clients.swapRemove(i);
    }
}

fn handleLine(client: *Client, line: []const u8) void {
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    const command = words.next() orelse "";
    if (std.mem.eql(u8, command, "watch")) {
        client.topic = std.meta.stringToEnum(Topic, words.next() orelse "") orelse {
            reply(client, "error: the topic must be workspaces, title, mode or lock\n");
            client.closed = true;
            return;
        };
        client.output = words.next() orelse "";
        if (client.topic == .lock) {
            // `zig-wm idle` relies on the first answer before sleep. River tells the state in each manage
            // sequence, but one which is on its way can be too old. Wait for one that starts after this.
            client.sync = wm.display.sync() catch null;
            if (client.sync) |sync| sync.setListener(*Ipc, handleSync, &wm.ipc) else client.closed = true;
            return;
        }
        return publishTo(client);
    }
    if (std.mem.eql(u8, command, "pick")) {
        const kind = words.rest();
        return wm.switcher.pick(client, !std.mem.eql(u8, kind, "windows"), !std.mem.eql(u8, kind, "outputs"));
    }
    if (std.mem.eql(u8, command, "msg")) {
        runMessage(client, words.rest());
    } else if (std.mem.eql(u8, command, "workspace")) {
        showWorkspace(client, words.next() orelse "", words.next() orelse "");
    } else if (std.mem.eql(u8, command, "windows")) {
        listWindows(client) catch Wm.oom();
    } else if (std.mem.eql(u8, command, "activate")) {
        activateWindow(client, words.rest());
    } else {
        reply(client, "error: unknown command\n");
    }
    client.closed = true;
}

fn runMessage(client: *Client, source: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(wm.gpa);
    defer arena.deinit();
    var out: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out);
    writer.writeAll("error: ") catch {};
    const action = cfg.parseAction(arena.allocator(), source, wm.config(), &writer) catch {
        writer.writeByte('\n') catch {};
        return reply(client, writer.buffered());
    };
    wm.run(action, .{});
    wm.markDirty();
    reply(client, "ok\n");
}

/// The plugin for waybar uses this instead of an action, which would apply to the
/// active output and not to the one with the bar.
fn showWorkspace(client: *Client, number: []const u8, name: []const u8) void {
    const n = std.fmt.parseInt(u8, number, 10) catch 0;
    if (n < 1 or n > cfg.workspace_count) return reply(client, "error: there is no such workspace\n");
    for (wm.outputs.items) |output| {
        if (std.mem.eql(u8, name, output.name orelse "")) wm.active_output = output;
    }
    wm.run(.{ .workspace = n }, .{});
    wm.markDirty();
    reply(client, "ok\n");
}

/// Send all windows as JSON, the most recently used one first.
fn listWindows(client: *Client) !void {
    var arena_state: std.heap.ArenaAllocator = .init(wm.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Item = struct { id: []const u8, title: []const u8, app_id: []const u8, workspace: u8, minimized: bool, focused: bool };
    var items: std.ArrayList(Item) = .empty;
    for (wm.recent.items) |window| {
        if (window.new) continue;
        try items.append(arena, .{
            .id = window.identifier orelse continue,
            // Text from X11 is not always valid, and JSON must be.
            .title = try std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(window.title orelse "")}),
            .app_id = try std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(window.app_id orelse "")}),
            .workspace = window.workspace.number,
            .minimized = window.minimized,
            .focused = window == wm.focused,
        });
    }
    reply(client, try std.fmt.allocPrint(arena, "{f}\n", .{std.json.fmt(items.items, .{})}));
}

fn activateWindow(client: *Client, id: []const u8) void {
    for (wm.recent.items) |window| {
        if (window.new or !std.mem.eql(u8, window.identifier orelse continue, id)) continue;
        wm.activate(window);
        wm.markDirty();
        return reply(client, "ok\n");
    }
    reply(client, "error: there is no such window\n");
}

fn handleSync(callback: *wl.Callback, _: wl.Callback.Event, ipc: *Ipc) void {
    for (ipc.clients.items) |client| if (client.sync == callback) {
        client.sync = null;
        wm.markDirty();
    };
    callback.destroy();
}

fn reply(client: *Client, text: []const u8) void {
    const rc = linux.sendto(client.fd, text.ptr, text.len, linux.MSG.NOSIGNAL, null, 0);
    if (linux.errno(rc) != .SUCCESS or rc != text.len) client.closed = true;
}

pub fn publish(ipc: *Ipc) void {
    for (ipc.clients.items) |client| if (!client.closed and client.topic != null and client.sync == null) publishTo(client);
}

/// A workspace which is shown or has windows. It is urgent if one of them asks for attention.
const WorkspaceItem = struct { number: u8, active: bool, urgent: bool };

/// Send the state as JSON for a custom module of waybar. The plugin for waybar uses
/// `workspaces` instead of `text`.
fn publishTo(client: *Client) void {
    var text: std.Io.Writer.Allocating = .init(wm.gpa);
    defer text.deinit();
    var line: std.Io.Writer.Allocating = .init(wm.gpa);
    defer line.deinit();
    var buffer: [cfg.workspace_count]WorkspaceItem = undefined;
    var items: std.ArrayList(WorkspaceItem) = .initBuffer(&buffer);
    var alt: ?[]const u8 = null;
    const class = writeTopic(client, &text.writer, &items, &alt) catch return;
    const state = .{
        .text = text.written(),
        .alt = alt,
        .class = class,
        .workspaces = if (client.topic == .workspaces) items.items else null,
    };
    line.writer.print("{f}\n", .{std.json.fmt(state, .{ .emit_null_optional_fields = false })}) catch return;
    const hash = std.hash.Wyhash.hash(0, line.written());
    if (hash == client.last) return;
    client.last = hash;
    reply(client, line.written());
}

/// Returns the class. `alt` is for the icon.
fn writeTopic(client: *const Client, w: *std.Io.Writer, items: *std.ArrayList(WorkspaceItem), alt: *?[]const u8) ![]const u8 {
    switch (client.topic.?) {
        .mode => {
            if (wm.mode != 0) try w.writeAll(wm.modeName());
            return wm.modeName();
        },
        .lock => return if (wm.locked) "locked" else "unlocked",
        .title => {
            const window = wm.focused orelse return "empty";
            const output = window.workspace.output orelse return "empty";
            if (client.output.len > 0 and !std.mem.eql(u8, client.output, output.name orelse "")) return "empty";
            try w.writeAll(window.title orelse window.app_id orelse "");
            alt.* = switch (window.pinned()) {
                .none => null,
                else => |pin| @tagName(pin),
            };
            return "focused";
        },
        .workspaces => {
            for (&wm.workspaces) |*ws| {
                var used = false;
                var urgent = false;
                for (wm.windows.items) |window| {
                    if (window.workspace.number != ws.number) continue;
                    used = true;
                    if (window.attention_serial != 0) urgent = true;
                }
                var shown = false;
                var here = false;
                for (wm.outputs.items) |output| {
                    if ((output.workspace orelse continue).number != ws.number) continue;
                    shown = true;
                    if (client.output.len > 0) {
                        if (std.mem.eql(u8, client.output, output.name orelse "")) here = true;
                    } else if (output == wm.active_output) here = true;
                }
                if (!used and !shown) continue;
                items.appendAssumeCapacity(.{ .number = ws.number, .active = here, .urgent = urgent });
                if (w.end > 0) try w.writeAll("  ");
                if (urgent) try w.writeAll("<u>");
                if (here) {
                    try w.print("<span color='#{x:0>6}'><b>{d}</b></span>", .{ wm.config().switcher.accent, ws.number });
                } else {
                    try w.print("{d}", .{ws.number});
                }
                if (urgent) try w.writeAll("</u>");
            }
            return "workspaces";
        },
    }
}
