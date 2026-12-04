// Win32 + GDI: RGBA framebuffer in, input events out, the shape of x11.zig plus file dialogs.
// UNTESTED on real Windows: only cross-compiled. `wndProc` queues `Event`s; `next`/`pending` pump
// the message loop
const std = @import("std");

const platform = @import("platform.zig");
const icon_png = platform.icon;
const Special = platform.SpecialKey;
const Rect = platform.Rect;
const Event = platform.Event;

const HWND = *opaque {};
const HANDLE = *opaque {};
const HDC = *opaque {};
const POINT = extern struct { x: i32, y: i32 };
const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const WINDOWPLACEMENT = extern struct {
    length: u32 = @sizeOf(WINDOWPLACEMENT),
    flags: u32 = 0,
    showCmd: u32 = 0,
    ptMinPosition: POINT = .{ .x = 0, .y = 0 },
    ptMaxPosition: POINT = .{ .x = 0, .y = 0 },
    rcNormalPosition: RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
};
const MONITORINFO = extern struct {
    cbSize: u32 = @sizeOf(MONITORINFO),
    rcMonitor: RECT = undefined,
    rcWork: RECT = undefined,
    dwFlags: u32 = 0,
};
const GWL_STYLE: i32 = -16;
const MONITOR_DEFAULTTONEAREST: u32 = 2;
const SWP_NOOWNERZORDER: u32 = 0x200;
const SWP_FRAMECHANGED: u32 = 0x20;
const SWP_NOMOVE: u32 = 2;
const SWP_NOSIZE: u32 = 1;
const WNDPROC = *const fn (HWND, u32, usize, isize) callconv(.winapi) isize;
const WNDCLASSEXW = extern struct {
    cbSize: u32 = @sizeOf(WNDCLASSEXW),
    style: u32 = 0,
    lpfnWndProc: WNDPROC,
    cbClsExtra: i32 = 0,
    cbWndExtra: i32 = 0,
    hInstance: ?HANDLE,
    hIcon: ?HANDLE = null,
    hCursor: ?HANDLE,
    hbrBackground: ?HANDLE = null,
    lpszMenuName: ?[*:0]const u16 = null,
    lpszClassName: [*:0]const u16,
    hIconSm: ?HANDLE = null,
};
const MSG = extern struct {
    hwnd: ?HWND,
    message: u32,
    wParam: usize,
    lParam: isize,
    time: u32,
    pt: POINT,
    lPrivate: u32,
};
const BITMAPINFOHEADER = extern struct {
    biSize: u32 = @sizeOf(BITMAPINFOHEADER),
    biWidth: i32,
    biHeight: i32,
    biPlanes: u16 = 1,
    biBitCount: u16 = 32,
    biCompression: u32 = 0, // BI_RGB
    biSizeImage: u32 = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: u32 = 0,
    biClrImportant: u32 = 0,
};
const OPENFILENAMEW = extern struct {
    lStructSize: u32 = @sizeOf(OPENFILENAMEW),
    hwndOwner: ?HWND = null,
    hInstance: ?HANDLE = null,
    lpstrFilter: ?[*:0]const u16 = null,
    lpstrCustomFilter: ?[*:0]u16 = null,
    nMaxCustFilter: u32 = 0,
    nFilterIndex: u32 = 0,
    lpstrFile: [*]u16,
    nMaxFile: u32,
    lpstrFileTitle: ?[*]u16 = null,
    nMaxFileTitle: u32 = 0,
    lpstrInitialDir: ?[*:0]const u16 = null,
    lpstrTitle: ?[*:0]const u16 = null,
    Flags: u32 = 0,
    nFileOffset: u16 = 0,
    nFileExtension: u16 = 0,
    lpstrDefExt: ?[*:0]const u16 = null,
    lCustData: isize = 0,
    lpfnHook: ?*anyopaque = null,
    lpTemplateName: ?[*:0]const u16 = null,
    pvReserved: ?*anyopaque = null,
    dwReserved: u32 = 0,
    FlagsEx: u32 = 0,
};

extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "user32" fn SetProcessDpiAwarenessContext(isize) callconv(.winapi) i32;
extern "user32" fn GetKeyState(i32) callconv(.winapi) i16;
extern "user32" fn CreateIconFromResourceEx(
    [*]const u8,
    u32,
    i32,
    u32,
    i32,
    i32,
    u32,
) callconv(.winapi) ?HANDLE;
extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) u16;
extern "user32" fn LoadCursorW(?HANDLE, usize) callconv(.winapi) ?HANDLE;
extern "user32" fn AdjustWindowRectEx(*RECT, u32, i32, u32) callconv(.winapi) i32;
extern "user32" fn CreateWindowExW(
    u32,
    [*:0]const u16,
    [*:0]const u16,
    u32,
    i32,
    i32,
    i32,
    i32,
    ?HWND,
    ?HANDLE,
    ?HANDLE,
    ?*anyopaque,
) callconv(.winapi) ?HWND;
extern "user32" fn ShowWindow(HWND, i32) callconv(.winapi) i32;
extern "user32" fn DestroyWindow(HWND) callconv(.winapi) i32;
extern "user32" fn DefWindowProcW(HWND, u32, usize, isize) callconv(.winapi) isize;
extern "user32" fn GetMessageW(*MSG, ?HWND, u32, u32) callconv(.winapi) i32;
extern "user32" fn MsgWaitForMultipleObjects(
    u32,
    ?*const HANDLE,
    i32,
    u32,
    u32,
) callconv(.winapi) u32;
extern "user32" fn PeekMessageW(*MSG, ?HWND, u32, u32, u32) callconv(.winapi) i32;
extern "user32" fn TranslateMessage(*const MSG) callconv(.winapi) i32;
extern "user32" fn DispatchMessageW(*const MSG) callconv(.winapi) isize;
extern "user32" fn SetWindowTextW(HWND, [*:0]const u16) callconv(.winapi) i32;
extern "user32" fn GetDC(HWND) callconv(.winapi) ?HDC;
extern "user32" fn ReleaseDC(HWND, HDC) callconv(.winapi) i32;
// PAINTSTRUCT is 72 bytes on 64-bit, 64 on 32-bit: 72 is enough for both
extern "user32" fn BeginPaint(HWND, *[72]u8) callconv(.winapi) ?HDC;
extern "user32" fn EndPaint(HWND, *const [72]u8) callconv(.winapi) i32;
extern "user32" fn SetCapture(HWND) callconv(.winapi) ?HWND;
extern "user32" fn ReleaseCapture() callconv(.winapi) i32;
extern "user32" fn GetDpiForWindow(HWND) callconv(.winapi) u32;
extern "user32" fn SetWindowPos(HWND, ?HWND, i32, i32, i32, i32, u32) callconv(.winapi) i32;
extern "user32" fn GetWindowLongPtrW(HWND, i32) callconv(.winapi) isize;
extern "user32" fn SetWindowLongPtrW(HWND, i32, isize) callconv(.winapi) isize;
extern "user32" fn GetWindowPlacement(HWND, *WINDOWPLACEMENT) callconv(.winapi) i32;
extern "user32" fn SetWindowPlacement(HWND, *const WINDOWPLACEMENT) callconv(.winapi) i32;
extern "user32" fn MonitorFromWindow(HWND, u32) callconv(.winapi) ?HANDLE;
extern "user32" fn GetMonitorInfoW(HANDLE, *MONITORINFO) callconv(.winapi) i32;
extern "gdi32" fn SetDIBitsToDevice(
    HDC,
    i32,
    i32,
    u32,
    u32,
    i32,
    i32,
    u32,
    u32,
    *const anyopaque,
    *const BITMAPINFOHEADER,
    u32,
) callconv(.winapi) i32;
extern "shell32" fn DragAcceptFiles(HWND, i32) callconv(.winapi) void;
extern "shell32" fn DragQueryFileW(HANDLE, u32, ?[*]u16, u32) callconv(.winapi) u32;
extern "shell32" fn DragFinish(HANDLE) callconv(.winapi) void;
extern "shell32" fn DragQueryPoint(HANDLE, *POINT) callconv(.winapi) i32;
extern "ole32" fn OleInitialize(?*anyopaque) callconv(.winapi) i32;
extern "comdlg32" fn GetOpenFileNameW(*OPENFILENAMEW) callconv(.winapi) i32;
extern "comdlg32" fn GetSaveFileNameW(*OPENFILENAMEW) callconv(.winapi) i32;

