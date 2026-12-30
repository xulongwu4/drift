const std = @import("std");

const Scanner = @import("wayland").Scanner;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const scanner = Scanner.create(b, .{});
    scanner.addSystemProtocol("stable/viewporter/viewporter.xml");
    scanner.addSystemProtocol("stable/xdg-shell/xdg-shell.xml");
    scanner.addSystemProtocol("staging/single-pixel-buffer/single-pixel-buffer-v1.xml");
    scanner.addSystemProtocol("staging/alpha-modifier/alpha-modifier-v1.xml");
    scanner.addSystemProtocol("unstable/tablet/tablet-unstable-v2.xml");
    scanner.addSystemProtocol("unstable/xdg-output/xdg-output-unstable-v1.xml");
    scanner.addSystemProtocol("staging/cursor-shape/cursor-shape-v1.xml");
    scanner.addSystemProtocol("staging/ext-idle-notify/ext-idle-notify-v1.xml");
    scanner.addSystemProtocol("staging/ext-session-lock/ext-session-lock-v1.xml");
    scanner.addSystemProtocol("staging/ext-foreign-toplevel-list/ext-foreign-toplevel-list-v1.xml");
    scanner.addSystemProtocol("staging/ext-image-capture-source/ext-image-capture-source-v1.xml");
    scanner.addSystemProtocol("staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml");
    scanner.addCustomProtocol(b.path("protocol/river-window-management-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-xkb-bindings-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-layer-shell-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-input-management-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-libinput-config-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/wlr-layer-shell-unstable-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/wlr-output-management-unstable-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/wlr-output-power-management-unstable-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/drift-attention-v1.xml"));

    scanner.generate("wl_compositor", 4);
    scanner.generate("wl_subcompositor", 1);
    scanner.generate("wl_shm", 1);
    scanner.generate("wl_output", 4);
    scanner.generate("wl_seat", 5);
    scanner.generate("zxdg_output_manager_v1", 3);
    scanner.generate("wp_viewporter", 1);
    scanner.generate("wp_single_pixel_buffer_manager_v1", 1);
    scanner.generate("wp_alpha_modifier_v1", 1);
    scanner.generate("wp_cursor_shape_manager_v1", 1);
    scanner.generate("ext_idle_notifier_v1", 2);
    scanner.generate("ext_session_lock_manager_v1", 1);
    scanner.generate("ext_foreign_toplevel_list_v1", 1);
    scanner.generate("ext_foreign_toplevel_image_capture_source_manager_v1", 1);
    scanner.generate("ext_output_image_capture_source_manager_v1", 1);
    scanner.generate("ext_image_copy_capture_manager_v1", 1);
    scanner.generate("river_window_manager_v1", 4);
    scanner.generate("river_xkb_bindings_v1", 3);
    scanner.generate("river_layer_shell_v1", 1);
    scanner.generate("river_input_manager_v1", 2);
    scanner.generate("river_libinput_config_v1", 2);
    scanner.generate("zwlr_layer_shell_v1", 1);
    scanner.generate("zwlr_output_manager_v1", 4);
    scanner.generate("zwlr_output_power_manager_v1", 1);
    scanner.generate("drift_attention_v1", 1);

    const c = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    c.linkSystemLibrary("pangocairo", .{});
    c.linkSystemLibrary("libsystemd", .{});

    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "wayland", .module = b.createModule(.{ .root_source_file = scanner.result }) },
            .{ .name = "xkbcommon", .module = b.dependency("xkbcommon", .{}).module("xkbcommon") },
            .{ .name = "c", .module = c.createModule() },
        },
    });
    root.addAnonymousImport("default_config", .{ .root_source_file = b.path("src/default_config.zon") });
    root.linkSystemLibrary("wayland-client", .{});
    root.linkSystemLibrary("xkbcommon", .{});
    root.linkSystemLibrary("pangocairo", .{});
    root.linkSystemLibrary("libsystemd", .{});
    root.linkSystemLibrary("pam", .{});

    const exe = b.addExecutable(.{ .name = "drift", .root_module = root });
    b.installArtifact(exe);
    b.installFile("icons/drift.svg", "share/icons/hicolor/scalable/apps/drift.svg");

    const tests = b.addTest(.{ .root_module = root });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);

    // The plugin for waybar. It is not built by default because it needs GTK 3.
    const gtk = b.addTranslateC(.{
        .root_source_file = b.path("src/waybar.h"),
        .target = target,
        .optimize = optimize,
    });
    gtk.linkSystemLibrary("gtk+-3.0", .{});
    const plugin_root = b.createModule(.{
        .root_source_file = b.path("src/waybar.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = gtk.createModule() }},
    });
    plugin_root.linkSystemLibrary("gtk+-3.0", .{});
    const plugin = b.addLibrary(.{ .name = "drift-waybar", .linkage = .dynamic, .root_module = plugin_root });
    b.step("waybar", "Build the plugin for waybar").dependOn(&b.addInstallArtifact(plugin, .{}).step);
    const plugin_tests = b.addTest(.{ .root_module = plugin_root });
    b.step("test-waybar", "Run unit tests of the plugin for waybar").dependOn(&b.addRunArtifact(plugin_tests).step);
}
