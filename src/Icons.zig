//! Names and icons of applications, from the desktop entries and icon themes
//! which are installed.
const Icons = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const c = @import("c");

const wm = &@import("main.zig").wm;

const log = std.log.scoped(.icons);

/// Icons are loaded for this size and drawn smaller where that is needed.
pub const size = 64;

pub const App = struct { name: []const u8, icon: ?*c.cairo_surface_t, terminal: bool };

arena: ?std.heap.ArenaAllocator = null,
/// By app_id.
apps: std.StringHashMapUnmanaged(App) = .empty,
librsvg: ?std.DynLib = null,

pub fn get(icons: *Icons, app_id: []const u8) !App {
    if (icons.apps.get(app_id)) |app| return app;

    if (icons.arena == null) icons.arena = .init(wm.gpa);
    const keep = icons.arena.?.allocator();
    var scratch: std.heap.ArenaAllocator = .init(wm.gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const dirs = try dataDirs(arena);
    const entry = try findEntry(arena, dirs, app_id);
    const path = try findIcon(arena, dirs, entry.icon orelse app_id) orelse
        try findIcon(arena, dirs, "application-x-executable");
    const app: App = .{
        .name = try keep.dupe(u8, entry.name orelse app_id),
        .icon = if (path) |p| icons.load(p) else null,
        .terminal = entry.terminal,
    };
    try icons.apps.put(keep, try keep.dupe(u8, app_id), app);
    return app;
}

/// Look everything up again, for example in another icon theme.
pub fn clear(icons: *Icons) void {
    var it = icons.apps.valueIterator();
    while (it.next()) |app| if (app.icon) |icon| c.cairo_surface_destroy(icon);
    icons.apps = .empty;
    if (icons.arena) |*arena| arena.deinit();
    icons.arena = null;
}

fn dataDirs(arena: Allocator) ![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    if (wm.env.get("XDG_DATA_HOME")) |dir| {
        try dirs.append(arena, dir);
    } else if (wm.env.get("HOME")) |home| {
        try dirs.append(arena, try std.fs.path.join(arena, &.{ home, ".local/share" }));
    }
    var it = mem.tokenizeScalar(u8, wm.env.get("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share", ':');
    while (it.next()) |dir| try dirs.append(arena, dir);
    return dirs.items;
}

fn read(arena: Allocator, dir: std.Io.Dir, path: []const u8) ?[]const u8 {
    return dir.readFileAlloc(wm.io, path, arena, .limited(1 << 20)) catch null;
}

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(wm.io, path, .{}) catch return false;
    return true;
}

// Desktop entries

const Entry = struct {
    name: ?[]const u8 = null,
    icon: ?[]const u8 = null,
    class: ?[]const u8 = null,
    terminal: bool = false,

    fn parse(text: []const u8) Entry {
        var entry: Entry = .{};
        var inside = false;
        var lines = mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            if (line[0] == '[') {
                inside = mem.eql(u8, line, "[Desktop Entry]");
                continue;
            }
            const key, const value = setting(line) orelse continue;
            if (!inside) continue;
            if (mem.eql(u8, key, "Name")) entry.name = value;
            if (mem.eql(u8, key, "Icon")) entry.icon = value;
            if (mem.eql(u8, key, "StartupWMClass")) entry.class = value;
            if (mem.eql(u8, key, "Categories")) entry.terminal = mem.indexOf(u8, value, "TerminalEmulator") != null;
        }
        return entry;
    }

    /// How well the entry fits to an application, 0 if it does not.
    fn rank(entry: Entry, id: []const u8, app_id: []const u8) u8 {
        if (std.ascii.eqlIgnoreCase(id, app_id)) return 3;
        if (entry.class) |class| if (std.ascii.eqlIgnoreCase(class, app_id)) return 2;
        // For example org.gnome.Nautilus and nautilus.
        if (std.ascii.eqlIgnoreCase(lastPart(id), lastPart(app_id))) return 1;
        return 0;
    }
};

fn setting(line: []const u8) ?struct { []const u8, []const u8 } {
    const i = mem.indexOfScalar(u8, line, '=') orelse return null;
    return .{ mem.trim(u8, line[0..i], " "), mem.trim(u8, line[i + 1 ..], " ") };
}

fn lastPart(id: []const u8) []const u8 {
    return id[if (mem.lastIndexOfScalar(u8, id, '.')) |i| i + 1 else 0..];
}

