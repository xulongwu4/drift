//! Which buttons a titlebar has and where they are. This follows the setting button-layout of
//! GNOME, which GTK applications use for their own titlebars. main.zig reads it.
const ButtonLayout = @This();

const std = @import("std");

pub const Button = enum { minimize, maximize, close };

/// Distance between the centres of two buttons.
const pitch = 22;
/// Distance from the centre of the outermost button to the edge of the window.
const margin = 17;

/// From left to right. The first `left` of them are on the left side of the title.
buttons: [3]Button = .{ .minimize, .maximize, .close },
len: usize = 3,
left: usize = 0,

/// For example "close:minimize,maximize", the colon is where the title is. Names of other
/// things, such as menus, are ignored.
pub fn parse(text: []const u8) ButtonLayout {
    var layout: ButtonLayout = .{ .len = 0 };
    var sides = std.mem.splitScalar(u8, text, ':');
    layout.add(sides.first());
    layout.left = layout.len;
    layout.add(sides.next() orelse "");
    return layout;
}

fn add(layout: *ButtonLayout, side: []const u8) void {
    var names = std.mem.splitScalar(u8, side, ',');
    while (names.next()) |name| {
        const button = std.meta.stringToEnum(Button, name) orelse continue;
        if (std.mem.findScalar(Button, layout.shown(), button) != null) continue;
        layout.buttons[layout.len] = button;
        layout.len += 1;
    }
}

pub fn shown(layout: *const ButtonLayout) []const Button {
    return layout.buttons[0..layout.len];
}

/// Centre of the button with this index in a titlebar of the width `w`.
pub fn center(layout: *const ButtonLayout, w: i32, index: usize) i32 {
    if (index < layout.left) return margin + @as(i32, @intCast(index)) * pitch;
    return w - margin - @as(i32, @intCast(layout.len - 1 - index)) * pitch;
}

/// The buttons can be pressed over the whole height, and the outermost ones as far as the
/// edge of the window, so that they are easy to hit in a maximized window.
pub fn at(layout: *const ButtonLayout, w: i32, x: i32) ?Button {
    for (layout.shown(), 0..) |button, i| {
        const middle = layout.center(w, i);
        const first = i == 0 and layout.left > 0;
        const last = i + 1 == layout.len and layout.left < layout.len;
        if ((first or x >= middle - pitch / 2) and (last or x < middle + pitch / 2)) return button;
    }
    return null;
}

/// The space for the title.
pub fn title(layout: *const ButtonLayout, w: i32) struct { start: i32, end: i32 } {
    return .{ .start = used(layout.left), .end = w - used(layout.len - layout.left) };
}

fn used(count: usize) i32 {
    return if (count == 0) 10 else margin + @as(i32, @intCast(count)) * pitch;
}

fn expectLayout(text: []const u8, left: []const Button, right: []const Button) !void {
    const layout = parse(text);
    try std.testing.expectEqualSlices(Button, left, layout.shown()[0..layout.left]);
    try std.testing.expectEqualSlices(Button, right, layout.shown()[layout.left..]);
}

test parse {
    try expectLayout("appmenu:minimize,maximize,close", &.{}, &.{ .minimize, .maximize, .close });
    try expectLayout("close,minimize,maximize:", &.{ .close, .minimize, .maximize }, &.{});
    try expectLayout("close:minimize,spacer,maximize", &.{.close}, &.{ .minimize, .maximize });
    try expectLayout("appmenu:close", &.{}, &.{.close});
    try expectLayout("close,close:close,minimize", &.{.close}, &.{.minimize});
    try expectLayout("close", &.{.close}, &.{});
    try expectLayout("", &.{}, &.{});
    try std.testing.expectEqual(ButtonLayout{}, parse(":minimize,maximize,close"));
}

test "every button can be hit around its centre, the outermost ones up to the edge" {
    const w = 560;
    for ([_][]const u8{ ":minimize,maximize,close", "close,minimize,maximize:", "close:minimize,maximize", ":close" }) |text| {
        const layout = parse(text);
        for (layout.shown(), 0..) |button, i| {
            const x = layout.center(w, i);
            try std.testing.expectEqual(button, layout.at(w, x - pitch / 2));
            try std.testing.expectEqual(button, layout.at(w, x + pitch / 2 - 1));
        }
        const space = layout.title(w);
        try std.testing.expectEqual(null, layout.at(w, space.start));
        try std.testing.expectEqual(null, layout.at(w, space.end));
        const buttons = layout.shown();
        try std.testing.expectEqual(if (layout.left > 0) buttons[0] else null, layout.at(w, -1));
        try std.testing.expectEqual(if (layout.left < layout.len) buttons[layout.len - 1] else null, layout.at(w, w));
    }
}
