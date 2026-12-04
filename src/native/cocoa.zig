// Cocoa: RGBA framebuffer in, input events out, the shape of x11.zig plus file dialogs. Barely
// tested on a Mac. No SDK is linked (Zig cannot find one when cross-compiling): the frameworks are
// `dlopen`ed and every call goes through `objc_msgSend` (`msg`). A runtime-made NSView subclass
// shows the framebuffer in a ring of IOSurfaces; title bar clicks and Cmd keys go to `sendEvent:`
// so moving the window and Cmd-Q keep working. Sizes are physical pixels
const std = @import("std");
const builtin = @import("builtin");

const platform = @import("platform.zig");
const icon = platform.icon;
const Special = platform.SpecialKey;
const Rect = platform.Rect;
const Event = platform.Event;

const Id = ?*anyopaque;
const NSPoint = extern struct { x: f64, y: f64 };
const NSRect = extern struct { x: f64, y: f64, w: f64, h: f64 };

extern "c" fn dlopen([*:0]const u8, c_int) ?*anyopaque;
extern "c" fn dlsym(?*anyopaque, [*:0]const u8) ?*anyopaque;

var sel_registerName: *const fn ([*:0]const u8) callconv(.c) Id = undefined;
var objc_getClass: *const fn ([*:0]const u8) callconv(.c) Id = undefined;
var objc_allocateClassPair: *const fn (Id, [*:0]const u8, usize) callconv(.c) Id = undefined;
var objc_registerClassPair: *const fn (Id) callconv(.c) void = undefined;
var class_addMethod: *const fn (
    Id,
    Id,
    *const anyopaque,
    [*:0]const u8,
) callconv(.c) u8 = undefined;
var pool_push: *const fn () callconv(.c) ?*anyopaque = undefined;
var pool_pop: *const fn (?*anyopaque) callconv(.c) void = undefined;
var send_p: *const anyopaque = undefined;
var send_stret_p: ?*const anyopaque = null;

var IOSurfaceCreate: *const fn (Id) callconv(.c) Id = undefined;
var IOSurfaceLock: *const fn (Id, u32, ?*u32) callconv(.c) i32 = undefined;
var IOSurfaceUnlock: *const fn (Id, u32, ?*u32) callconv(.c) i32 = undefined;
var IOSurfaceGetBaseAddress: *const fn (Id) callconv(.c) ?[*]u8 = undefined;
var IOSurfaceGetBytesPerRow: *const fn (Id) callconv(.c) usize = undefined;
var IOSurfaceIsInUse: *const fn (Id) callconv(.c) u8 = undefined;
var CFRelease: *const fn (Id) callconv(.c) void = undefined;
// CFStringRefs, i.e. NSStrings
var surface_keys: [4]Id = undefined;

fn sym(comptime T: type, h: ?*anyopaque, name: [*:0]const u8) !T {
    return @ptrCast(@alignCast(dlsym(h, name) orelse return error.MissingSymbol));
}

// argument types must be exact (u64, f64, Id, NSRect, ...); `args` is a tuple of up to 4
fn msg(comptime R: type, target: Id, selector: [*:0]const u8, args: anytype) R {
    const s = sel_registerName(selector);
    // large struct results: x86_64 only
    const p = if (comptime builtin.cpu.arch == .x86_64 and @sizeOf(R) > 16) send_stret_p.? else send_p;
    switch (args.len) {
        0 => return @as(*const fn (Id, Id) callconv(.c) R, @ptrCast(@alignCast(p)))(target, s),
        1 => return @as(
            *const fn (Id, Id, @TypeOf(args[0])) callconv(.c) R,
            @ptrCast(@alignCast(p)),
        )(target, s, args[0]),
        2 => return @as(
            *const fn (Id, Id, @TypeOf(args[0]), @TypeOf(args[1])) callconv(.c) R,
            @ptrCast(@alignCast(p)),
        )(target, s, args[0], args[1]),
        3 => return @as(
            *const fn (Id, Id, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2])) callconv(.c) R,
            @ptrCast(@alignCast(p)),
        )(target, s, args[0], args[1], args[2]),
        4 => return @as(
            *const fn (Id, Id, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2]), @TypeOf(args[3])) callconv(.c) R,
            @ptrCast(@alignCast(p)),
        )(target, s, args[0], args[1], args[2], args[3]),
        else => @compileError("msg: too many arguments"),
    }
}

fn cls(name: [*:0]const u8) Id {
    return objc_getClass(name);
}

fn nsstr(s: [*:0]const u8) Id {
    return msg(Id, cls("NSString"), "stringWithUTF8String:", .{s});
}

fn sel(name: [*:0]const u8) Id {
    return sel_registerName(name);
}