const WS_OVERLAPPEDWINDOW: u32 = 0x00CF0000;
const CW_USEDEFAULT: i32 = @bitCast(@as(u32, 0x80000000));
const SW_SHOW = 5;
const PM_REMOVE = 1;
const SIZE_MINIMIZED = 1;
const IDC_ARROW = 32512;
const DPI_PER_MONITOR_V2: isize = -4;
const SWP_NOZORDER: u32 = 4;
const SWP_NOACTIVATE: u32 = 0x10;
const WM_SIZE = 0x5;
const WM_PAINT = 0xF;
const WM_CLOSE = 0x10;
const WM_ERASEBKGND = 0x14;
const WM_KEYDOWN = 0x100;
const WM_CHAR = 0x102;
const WM_MOUSEMOVE = 0x200;
const WM_LBUTTONDOWN = 0x201;
const WM_LBUTTONUP = 0x202;
// instead of the second WM_LBUTTONDOWN of a double click (the class has CS_DBLCLKS)
const WM_LBUTTONDBLCLK = 0x203;
const CS_DBLCLKS = 0x8;
const WM_RBUTTONDOWN = 0x204;
const WM_RBUTTONUP = 0x205;
const WM_MOUSEWHEEL = 0x20A;
const WM_DROPFILES = 0x233;
const WM_DPICHANGED = 0x2E0;
const VK_BACK = 0x08;
const VK_RETURN = 0x0D;
const VK_ESCAPE = 0x1B;
const VK_LEFT = 0x25;
const VK_UP = 0x26;
const VK_RIGHT = 0x27;
const VK_DOWN = 0x28;
const VK_END = 0x23;
const VK_HOME = 0x24;
const VK_DELETE = 0x2E;
const VK_SHIFT = 0x10;
const VK_CONTROL = 0x11;

// one window per process: the queue and the last size are file-level state, as `wndProc` has no
// other context

var queue: [256]Event = undefined;
var q_head: usize = 0;
var q_len: usize = 0;
var last_w: u32 = 0; // client size as of the last queued resize
var last_h: u32 = 0;
var drop_buf: [4096]u8 = undefined;

fn push(ev: Event) void {
    // mouse moves arrive faster than we draw: keep only the newest of a run
    if (ev == .pointer_move and q_len > 0) {
        const last = &queue[(q_head + q_len - 1) % queue.len];
        if (std.meta.activeTag(last.*) == std.meta.activeTag(ev)) {
            last.* = ev;
            return;
        }
    }
    if (q_len == queue.len) return; // full: drop the event
    queue[(q_head + q_len) % queue.len] = ev;
    q_len += 1;
}

fn pop() ?Event {
    if (q_len == 0) return null;
    const ev = queue[q_head];
    q_head = (q_head + 1) % queue.len;
    q_len -= 1;
    return ev;
}

fn loword(v: usize) u16 {
    return @truncate(v);
}
fn hiword(v: usize) u16 {
    return @truncate(v >> 16);
}
fn coord(lp: isize, high: bool) i32 {
    const u: usize = @bitCast(lp);
    return @as(i16, @bitCast(if (high) hiword(u) else loword(u)));
}

