<img src="icons/drift.svg" alt="" width="96">

# drift

A floating, keyboard driven window manager for Wayland, written in Zig. It runs on
[River](https://codeberg.org/river/river) 0.5, which does the rendering, input and Xwayland.
One file, `~/.config/drift/config.zon`, describes the session: keys, rules, monitors, input devices,
environment and autostart.

![Three floating windows and the window switcher with their pictures](screenshot.png)

It is developed and tested on Solus only, with AMD and NVIDIA graphics.

## Install

1. Install the build dependencies of River and drift. On Solus:

       sudo eopkg install -c system.devel
       sudo eopkg install wlroots-devel libevdev-devel libinput-devel libdrm-devel xcb-util-renderutil-devel xcb-util-wm-devel xcb-util-errors-devel libdisplay-info-devel libliftoff-devel seatd-devel mesalib-devel wayland-devel libxkbcommon-devel pango-devel systemd-devel pam-devel

2. In a checkout of River 0.5.2, build River:

       zig build -Dxwayland -Doptimize=ReleaseSafe --prefix ~/.local

3. In this repository, build drift (Zig 0.17.1):

       zig build -Doptimize=ReleaseSafe --prefix ~/.local

4. Start your configuration from the default one:

       mkdir -p ~/.config/drift
       cp src/default_config.zon ~/.config/drift/config.zon

5. Add the session to the login screen:

       sed "s#@HOME@#$HOME#" drift.desktop | sudo tee /usr/share/wayland-sessions/drift.desktop

   slick-greeter shows a badge beside the session:

       sudo install -m 644 icons/badge.svg /usr/share/slick-greeter/badges/drift.svg

`river` and `drift` must be in the `PATH` of the session, and some login screens leave out `~/.local/bin`. If yours
does, set `PATH` in `.env` of `config.zon`. The value is used as it is, so write the whole list without `~` or `$HOME`:

    .env = .{
        .{ .name = "PATH", .value = "/home/you/.local/bin:/usr/bin:/bin" },
    },

## Use

| Command | Effect |
| --- | --- |
| `drift session` | Start River with drift |
| `drift check` | Check the configuration |
| `drift msg <action>` | Run an action, for example `drift msg '.{ .workspace = 2 }'` |
| `drift watch <workspaces\|title\|mode\|lock>` | Print JSON lines for waybar |
| `drift windows` | List the windows as JSON, the most recently used one first |
| `drift activate <id>` | Switch to a window from that list |
| `drift pick` | Choose a monitor or a window to share and print it, see below |
| `drift idle` | Lock the screen and turn the monitors off when idle, see below |
| `drift lock` | Lock the screen, see below. Returns when it is locked |
| `drift wallpaper` | Show the wallpapers of the monitors, see below |

`--config <path>` selects another file. `--no-autostart` skips the autostart commands.

The configuration is read again when it is saved. If it has a mistake, the old one stays active.
If the file is missing or wrong at startup, the built-in `src/default_config.zon` is used.
After a reload, `.env` applies to programs started from then on; River itself and `.autostart` need a
new login.

The titlebar buttons have the order and side of the setting `button-layout` of GNOME, which GTK
applications follow too. A change applies at once:

    gsettings set org.gnome.desktop.wm.preferences button-layout 'close:minimize,maximize'

Without `gsettings`, the buttons are on the right. Their colours are in `.titlebar`, and
`.button_style = .plain` there replaces the coloured circles with symbols in the colour of the title.

`src/config.zig` lists all options and actions with their defaults.

A workspace covers all monitors, which switch together. With `.workspaces = .per_output`, each monitor
shows its own workspace instead.

The window switcher takes application icons from `.switcher.icon_theme`, which is `hicolor` if it is not
set. SVG icons need librsvg, which is loaded when it is installed.

### Waybar

`drift watch` is for custom modules with `"return-type": "json"`. Workspaces which can be clicked need the
plugin, which is built with the headers of GTK 3 (`libgtk-3-devel` on Solus):

    zig build waybar -Doptimize=ReleaseSafe
    install -D zig-out/lib/libdrift-waybar.so ~/.local/lib/drift/libdrift-waybar.so

Then add this module. Waybar does not expand `~` in the path:

    "cffi/workspaces": {
      "module_path": "/home/you/.local/lib/drift/libdrift-waybar.so",
      "on-scroll-up": "drift msg .workspace_prev",
      "on-scroll-down": "drift msg .workspace_next"
    }

In the CSS, the buttons are `#workspaces button`, and those of visible workspaces have the class `active`.

A window that asks for attention, for example because a link was opened in it, gets the focus if its
workspace is open. Otherwise that workspace has the class `urgent` until the window is visible. In the text of
`drift watch`, it is underlined.
This needs a River that offers the protocol in `protocol/drift-attention-v1.xml`, because River 0.5.2 does
not tell window managers about it.

If the focused window is pinned, `drift watch title` has `workspace` or `everywhere` as `alt`, which
`format-icons` can turn into an icon.

### Animations

They are off by default. Turn on those which you like:

    .animations = .{
        .overview = true, // the pictures glide into the overview and back
        .workspaces = true, // workspaces slide sideways
        .minimize = true, // windows shrink to the bottom of the monitor, and come back from there
        .resize = true, // maximized, tiled and fullscreen windows grow and shrink to their new place
        .open_close = true, // windows fade in and out
    },

- A window which an application closes by itself disappears at once.
- A workspace with a fullscreen window appears at once.

### Idle and sleep

`drift idle` replaces programs like swayidle:

    .idle = .{
        .lock = .{ .after = 300 },
        .screens_off = .{ .after = 330, .after_lock = 30 },
    },
    .autostart = .{
        "until drift idle; do sleep 1; done",
    },

The times are seconds without input. The loop starts it again after an error. `.after_sleep` is a command for
the time when the computer wakes up. `.lock.run` is the command for the lock screen, `drift lock` if it is not set.
`.after_lock` turns the monitors off sooner while the screen is locked, also if you locked it yourself.

- The screen is locked before the computer sleeps. Sleep waits until River says that the screen is locked, but
  systemd-logind waits only for 5 seconds unless `InhibitDelayMaxSec` is changed.
  Until then, the command runs again every second.
- The command for the lock screen can also run while the screen is locked already. `drift lock` and hyprlock can
  deal with that.
- Videos and calls keep the screen on. Applications ask for it with the Wayland protocol idle-inhibit, with
  `org.freedesktop.ScreenSaver` on D-Bus, or with `systemd-inhibit`. Only one program can answer on D-Bus, so do
  not run another one like hypridle at the same time. `.after_lock` ignores them.
- `loginctl lock-session` locks the screen.

### Lock screen

`drift lock` locks the session with the Wayland protocol ext-session-lock and asks for your password. Until the
password was right, River shows no window, and only keys with `.locked = true` work. If the lock screen crashes, the
session stays locked and the lock screen starts again with a plain background.

    .lock = .{ .image = "~/Pictures/wallpaper.jpg", .font = "Noto Sans" },
    .binds = .{
        .{ .key = "super+shift+Escape", .locked = true, .do = .{ .spawn = "drift lock" } },
    },

- The image is a JPEG or PNG file and covers every monitor. JPEG needs libjpeg-turbo, which is loaded when it is
  installed. Without an image, the screen has the colour `.background`.
- The password is checked by PAM with the service `drift` if you add a file `/etc/pam.d/drift`, and otherwise
  with the service `su`, which exists on nearly every system. Without both, the screen is not locked. Add the file if
  `su` lets you in without a password on your system, because then any password would unlock the screen.
- Escape, Ctrl+U and Ctrl+Backspace clear the password. Dead keys and input methods do not work.
- If the screen is locked but nothing asks for the password, press the key for the lock screen again. It works only
  with `.locked = true`. If that does not help, log in on a text console, for example with Ctrl+Alt+F3, and end
  River: `pkill -x river`. This closes all windows.
- If you lock the screen while you drag something, River 0.5.2 sends your keys to the window you dragged from. The
  lock screen gets them about half a second after the drag has ended, so check that the password field shows what you
  type.
- The lock keeps people out, not programs that already run under your name.

### Wallpaper

`drift wallpaper` replaces programs like swaybg:

    .outputs = .{
        .{ .name = "DP-3", .wallpaper = "~/Pictures/wallpaper.jpg" },
    },
    .autostart = .{
        "until drift wallpaper; do sleep 1; done",
    },

- The image is a JPEG or PNG file. It covers the whole monitor, and what does not fit is cut off on both sides. JPEG
  needs libjpeg-turbo, which is loaded when it is installed.
- `.wallpaper` outside of `.outputs` is for the monitors which have none of their own. Without it, they stay black.
- Changes of the configuration are shown at once. If the new image cannot be read, the old one stays. The overview
  shows the new one after the monitor has had no windows for a second.
- The rotation in the EXIF data of photos is ignored. `magick photo.jpg -auto-orient wallpaper.jpg` makes an upright
  copy.
- It is a process of its own, so the wallpaper stays while drift starts again.

### Screen sharing

Install `xdg-desktop-portal-wlr` 0.8 or newer. By itself it offers only monitors. To choose from pictures of the
monitors and windows, put this in `~/.config/xdg-desktop-portal-wlr/config`:

    [screencast]
    chooser_type=dmenu
    chooser_cmd=$HOME/.local/bin/drift pick

Then restart the portal with `systemctl --user restart xdg-desktop-portal-wlr.service`. In the picker, use the
arrow keys and Return, or click. Escape cancels.

## Default keys

| Key | Action |
| --- | --- |
| Alt+Tab, Super+Tab, Alt+grave | Switch between all windows, those of the workspace, those of the application |
| Super+a | Show all windows of the workspace next to each other |
| Super+n, Super+Shift+n | Minimize, restore |
| Super+Return, Super+r | Terminal, launcher |
| Super+w, then f | Maximize |
| Super+w, then Shift+f | Fullscreen |
| Super+arrows | Snap to halves and quarters |
| Super+h/j/k/l | Focus in a direction |
| Super+1..0, Super+Shift+1..0 | Show a workspace on all monitors, move the window to it |
| Super+q | Close |
| Super+d | Show the desktop |
| Super+t, Super+Shift+t | Keep the window on top, on all workspaces |
| Super+Escape, Super+Shift+e | Reload the configuration, log out |
| Super+left/right mouse button | Move, resize |

### The overview

Super+a shows pictures of all windows of the workspace on every monitor, and above them small versions of the
workspaces.

- Click a window to go to it, or use the arrow keys and Return. Escape goes back.
- Type a part of a title or of the name of an application to see only those windows. The field is on the monitor with
  the pointer, but it is for all monitors.
- Drag a window onto a workspace or onto another monitor to move it there.
- Click a workspace to see its windows. Click beside the windows to open it.
- Middle click a window to close it, or press Delete.

The small workspaces show the wallpaper. drift takes a new picture of it when a monitor has had no windows for a
second.

## Test

`zig build test` runs the unit tests.

## License

GPL-3.0-or-later, see [LICENSE](LICENSE). The files in `protocol/` have their own licenses, which are in their
headers. `src/waylock/` is from [waylock](https://codeberg.org/ifreund/waylock) and has its ISC license.