var loaded = false;
var full_screen = false;
var app_obj: Id = null;

fn ensureInit() !void {
    if (loaded) return;
    const lazy = 1; // RTLD_LAZY
    const objc = dlopen("/usr/lib/libobjc.A.dylib", lazy) orelse return error.NoObjc;
    const appkit = dlopen(
        "/System/Library/Frameworks/AppKit.framework/AppKit",
        lazy,
    ) orelse return error.NoAppKit;
    const ios = dlopen(
        "/System/Library/Frameworks/IOSurface.framework/IOSurface",
        lazy,
    ) orelse return error.NoIOSurface;
    const cf = dlopen( // AppKit loads it anyway
        "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation",
        lazy,
    ) orelse appkit;
    // CATransaction; optional
    _ = dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", lazy);
    sel_registerName = try sym(@TypeOf(sel_registerName), objc, "sel_registerName");
    objc_getClass = try sym(@TypeOf(objc_getClass), objc, "objc_getClass");
    objc_allocateClassPair = try sym(
        @TypeOf(objc_allocateClassPair),
        objc,
        "objc_allocateClassPair",
    );
    objc_registerClassPair = try sym(
        @TypeOf(objc_registerClassPair),
        objc,
        "objc_registerClassPair",
    );
    class_addMethod = try sym(@TypeOf(class_addMethod), objc, "class_addMethod");
    pool_push = try sym(@TypeOf(pool_push), objc, "objc_autoreleasePoolPush");
    pool_pop = try sym(@TypeOf(pool_pop), objc, "objc_autoreleasePoolPop");
    send_p = dlsym(objc, "objc_msgSend") orelse return error.MissingSymbol;
    send_stret_p = dlsym(objc, "objc_msgSend_stret");
    IOSurfaceCreate = try sym(@TypeOf(IOSurfaceCreate), ios, "IOSurfaceCreate");
    IOSurfaceLock = try sym(@TypeOf(IOSurfaceLock), ios, "IOSurfaceLock");
    IOSurfaceUnlock = try sym(@TypeOf(IOSurfaceUnlock), ios, "IOSurfaceUnlock");
    IOSurfaceGetBaseAddress = try sym(
        @TypeOf(IOSurfaceGetBaseAddress),
        ios,
        "IOSurfaceGetBaseAddress",
    );
    IOSurfaceGetBytesPerRow = try sym(
        @TypeOf(IOSurfaceGetBytesPerRow),
        ios,
        "IOSurfaceGetBytesPerRow",
    );
    IOSurfaceIsInUse = try sym(@TypeOf(IOSurfaceIsInUse), ios, "IOSurfaceIsInUse");
    CFRelease = try sym(@TypeOf(CFRelease), cf, "CFRelease");
    const key_names = [_][*:0]const u8{
        "kIOSurfaceWidth", "kIOSurfaceHeight", "kIOSurfaceBytesPerElement", "kIOSurfacePixelFormat",
    };
    for (&surface_keys, key_names) |*k, name| {
        k.* = (try sym(*const Id, ios, name)).*;
    }
    loaded = true;

    const pool = pool_push();
    defer pool_pop(pool);
    app_obj = msg(Id, cls("NSApplication"), "sharedApplication", .{});
    // NSApplicationActivationPolicyRegular: dock icon, menu bar, focus
    _ = msg(u8, app_obj, "setActivationPolicy:", .{@as(i64, 0)});
    makeMenu();
    const data = msg(
        Id,
        cls("NSData"),
        "dataWithBytes:length:",
        .{ @as([*]const u8, icon.png.ptr), @as(usize, icon.png.len) },
    );
    const image = msg(Id, msg(Id, cls("NSImage"), "alloc", .{}), "initWithData:", .{data});
    // the Dock icon (a bare executable has no bundle icon)
    if (image != null) msg(void, app_obj, "setApplicationIconImage:", .{image});
}

// Cmd-Q (and, being the same item, nothing else) closes the window, which ends the program like the
// close button
fn makeMenu() void {
    const menubar = msg(Id, msg(Id, cls("NSMenu"), "alloc", .{}), "init", .{});
    const top = msg(Id, msg(Id, cls("NSMenuItem"), "alloc", .{}), "init", .{});
    msg(void, menubar, "addItem:", .{top});
    const menu = msg(Id, msg(Id, cls("NSMenu"), "alloc", .{}), "init", .{});
    const quit = msg(
        Id,
        msg(Id, cls("NSMenuItem"), "alloc", .{}),
        "initWithTitle:action:keyEquivalent:",
        .{ nsstr("Quit niftiview"), sel("performClose:"), nsstr("q") },
    );
    msg(void, menu, "addItem:", .{quit});
    msg(void, top, "setSubmenu:", .{menu});
    msg(void, app_obj, "setMainMenu:", .{menubar});
}