fn wndProc(hwnd: HWND, msg: u32, wp: usize, lp: isize) callconv(.winapi) isize {
    switch (msg) {
        WM_CLOSE => {
            push(.close); // destroyed by `Window.close` after the event loop ends
            return 0;
        },
        WM_ERASEBKGND => return 1, // every pixel is ours; no flicker
        WM_PAINT => {
            var ps: [72]u8 = undefined;
            _ = BeginPaint(hwnd, &ps);
            _ = EndPaint(hwnd, &ps);
            push(.expose);
            return 0;
        },
        WM_SIZE => {
            if (wp == SIZE_MINIMIZED) return 0;
            const w: u32 = loword(@bitCast(lp));
            const h: u32 = hiword(@bitCast(lp));
            if (w == 0 or h == 0 or (w == last_w and h == last_h)) return 0;
            last_w = w;
            last_h = h;
            push(.{ .resize = .{ .w = w, .h = h } });
            return 0;
        },
        WM_LBUTTONDOWN, WM_RBUTTONDOWN, WM_LBUTTONDBLCLK => {
            _ = SetCapture(hwnd); // keep receiving moves and the release outside the window
            push(
                .{
                    .pointer_down = .{
                        .x = coord(lp, false),
                        .y = coord(lp, true),
                        .right = msg == WM_RBUTTONDOWN,
                        .double = msg == WM_LBUTTONDBLCLK,
                    },
                },
            );
            return 0;
        },
        WM_LBUTTONUP, WM_RBUTTONUP => {
            _ = ReleaseCapture();
            push(.pointer_up);
            return 0;
        },
        WM_MOUSEMOVE => {
            push(.{ .pointer_move = .{ .x = coord(lp, false), .y = coord(lp, true) } });
            return 0;
        },
        WM_MOUSEWHEEL => {
            const delta: i16 = @bitCast(hiword(wp));
            // positive = away from the user = previous slice (as X11 button 4)
            push(.{ .wheel = if (delta > 0) -1 else 1 });
            return 0;
        },
        WM_KEYDOWN => {
            const s: ?Special = switch (wp) {
                VK_RETURN => .enter,
                VK_ESCAPE => .escape,
                VK_BACK => .backspace,
                VK_LEFT => .left,
                VK_RIGHT => .right,
                VK_UP => .up,
                VK_DOWN => .down,
                VK_DELETE => .delete,
                VK_HOME => .home,
                VK_END => .end,
                else => null,
            };
            if (s) |k| push(.{ .special = .{ .key = k, .shift = GetKeyState(VK_SHIFT) < 0 } });
            if (GetKeyState(VK_CONTROL) < 0) {
                if (wp == 'B') push(.{ .special = .{ .key = .b, .ctrl = true } });
                if (wp == 'S') push(.{ .special = .{ .key = .s, .ctrl = true } });
                if (wp == 'L') push(.{ .special = .{ .key = .l, .ctrl = true } });
            }
            return 0;
        },
        WM_CHAR => {
            // Enter, Esc and Backspace also produce WM_CHAR below 32
            if (wp >= 32 and wp < 127) push(.{ .char = @intCast(wp) });
            return 0;
        },
        WM_DROPFILES => { // reports the drop only, not the drag before it
            const hdrop: HANDLE = @ptrFromInt(wp);
            defer DragFinish(hdrop);
            var pt: POINT = .{ .x = 0, .y = 0 };
            _ = DragQueryPoint(hdrop, &pt); // client coordinates
            pushDrop(hdrop, pt);
            return 0;
        },
        WM_DPICHANGED => {
            push(.{ .ui_scale = scaleFromDpi(loword(wp)) });
            // the size Windows suggests at the new DPI
            const r: *const RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
            _ = SetWindowPos(
                hwnd,
                null,
                r.left,
                r.top,
                r.right - r.left,
                r.bottom - r.top,
                SWP_NOZORDER | SWP_NOACTIVATE,
            );
            return 0;
        },
        else => return DefWindowProcW(hwnd, msg, wp, lp),
    }
}

// UTF-8, newline-separated, at client point `pt`
fn pushDrop(hdrop: HANDLE, pt: POINT) void {
    const count = DragQueryFileW(hdrop, 0xFFFFFFFF, null, 0);
    var len: usize = 0;
    var k: u32 = 0;
    while (k < count) : (k += 1) {
        var wbuf: [2048]u16 = undefined;
        const n = DragQueryFileW(hdrop, k, &wbuf, wbuf.len);
        if (n == 0 or n >= wbuf.len) continue;
        var tmp: [4096]u8 = undefined;
        const m = std.unicode.utf16LeToUtf8(&tmp, wbuf[0..n]) catch continue;
        if (len + m + 1 > drop_buf.len) break;
        if (len > 0) {
            drop_buf[len] = '\n';
            len += 1;
        }
        @memcpy(drop_buf[len..][0..m], tmp[0..m]);
        len += m;
    }
    if (len > 0) push(.{ .drop = .{ .x = pt.x, .y = pt.y, .paths = drop_buf[0..len] } });
}

