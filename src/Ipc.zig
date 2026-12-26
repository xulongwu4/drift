//! A socket for bars and scripts.
//!
//! A client sends one line: "msg <action>" runs an action which is written like in
//! the configuration, "watch <topic> <output>" prints a line whenever it changes.
const Ipc = @This();

const std = @import("std");
const linux = std.os.linux;

const cfg = @import("config.zig");
const wm = &@import("main.zig").wm;

const log = std.log.scoped(.ipc);

pub const Topic = enum { workspaces, title, mode };

pub const Client = struct {
    fd: i32,
    buf: [4096]u8 = undefined,
    len: usize = 0,
    topic: ?Topic = null,
    output: []const u8 = "",
    last: u64 = 0,
    closed: bool = false,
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
            reply(client, "error: the topic must be workspaces, title or mode\n");
            client.closed = true;
            return;
        };
        client.output = words.next() orelse "";
        return publishTo(client);
    }
    if (std.mem.eql(u8, command, "msg")) {
        runMessage(client, words.rest());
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

fn reply(client: *Client, text: []const u8) void {
    const rc = linux.sendto(client.fd, text.ptr, text.len, linux.MSG.NOSIGNAL, null, 0);
    if (linux.errno(rc) != .SUCCESS or rc != text.len) client.closed = true;
}

pub fn publish(ipc: *Ipc) void {
    for (ipc.clients.items) |client| if (!client.closed and client.topic != null) publishTo(client);
}

/// Send the state as JSON for a custom module of waybar.
fn publishTo(client: *Client) void {
    var text: std.Io.Writer.Allocating = .init(wm.gpa);
    defer text.deinit();
    var line: std.Io.Writer.Allocating = .init(wm.gpa);
    defer line.deinit();
    const class = writeTopic(client, &text.writer) catch return;
    line.writer.print("{f}\n", .{std.json.fmt(.{ .text = text.written(), .class = class }, .{})}) catch return;
    const hash = std.hash.Wyhash.hash(0, line.written());
    if (hash == client.last) return;
    client.last = hash;
    reply(client, line.written());
}

fn writeTopic(client: *const Client, w: *std.Io.Writer) ![]const u8 {
    switch (client.topic.?) {
        .mode => {
            if (wm.mode != 0) try w.writeAll(wm.modeName());
            return wm.modeName();
        },
        .title => {
            const window = wm.focused orelse return "empty";
            const output = window.workspace.output orelse return "empty";
            if (client.output.len > 0 and !std.mem.eql(u8, client.output, output.name orelse "")) return "empty";
            try w.writeAll(window.title orelse window.app_id orelse "");
            return "focused";
        },
        .workspaces => {
            for (&wm.workspaces) |*ws| {
                const used = for (wm.windows.items) |window| {
                    if (window.workspace == ws) break true;
                } else false;
                if (!used and ws.output == null) continue;
                const here = if (ws.output) |output|
                    if (client.output.len > 0) std.mem.eql(u8, client.output, output.name orelse "") else output == wm.active_output
                else
                    false;
                if (w.end > 0) try w.writeAll("  ");
                if (here) {
                    try w.print("<span color='#{x:0>6}'><b>{d}</b></span>", .{ wm.config().switcher.selected_bg, ws.number });
                } else {
                    try w.print("{d}", .{ws.number});
                }
            }
            return "workspaces";
        },
    }
}