var queue: [256]Event = undefined;
var q_head: usize = 0;
var q_len: usize = 0;
var drop_buf: [4096]u8 = undefined;

fn push(ev: Event) void {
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

var window: Id = null;
var view: Id = null;
var scale_f: f64 = 1; // backingScaleFactor
var last_w: u32 = 0; // content size in pixels as of the last queued resize
var last_h: u32 = 0;
var dragging = false; // the left button went down in the content area
var scroll_acc: f64 = 0;
var shown: Id = null; // the surface of `surfs` the layer shows
var transaction_ok = false;
var classes_done = false;

fn uiScaleOf(f: f64) f32 { // clamped to 1..8
    return @floatCast(std.math.clamp(f, 1, 8));
}

fn syncSize() void {
    if (window == null or view == null) return;
    const s = msg(f64, window, "backingScaleFactor", .{});
    if (s != scale_f and s > 0) {
        scale_f = s;
        push(.{ .ui_scale = uiScaleOf(s) });
    }
    const b = msg(NSRect, view, "bounds", .{});
    const w: u32 = @intFromFloat(@max(1, @round(b.w * scale_f)));
    const h: u32 = @intFromFloat(@max(1, @round(b.h * scale_f)));
    if (w != last_w or h != last_h) {
        last_w = w;
        last_h = h;
        push(.{ .resize = .{ .w = w, .h = h } });
    }
}

fn onShouldClose(self: Id, _cmd: Id, sender: Id) callconv(.c) u8 {
    _ = .{ self, _cmd, sender };
    push(.close); // the window is destroyed by `Window.close` after the event loop ends
    return 0;
}

fn onResize(self: Id, _cmd: Id, note: Id) callconv(.c) void {
    _ = .{ self, _cmd, note };
    syncSize();
}

fn yes(self: Id, _cmd: Id) callconv(.c) u8 {
    _ = .{ self, _cmd };
    return 1;
}

fn updateLayer(self: Id, _cmd: Id) callconv(.c) void {
    _ = _cmd;
    if (shown) |_| msg(void, msg(Id, self, "layer", .{}), "setContents:", .{shown});
}

// drag-and-drop callbacks run inside `nextEventMatchingMask:` without it returning: an empty event
// wakes it, else their events would wait for the next real one
fn wake() void {
    const F = *const fn (Id, Id, u64, NSPoint, u64, f64, i64, Id, i16, i64, i64) callconv(.c) Id;
    // NSEventTypeApplicationDefined
    const ev = @as(F, @ptrCast(@alignCast(send_p)))(cls("NSEvent"), sel(
        "otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:",
    ), 15, .{ .x = 0, .y = 0 }, 0, 0, 0, null, 0, 0, 0);
    if (ev != null) msg(void, app_obj, "postEvent:atStart:", .{ ev, @as(u8, 0) });
}

fn dragPoint(info: Id) struct { x: i32, y: i32 } { // content pixels, top-left origin
    const loc = msg(NSPoint, info, "draggingLocation", .{});
    const p = msg(NSPoint, view, "convertPoint:fromView:", .{ loc, @as(Id, null) });
    const b = msg(NSRect, view, "bounds", .{});
    return .{
        .x = @intFromFloat(@round(p.x * scale_f)),
        .y = @intFromFloat(@round((b.h - p.y) * scale_f)),
    };
}

fn dragUpdated(self: Id, _cmd: Id, info: Id) callconv(.c) u64 {
    _ = .{ self, _cmd, info };
    return 1; // NSDragOperationCopy
}

fn pathFromFileUrl(s: []const u8, out: []u8) ?[]const u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, s, prefix)) return null;
    var n: usize = 0;
    var i: usize = prefix.len;
    while (i < s.len and n < out.len) : (n += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            out[n] = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch '?';
            i += 3;
        } else {
            out[n] = s[i];
            i += 1;
        }
    }
    return out[0..n];
}