fn scaleFromDpi(dpi: u32) f32 { // 96 = 1, 144 = 1.5; clamped to 1..8
    const f: f32 = @floatFromInt(dpi);
    return std.math.clamp(f / 96, 1, 8);
}

fn wide(buf: []u16, s: []const u8) [:0]const u16 {
    const n = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], s) catch 0;
    buf[n] = 0;
    return buf[0..n :0];
}

// null: the default icon
fn icon(size: i32) ?HANDLE {
    return CreateIconFromResourceEx(
        icon_png.png.ptr,
        icon_png.png.len,
        1,
        0x00030000,
        size,
        size,
        0,
    );
}

pub const Window = struct {
    hwnd: HWND,
    width: u32,
    height: u32,
    bgra: []u8 = &.{}, // BGRA copy of the regions being presented
    gpa: std.mem.Allocator,
    placement: WINDOWPLACEMENT = .{}, // restored when fullscreen ends
    fullscreen: bool = false,

    pub fn open(gpa: std.mem.Allocator, width: u32, height: u32, title: [:0]const u8) !Window {
        // render at physical pixels; fails harmlessly when already set
        _ = SetProcessDpiAwarenessContext(DPI_PER_MONITOR_V2);
        const inst = GetModuleHandleW(null);
        const class = std.unicode.utf8ToUtf16LeStringLiteral("niftiview");
        const wc: WNDCLASSEXW = .{
            .style = CS_DBLCLKS,
            .hIcon = icon(32),
            .hIconSm = icon(16),
            .lpfnWndProc = wndProc,
            .hInstance = inst,
            .hCursor = LoadCursorW(null, IDC_ARROW),
            .lpszClassName = class,
        };
        if (RegisterClassExW(&wc) == 0) return error.NoWindowClass;
        var rect: RECT = .{
            .left = 0,
            .top = 0,
            .right = @intCast(width),
            .bottom = @intCast(height),
        };
        _ = AdjustWindowRectEx(&rect, WS_OVERLAPPEDWINDOW, 0, 0);
        var tbuf: [512]u16 = undefined;
        const hwnd = CreateWindowExW(
            0,
            class,
            wide(&tbuf, title),
            WS_OVERLAPPEDWINDOW,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            rect.right - rect.left,
            rect.bottom - rect.top,
            null,
            null,
            inst,
            null,
        ) orelse return error.NoWindow;
        q_head = 0;
        q_len = 0;
        last_w = width;
        last_h = height;
        _ = OleInitialize(null); // a single-threaded apartment, which the folder dialog wants
        DragAcceptFiles(hwnd, 1);
        _ = ShowWindow(hwnd, SW_SHOW);
        return .{ .hwnd = hwnd, .width = width, .height = height, .gpa = gpa };
    }

    pub fn close(w: *Window) void {
        w.gpa.free(w.bgra);
        _ = DestroyWindow(w.hwnd);
    }

    pub fn pending(w: *Window) bool {
        _ = w;
        var m: MSG = undefined;
        while (PeekMessageW(&m, null, 0, 0, PM_REMOVE) != 0) {
            _ = TranslateMessage(&m);
            _ = DispatchMessageW(&m);
        }
        return q_len > 0;
    }

    pub fn wait(w: *Window, ms: u32) bool { // may return early without one
        if (w.pending()) return true;
        const QS_ALLINPUT = 0x04FF;
        _ = MsgWaitForMultipleObjects(0, null, 0, ms, QS_ALLINPUT);
        return w.pending();
    }

    pub fn next(w: *Window) Event {
        while (true) {
            if (pop()) |ev| {
                if (ev == .resize) {
                    w.width = ev.resize.w;
                    w.height = ev.resize.h;
                }
                return ev;
            }
            var m: MSG = undefined;
            if (GetMessageW(&m, null, 0, 0) <= 0) return .close; // WM_QUIT or an error
            _ = TranslateMessage(&m);
            _ = DispatchMessageW(&m);
        }
    }

    // the usual Win32 recipe: drop WS_OVERLAPPEDWINDOW, restore the placement
    pub fn setFullscreen(w: *Window, on: bool) void {
        if (on == w.fullscreen) return;
        const style = GetWindowLongPtrW(w.hwnd, GWL_STYLE);
        if (on) {
            var mi: MONITORINFO = .{};
            const mon = MonitorFromWindow(w.hwnd, MONITOR_DEFAULTTONEAREST) orelse return;
            if (GetWindowPlacement(w.hwnd, &w.placement) == 0 or GetMonitorInfoW(mon, &mi) == 0) return;
            _ = SetWindowLongPtrW(w.hwnd, GWL_STYLE, style & ~@as(isize, WS_OVERLAPPEDWINDOW));
            const r = mi.rcMonitor;
            _ = SetWindowPos(
                w.hwnd,
                null,
                r.left,
                r.top,
                r.right - r.left,
                r.bottom - r.top,
                SWP_NOOWNERZORDER | SWP_FRAMECHANGED,
            );
        } else {
            _ = SetWindowLongPtrW(w.hwnd, GWL_STYLE, style | WS_OVERLAPPEDWINDOW);
            _ = SetWindowPlacement(w.hwnd, &w.placement);
            _ = SetWindowPos(
                w.hwnd,
                null,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED,
            );
        }
        w.fullscreen = on;
    }

    pub fn setTitle(w: *Window, title: [:0]const u8) void {
        var tbuf: [512]u16 = undefined;
        _ = SetWindowTextW(w.hwnd, wide(&tbuf, title));
    }

    pub fn uiScale(w: *Window) f32 { // 96 dpi = 1, fractional
        return scaleFromDpi(GetDpiForWindow(w.hwnd));
    }

    // with `rects` only those regions are converted and sent
    pub fn present(w: *Window, rgba: []const u8, rects: ?[]const Rect) !void {
        const n = @as(usize, w.width) * w.height * 4;
        if (rgba.len < n) return error.BufferTooSmall;
        const hdc = GetDC(w.hwnd) orelse return error.NoDC;
        defer _ = ReleaseDC(w.hwnd, hdc);
        const all = [_]Rect{.{ .x = 0, .y = 0, .w = w.width, .h = w.height }};
        for (rects orelse &all) |r| {
            if (r.x >= w.width or r.y >= w.height) continue;
            const rw = @min(r.w, w.width - r.x);
            const rh = @min(r.h, w.height - r.y);
            if (rw == 0 or rh == 0) continue;
            // each region becomes its own small top-down DIB, so no source-origin arithmetic (which
            // differs for top-down bitmaps) is needed
            const need = @as(usize, rw) * rh * 4;
            if (w.bgra.len < need) w.bgra = try w.gpa.realloc(w.bgra, need);
            for (0..rh) |y| {
                var s: usize = ((r.y + y) * w.width + r.x) * 4;
                var d: usize = y * rw * 4;
                for (0..rw) |_| {
                    w.bgra[d] = rgba[s + 2];
                    w.bgra[d + 1] = rgba[s + 1];
                    w.bgra[d + 2] = rgba[s];
                    w.bgra[d + 3] = 255;
                    s += 4;
                    d += 4;
                }
            }
            const bmi: BITMAPINFOHEADER = .{
                .biWidth = @intCast(rw),
                .biHeight = -@as(i32, @intCast(rh)),
            };
            _ = SetDIBitsToDevice(
                hdc,
                @intCast(r.x),
                @intCast(r.y),
                rw,
                rh,
                0,
                0,
                0,
                rh,
                w.bgra.ptr,
                &bmi,
                0,
            );
        }
    }
};