fn findEntry(arena: Allocator, dirs: []const []const u8, app_id: []const u8) !Entry {
    var best: Entry = .{};
    var best_rank: u8 = 0;
    for (dirs) |data| {
        const path = try std.fs.path.join(arena, &.{ data, "applications" });
        const dir = std.Io.Dir.cwd().openDir(wm.io, path, .{ .iterate = true }) catch continue;
        defer dir.close(wm.io);
        var it = dir.iterate();
        while (it.next(wm.io) catch null) |file| {
            const suffix = ".desktop";
            if (!mem.endsWith(u8, file.name, suffix)) continue;
            const entry: Entry = .parse(read(arena, dir, file.name) orelse continue);
            const rank = entry.rank(file.name[0 .. file.name.len - suffix.len], app_id);
            if (rank > best_rank) {
                best = entry;
                best_rank = rank;
            }
        }
    }
    return best;
}

// Icon themes

const Theme = struct {
    parents: []const []const u8 = &.{},
    folders: []const Folder = &.{},

    /// A directory with icons which are meant for sizes from min to max.
    const Folder = struct {
        path: []const u8,
        min: i32,
        max: i32,

        fn distance(folder: Folder, wanted: i32) i32 {
            if (wanted < folder.min) return folder.min - wanted;
            // Small icons do not look good when they are enlarged.
            if (wanted > folder.max) return 4 * (wanted - folder.max);
            return 0;
        }
    };

    fn parse(arena: Allocator, text: []const u8) !Theme {
        var parents: std.ArrayList([]const u8) = .empty;
        var folders: std.ArrayList(Folder) = .empty;
        var sections = mem.tokenizeSequence(u8, text, "\n[");
        while (sections.next()) |section| {
            var lines = mem.tokenizeAny(u8, section, "\r\n");
            const title = mem.trim(u8, lines.next() orelse continue, "[] ");
            var kind: []const u8 = "Threshold";
            var nominal: i32 = 0;
            var min: ?i32 = null;
            var max: ?i32 = null;
            var threshold: i32 = 2;
            var scale: i32 = 1;
            while (lines.next()) |line| {
                const key, const value = setting(line) orelse continue;
                if (mem.eql(u8, key, "Inherits")) {
                    var names = mem.tokenizeAny(u8, value, ", ");
                    while (names.next()) |name| try parents.append(arena, name);
                }
                if (mem.eql(u8, key, "Type")) kind = value;
                const number = std.fmt.parseInt(i32, value, 10) catch continue;
                if (mem.eql(u8, key, "Size")) nominal = number;
                if (mem.eql(u8, key, "MinSize")) min = number;
                if (mem.eql(u8, key, "MaxSize")) max = number;
                if (mem.eql(u8, key, "Threshold")) threshold = number;
                if (mem.eql(u8, key, "Scale")) scale = number;
            }
            if (nominal == 0 or scale != 1) continue;
            const scalable = mem.eql(u8, kind, "Scalable");
            const slack = if (mem.eql(u8, kind, "Threshold")) threshold else 0;
            try folders.append(arena, .{
                .path = title,
                .min = if (scalable) min orelse nominal else nominal - slack,
                .max = if (scalable) max orelse nominal else nominal + slack,
            });
        }
        return .{ .parents = parents.items, .folders = folders.items };
    }
};

fn findIcon(arena: Allocator, dirs: []const []const u8, name: []const u8) !?[:0]const u8 {
    if (name.len == 0) return null;
    if (name[0] == '/') return if (exists(name)) try arena.dupeSentinel(u8, name, 0) else null;

    var themes: std.ArrayList([]const u8) = .empty;
    try themes.append(arena, wm.config().switcher.icon_theme);
    var i: usize = 0;
    while (i < themes.items.len) : (i += 1) {
        var theme: Theme = .{};
        // A theme can be spread over several directories.
        var roots: std.ArrayList([]const u8) = .empty;
        for (dirs) |data| {
            const root = try std.fs.path.join(arena, &.{ data, "icons", themes.items[i] });
            if (!exists(root)) continue;
            try roots.append(arena, root);
            if (theme.folders.len > 0) continue;
            const index = try std.fs.path.join(arena, &.{ root, "index.theme" });
            if (read(arena, .cwd(), index)) |text| theme = try .parse(arena, text);
        }
        if (try findInTheme(arena, theme, roots.items, name)) |path| return path;
        for (theme.parents) |parent| try addTheme(arena, &themes, parent);
        if (i + 1 == themes.items.len) try addTheme(arena, &themes, "hicolor");
    }
    for (dirs) |data| for ([_][]const u8{ "svg", "png" }) |extension| {
        const path = try std.fmt.allocPrintSentinel(arena, "{s}/pixmaps/{s}.{s}", .{ data, name, extension }, 0);
        if (exists(path)) return path;
    };
    return null;
}

fn addTheme(arena: Allocator, themes: *std.ArrayList([]const u8), name: []const u8) !void {
    for (themes.items) |theme| if (mem.eql(u8, theme, name)) return;
    try themes.append(arena, name);
}