fn performDrag(self: Id, _cmd: Id, info: Id) callconv(.c) u8 {
    _ = .{ self, _cmd };
    const at = dragPoint(info);
    defer wake();
    const pb = msg(Id, info, "draggingPasteboard", .{});
    // NSArray of paths (deprecated, still works)
    const list = msg(Id, pb, "propertyListForType:", .{nsstr("NSFilenamesPboardType")});
    if (list != null) {
        const count = msg(u64, list, "count", .{});
        var n: usize = 0;
        var k: u64 = 0;
        while (k < count) : (k += 1) {
            const item = msg(Id, list, "objectAtIndex:", .{k});
            const c = msg(?[*:0]const u8, item, "UTF8String", .{}) orelse continue;
            const p = std.mem.span(c);
            if (n + p.len + 1 > drop_buf.len) break;
            if (n > 0) {
                drop_buf[n] = '\n';
                n += 1;
            }
            @memcpy(drop_buf[n..][0..p.len], p);
            n += p.len;
        }
        if (n > 0) {
            push(.{ .drop = .{ .x = at.x, .y = at.y, .paths = drop_buf[0..n] } });
            return 1;
        }
    }
    const str = msg(Id, pb, "stringForType:", .{nsstr("public.file-url")});
    if (str != null) if (msg(?[*:0]const u8, str, "UTF8String", .{})) |c| {
        var tmp: [4096]u8 = undefined;
        if (pathFromFileUrl(std.mem.span(c), &tmp)) |p| {
            @memcpy(drop_buf[0..p.len], p);
            push(.{ .drop = .{ .x = at.x, .y = at.y, .paths = drop_buf[0..p.len] } });
            return 1;
        }
    };
    return 0;
}

fn defineClass(super: [*:0]const u8, name: [*:0]const u8) !Id {
    if (objc_getClass(name)) |c| return c; // defined by an earlier `open`
    const c = objc_allocateClassPair(cls(super), name, 0) orelse return error.NoClass;
    return c;
}

fn addMethod(c: Id, name: [*:0]const u8, imp: *const anyopaque, types: [*:0]const u8) void {
    _ = class_addMethod(c, sel(name), imp, types);
}

const NSLeftMouseDown = 1;
const NSLeftMouseUp = 2;
const NSMouseMoved = 5;
const NSLeftMouseDragged = 6;
const NSRightMouseDown = 3;
const NSRightMouseUp = 4;
const NSRightMouseDragged = 7;
const NSKeyDown = 10;
const NSScrollWheel = 22;
const cmd_flag: u64 = 1 << 20;

fn locate(ev: Id) struct { x: i32, y: i32, inside: bool } { // content pixels, top-left origin
    const loc = msg(NSPoint, ev, "locationInWindow", .{});
    const p = msg(NSPoint, view, "convertPoint:fromView:", .{ loc, @as(Id, null) });
    const b = msg(NSRect, view, "bounds", .{});
    return .{
        .x = @intFromFloat(@round(p.x * scale_f)),
        .y = @intFromFloat(@round((b.h - p.y) * scale_f)),
        .inside = p.x >= 0 and p.y >= 0 and p.x < b.w and p.y < b.h,
    };
}

fn keyEvent(ev: Id) void {
    const special: ?Special = switch (msg(u16, ev, "keyCode", .{})) {
        36, 76 => .enter,
        53 => .escape,
        51 => .backspace,
        123 => .left,
        124 => .right,
        125 => .down,
        126 => .up,
        117 => .delete, // forward delete (Fn+Backspace)
        115 => .home,
        119 => .end,
        else => null,
    };
    if (special) |k| {
        const shift_flag: u64 = 1 << 17; // NSEventModifierFlagShift
        push(
            .{
                .special = .{
                    .key = k,
                    .shift = msg(u64, ev, "modifierFlags", .{}) & shift_flag != 0,
                },
            },
        );
        return;
    }
    const chars = msg(Id, ev, "characters", .{});
    if (chars == null) return;
    const c = msg(?[*:0]const u8, chars, "UTF8String", .{}) orelse return;
    const s = std.mem.span(c);
    if (s.len > 0 and s[0] >= 32 and s[0] < 127) push(.{ .char = s[0] });
}

fn isLetter(chars: Id, l: u8) bool { // `chars` is the single letter `l`, either case
    if (chars == null) return false;
    const c = msg(?[*:0]const u8, chars, "UTF8String", .{}) orelse return false;
    const s = std.mem.span(c);
    return s.len == 1 and s[0] | 0x20 == l;
}