// UTF-8, separated by '\n', owned by the caller; null when cancelled
pub fn pickOpen(gpa: std.mem.Allocator, title: []const u8, multi: bool) ?[]u8 {
    var tbuf: [256]u16 = undefined;
    const wtitle = wide(&tbuf, title);
    const buf = gpa.alloc(u16, 1 << 15) catch return null; // several full paths
    defer gpa.free(buf);
    @memset(buf, 0); // a single path ends in one NUL only: the zeros after it end the list
    // "Images (*.nii;...)\0...\0All files\0*.*\0\0"
    const filter = std.unicode.utf8ToUtf16LeStringLiteral(
        "Images\x00*.nii;*.nii.gz;*.nii.zst;*.hdr;*.img;*.dcm\x00All files\x00*.*\x00",
    );
    // FILEMUSTEXIST | PATHMUSTEXIST | EXPLORER | ALLOWMULTISELECT
    const flags: u32 = 0x00001000 | 0x00000800 | 0x00080000 | @as(
        u32,
        if (multi) 0x00000200 else 0,
    );
    var ofn: OPENFILENAMEW = .{
        .lpstrFilter = filter,
        .nFilterIndex = 1,
        .lpstrFile = buf.ptr,
        .nMaxFile = @intCast(buf.len),
        .lpstrTitle = wtitle.ptr,
        .Flags = flags,
    };
    if (GetOpenFileNameW(&ofn) == 0) return null;
    // one file: its path; several: the folder, then the file names, each NUL-terminated, then an
    // empty one
    var parts = std.mem.splitScalar(
        u16,
        buf[0 .. std.mem.indexOf(u16, buf, &.{ 0, 0 }) orelse return null],
        0,
    );
    const first = parts.next() orelse return null;
    if (first.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa); // empty after toOwnedSlice
    const dir = std.unicode.utf16LeToUtf8Alloc(gpa, first) catch return null;
    defer gpa.free(dir);
    var n: usize = 0;
    while (parts.next()) |name| : (n += 1) {
        const f = std.unicode.utf16LeToUtf8Alloc(gpa, name) catch return null;
        defer gpa.free(f);
        if (n > 0) out.append(gpa, '\n') catch return null;
        // a drive root (C:\) ends in one already
        const sep: []const u8 = if (std.mem.endsWith(u8, dir, "\\")) "" else "\\";
        out.print(gpa, "{s}{s}{s}", .{ dir, sep, f }) catch return null;
    }
    if (n == 0) return gpa.dupe(u8, dir) catch null;
    return out.toOwnedSlice(gpa) catch null;
}