fn findInTheme(arena: Allocator, theme: Theme, roots: []const []const u8, name: []const u8) !?[:0]const u8 {
    var best: ?[:0]const u8 = null;
    var best_distance: i32 = std.math.maxInt(i32);
    for (theme.folders) |folder| {
        const distance = folder.distance(size);
        if (distance >= best_distance) continue;
        search: for (roots) |root| for ([_][]const u8{ "svg", "png" }) |extension| {
            const path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}/{s}.{s}", .{ root, folder.path, name, extension }, 0);
            if (!exists(path)) continue;
            best = path;
            best_distance = distance;
            break :search;
        };
    }
    return best;
}

// Images

fn load(icons: *Icons, path: [:0]const u8) ?*c.cairo_surface_t {
    if (mem.endsWith(u8, path, ".svg")) return icons.loadSvg(path) catch |err| {
        log.warn("{s}: {t}", .{ path, err });
        return null;
    };
    const surface = c.cairo_image_surface_create_from_png(path);
    if (c.cairo_surface_status(surface) == c.CAIRO_STATUS_SUCCESS) return surface;
    c.cairo_surface_destroy(surface);
    return null;
}

/// librsvg is loaded when it is needed, so that zig-wm also runs without it.
fn loadSvg(icons: *Icons, path: [:0]const u8) !*c.cairo_surface_t {
    if (icons.librsvg == null) icons.librsvg = std.DynLib.open("librsvg-2.so.2") catch return error.LibrsvgMissing;
    const library = &icons.librsvg.?;
    const open = library.lookup(*const fn ([*:0]const u8, ?*anyopaque) callconv(.c) ?*anyopaque, "rsvg_handle_new_from_file") orelse
        return error.LibrsvgTooOld;
    const draw = library.lookup(*const fn (*anyopaque, *c.cairo_t, *const [4]f64, ?*anyopaque) callconv(.c) c_int, "rsvg_handle_render_document") orelse
        return error.LibrsvgTooOld;

    const handle = open(path, null) orelse return error.InvalidSvg;
    defer c.g_object_unref(handle);
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, size, size) orelse return error.OutOfMemory;
    errdefer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return error.OutOfMemory;
    defer c.cairo_destroy(cr);
    if (draw(handle, cr, &.{ 0, 0, size, size }, null) == 0) return error.InvalidSvg;
    return surface;
}

test "a desktop entry is read without its actions" {
    const entry: Entry = .parse(
        \\# comment
        \\[Desktop Entry]
        \\Name=Brave Web Browser
        \\Name[de]=Brave Webbrowser
        \\Icon = brave-browser
        \\StartupWMClass=Brave-browser
        \\[Desktop Action new-window]
        \\Name=New Window
        \\Icon=other
    );
    try std.testing.expectEqualStrings("Brave Web Browser", entry.name.?);
    try std.testing.expectEqualStrings("brave-browser", entry.icon.?);
    try std.testing.expectEqualStrings("Brave-browser", entry.class.?);
    try std.testing.expect(!entry.terminal);
    try std.testing.expect(Entry.parse("[Desktop Entry]\nCategories=System;TerminalEmulator;").terminal);
}

test "the best desktop entry for an application" {
    const plain: Entry = .{};
    const with_class: Entry = .{ .class = "Code" };
    try std.testing.expectEqual(3, plain.rank("Foot", "foot"));
    try std.testing.expectEqual(2, with_class.rank("visual-studio", "code"));
    try std.testing.expectEqual(1, plain.rank("org.gnome.Nautilus", "nautilus"));
    try std.testing.expectEqual(0, with_class.rank("foot-server", "foot"));
}

test "the folders of an icon theme" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const theme: Theme = try .parse(arena.allocator(),
        \\[Icon Theme]
        \\Name=Test
        \\Inherits=Papirus-Dark, hicolor
        \\Directories=48x48/apps,64x64@2x/apps,scalable/apps
        \\
        \\[48x48/apps]
        \\Size=48
        \\Type=Fixed
        \\
        \\[64x64@2x/apps]
        \\Size=64
        \\Scale=2
        \\
        \\[scalable/apps]
        \\Size=128
        \\MinSize=8
        \\MaxSize=512
        \\Type=Scalable
    );
    try std.testing.expectEqual(2, theme.parents.len);
    try std.testing.expectEqualStrings("hicolor", theme.parents[1]);
    try std.testing.expectEqual(2, theme.folders.len);
    try std.testing.expectEqualStrings("48x48/apps", theme.folders[0].path);
    try std.testing.expectEqual(4 * 16, theme.folders[0].distance(64));
    try std.testing.expectEqual(0, theme.folders[1].distance(64));
}