fn handleNs(ev: Id) void {
    const t = msg(u64, ev, "type", .{});
    const ours = msg(Id, ev, "window", .{}) == window;
    switch (t) {
        NSLeftMouseDown, NSRightMouseDown => if (ours) {
            const l = locate(ev);
            if (l.inside) {
                dragging = true;
                // the system's double-click interval
                const double = t == NSLeftMouseDown and msg(i64, ev, "clickCount", .{}) == 2;
                push(
                    .{
                        .pointer_down = .{
                            .x = l.x,
                            .y = l.y,
                            .right = t == NSRightMouseDown,
                            .double = double,
                        },
                    },
                );
                return;
            }
        },
        NSLeftMouseUp, NSRightMouseUp => if (dragging) {
            dragging = false;
            push(.pointer_up);
            return;
        },
        NSLeftMouseDragged, NSRightMouseDragged => if (dragging) {
            const l = locate(ev);
            push(.{ .pointer_move = .{ .x = l.x, .y = l.y } });
            return;
        },
        NSMouseMoved => if (ours) {
            const l = locate(ev);
            if (l.inside) push(.{ .pointer_move = .{ .x = l.x, .y = l.y } });
            return;
        },
        NSScrollWheel => if (ours) {
            const dy = msg(f64, ev, "scrollingDeltaY", .{});
            const precise = msg(u8, ev, "hasPreciseScrollingDeltas", .{}) != 0;
            // trackpad: pixels, 10 per slice; wheel: lines
            scroll_acc += if (precise) dy else dy * 10;
            // positive = away from the user = previous slice
            while (scroll_acc >= 10) : (scroll_acc -= 10) push(.{ .wheel = -1 });
            while (scroll_acc <= -10) : (scroll_acc += 10) push(.{ .wheel = 1 });
            return;
        },
        NSKeyDown => if (ours) {
            if (msg(u64, ev, "modifierFlags", .{}) & cmd_flag == 0) {
                keyEvent(ev);
                return;
            }
            // Cmd+B / Cmd+S / Cmd+L, by the letter whatever the keyboard layout
            const chars = msg(Id, ev, "charactersIgnoringModifiers", .{});
            if (isLetter(chars, 'b')) return push(.{ .special = .{ .key = .b, .ctrl = true } });
            if (isLetter(chars, 's')) return push(.{ .special = .{ .key = .s, .ctrl = true } });
            if (isLetter(chars, 'l')) return push(.{ .special = .{ .key = .l, .ctrl = true } });
        },
        else => {},
    }
    msg(void, app_obj, "sendEvent:", .{ev});
}

fn pump(block: bool) bool { // blocks until one arrives when `block`
    return pumpFor(if (block) null else 0);
}

fn pumpFor(secs: ?f64) bool { // null: forever, 0: not at all
    const pool = pool_push();
    defer pool_pop(pool);
    const date = if (secs) |t| (if (t > 0) msg(
        Id,
        cls("NSDate"),
        "dateWithTimeIntervalSinceNow:",
        .{t},
    ) else @as(Id, null)) else msg(
        Id,
        cls("NSDate"),
        "distantFuture",
        .{},
    );
    const ev = msg(
        Id,
        app_obj,
        "nextEventMatchingMask:untilDate:inMode:dequeue:",
        .{ ~@as(u64, 0), date, nsstr("kCFRunLoopDefaultMode"), @as(u8, 1) },
    );
    if (ev) |_| handleNs(ev);
    syncSize();
    return ev != null;
}