// UTF-8 owned by the caller, null when cancelled. `exts` fill "Save as type"; the chosen type's
// extension is appended when none is typed
pub fn pickSave(
    gpa: std.mem.Allocator,
    name: []const u8,
    title: []const u8,
    exts: []const [:0]const u8,
) ?[]u8 {
    var tbuf: [256]u16 = undefined;
    var ebuf: [16]u16 = undefined;
    var fbuf: [256]u16 = undefined;
    var path: [1024]u16 = undefined;
    _ = wide(&path, name);
    // "PNG (*.png)\0*.png\0SVG (*.svg)\0*.svg\0\0"
    var fbytes: [256]u8 = undefined;
    var fw: std.Io.Writer = .fixed(&fbytes);
    for (exts) |e| {
        var up: [16]u8 = undefined;
        fw.print(
            "{s} (*.{s})\x00*.{s}\x00",
            .{ std.ascii.upperString(&up, e[0..@min(e.len, up.len)]), e, e },
        ) catch break;
    }
    const filter = wide(&fbuf, fw.buffered()); // `wide` ends it with the second NUL
    const ext = std.fs.path.extension(name);
    var ofn: OPENFILENAMEW = .{
        .lpstrFilter = if (exts.len > 0) filter.ptr else null,
        .nFilterIndex = 1,
        .lpstrFile = &path,
        .nMaxFile = path.len,
        .lpstrTitle = wide(&tbuf, title).ptr,
        .lpstrDefExt = if (ext.len > 1) wide(&ebuf, ext[1..]).ptr else null,
        .Flags = 0x00000002 | 0x00000800 | 0x00080000, // OVERWRITEPROMPT | PATHMUSTEXIST | EXPLORER
    };
    if (GetSaveFileNameW(&ofn) == 0) return null;
    const len = std.mem.indexOfScalar(u16, &path, 0) orelse return null;
    if (len == 0) return null;
    return std.unicode.utf16LeToUtf8Alloc(gpa, path[0..len]) catch null;
}
