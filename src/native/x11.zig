// Xlib: RGBA framebuffer in, input events out. The other backends have the same shape (`open`,
// `pending`, `next`, `present`, `close`)
const std = @import("std");
const c = @import("x11_c");

const platform = @import("platform.zig");
const icon64 = @import("icon64").rgba; // 64x64 straight RGBA
const Rect = platform.Rect;
const Event = platform.Event;

// a second left press this soon (ms, the desktops' usual default) and this near (px) is a double
// click
const double_ms = 400;
const double_px = 4;

const Atoms = struct {
    enter: c.Atom,
    position: c.Atom,
    leave: c.Atom,
    status: c.Atom,
    drop: c.Atom,
    finished: c.Atom,
    selection: c.Atom,
    copy: c.Atom,
    uri_list: c.Atom,
    data: c.Atom,
};

pub const Window = struct {
    dpy: *c.Display,
    win: c.Window,
    gc: c.GC,
    wm_delete: c.Atom,
    visual: *c.Visual,
    depth: c_int,
    width: u32,
    height: u32,
    // BGRA copy of the last framebuffer, as a 24-bit TrueColor visual wants it
    bgra: []u8 = &.{},
    gpa: std.mem.Allocator,
    // XDND: the drag's source window, its last position (XdndDrop has none) and the last drop's
    // paths
    dnd_source: c.Window = 0,
    dnd_x: i32 = 0,
    dnd_y: i32 = 0,
    drop_buf: [16384]u8 = undefined,
    peeked: ?Event = null, // taken from the queue by `pending`, returned by `next`
    last_press: struct { time: c.Time = 0, x: i32 = 0, y: i32 = 0 } = .{}, // X has no double clicks
    atoms: Atoms = undefined,

    pub fn open(gpa: std.mem.Allocator, width: u32, height: u32, title: [:0]const u8) !Window {
        const dpy = c.XOpenDisplay(null) orelse return error.NoDisplay;
        errdefer _ = c.XCloseDisplay(dpy);
        const screen = c.DefaultScreen(dpy);
        const vis = c.DefaultVisual(dpy, screen);
        // the BGRA conversion in `present` assumes the usual 24/32-bit TrueColor layout
        if (vis.*.red_mask != 0xff0000 or vis.*.green_mask != 0xff00 or vis.*.blue_mask != 0xff)
            return error.UnsupportedVisual;
        const win = c.XCreateSimpleWindow(
            dpy,
            c.RootWindow(dpy, screen),
            0,
            0,
            width,
            height,
            0,
            0,
            c.BlackPixel(dpy, screen),
        );
        _ = c.XStoreName(dpy, win, title.ptr);
        // WM_CLASS = the app id of niftiview.desktop (StartupWMClass, src/native/install.zig):
        // docks show the menu entry's icon and name for this window
        var class_name = "niftiview".*;
        var class_hint: c.XClassHint = .{ .res_name = &class_name, .res_class = &class_name };
        _ = c.XSetClassHint(dpy, win, &class_hint);
        setIcon(dpy, win);
        _ = c.XSelectInput(
            dpy,
            win,
            c.ExposureMask | c.StructureNotifyMask | c.ButtonPressMask | c.ButtonReleaseMask |
                c.PointerMotionMask | c.KeyPressMask,
        );
        var wm_delete = c.XInternAtom(dpy, "WM_DELETE_WINDOW", 0);
        _ = c.XSetWMProtocols(dpy, win, &wm_delete, 1);
        const gc = c.XCreateGC(dpy, win, 0, null);
        _ = c.XMapWindow(dpy, win);
        const at: Atoms = .{
            .enter = c.XInternAtom(dpy, "XdndEnter", 0),
            .position = c.XInternAtom(dpy, "XdndPosition", 0),
            .leave = c.XInternAtom(dpy, "XdndLeave", 0),
            .status = c.XInternAtom(dpy, "XdndStatus", 0),
            .drop = c.XInternAtom(dpy, "XdndDrop", 0),
            .finished = c.XInternAtom(dpy, "XdndFinished", 0),
            .selection = c.XInternAtom(dpy, "XdndSelection", 0),
            .copy = c.XInternAtom(dpy, "XdndActionCopy", 0),
            .uri_list = c.XInternAtom(dpy, "text/uri-list", 0),
            .data = c.XInternAtom(dpy, "NIFTIVIEW_DROP", 0),
        };
        var dnd_version: c.Atom = 5; // announce XDND support (version 5); 4 = XA_ATOM
        _ = c.XChangeProperty(
            dpy,
            win,
            c.XInternAtom(dpy, "XdndAware", 0),
            4,
            32,
            c.PropModeReplace,
            @ptrCast(&dnd_version),
            1,
        );
        return .{
            .dpy = dpy,
            .win = win,
            .gc = gc,
            .wm_delete = wm_delete,
            .visual = vis,
            .depth = c.DefaultDepth(dpy, screen),
            .width = width,
            .height = height,
            .gpa = gpa,
            .atoms = at,
        };
    }

    pub fn close(w: *Window) void {
        w.gpa.free(w.bgra);
        _ = c.XFreeGC(w.dpy, w.gc);
        _ = c.XDestroyWindow(w.dpy, w.win);
        _ = c.XCloseDisplay(w.dpy);
    }

    // X events nobody uses (a wheel button's release, ...) are consumed here: counting them would
    // make the caller block in `next` before drawing what it has already handled
    pub fn pending(w: *Window) bool {
        while (w.peeked == null and c.XPending(w.dpy) > 0) {
            var ev: c.XEvent = undefined;
            _ = c.XNextEvent(w.dpy, &ev);
            w.peeked = w.translate(&ev);
        }
        return w.peeked != null;
    }

    pub fn wait(w: *Window, ms: u32) bool { // may return early without one
        if (w.pending()) return true;
        _ = c.XFlush(w.dpy);
        var fds = [_]std.posix.pollfd{
            .{ .fd = c.XConnectionNumber(w.dpy), .events = std.posix.POLL.IN, .revents = 0 },
        };
        _ = std.posix.poll(&fds, @intCast(@min(ms, std.math.maxInt(i32)))) catch {};
        return w.pending();
    }

    pub fn next(w: *Window) Event {
        if (w.peeked) |e| {
            w.peeked = null;
            return e;
        }
        while (true) {
            var ev: c.XEvent = undefined;
            _ = c.XNextEvent(w.dpy, &ev);
            if (w.translate(&ev)) |e| return e;
        }
    }

    fn translate(w: *Window, ev: *c.XEvent) ?Event {
        switch (ev.type) {
            c.Expose => return .expose,
            c.ConfigureNotify => {
                const cw: u32 = @intCast(ev.xconfigure.width);
                const ch: u32 = @intCast(ev.xconfigure.height);
                if (cw != w.width or ch != w.height) {
                    w.width = cw;
                    w.height = ch;
                    return .{ .resize = .{ .w = cw, .h = ch } };
                }
            },
            c.ButtonPress => switch (ev.xbutton.button) {
                1 => {
                    const b = &ev.xbutton;
                    const p = w.last_press;
                    const double = p.time != 0 and b.time -% p.time < double_ms and
                        @abs(b.x - p.x) <= double_px and @abs(b.y - p.y) <= double_px;
                    w.last_press = if (double) .{} else .{ .time = b.time, .x = b.x, .y = b.y };
                    return .{ .pointer_down = .{ .x = b.x, .y = b.y, .double = double } };
                },
                3 => return .{
                    .pointer_down = .{ .x = ev.xbutton.x, .y = ev.xbutton.y, .right = true },
                },
                4 => return .{ .wheel = -1 },
                5 => return .{ .wheel = 1 },
                else => {},
            },
            c.ButtonRelease => if (ev.xbutton.button == 1 or ev.xbutton.button == 3) return .pointer_up,
            c.MotionNotify => return .{ .pointer_move = .{ .x = ev.xmotion.x, .y = ev.xmotion.y } },
            c.KeyPress => if (keyEvent(&ev.xkey)) |e| return e,
            c.ClientMessage => {
                const m = &ev.xclient;
                if (m.message_type == w.atoms.enter) {
                    w.dnd_source = @intCast(m.data.l[0]);
                } else if (m.message_type == w.atoms.position) {
                    w.dndReply(true);
                    // data.l[2] = the pointer in root coordinates, x << 16 | y
                    const xy: u32 = @truncate(@as(c_ulong, @bitCast(m.data.l[2])));
                    var wx: c_int = 0;
                    var wy: c_int = 0;
                    var child: c.Window = 0;
                    _ = c.XTranslateCoordinates(
                        w.dpy,
                        c.DefaultRootWindow(w.dpy),
                        w.win,
                        @intCast(xy >> 16),
                        @intCast(xy & 0xffff),
                        &wx,
                        &wy,
                        &child,
                    );
                    w.dnd_x = wx;
                    w.dnd_y = wy;
                } else if (m.message_type == w.atoms.leave) {
                    w.dnd_source = 0;
                } else if (m.message_type == w.atoms.drop) {
                    _ = c.XConvertSelection(
                        w.dpy,
                        w.atoms.selection,
                        w.atoms.uri_list,
                        w.atoms.data,
                        w.win,
                        @intCast(m.data.l[2]),
                    );
                } else if (@as(c.Atom, @intCast(m.data.l[0])) == w.wm_delete) return .close;
            },
            c.SelectionNotify => {
                const ok = ev.xselection.property != 0;
                var res: ?[]const u8 = null;
                if (ok) res = w.readDrop();
                w.dndReply(false);
                if (res) |p| return .{ .drop = .{ .x = w.dnd_x, .y = w.dnd_y, .paths = p } };
            },
            else => {},
        }
        return null;
    }

    // XdndStatus (`status`, while dragging over us) or XdndFinished (after the drop)
    fn dndReply(w: *Window, status: bool) void {
        if (w.dnd_source == 0) return;
        var e: c.XEvent = std.mem.zeroes(c.XEvent);
        e.xclient.type = c.ClientMessage;
        e.xclient.display = w.dpy;
        e.xclient.window = w.dnd_source;
        e.xclient.message_type = if (status) w.atoms.status else w.atoms.finished;
        e.xclient.format = 32;
        e.xclient.data.l[0] = @intCast(w.win);
        e.xclient.data.l[1] = 1;
        if (status) e.xclient.data.l[4] = @intCast(w.atoms.copy) else e.xclient.data.l[2] = @intCast(w.atoms.copy);
        _ = c.XSendEvent(w.dpy, w.dnd_source, 0, c.NoEventMask, &e);
        _ = c.XFlush(w.dpy);
        if (!status) w.dnd_source = 0;
    }

    fn readDrop(w: *Window) ?[]const u8 { // newline-separated in `drop_buf`
        var actual: c.Atom = 0;
        var fmt: c_int = 0;
        var n: c_ulong = 0;
        var left: c_ulong = 0;
        var data: [*c]u8 = null;
        if (c.XGetWindowProperty( // the length is in 32-bit units
            w.dpy,
            w.win,
            w.atoms.data,
            0,
            std.math.maxInt(c_long) / 4,
            1,
            c.AnyPropertyType,
            &actual,
            &fmt,
            &n,
            &left,
            &data,
        ) != 0 or data == null)
            return null;
        defer _ = c.XFree(data);
        return platform.decodeUriList(data[0..n], &w.drop_buf);
    }

    // `_NET_WM_ICON`: width, height, then ARGB pixels, each in a C long
    fn setIcon(dpy: *c.Display, win: c.Window) void {
        const n = 64;
        var buf: [2 + n * n]c_ulong = undefined;
        buf[0] = n;
        buf[1] = n;
        for (0..n * n) |i| {
            const p = icon64[i * 4 ..][0..4];
            buf[2 + i] = @as(c_ulong, p[3]) << 24 | @as(c_ulong, p[0]) << 16 | @as(
                c_ulong,
                p[1],
            ) << 8 | p[2];
        }
        _ = c.XChangeProperty(
            dpy,
            win,
            c.XInternAtom(dpy, "_NET_WM_ICON", 0),
            c.XA_CARDINAL,
            32,
            c.PropModeReplace,
            @ptrCast(&buf),
            buf.len,
        );
    }

    // the size arrives as a resize event
    pub fn setFullscreen(w: *Window, on: bool) void {
        var e: c.XEvent = std.mem.zeroes(c.XEvent);
        e.xclient.type = c.ClientMessage;
        e.xclient.display = w.dpy;
        e.xclient.window = w.win;
        e.xclient.message_type = c.XInternAtom(w.dpy, "_NET_WM_STATE", 0);
        e.xclient.format = 32;
        e.xclient.data.l[0] = @intFromBool(on); // 1 add, 0 remove
        e.xclient.data.l[1] = @intCast(c.XInternAtom(w.dpy, "_NET_WM_STATE_FULLSCREEN", 0));
        e.xclient.data.l[3] = 1; // source: a normal application
        _ = c.XSendEvent(
            w.dpy,
            c.DefaultRootWindow(w.dpy),
            0,
            c.SubstructureRedirectMask | c.SubstructureNotifyMask,
            &e,
        );
        _ = c.XFlush(w.dpy);
    }

    pub fn setTitle(w: *Window, title: [:0]const u8) void {
        _ = c.XStoreName(w.dpy, w.win, title.ptr);
        _ = c.XFlush(w.dpy);
    }

    pub fn uiScale(w: *Window) f32 { // `Xft.dpi` / 96, 1 when unset
        const rm = c.XResourceManagerString(w.dpy) orelse return 1;
        const text = std.mem.span(rm);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (!std.mem.startsWith(u8, line, "Xft.dpi:")) continue;
            const v = std.mem.trim(u8, line["Xft.dpi:".len..], " \t");
            const dpi = std.fmt.parseFloat(f32, v) catch return 1;
            return if (dpi > 0) std.math.clamp(dpi / 96, 1, 8) else 1;
        }
        return 1;
    }

    fn keyEvent(k: *c.XKeyEvent) ?Event {
        var buf: [8]u8 = undefined;
        var sym: c.KeySym = 0;
        const n = c.XLookupString(k, &buf, buf.len, &sym, null);
        const special: ?platform.SpecialKey = switch (sym) {
            c.XK_Return, c.XK_KP_Enter => .enter,
            c.XK_Escape => .escape,
            c.XK_BackSpace => .backspace,
            c.XK_Left => .left,
            c.XK_Right => .right,
            c.XK_Up => .up,
            c.XK_Down => .down,
            c.XK_Delete, c.XK_KP_Delete => .delete,
            c.XK_Home, c.XK_KP_Home => .home,
            c.XK_End, c.XK_KP_End => .end,
            else => null,
        };
        if (special) |s| return .{ .special = .{ .key = s, .shift = k.state & c.ShiftMask != 0 } };
        if (k.state & c.ControlMask != 0 and (sym == c.XK_b or sym == c.XK_B)) return .{
            .special = .{ .key = .b, .ctrl = true },
        };
        if (k.state & c.ControlMask != 0 and (sym == c.XK_s or sym == c.XK_S)) return .{
            .special = .{ .key = .s, .ctrl = true },
        };
        if (k.state & c.ControlMask != 0 and (sym == c.XK_l or sym == c.XK_L)) return .{
            .special = .{ .key = .l, .ctrl = true },
        };
        if (n == 1 and buf[0] >= 32 and buf[0] < 127) return .{ .char = buf[0] };
        return null;
    }

    // with `rects` only those regions are converted and sent
    pub fn present(w: *Window, rgba: []const u8, rects: ?[]const Rect) !void {
        const n = @as(usize, w.width) * w.height * 4;
        if (rgba.len < n) return error.BufferTooSmall;
        if (w.bgra.len != n) w.bgra = try w.gpa.realloc(w.bgra, n);
        const all = [_]Rect{.{ .x = 0, .y = 0, .w = w.width, .h = w.height }};
        const img = c.XCreateImage(
            w.dpy,
            w.visual,
            @intCast(w.depth),
            c.ZPixmap,
            0,
            w.bgra.ptr,
            w.width,
            w.height,
            32,
            0,
        ) orelse return error.NoImage;
        for (rects orelse &all) |r| {
            if (r.x >= w.width or r.y >= w.height) continue;
            const rw = @min(r.w, w.width - r.x);
            const rh = @min(r.h, w.height - r.y);
            for (r.y..r.y + rh) |y| {
                const row = (y * w.width + r.x) * 4;
                var i: usize = row;
                while (i < row + rw * 4) : (i += 4) {
                    w.bgra[i] = rgba[i + 2];
                    w.bgra[i + 1] = rgba[i + 1];
                    w.bgra[i + 2] = rgba[i];
                    w.bgra[i + 3] = 255;
                }
            }
            _ = c.XPutImage(
                w.dpy,
                w.win,
                w.gc,
                img,
                @intCast(r.x),
                @intCast(r.y),
                @intCast(r.x),
                @intCast(r.y),
                rw,
                rh,
            );
        }
        img.*.data = null; // the buffer is ours
        _ = c.XFree(img);
        _ = c.XFlush(w.dpy);
    }
};