pub const Window = struct {
    width: u32,
    height: u32,
    gpa: std.mem.Allocator,

    // `width` x `height` points (2x the pixels on retina); a `resize` event follows when the pixel
    // size differs
    pub fn open(gpa: std.mem.Allocator, width: u32, height: u32, title: [:0]const u8) !Window {
        try ensureInit();
        const pool = pool_push();
        defer pool_pop(pool);

        const vc = try defineClass("NSView", "NVView");
        const dc = try defineClass("NSObject", "NVDelegate");
        if (!classes_done) {
            classes_done = true;
            addMethod(vc, "wantsUpdateLayer", &yes, "c@:");
            addMethod(vc, "updateLayer", &updateLayer, "v@:");
            addMethod(vc, "acceptsFirstResponder", &yes, "c@:");
            addMethod(vc, "draggingEntered:", &dragUpdated, "Q@:@");
            addMethod(vc, "draggingUpdated:", &dragUpdated, "Q@:@");
            addMethod(vc, "performDragOperation:", &performDrag, "c@:@");
            objc_registerClassPair(vc);
            addMethod(dc, "windowShouldClose:", &onShouldClose, "c@:@");
            addMethod(dc, "windowDidResize:", &onResize, "v@:@");
            addMethod(dc, "windowDidChangeBackingProperties:", &onResize, "v@:@");
            objc_registerClassPair(dc);
        }

        const frame: NSRect = .{
            .x = 0,
            .y = 0,
            .w = @floatFromInt(width),
            .h = @floatFromInt(height),
        };
        const style: u64 = 1 | 2 | 4 | 8; // titled, closable, miniaturizable, resizable
        window = msg(
            Id,
            msg(Id, cls("NSWindow"), "alloc", .{}),
            "initWithContentRect:styleMask:backing:defer:",
            .{ frame, style, @as(u64, 2), @as(u8, 0) },
        );
        if (window == null) return error.NoWindow;
        view = msg(Id, msg(Id, vc, "alloc", .{}), "initWithFrame:", .{frame});
        msg(void, view, "setWantsLayer:", .{@as(u8, 1)});
        msg(
            void,
            view,
            "registerForDraggedTypes:",
            .{
                msg(
                    Id,
                    cls("NSArray"),
                    "arrayWithObjects:count:",
                    .{
                        @as(
                            [*]const Id,
                            &[_]Id{ nsstr("NSFilenamesPboardType"), nsstr("public.file-url") },
                        ),
                        @as(u64, 2),
                    },
                ),
            },
        );
        msg(void, window, "setContentView:", .{view});
        msg(void, window, "setDelegate:", .{msg(Id, msg(Id, dc, "alloc", .{}), "init", .{})});
        msg(void, window, "setAcceptsMouseMovedEvents:", .{@as(u8, 1)});
        msg(void, window, "setReleasedWhenClosed:", .{@as(u8, 0)});
        msg(void, window, "setTitle:", .{nsstr(title)});
        msg(void, window, "center", .{});
        msg(void, window, "makeKeyAndOrderFront:", .{@as(Id, null)});
        _ = msg(u8, window, "makeFirstResponder:", .{view});
        msg(void, app_obj, "activateIgnoringOtherApps:", .{@as(u8, 1)});
        msg(void, app_obj, "finishLaunching", .{});
        transaction_ok = cls("CATransaction") != null;

        q_head = 0;
        q_len = 0;
        scale_f = msg(f64, window, "backingScaleFactor", .{});
        const b = msg(NSRect, view, "bounds", .{});
        const w: u32 = @intFromFloat(@max(1, @round(b.w * scale_f)));
        const h: u32 = @intFromFloat(@max(1, @round(b.h * scale_f)));
        last_w = w;
        last_h = h;
        // the caller asked for pixels, we have points * scale
        if (w != width or h != height) push(.{ .resize = .{ .w = w, .h = h } });
        push(.expose);
        return .{ .width = w, .height = h, .gpa = gpa };
    }

    pub fn close(w: *Window) void {
        _ = w;
        const pool = pool_push();
        defer pool_pop(pool);
        shown = null;
        freeSurfaces();
        msg(void, window, "setDelegate:", .{@as(Id, null)});
        msg(void, window, "close", .{});
        window = null;
        view = null;
    }

    pub fn pending(w: *Window) bool {
        _ = w;
        while (pump(false)) {}
        return q_len > 0;
    }

    pub fn wait(w: *Window, ms: u32) bool { // may return early without one
        if (w.pending()) return true;
        _ = pumpFor(@as(f64, @floatFromInt(ms)) / 1000);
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
            _ = pump(true);
        }
    }

    // `toggleFullScreen:` is a toggle: the state is tracked here. Untested on a Mac
    pub fn setFullscreen(w: *Window, on: bool) void {
        _ = w;
        if (on == full_screen) return;
        const pool = pool_push();
        defer pool_pop(pool);
        msg(void, window, "toggleFullScreen:", .{@as(Id, null)});
        full_screen = on;
    }

    pub fn setTitle(w: *Window, title: [:0]const u8) void {
        _ = w;
        const pool = pool_push();
        defer pool_pop(pool);
        msg(void, window, "setTitle:", .{nsstr(title)});
    }

    pub fn uiScale(w: *Window) f32 {
        _ = w;
        return uiScaleOf(scale_f);
    }

    // `rects`: the regions changed since the last call (null = all), the only ones copied into the
    // IOSurface
    pub fn present(w: *Window, rgba: []const u8, rects: ?[]const Rect) !void {
        if (rgba.len < @as(usize, w.width) * w.height * 4) return error.BufferTooSmall;
        const pool = pool_push();
        defer pool_pop(pool);
        try presentSurface(w.width, w.height, rgba, rects);
    }
};

fn show(contents: Id) void {
    if (transaction_ok) {
        msg(void, cls("CATransaction"), "begin", .{});
        msg(void, cls("CATransaction"), "setDisableActions:", .{@as(u8, 1)}); // no cross-fade
    }
    const layer = msg(Id, view, "layer", .{});
    msg(void, layer, "setContentsScale:", .{scale_f});
    msg(void, layer, "setContents:", .{contents});
    if (transaction_ok) msg(void, cls("CATransaction"), "commit", .{});
    shown = contents;
}

// the layer shows an IOSurface directly; the next frame goes into another, so the one being
// composited is never written to. Each remembers the regions changed since it was last written

const ring_n = 3;
const max_pending = 64;

const Surf = struct {
    ref: Id = null,
    // everything must be copied (new surface, a full repaint, or too many regions to remember)
    full: bool = true,
    n: usize = 0,
    pending: [max_pending]Rect = undefined,

    fn note(s: *Surf, rects: ?[]const Rect) void {
        if (s.full) return;
        const rs = rects orelse {
            s.full = true;
            return;
        };
        if (s.n + rs.len > max_pending) {
            s.full = true;
            return;
        }
        @memcpy(s.pending[s.n..][0..rs.len], rs);
        s.n += rs.len;
    }
};

