//! A plugin for waybar with a button for each workspace.
//!
//! Waybar loads it as a "cffi" module, see waybar-cffi(5).
const Bar = @This();

const std = @import("std");
const linux = std.os.linux;
const c = @import("c");

/// As in config.zig.
const workspace_count = 10;

const gpa = std.heap.c_allocator;

/// How long to wait before connecting again after zig-wm has stopped.
const retry_ms = 500;

box: *c.GtkWidget,
buttons: [workspace_count]*c.GtkWidget,
fd: i32 = -1,
/// The event source of the socket, or of the timer for the next try.
source: c.guint = 0,
line: std.ArrayList(u8) = .empty,

// Interface of waybar

const InitInfo = extern struct {
    obj: *anyopaque,
    waybar_version: [*:0]const u8,
    get_root_widget: *const fn (*anyopaque) callconv(.c) *c.GtkContainer,
    queue_update: *const fn (*anyopaque) callconv(.c) void,
};

export const wbcffi_version: usize = 2;

export fn wbcffi_init(info: *const InitInfo, _: *const anyopaque, _: usize) ?*Bar {
    const bar = gpa.create(Bar) catch return null;
    bar.* = .{ .box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0).?, .buttons = undefined };
    c.gtk_widget_set_name(bar.box, "workspaces");
    for (&bar.buttons, 1..) |*button, number| {
        var label: [8]u8 = undefined;
        button.* = c.gtk_button_new_with_label(std.fmt.bufPrintSentinel(&label, "{d}", .{number}, 0) catch unreachable).?;
        // Waybar shows all widgets when it starts.
        c.gtk_widget_show_all(button.*);
        c.gtk_widget_hide(button.*);
        c.gtk_widget_set_no_show_all(button.*, 1);
        c.gtk_widget_set_can_focus(button.*, 0);
        connectSignal(button.*, "clicked", &clicked, bar);
        c.gtk_container_add(@ptrCast(bar.box), button.*);
    }
    c.gtk_container_add(info.get_root_widget(info.obj), bar.box);
    // The output is not known before the bar is on the screen.
    connectSignal(bar.box, "map", &mapped, bar);
    return bar;
}

export fn wbcffi_deinit(bar: *Bar) void {
    bar.disconnect();
    bar.line.deinit(gpa);
    gpa.destroy(bar);
}

fn connectSignal(widget: *c.GtkWidget, name: [*:0]const u8, handler: *const anyopaque, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(widget, name, @ptrCast(@alignCast(handler)), data, null, 0);
}

fn mapped(_: *c.GtkWidget, bar: *Bar) callconv(.c) void {
    if (bar.source == 0) bar.connect();
}

fn clicked(button: *c.GtkWidget, bar: *Bar) callconv(.c) void {
    const number = std.mem.indexOfScalar(*c.GtkWidget, &bar.buttons, button).? + 1;
    const fd = open() catch return;
    defer _ = linux.close(fd);
    var buf: [256]u8 = undefined;
    send(fd, std.fmt.bufPrint(&buf, "workspace {d} {s}\n", .{ number, bar.outputName() }) catch return) catch {};
}

// Connection to zig-wm

