// every backend has the same shape (see x11.zig); gui.zig only uses this file
const std = @import("std");
const builtin = @import("builtin");

// with Shift, see `Event.special`. `b`, `s`, `l`: Ctrl (Cmd on macOS) + B, S, L; `delete`, `home`,
// `end`: only for text fields
pub const SpecialKey = enum { enter, escape, backspace, left, right, up, down, delete, home, end, b, s, l };

pub const Rect = struct { x: u32, y: u32, w: u32, h: u32 };

pub const Event = union(enum) {
    resize: struct { w: u32, h: u32 },
    // `right`: the secondary button; `double`: the second press of a double click
    pointer_down: struct { x: i32, y: i32, right: bool = false, double: bool = false },
    pointer_move: struct { x: i32, y: i32 },
    pointer_up,
    wheel: i32, // +1: towards the user (higher slice numbers)
    char: u8, // printable ASCII
    // `ctrl` is Cmd on macOS
    special: struct { key: SpecialKey, shift: bool = false, ctrl: bool = false },
    expose,
    // newline-separated paths, valid until the next call of `next`
    drop: struct { x: i32, y: i32, paths: []const u8 },
    ui_scale: f32, // Win32, Cocoa: moved to a monitor with another DPI; never on X11
    close,
};

// the `file://` entries, host names dropped, percent-decoded, newline-separated; null when there is
// none. A path that does not fit `buf` is left out with the ones after it
pub fn decodeUriList(list: []const u8, buf: []u8) ?[]const u8 {
    var len: usize = 0;
    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |line| {
        var uri = std.mem.trim(u8, line, " \r\x00");
        if (!std.mem.startsWith(u8, uri, "file://")) continue;
        uri = uri["file://".len..];
        if (std.mem.indexOfScalar(u8, uri, '/')) |slash| uri = uri[slash..]; // drop a host name
        var n = len + @intFromBool(len > 0);
        var i: usize = 0;
        while (i < uri.len) : (n += 1) {
            if (n >= buf.len) return if (len == 0) null else buf[0..len];
            if (uri[i] == '%' and i + 2 < uri.len) {
                buf[n] = std.fmt.parseInt(u8, uri[i + 1 .. i + 3], 16) catch '?';
                i += 3;
            } else {
                buf[n] = uri[i];
                i += 1;
            }
        }
        if (len > 0) buf[len] = '\n';
        len = n;
    }
    return if (len == 0) null else buf[0..len];
}

test decodeUriList {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "/a b/c.nii\n/d.nii",
        decodeUriList("file:///a%20b/c.nii\r\nfile://host/d.nii\r\n", &buf).?,
    );
    try std.testing.expectEqualStrings(
        "/a.nii",
        decodeUriList("file:///a.nii\nfile:///this/one/is/far/too/long.nii\n", &buf).?,
    );
    try std.testing.expectEqual(null, decodeUriList("http://x/y\n", &buf));
}

// `icon.png` (256x256 RGBA): Cocoa and Win32 take the PNG, X11 64x64 raw pixels that build.zig
// derives from it (`_NET_WM_ICON`), the browser inlines the PNG
pub const icon = struct {
    pub const png = @embedFile("icon.png");
};

const impl = switch (builtin.os.tag) {
    .windows => @import("win32.zig"),
    .macos => @import("cocoa.zig"),
    else => @import("x11.zig"),
};

pub const Window = impl.Window;
// Windows and macOS; elsewhere gui.zig asks zenity
pub const pickOpen = if (builtin.os.tag == .windows or builtin.os.tag == .macos) impl.pickOpen else {};
pub const pickSave = if (builtin.os.tag == .windows or builtin.os.tag == .macos) impl.pickSave else {};