var surfs: [ring_n]Surf = @splat(.{});
var surf_w: u32 = 0;
var surf_h: u32 = 0;
var surf_cur: usize = 0; // index of the surface on screen

fn freeSurfaces() void {
    for (&surfs) |*s| if (s.ref != null) CFRelease(s.ref);
    surfs = @splat(.{});
    surf_w = 0;
    surf_h = 0;
}

fn newSurface(w: u32, h: u32) Id {
    // 'BGRA': the window server's native format (RGBA surfaces are not shown by Core Animation)
    const bgra: u32 = 0x42475241;
    const vals = [4]Id{
        msg(Id, cls("NSNumber"), "numberWithUnsignedInt:", .{w}),
        msg(Id, cls("NSNumber"), "numberWithUnsignedInt:", .{h}),
        msg(Id, cls("NSNumber"), "numberWithUnsignedInt:", .{@as(u32, 4)}),
        msg(Id, cls("NSNumber"), "numberWithUnsignedInt:", .{bgra}),
    };
    const props = msg(
        Id,
        cls("NSDictionary"),
        "dictionaryWithObjects:forKeys:count:",
        .{ @as([*]const Id, &vals), @as([*]const Id, &surface_keys), @as(u64, 4) },
    );
    return IOSurfaceCreate(props);
}

fn presentSurface(w: u32, h: u32, rgba: []const u8, rects: ?[]const Rect) error{NoSurface}!void {
    if (w != surf_w or h != surf_h) {
        freeSurfaces();
        for (&surfs) |*s| {
            s.ref = newSurface(w, h);
            // the next call starts over (`surf_w` is still 0)
            if (s.ref == null) return error.NoSurface;
        }
        surf_w = w;
        surf_h = h;
        surf_cur = ring_n - 1;
    } else if (rects) |rs| if (rs.len == 0 and shown == surfs[surf_cur].ref) return;
    for (&surfs) |*s| s.note(rects);
    // the next surface the window server is done with (all busy: the oldest one)
    var i = (surf_cur + 1) % ring_n;
    for (1..ring_n) |k| {
        const j = (surf_cur + k) % ring_n;
        if (IOSurfaceIsInUse(surfs[j].ref) == 0) {
            i = j;
            break;
        }
    }
    const s = &surfs[i];
    {
        if (IOSurfaceLock(s.ref, 0, null) != 0) return error.NoSurface;
        defer _ = IOSurfaceUnlock(s.ref, 0, null); // before `show`
        const base = IOSurfaceGetBaseAddress(s.ref) orelse return error.NoSurface;
        const bpr = IOSurfaceGetBytesPerRow(s.ref);
        if (s.full) {
            copyBgra(base, bpr, rgba, w, .{ .x = 0, .y = 0, .w = w, .h = h });
        } else for (s.pending[0..s.n]) |r| copyBgra(base, bpr, rgba, w, r);
    }
    s.full = false;
    s.n = 0;
    show(s.ref);
    surf_cur = i;
}

// 16 pixels per step: R and B swapped by one shuffle, alpha set with an OR (2.7x the scalar loop)
const swz_lanes = 64;
const swz_mask: @Vector(swz_lanes, i32) = blk: {
    var m: [swz_lanes]i32 = undefined;
    for (0..swz_lanes / 4) |i| m[i * 4 ..][0..4].* = .{ i * 4 + 2, i * 4 + 1, i * 4, i * 4 + 3 };
    break :blk m;
};
const swz_alpha: @Vector(swz_lanes, u8) = blk: {
    var m: [swz_lanes]u8 = @splat(0);
    for (0..swz_lanes / 4) |i| m[i * 4 + 3] = 255;
    break :blk m;
};

fn copyBgra(dst: [*]u8, bpr: usize, rgba: []const u8, fw: u32, r: Rect) void {
    const n = @as(usize, r.w) * 4;
    for (r.y..r.y + r.h) |y| {
        const src = rgba[(y * fw + r.x) * 4 ..][0..n];
        const out = dst[y * bpr + @as(usize, r.x) * 4 ..][0..n];
        var i: usize = 0;
        while (i + swz_lanes <= n) : (i += swz_lanes) {
            const v: @Vector(swz_lanes, u8) = src[i..][0..swz_lanes].*;
            out[i..][0..swz_lanes].* = @shuffle(u8, v, undefined, swz_mask) | swz_alpha;
        }
        while (i < n) : (i += 4) out[i..][0..4].* = .{ src[i + 2], src[i + 1], src[i], 255 };
    }
}