fn open() !i32 {
    const dir = std.c.getenv("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
    const display = std.c.getenv("WAYLAND_DISPLAY") orelse return error.NoWaylandDisplay;
    var addr: linux.sockaddr.un = .{ .path = @splat(0) };
    _ = try std.fmt.bufPrintSentinel(&addr.path, "{s}/zig-wm-{s}.sock", .{ dir, std.fs.path.basename(std.mem.span(display)) }, 0);
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    if (linux.errno(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.NotRunning;
    return fd;
}

fn send(fd: i32, text: []const u8) !void {
    if (linux.sendto(fd, text.ptr, text.len, linux.MSG.NOSIGNAL, null, 0) != text.len) return error.NotRunning;
}

fn connect(bar: *Bar) void {
    bar.watch() catch bar.connectLater();
}

fn connectLater(bar: *Bar) void {
    bar.disconnect();
    bar.source = c.g_timeout_add(retry_ms, @ptrCast(&retry), bar);
}

fn watch(bar: *Bar) !void {
    bar.fd = try open();
    var buf: [256]u8 = undefined;
    try send(bar.fd, try std.fmt.bufPrint(&buf, "watch workspaces {s}\n", .{bar.outputName()}));
    bar.source = c.g_unix_fd_add(bar.fd, c.G_IO_IN | c.G_IO_HUP | c.G_IO_ERR, @ptrCast(&readable), bar);
}

fn disconnect(bar: *Bar) void {
    if (bar.source != 0) _ = c.g_source_remove(bar.source);
    bar.source = 0;
    if (bar.fd >= 0) _ = linux.close(bar.fd);
    bar.fd = -1;
    bar.line.clearRetainingCapacity();
}

fn retry(bar: *Bar) callconv(.c) c.gboolean {
    bar.source = 0; // Returning false removes it.
    bar.connect();
    return 0;
}

/// Waybar does not tell the output to plugins, but its window has the name as a class.
fn outputName(bar: *Bar) []const u8 {
    const style = c.gtk_widget_get_style_context(c.gtk_widget_get_toplevel(bar.box));
    const screen = c.gtk_widget_get_screen(bar.box);
    for (0..@intCast(c.gdk_screen_get_n_monitors(screen))) |i| {
        const name = c.gdk_screen_get_monitor_plug_name(screen, @intCast(i)) orelse continue;
        defer c.g_free(name);
        if (c.gtk_style_context_has_class(style, name) == 0) continue;
        // A quark is never freed.
        return std.mem.span(@as([*:0]const u8, c.g_quark_to_string(c.g_quark_from_string(name))));
    }
    return "";
}

fn readable(_: c.gint, _: c.GIOCondition, bar: *Bar) callconv(.c) c.gboolean {
    bar.read() catch {
        bar.connectLater();
        return 0;
    };
    return 1;
}

fn read(bar: *Bar) !void {
    var buf: [4096]u8 = undefined;
    const n = std.posix.read(bar.fd, &buf) catch |err| return if (err == error.WouldBlock) {} else err;
    if (n == 0) return error.NotRunning;
    try bar.line.appendSlice(gpa, buf[0..n]);
    while (std.mem.indexOfScalar(u8, bar.line.items, '\n')) |end| {
        const state = try parse(bar.line.items[0..end]);
        for (bar.buttons, state) |button, s| {
            const style = c.gtk_widget_get_style_context(button);
            if (s.active) c.gtk_style_context_add_class(style, "active") else c.gtk_style_context_remove_class(style, "active");
            if (s.urgent) c.gtk_style_context_add_class(style, "urgent") else c.gtk_style_context_remove_class(style, "urgent");
            c.gtk_widget_set_visible(button, @intFromBool(s.shown));
        }
        bar.line.replaceRangeAssumeCapacity(0, end + 1, "");
    }
}

const State = struct { shown: bool = false, active: bool = false, urgent: bool = false };

fn parse(line: []const u8) ![workspace_count]State {
    const Message = struct { workspaces: []const struct { number: u8, active: bool, urgent: bool = false } };
    const message = try std.json.parseFromSlice(Message, gpa, line, .{ .ignore_unknown_fields = true });
    defer message.deinit();
    var state: [workspace_count]State = @splat(.{});
    for (message.value.workspaces) |ws| {
        if (ws.number == 0 or ws.number > state.len) return error.UnknownWorkspace;
        state[ws.number - 1] = .{ .shown = true, .active = ws.active, .urgent = ws.urgent };
    }
    return state;
}

test parse {
    const state = try parse(
        \\{"text":"<u>1</u>  <b>3</b>","class":"workspaces","workspaces":[{"number":1,"active":false,"urgent":true},{"number":3,"active":true}]}
    );
    try std.testing.expectEqualSlices(State, &.{
        .{ .shown = true, .urgent = true },
        .{},
        .{ .shown = true, .active = true },
        .{},
    }, state[0..4]);
    try std.testing.expectError(error.UnknownWorkspace, parse(
        \\{"workspaces":[{"number":200,"active":false}]}
    ));
}