// caller frees; null when cancelled. `multi`: several files, and folders too (a DICOM folder)
pub fn pickOpen(gpa: std.mem.Allocator, title: []const u8, multi: bool) ?[]u8 {
    ensureInit() catch return null;
    const pool = pool_push();
    defer pool_pop(pool);
    var tbuf: [256]u8 = undefined;
    const panel = msg(Id, cls("NSOpenPanel"), "openPanel", .{});
    msg(void, panel, "setCanChooseFiles:", .{@as(u8, 1)});
    msg(void, panel, "setCanChooseDirectories:", .{@as(u8, @intFromBool(multi))});
    msg(void, panel, "setAllowsMultipleSelection:", .{@as(u8, @intFromBool(multi))});
    msg(void, panel, "setMessage:", .{nsstr(zstr(&tbuf, title))});
    msg(void, app_obj, "activateIgnoringOtherApps:", .{@as(u8, 1)});
    if (msg(i64, panel, "runModal", .{}) != 1) return null; // NSModalResponseOK
    const urls = msg(Id, panel, "URLs", .{});
    if (urls == null) return null;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa); // empty after toOwnedSlice
    for (0..msg(u64, urls, "count", .{})) |i| {
        const path = msg(Id, msg(Id, urls, "objectAtIndex:", .{@as(u64, i)}), "path", .{});
        if (path == null) continue;
        const c = msg(?[*:0]const u8, path, "UTF8String", .{}) orelse continue;
        if (out.items.len > 0) out.append(gpa, '\n') catch return null;
        out.appendSlice(gpa, std.mem.span(c)) catch return null;
    }
    if (out.items.len == 0) return null;
    return out.toOwnedSlice(gpa) catch null;
}

// null when cancelled, caller frees. With several `exts` a format menu (macOS 15+) switches the
// name's extension
pub fn pickSave(
    gpa: std.mem.Allocator,
    name: []const u8,
    title: []const u8,
    exts: []const [:0]const u8,
) ?[]u8 {
    ensureInit() catch return null;
    const pool = pool_push();
    defer pool_pop(pool);
    var tbuf: [256]u8 = undefined;
    var nbuf: [256]u8 = undefined;
    const panel = msg(Id, cls("NSSavePanel"), "savePanel", .{});
    msg(void, panel, "setMessage:", .{nsstr(zstr(&tbuf, title))});
    msg(void, panel, "setNameFieldStringValue:", .{nsstr(zstr(&nbuf, name))});
    msg(void, panel, "setCanCreateDirectories:", .{@as(u8, 1)});
    var types: [4]Id = undefined;
    const n = @min(exts.len, types.len);
    // UTType (macOS 11+)
    _ = dlopen(
        "/System/Library/Frameworks/UniformTypeIdentifiers.framework/UniformTypeIdentifiers",
        1,
    );
    const ut = cls("UTType");
    var ok = ut != null;
    for (exts[0..n], types[0..n]) |e, *t| {
        t.* = if (ut != null) msg(
            Id,
            ut,
            "typeWithFilenameExtension:",
            .{nsstr(e.ptr)},
        ) else nsstr(e.ptr);
        ok = ok and t.* != null;
    }
    if (n > 0) {
        const list = msg(
            Id,
            cls("NSArray"),
            "arrayWithObjects:count:",
            .{ @as([*]const Id, &types), @as(u64, n) },
        );
        if (ok) msg(void, panel, "setAllowedContentTypes:", .{list}) else if (ut == null) msg(
            void,
            panel,
            "setAllowedFileTypes:",
            .{list},
        );
        if (ok and n > 1 and msg(u8, panel, "respondsToSelector:", .{sel("setShowsContentTypes:")}) != 0)
            msg(void, panel, "setShowsContentTypes:", .{@as(u8, 1)});
    }
    return runPanel(gpa, panel);
}

fn runPanel(gpa: std.mem.Allocator, panel: Id) ?[]u8 { // caller frees
    msg(void, app_obj, "activateIgnoringOtherApps:", .{@as(u8, 1)});
    if (msg(i64, panel, "runModal", .{}) != 1) return null; // NSModalResponseOK
    const url = msg(Id, panel, "URL", .{});
    if (url == null) return null;
    const path = msg(Id, url, "path", .{});
    if (path == null) return null;
    const c = msg(?[*:0]const u8, path, "UTF8String", .{}) orelse return null;
    return gpa.dupe(u8, std.mem.span(c)) catch null;
}

fn zstr(buf: []u8, s: []const u8) [*:0]const u8 { // truncated to fit
    const n = @min(s.len, buf.len - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    return buf[0..n :0].ptr;
}
