const std = @import("std");
const nv = @import("niftiview");
const view = nv.view;
const colormap = nv.colormap;
const window = nv.window;
const layout = nv.layout;
const niio = @import("niio");
const app_mod = @import("app.zig");
const menu = @import("menu.zig");
const input = @import("input.zig");
const font = nv.font;
const App = app_mod.App;
const Event = input.Event;
const Request = app_mod.Request;
const Side = nv.annotate.Side;

const tst = std.testing;

// the tests work through the sidebar: open, unlike the viewer's default
fn testApp(
    gpa: std.mem.Allocator,
    vol: niio.Volume,
    owner: ?app_mod.Owner,
    w: u32,
    h: u32,
) !App {
    var a = try App.init(gpa, vol, owner, w, h);
    a.menu = true;
    return a;
}

fn testVolume(buf: []u8, nx: u32, ny: u32, nz: u32) niio.Volume {
    for (0..@as(usize, nx) * ny * nz) |i| std.mem.writeInt(
        i16,
        buf[i * 2 ..][0..2],
        @intCast((i * 7) % 251),
        .little,
    );
    return .{ .dtype = .i16, .ndim = 3, .shape = .{ nx, ny, nz, 1, 1, 1, 1 }, .data = buf };
}

var small_buf: [6 * 5 * 4 * 2]u8 = undefined;
var medium_buf: [16 * 14 * 12 * 2]u8 = undefined;

fn toF64(x: anytype) f64 {
    return @floatFromInt(x);
}

// every call returns the same buffer: tests that need distinct volumes have their own
fn small() niio.Volume {
    return testVolume(&small_buf, 6, 5, 4);
}

// shared like `small`
fn medium() niio.Volume {
    return testVolume(&medium_buf, 16, 14, 12);
}

const Count = struct {
    n: u32 = 0,
    fn owner(c: *Count) app_mod.Owner {
        return .{ .ptr = c, .release = release };
    }
    fn release(p: *anyopaque) void {
        const c: *Count = @ptrCast(@alignCast(p));
        c.n += 1;
    }
};

test "panel pixels equal the plain render, crosshair aside" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 6, 5);
    defer a.deinit();
    a.hud = false;
    a.ann.crosshair = false;
    var values: [30]f32 = undefined;
    var ref: [120]u8 = undefined;
    for ([_]view.Plane{ .axial, .coronal, .sagittal }) |plane| {
        try tst.expect(a.setLayout(@tagName(plane)));
        a.event(
            .{
                .resize = .{
                    .w = a.liveCell().geom.planeInfo(plane).width,
                    .h = a.liveCell().geom.planeInfo(plane).height,
                },
            },
        );
        const fb = try a.draw();
        const info = a.liveCell().geom.planeInfo(plane);
        try a.liveCell().geom.extract(
            plane,
            a.liveCell().pos[view.planeAxes(plane).depth],
            0,
            false,
            values[0 .. info.width * info.height],
        );
        colormap.toRgba(
            values[0 .. info.width * info.height],
            .{ .win = a.liveCell().win },
            colormap.Colormap.gray.lut(),
            &ref,
        );
        try tst.expectEqualSlices(
            u8,
            ref[0 .. info.width * info.height * 4],
            fb[0 .. info.width * info.height * 4],
        );
    }
}

test "crosshair follows the pointer and the slice follows the wheel" {
    var a = try testApp(tst.allocator, small(), null, 12, 10); // panel scaled x2
    defer a.deinit();
    try tst.expect(a.setLayout("axial"));
    a.hud = false;
    clickAt(&a, 5, 0); // col 2, top row = highest y
    try tst.expectEqual(@as(u32, 2), a.liveCell().pos[0]);
    try tst.expectEqual(@as(u32, 4), a.liveCell().pos[1]);
    a.event(.{ .key = .toggle_radiological });
    a.event(.{ .pointer_down = .{ .x = 0, .y = 0 } });
    try tst.expectEqual(@as(u32, 5), a.liveCell().pos[0]); // flipped
    a.event(.{ .wheel = 1 });
    a.event(.{ .wheel = 1 });
    // started at 4>>1 = 2, clamped at count-1
    try tst.expectEqual(@as(u32, 3), a.liveCell().pos[2]);
    a.event(.{ .wheel = 1 });
    try tst.expectEqual(@as(u32, 3), a.liveCell().pos[2]);
}

test "right-drag sets window/level, the bottom bar reads the voxel under the pointer" {
    var a = try testApp(tst.allocator, small(), null, 12, 10); // panel scaled x2
    defer a.deinit();
    try tst.expect(a.setLayout("axial"));
    a.hud = false;
    a.coord_sys = .voxel;
    // voxel (2, 4, 2): value (2 + 6 * (4 + 5 * 2)) * 7 % 251 = 100
    a.event(.{ .pointer_move = .{ .x = 5, .y = 0 } });
    var txt: [96]u8 = undefined;
    try tst.expectEqualStrings("2 4 2   100", a.pointerText(&a.computeGrid(), &txt));

    const pos = a.liveCell().pos;
    const w0 = a.liveCell().win;
    // data range per 500 px at scale 1
    const k = (a.liveCell().data_range.hi - a.liveCell().data_range.lo) / 500;
    a.event(.{ .pointer_down = .{ .x = 5, .y = 0, .right = true } });
    a.event(.{ .pointer_move = .{ .x = 55, .y = 20 } });
    a.event(.pointer_up);
    const w = a.liveCell().win;
    try tst.expectApproxEqAbs(w0.hi - w0.lo + 50 * k, w.hi - w.lo, 1e-3);
    try tst.expectApproxEqAbs((w0.lo + w0.hi) / 2 + 20 * k, (w.lo + w.hi) / 2, 1e-3);
    try tst.expectEqual(pos, a.liveCell().pos); // the crosshair stays
    try tst.expect(!a.win_auto);
}

test "layout c|s|a: equal heights, flush, pointer picks the panel" {
    var buf: [8 * 6 * 4 * 2]u8 = undefined;
    var a = try testApp(tst.allocator, testVolume(&buf, 8, 6, 4), null, 200, 40);
    defer a.deinit();
    a.hud = false;
    try tst.expect(a.setLayout("c|s|a")); // the default is s|c/a (the Python app's sagittal++)
    try tst.expectEqual(@as(u8, 3), a.layout.count);
    var rects: [3]app_mod.Rect = undefined;
    for (0..3) |i| {
        rects[i] = a.panelRect(i);
        try tst.expect(rects[i].x + rects[i].w <= a.width and rects[i].y + rects[i].h <= 40);
    }
    // c|s|a: coronal (8/4), sagittal (6/4), axial (8/6) at the same height, side by side
    try tst.expectEqual(rects[0].h, rects[1].h);
    try tst.expectEqual(rects[1].h, rects[2].h);
    try tst.expectEqual(rects[0].x + rects[0].w, rects[1].x);
    try tst.expectEqual(rects[1].x + rects[1].w, rects[2].x);
    try tst.expectEqual(view.Plane.coronal, a.layout.panels[0].plane);
    const before = a.liveCell().pos;
    clickAt(&a, rects[1].x + 1, rects[1].y + 1);
    try tst.expectEqual(@as(u8, 1), a.active_panel);
    try tst.expectEqual(view.Plane.sagittal, a.activePlane());
    try tst.expectEqual(before[0], a.liveCell().pos[0]);
    try tst.expectEqual(@as(u32, 0), a.liveCell().pos[1]);
    a.event(.{ .pointer_move = .{ .x = @intCast(rects[2].x + 1), .y = @intCast(rects[2].y + 1) } });
    try tst.expectEqual(view.Plane.axial, a.activePlane());
    a.event(.{ .key = .plane_axial });
    try tst.expectEqual(@as(u8, 1), a.layout.count);
    a.event(.{ .key = .show_all }); // back to the default layout
    try tst.expectEqualStrings("s|c/a", a.layout_text.slice());
}

test "stacked layout s|c/a: stack flush in one column, hit tests" {
    var buf: [8 * 6 * 4 * 2]u8 = undefined;
    var a = try testApp(tst.allocator, testVolume(&buf, 8, 6, 4), null, 300, 120);
    defer a.deinit();
    a.hud = false;
    try tst.expect(a.setLayout("s|c/a"));
    const rs = [3]app_mod.Rect{ a.panelRect(0), a.panelRect(1), a.panelRect(2) };
    try tst.expectEqual(rs[1].x, rs[2].x);
    try tst.expectEqual(rs[1].w, rs[2].w);
    try tst.expectEqual(rs[1].y + rs[1].h, rs[2].y); // flush
    try tst.expectEqual(rs[0].x + rs[0].w, rs[1].x);
    try tst.expectEqual(rs[0].h, rs[1].h + rs[2].h); // the stack is as tall as the sagittal panel
    clickAt(&a, rs[2].x + 2, rs[2].y + 2);
    try tst.expectEqual(view.Plane.axial, a.activePlane());
    try tst.expect(a.setLayout("s|c[2]/a"));
    _ = try a.draw();
}

test "fixed slices: the wheel scrolls only the active one, clamped; a bad layout changes nothing" {
    var buf: [8 * 6 * 4 * 2]u8 = undefined;
    var a = try testApp(tst.allocator, testVolume(&buf, 8, 6, 4), null, 300, 120);
    defer a.deinit();
    a.hud = false;
    try tst.expect(a.setLayout("a[1]|a[3]"));
    try tst.expectEqual(@as(u32, 1), a.sliceOf(a.currentView().live, 0));
    try tst.expectEqual(@as(u32, 3), a.sliceOf(a.currentView().live, 1));
    a.event(
        .{
            .pointer_move = .{
                .x = @intCast(a.panelRect(1).x + 1),
                .y = @intCast(a.panelRect(1).y + 1),
            },
        },
    );
    a.event(.{ .wheel = -1 });
    try tst.expectEqual(@as(u32, 2), a.sliceOf(a.currentView().live, 1));
    try tst.expectEqual(@as(u32, 1), a.sliceOf(a.currentView().live, 0));
    try tst.expectEqual(@as(u32, 2), a.liveCell().pos[2]);
    try tst.expect(a.setLayout("a[99]"));
    try tst.expectEqual(@as(u32, 3), a.sliceOf(a.currentView().live, 0));
    try tst.expect(!a.setLayout("a||c"));
    try tst.expectEqualStrings("a[99]", a.layout_text.slice());
}

test "cycle_layout steps through the presets and the single planes (`menu_layouts`), wrapping around" {
    var a = try testApp(tst.allocator, small(), null, 300, 120);
    defer a.deinit();
    try tst.expect(a.setLayout("c|s|a"));
    a.event(.{ .key = .cycle_layout });
    try tst.expectEqualStrings("c|s/a", a.layout_text.slice());
    for (1..app_mod.menu_layouts.len) |_| a.event(.{ .key = .cycle_layout });
    try tst.expectEqualStrings("c|s|a", a.layout_text.slice());
}

test "colormap keys cycle and overlays composite" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 6, 5);
    defer a.deinit();
    a.hud = false;
    try tst.expect(a.setLayout("axial"));
    a.ann.crosshair = false;
    a.event(.{ .key = .cmap_prev });
    try tst.expect(a.cmap != .gray);
    a.event(.{ .key = .cmap_next });
    try tst.expectEqual(colormap.Colormap.gray, a.cmap);
    var fb0: [120]u8 = undefined;
    @memcpy(&fb0, (try a.draw())[0..120]);
    const slot = try a.addOverlay(vol, null);
    try tst.expectEqual(@as(u8, 0), slot);
    a.liveCell().overlays[slot].?.style.transp = null;
    var fb1 = (try a.draw())[0..120];
    try tst.expect(!std.mem.eql(u8, &fb0, fb1)); // coloured overlay changes the panel
    a.event(.{ .key = .overlay_toggle }); // hidden: identical to no overlay
    fb1 = (try a.draw())[0..120];
    try tst.expectEqualSlices(u8, &fb0, fb1);
    a.event(.{ .key = .overlay_toggle });
    for (0..10) |_| a.overlayOp(a.currentView().active_overlay, .alpha_down);
    try tst.expectEqual(@as(f64, 0), a.liveCell().overlays[0].?.style.alpha);
    fb1 = (try a.draw())[0..120];
    try tst.expectEqualSlices(u8, &fb0, fb1); // alpha 0
    a.removeOverlay(0);
    try tst.expectEqual(@as(?u8, null), a.currentView().active_overlay);
}

// in layout order: the controls (arrows as "<", ">", "-", "+") and the texts
const Collect = struct {
    ctl: List = .{},
    texts: List = .{},

    const List = struct {
        const cap = 128;
        const max_len = 128;
        n: usize = 0,
        labels: [cap][max_len]u8 = undefined,
        lens: [cap]u8 = undefined,
        rects: [cap]app_mod.Rect = undefined,
        fn add(l: *List, r: app_mod.Rect, s: []const u8) void {
            // loud instead of a lookup that silently finds nothing
            if (l.n == cap or s.len > max_len) @panic(
                "Collect: more sidebar items or a longer label than it holds; raise cap / max_len",
            );
            @memcpy(l.labels[l.n][0..s.len], s);
            l.lens[l.n] = @intCast(s.len);
            l.rects[l.n] = r;
            l.n += 1;
        }
        fn label(l: *const List, i: usize) []const u8 {
            return l.labels[i][0..l.lens[i]];
        }
    };

    pub fn control(c: *Collect, k: app_mod.Control) void {
        switch (k.kind) {
            .text => c.texts.add(k.rect, k.label),
            .selection => {},
            else => c.ctl.add(k.rect, k.name()),
        }
    }
    fn find(c: *const Collect, label: []const u8, nth: usize) ?app_mod.Rect {
        var k: usize = 0;
        for (0..c.ctl.n) |i| if (std.mem.eql(u8, c.ctl.label(i), label)) {
            if (k == nth) return c.ctl.rects[i];
            k += 1;
        };
        return null;
    }
    // `below`: rows under it (the unlabelled upper-bound rows of a range)
    fn rowY(c: *const Collect, row: []const u8, below: u8) ?u32 {
        const first = for (0..c.texts.n) |i| {
            if (std.mem.eql(u8, c.texts.label(i), row)) break i;
        } else return null;
        var y = c.texts.rects[first].y;
        var left = below;
        for (first + 1..c.texts.n) |i| {
            if (left == 0) break;
            if (c.texts.rects[i].y == y) continue; // the value shown between a row's arrows
            y = c.texts.rects[i].y;
            left -= 1;
        }
        return if (left == 0) y else null;
    }
    fn onRow(c: *const Collect, on: On) ?app_mod.Rect {
        const y = c.rowY(on.row, on.below) orelse return null;
        var k: usize = 0;
        for (0..c.ctl.n) |i| if (c.ctl.rects[i].y == y and std.mem.eql(
            u8,
            c.ctl.label(i),
            on.label,
        )) {
            if (k == on.nth) return c.ctl.rects[i];
            k += 1;
        };
        return null;
    }
};

// e.g. `.{ .row = "Colormap", .label = ">" }`; `below` counts rows under the labelled one
const On = struct { row: []const u8, below: u8 = 0, label: []const u8, nth: usize = 0 };

fn collect(a: *const App) Collect {
    var c: Collect = .{};
    a.walkMenu(&c);
    return c;
}

fn clickAt(a: *App, x: u32, y: u32) void {
    a.event(.{ .pointer_down = .{ .x = @intCast(x), .y = @intCast(y) } });
    a.event(.pointer_up);
}

fn clickRect(a: *App, r: app_mod.Rect) void {
    clickAt(a, r.x + r.w / 2, r.y + r.h / 2);
}

fn clickLabel(a: *App, label: []const u8, nth: usize) !void {
    clickRect(a, collect(a).find(label, nth) orelse return error.NoSuchButton);
}

fn clickOn(a: *App, on: On) !void {
    clickRect(a, collect(a).onRow(on) orelse return error.NoSuchControl);
}

// a text field, whatever it shows
fn clickRow(a: *App, row: []const u8) !void {
    const y = collect(a).rowY(row, 0) orelse return error.NoSuchRow;
    clickAt(a, a.sidebarW() - a.dp(20), y + a.dp(app_mod.row_h) / 2);
}

fn showsText(a: *App, s: []const u8) bool {
    const c = collect(a);
    for (0..c.texts.n) |i| if (std.mem.eql(u8, c.texts.label(i), s)) return true;
    return false;
}

test "slow drag: bilinear until the release, which redraws at Lanczos-3" {
    var a = try testApp(tst.allocator, medium(), null, 400, 300);
    defer a.deinit();
    a.hud = false;
    const r = a.computeGrid().cellPanels(0)[0];
    const at: struct { x: i32, y: i32 } = .{
        .x = @intCast(r.x + r.w / 2),
        .y = @intCast(r.y + r.h / 2),
    };
    a.frameTook(1000); // no drag: ignored
    try tst.expectEqual(@as(?nv.resample.Filter, .lanczos3), a.filter());
    a.event(.{ .pointer_down = .{ .x = at.x, .y = at.y, .right = true } });
    const full = try tst.allocator.dupe(u8, try a.draw());
    defer tst.allocator.free(full);
    a.frameTook(input.slow_frame_ms - 1); // fast enough
    try tst.expectEqual(@as(?nv.resample.Filter, .lanczos3), a.filter());
    a.frameTook(input.slow_frame_ms + 1);
    try tst.expectEqual(@as(?nv.resample.Filter, .bilinear), a.filter());
    a.frameTook(1); // sticky for the rest of the drag
    try tst.expectEqual(@as(?nv.resample.Filter, .bilinear), a.filter());
    try tst.expect(!std.mem.eql(u8, try a.draw(), full));
    try expectCachedEqualsFull(&a);
    a.event(.pointer_up);
    try tst.expect(!a.fast_filter);
    try tst.expectEqualSlices(u8, try a.draw(), full);
    a.smooth = false; // nearest stays nearest
    a.fast_filter = true;
    a.press.drag = .plane;
    try tst.expectEqual(@as(?nv.resample.Filter, null), a.filter());
}

// bumping `cache.global_sig` makes the next draw ignore the panel cache
fn expectCachedEqualsFull(a: *App) !void {
    const cached = try tst.allocator.dupe(u8, try a.draw());
    defer tst.allocator.free(cached);
    a.cache.global_sig +%= 1;
    try tst.expectEqualSlices(u8, try a.draw(), cached);
}

test "dumpMenu: one line per control, as walkMenu lays them out" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 800, 1200);
    defer a.deinit();
    var w: std.Io.Writer.Allocating = .init(tst.allocator);
    defer w.deinit();
    try a.dumpMenu(&w.writer);
    const c = collect(&a);
    const main = c.find("Main", 0).?;
    var b: [64]u8 = undefined;
    try tst.expect(
        std.mem.indexOf(
            u8,
            w.written(),
            try std.fmt.bufPrint(
                &b,
                "header\t{d}\t{d}\t{d}\t{d}\tMain\n",
                .{ main.x, main.y, main.w, main.h },
            ),
        ) != null,
    );
    try tst.expect(std.mem.indexOf(u8, w.written(), "\tLayout\n") != null); // a row's label (text)
    try tst.expect(std.mem.indexOf(u8, w.written(), "\tz\n") != null); // the axial slider
}

test "menu: colormap and layout rows, the layout text field" {
    var a = try testApp(tst.allocator, small(), null, 800, 1200);
    defer a.deinit();
    try tst.expect(a.sidebarW() > 0);
    try tst.expectEqual(app_mod.Tab.main, a.tab);
    try clickOn(&a, .{ .row = "Colormap", .label = ">" });
    try tst.expect(a.cmap != .gray);
    try clickOn(&a, .{ .row = "Colormap", .label = "<" });
    try tst.expectEqual(colormap.Colormap.gray, a.cmap);
    try clickLabel(&a, "Annotate", 0);
    try clickLabel(&a, "Coordinates", 0);
    try tst.expect(a.ann.coordinates);
    try clickLabel(&a, "Main", 0);
    try tst.expectEqualStrings("s|c/a", a.layout_text.slice());
    try tst.expectEqual(@as(u8, '/'), a.layout.separators[1]);
    try clickOn(&a, .{ .row = "Layout", .label = ">" });
    try tst.expectEqualStrings("c|s|a", a.layout_text.slice());
    try clickOn(&a, .{ .row = "Layout", .label = "<" });
    try tst.expectEqualStrings("s|c/a", a.layout_text.slice());
    try clickOn(&a, .{ .row = "Layout", .label = "<" }); // wraps to the last entry: one plane
    try tst.expectEqual(@as(u8, 1), a.layout.count);
    try tst.expectEqual(view.Plane.axial, a.layout.panels[0].plane);
    try clickOn(&a, .{ .row = "Layout", .label = ">" });
    try tst.expectEqualStrings("s|c/a", a.layout_text.slice());
    try clickLabel(&a, "s|c/a", 0);
    try tst.expect(a.edit != null);
    retype(&a, "a[5]|c/s");
    try tst.expectEqualStrings("a[5]|c/s", a.layout_text.slice());
    try tst.expectEqual(@as(?i32, 5), a.layout.panels[0].slice);
    try clickLabel(&a, "a[5]|c/s", 0);
    retype(&a, "a||");
    try tst.expectEqualStrings("a[5]|c/s", a.layout_text.slice());
    try clickOn(&a, .{ .row = "Layout", .label = ">" });
    try tst.expectEqualStrings("s|c/a", a.layout_text.slice());
}

test "menu: the open block's requests and DICOM series arrows" {
    var a = try testApp(tst.allocator, small(), null, 800, 1200);
    defer a.deinit();
    try clickLabel(&a, "Open or drop files...", 0);
    try tst.expectEqual(Request.open_file, a.takeRequest().?);
    try tst.expectEqual(@as(?Request, null), a.takeRequest());
    const names = [_][]const u8{ "#1 t1", "#2 dwi", "#3 fmri" };
    a.currentView().series = try tst.allocator.alloc([]u8, names.len);
    for (names, a.currentView().series) |n, *d| d.* = try tst.allocator.dupe(u8, n);
    try clickOn(&a, .{ .row = "DICOM series", .label = ">" });
    try tst.expectEqual(Request{ .series = 1 }, a.takeRequest().?);
    try clickOn(&a, .{ .row = "DICOM series", .label = "<" });
    try tst.expectEqual(Request{ .series = 2 }, a.takeRequest().?); // wraps around
    try a.setSeries(null, 0);
    try clickLabel(&a, "niftiview " ++ app_mod.version, 0);
    try tst.expectEqual(Request.open_url, a.takeRequest().?);
}

test "menu: the platform's tools are buttons, their status a line" {
    var a = try testApp(tst.allocator, small(), null, 800, 1200);
    defer a.deinit();
    const tools = [_][]const u8{ "Brain extraction", "Bias correction" };
    a.setTools(&tools);
    try clickLabel(&a, "Bias correction", 0);
    try tst.expectEqual(Request{ .tool = 1 }, a.takeRequest().?);
    const before = a.sidebar().input.h;
    a.tool_status.set("TIV 1432 ml");
    try tst.expect(a.sidebar().input.h > before);
    try clickLabel(&a, "Brain extraction", 0);
    try tst.expectEqual(Request{ .tool = 0 }, a.takeRequest().?);
    try tst.expectEqual(@as(?Request, null), a.takeRequest());
}

test "menu: registering tools opens the sidebar by default" {
    var a = try App.init(tst.allocator, small(), null, 800, 1200);
    defer a.deinit();
    try tst.expect(!a.menu);
    const tools = [_][]const u8{"Brain extraction"};
    a.setTools(&tools);
    try tst.expect(a.menu);
}

test "buttons: coordinate system, fullscreen, sidebar, crosshair" {
    var a = try testApp(tst.allocator, small(), null, 800, 1200);
    defer a.deinit();
    const sys0 = a.coord_sys;
    clickRect(&a, a.coordRect());
    try tst.expect(a.coord_sys != sys0);
    for (1..app_mod.coord_systems.len) |_| clickRect(&a, a.coordRect());
    try tst.expectEqual(sys0, a.coord_sys);
    clickRect(&a, a.floatRect(.fullscreen));
    try tst.expectEqual(Request{ .fullscreen = true }, a.takeRequest().?);
    _ = a.keyDown("Escape", .{}); // leaves fullscreen
    try tst.expectEqual(Request{ .fullscreen = false }, a.takeRequest().?);
    try tst.expect(!a.fullscreen);
    clickRect(&a, a.floatRect(.sidebar));
    try tst.expectEqual(@as(u32, 0), a.sidebarW());
    clickRect(&a, a.floatRect(.sidebar));
    try tst.expect(a.sidebarW() > 0);
    const cross = a.ann.crosshair;
    clickRect(&a, a.floatRect(.crosshair));
    try tst.expect(a.ann.crosshair != cross);
    clickRect(&a, a.floatRect(.crosshair));
    try tst.expectEqual(cross, a.ann.crosshair);
}

test "menu: overlay rows; every tab draws at UI scale 2" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 800, 1200);
    defer a.deinit();
    try clickLabel(&a, "Image", 0);
    try clickLabel(&a, "Equalize histogram", 0);
    try tst.expect(a.equalize);
    try clickLabel(&a, "Equalize histogram", 0);
    try tst.expect(!a.equalize);

    try clickLabel(&a, "Overlay", 0);
    try clickLabel(&a, "Add overlay...", 0);
    try tst.expectEqual(Request.add_overlay, a.takeRequest().?);
    const s0 = try a.addOverlay(vol, null);
    a.setOverlayName(s0, "lesion.nii");
    const s1 = try a.addOverlay(vol, null);
    try tst.expectEqual(@as(?u8, s1), a.currentView().active_overlay);
    try clickLabel(&a, "lesion.nii", 0); // select
    try tst.expectEqual(@as(?u8, s0), a.currentView().active_overlay);
    try clickOn(&a, .{ .row = "Opacity [%]", .label = "+" });
    try tst.expectEqual(@as(f64, 0.6), a.liveCell().overlays[s0].?.style.alpha);
    try clickOn(&a, .{ .row = "Transparent if", .label = "=" }); // the rule of the selected overlay
    try tst.expect(a.liveCell().overlays[s0].?.style.transp.?.op == .lt);
    try tst.expect(a.liveCell().overlays[s1].?.style.transp.?.op == .eq);
    try clickLabel(&a, "show", 0);
    try tst.expect(!a.liveCell().overlays[s0].?.visible); // label flips to "hide"
    try clickLabel(&a, "x", 0);
    try tst.expect(a.liveCell().overlays[s0] == null);
    try tst.expect(a.liveCell().overlays[s1] != null);

    a.event(.{ .ui_scale = 2 });
    for (std.enums.values(app_mod.Tab)) |t| {
        a.tab = t;
        _ = try a.draw();
    }
}

test "menu: window reset, value arrows keep equalisation in step, label overlays" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 800, 1200);
    defer a.deinit();
    try clickLabel(&a, "Image", 0);
    a.setLayerQ(.base, .{ 0, 100 });
    try tst.expectEqual(a.liveCell().data_range.lo, a.liveCell().win.lo);
    try tst.expectEqual(a.liveCell().data_range.hi, a.liveCell().win.hi);
    try clickLabel(&a, "Reset range", 0);
    try tst.expectEqual(window.resolve(vol, .auto).hi, a.liveCell().win.hi);
    try tst.expect(!a.equalize);
    a.setEqualize(true);
    a.setLayerQ(.base, .{ 0, 99 });
    try tst.expect(a.equalize);
    try tst.expectEqual(a.liveCell().win.hi, a.liveCell().eq.knots[window.Equalizer.n_knots - 1]);
    try clickOn(&a, .{ .row = "Value range", .below = 1, .label = "-" });
    try tst.expect(a.equalize);
    try tst.expectEqual(a.liveCell().win.hi, a.liveCell().eq.knots[window.Equalizer.n_knots - 1]);
    const s = try a.addOverlay(vol, null);
    try clickLabel(&a, "Overlay", 0);
    try clickLabel(&a, "Is atlas", 0);
    try tst.expectEqual(
        @as(f32, a.liveCell().overlays[s].?.style.cmap.atlasWindow().hi),
        a.liveCell().overlays[s].?.win.hi,
    );
    try tst.expectEqual(@as(f32, 0), a.liveCell().overlays[s].?.win.lo);
    try clickLabel(&a, "Is atlas", 0);
    try tst.expect(!a.liveCell().overlays[s].?.style.atlas);
}

fn typeText(a: *App, s: []const u8) void {
    for (s) |c| a.event(.{ .text = c });
}

fn retype(a: *App, s: []const u8) void {
    for (0..app_mod.Edit.cap) |_| a.event(.{ .edit_key = .backspace });
    typeText(a, s);
    a.event(.{ .edit_key = .enter });
}

test "number fields: window, overlay window, hide threshold" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 800, 1200);
    defer a.deinit();
    try tst.expect(a.edit == null);
    try clickLabel(&a, "Image", 0);
    try clickLabel(&a, "0", 0);
    try tst.expect(a.edit != null);
    a.event(.{ .key = .toggle_crosshair }); // ignored while editing
    try tst.expect(a.ann.crosshair);
    retype(&a, "12.5x"); // 'x' is not a number character
    try tst.expect(a.edit == null);
    try tst.expectEqual(@as(f32, 12.5), a.liveCell().win.lo);
    var nb: [8]u8 = undefined;
    const shown = try std.fmt.bufPrint(&nb, "{d:.0}", .{@as(f32, 12.5)});
    try clickLabel(&a, shown, 0);
    for (0..24) |_| a.event(.{ .edit_key = .backspace });
    typeText(&a, "99");
    a.event(.{ .edit_key = .cancel });
    try tst.expectEqual(@as(f32, 12.5), a.liveCell().win.lo);
    try clickLabel(&a, shown, 0);
    retype(&a, "1e");
    try tst.expectEqual(@as(f32, 12.5), a.liveCell().win.lo);
    const hi = a.liveCell().win.hi;
    try clickLabel(&a, shown, 0);
    retype(&a, "1000");
    try tst.expectEqual(window.Range{ .lo = hi, .hi = 1000 }, a.liveCell().win);
    const s = try a.addOverlay(vol, null);
    try clickLabel(&a, "Overlay", 0);
    try clickLabel(&a, "0", 0);
    retype(&a, "5");
    try tst.expectEqual(@as(f32, 5), a.liveCell().overlays[s].?.win.lo);
    try tst.expectEqual(
        @as(?window.Range, .{ .lo = 5, .hi = a.liveCell().overlays[s].?.win.hi }),
        a.liveCell().overlays[s].?.style.vrange,
    );
    try clickLabel(&a, "0", 0);
    retype(&a, "3");
    try tst.expectEqual(@as(f32, 3), a.liveCell().overlays[s].?.style.transp.?.v);
    try clickOn(&a, .{ .row = "Transparent if", .label = "=" }); // rule cycles, value stays
    try tst.expect(
        a.liveCell().overlays[s].?.style.transp.?.op == .lt and a.liveCell().overlays[s].?.style.transp.?.v == 3,
    );
    try clickOn(&a, .{ .row = "Colormap", .label = "<" });
    try tst.expect(a.liveCell().overlays[s].?.style.cmap != .glasbey);
    try clickLabel(&a, "Reset range", 0);
    try tst.expectEqual(@as(?window.Range, null), a.liveCell().overlays[s].?.style.vrange);
    try clickLabel(&a, "3", 0);
    try tst.expect(a.edit != null);
    try clickLabel(&a, "Overlay", 0);
    try tst.expect(a.edit == null);
}

test "range arrows and keys: round value steps, percentiles clamp, lo <= hi" {
    var a = try testApp(tst.allocator, small(), null, 800, 1200);
    defer a.deinit();
    try clickLabel(&a, "Image", 0);
    a.liveCell().data_range = .{ .lo = 0, .hi = 100 }; // step 1
    a.liveCell().win = .{ .lo = 10, .hi = 90 };
    try clickOn(&a, .{ .row = "Value range", .label = "+" }); // the lower bound
    try tst.expectEqual(@as(f32, 11), a.liveCell().win.lo);
    try tst.expectEqual(@as(?[2]f32, null), a.q); // a typed window
    a.liveCell().win = .{ .lo = 10, .hi = 10.5 };
    try clickOn(&a, .{ .row = "Value range", .label = "+" });
    try tst.expectEqual(@as(f32, 10.5), a.liveCell().win.lo); // stops at hi
    try clickOn(&a, .{ .row = "Percentile range", .below = 1, .label = "-" });
    try tst.expectEqual(@as(?[2]f32, .{ 0, 98 }), a.q);
    // Shift+A/D/S/W: lower bound -5/+5, upper -1/+1, clamped to 0..100 and to each other
    _ = a.keyDown("D", .{});
    try tst.expectEqual(@as(?[2]f32, .{ 5, 98 }), a.q);
    _ = a.keyDown("W", .{});
    _ = a.keyDown("W", .{});
    _ = a.keyDown("W", .{});
    try tst.expectEqual(@as(?[2]f32, .{ 5, 100 }), a.q);
    for (0..30) |_| _ = a.keyDown("D", .{});
    try tst.expectEqual(@as(?[2]f32, .{ 100, 100 }), a.q);
    _ = a.keyDown("S", .{});
    try tst.expectEqual(@as(?[2]f32, .{ 100, 100 }), a.q);
    for (0..30) |_| _ = a.keyDown("A", .{});
    try tst.expectEqual(@as(?[2]f32, .{ 0, 100 }), a.q);
    try clickOn(&a, .{ .row = "Percentile range", .label = "-" });
    try tst.expectEqual(@as(?[2]f32, .{ 0, 100 }), a.q);
}

test "cached drawing equals a full repaint after any event" {
    const vol = medium();
    var a = try testApp(tst.allocator, vol, null, 240, 160);
    defer a.deinit();
    const events = [_]Event{
        .{ .pointer_down = .{ .x = 30, .y = 60 } },   .pointer_up,
        .{
            .wheel = 1,
        },
        .{ .key = .cmap_next },                       .{ .key = .toggle_crosshair },
        .{
            .key = .toggle_radiological,
        },
        .{ .key = .toggle_equalize },                 .{ .key = .cycle_layout },
        .{
            .resize = .{ .w = 300, .h = 200 },
        },
        .{ .pointer_move = .{ .x = 100, .y = 100 } }, .{ .key = .toggle_hud },
    };
    _ = try a.draw();
    for (events) |e| {
        a.event(e);
        try expectCachedEqualsFull(&a);
    }
}

test "cached drawing equals a full repaint after every command and every key binding" {
    // anything that changes a panel's pixels must be part of its signature (`App.panelSig`)
    var a = try testApp(tst.allocator, medium(), null, 900, 600);
    defer a.deinit();
    a.ann.cbar = .right;
    a.ann_title.set("T_1");
    _ = try a.addOverlay(medium(), null);
    _ = try a.draw();
    inline for (comptime std.enums.values(app_mod.Key)) |k| {
        if (k == .clear_overlays) continue; // last, below: the others act on the overlay too
        a.command(k);
        a.edit = null; // `go_to_path` opens a field
        try expectCachedEqualsFull(&a);
        a.command(k); // the toggles back, the others once more
        a.edit = null;
        try expectCachedEqualsFull(&a);
    }
    for (input.key_bindings) |b| {
        _ = a.keyDown(b.name, .{ .shift = b.shift, .ctrl = b.ctrl });
        a.edit = null;
        try expectCachedEqualsFull(&a);
    }
    a.command(.clear_overlays);
    try expectCachedEqualsFull(&a);
    while (a.takeRequest()) |_| {}
}

test "an unchanged window repaints only the strips; a wheel step does not repaint the whole window" {
    var a = try testApp(tst.allocator, medium(), null, 240, 160);
    defer a.deinit();
    _ = try a.draw();
    try tst.expect(hasWholeWindow(&a)); // the first frame: everything
    const full = a.dirtyRects().len;
    _ = try a.draw();
    const idle = a.dirtyRects().len;
    try tst.expect(idle < full and !hasWholeWindow(&a));
    a.event(.{ .wheel = 1 });
    _ = try a.draw();
    try tst.expect(a.dirtyRects().len > idle and !hasWholeWindow(&a));
}

// one rectangle of the last draw covers the whole window
fn hasWholeWindow(a: *const App) bool {
    for (a.dirtyRects()) |r| if (r.x == 0 and r.y == 0 and r.w == a.width and r.h == a.height) return true;
    return false;
}

test "menu scrolls with the wheel when it does not fit; the wheel over a slice slider moves it" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 800, 340);
    defer a.deinit();
    try clickLabel(&a, "Image", 0);
    try tst.expect(a.menuScrollMax() > 0);
    var c = collect(&a);
    try tst.expect(c.find("Reset range", 0) == null); // below the tab's visible part
    a.event(.{ .pointer_move = .{ .x = 500, .y = 60 } });
    a.event(.{ .wheel = 1 });
    try tst.expectEqual(@as(u32, 0), a.menu_scroll);
    a.event(.{ .pointer_move = .{ .x = 5, .y = @intCast(a.sidebar().sliders.y - 10) } });
    for (0..40) |_| a.event(.{ .wheel = 1 });
    try tst.expectEqual(a.menuScrollMax(), a.menu_scroll);
    c = collect(&a);
    try tst.expect(c.find("Reset range", 0) != null);
    a.win_auto = false;
    try clickLabel(&a, "Reset range", 0);
    try tst.expect(a.win_auto);
    for (0..40) |_| a.event(.{ .wheel = -1 });
    try tst.expectEqual(@as(u32, 0), a.menu_scroll);
    const r = a.sidebar().slider(.z);
    const z = a.liveCell().pos[2];
    a.event(.{ .pointer_move = .{ .x = @intCast(r.x + r.w / 2), .y = @intCast(r.y + r.h / 2) } });
    a.event(.{ .wheel = 1 });
    try tst.expectEqual(z + 1, a.liveCell().pos[2]);
    a.event(.{ .wheel = -1 });
    a.event(.{ .wheel = -1 });
    try tst.expectEqual(z - 1, a.liveCell().pos[2]);
    try tst.expectEqual(@as(u32, 0), a.menu_scroll);
}

test "sidebar is on the left: tabs switch, vertical sliders move the cut, hover frames a panel" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 800, 1200);
    defer a.deinit();
    try tst.expect(a.sidebarW() > 0);
    for (0..a.layout.count) |i| try tst.expect(a.panelRect(i).x >= a.sidebarW());
    var c = collect(&a);
    try tst.expect(c.find("Radiological", 0) != null);
    try tst.expect(c.find("Equalize histogram", 0) == null);
    try clickLabel(&a, "Image", 0);
    c = collect(&a);
    try tst.expect(c.find("Radiological", 0) == null);
    try tst.expect(c.find("Equalize histogram", 0) != null);
    try clickLabel(&a, "Main", 0);
    // bottom of the track = voxel 0, top = last voxel
    const r = a.sidebar().slider(.x);
    const tr = menu.sliderTrack(r, a.ui);
    a.event(.{ .pointer_down = .{ .x = @intCast(r.x + r.w / 2), .y = @intCast(tr.y + tr.h - 1) } });
    try tst.expectEqual(@as(u32, 0), a.liveCell().pos[0]);
    a.event(.{ .pointer_move = .{ .x = 900, .y = 0 } });
    try tst.expectEqual(@as(u32, 5), a.liveCell().pos[0]);
    a.event(.pointer_up);
    try tst.expectEqual(@as(u32, 5), a.liveCell().pos[0]);
    const tr_t = a.sidebar().slider(.t);
    clickAt(&a, tr_t.x + 2, tr_t.y + 30);
    try tst.expectEqual(@as(u32, 0), a.liveCell().frame);
    try tst.expect(!a.pointer.hover);
    const pr = a.panelRect(0);
    a.event(.{ .pointer_move = .{ .x = @intCast(pr.x + 1), .y = @intCast(pr.y + 1) } });
    try tst.expect(a.pointer.hover);
    a.event(.{ .pointer_move = .{ .x = 3, .y = 300 } });
    try tst.expect(!a.pointer.hover);
}

test "percentile and value range stay linked, for the base and for an overlay" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 800, 1200);
    defer a.deinit();
    try clickLabel(&a, "Image", 0);
    try tst.expectEqual(@as(?[2]f32, .{ 0, 99 }), a.q);
    a.setLayerQ(.base, .{ 10, 90 });
    const w = window.resolve(vol, .{ .quantiles = .{ .lo = 0.1, .hi = 0.9 } });
    try tst.expectEqual(w.lo, a.liveCell().win.lo);
    try tst.expectEqual(w.hi, a.liveCell().win.hi);
    var b: [32]u8 = undefined;
    try clickLabel(&a, try std.fmt.bufPrint(&b, "{d:.0}", .{a.liveCell().win.lo}), 0);
    retype(&a, "7");
    try tst.expectEqual(@as(f32, 7), a.liveCell().win.lo);
    try tst.expectEqual(@as(?[2]f32, null), a.q);
    try clickOn(&a, .{ .row = "Percentile range", .label = "-", .nth = 1 });
    retype(&a, "20");
    try tst.expectEqual(@as(?[2]f32, .{ 20, 99 }), a.q);
    try clickLabel(&a, "Reset range", 0);
    try tst.expectEqual(@as(?[2]f32, .{ 0, 99 }), a.q);
    // an overlay keeps its percentile range in the model (no rows in its tab)
    const s = try a.addOverlay(vol, null);
    try tst.expectEqual(@as(?[2]f32, null), a.liveCell().overlays[s].?.q);
    try clickLabel(&a, "Overlay", 0);
    a.setLayerQ(.{ .overlay = s }, .{ 0, 99 });
    try tst.expectEqual(@as(?[2]f32, .{ 0, 99 }), a.liveCell().overlays[s].?.q);
    const ow = window.resolve(vol, .{ .quantiles = .{ .lo = 0, .hi = 0.99 } });
    try tst.expectEqual(ow.hi, a.liveCell().overlays[s].?.win.hi);
    try clickLabel(&a, "Reset range", 0);
    try tst.expectEqual(@as(?[2]f32, null), a.liveCell().overlays[s].?.q);
}

test "config text round-trips the preferences only; partial files change what they name, garbage nothing" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 800, 1200);
    defer a.deinit();
    _ = try a.addOverlay(vol, null);
    a.cmap = .turbo;
    a.ann.crosshair = false;
    try tst.expect(a.setLayout("a|c"));
    a.setLayerQ(.base, .{ 5, 80 });
    const text = try a.configText(tst.allocator);
    defer tst.allocator.free(text);

    var b = try testApp(tst.allocator, vol, null, 800, 1200);
    defer b.deinit();
    try b.applyConfig(text);
    try tst.expectEqual(colormap.Colormap.turbo, b.cmap);
    try tst.expect(!b.ann.crosshair);
    try tst.expectEqualStrings(app_mod.default_layout, b.layout_text.slice());
    try tst.expect(!std.meta.eql(b.q, .{ 5, 80 }));
    // partial and foreign files: only what they name changes; garbage is an error and changes
    // nothing
    try b.applyConfig("{\"radiological\": true, \"unknown\": [1, 2]}");
    try tst.expect(b.radiological and b.cmap == .turbo);
    try tst.expectError(error.BadConfig, b.applyConfig("not json"));
    try tst.expect(b.radiological);
}

test "Reset settings in the open block puts the preferences back to the defaults, not the view" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 800, 1200);
    defer a.deinit();
    const defaults = try a.configText(tst.allocator);
    defer tst.allocator.free(defaults);
    try a.applyConfig("{\"cmap\": \"turbo\", \"radiological\": true, \"crosshair\": false, " ++
        "\"coord_sys\": \"world\", \"fontsize\": 40," ++
        " \"header\": true, \"cbar\": \"left\", \"cbar_pad\": true, \"linecolor\": \"#ff0000\", \"export_dpi\": 384}");
    try tst.expect(a.setLayout("a|c"));
    a.ann_title.set("t");
    try clickLabel(&a, "Reset settings", 0);
    const text = try a.configText(tst.allocator);
    defer tst.allocator.free(text);
    try tst.expectEqualStrings(defaults, text);
    try tst.expectEqualStrings("a|c", a.layout_text.slice());
    try tst.expectEqualStrings("t", a.ann_title.slice());
}

test "peek: overlays are not drawn while it is on" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 800, 1200);
    defer a.deinit();
    _ = try a.addOverlay(vol, null);
    a.liveCell().overlays[0].?.visible = true;
    a.liveCell().overlays[0].?.style.transp = null;
    a.hud = false;
    a.ann.crosshair = false;
    const with = try tst.allocator.dupe(u8, try a.draw());
    defer tst.allocator.free(with);
    a.event(.{ .peek = true });
    const without = try tst.allocator.dupe(u8, try a.draw());
    defer tst.allocator.free(without);
    try tst.expect(!std.mem.eql(u8, with, without));
    a.event(.{ .peek = false });
    try tst.expectEqualSlices(u8, with, try a.draw());
    a.event(.{ .key = .peek_toggle });
    try tst.expect(a.overlays_hidden);
    a.event(.{ .key = .peek_toggle });
    try tst.expect(!a.overlays_hidden);
}

test "library: the template row steps, the atlas row adds or replaces; the open block keeps its height" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 800, 1200);
    defer a.deinit();
    _ = try a.addOverlay(vol, null);
    const t = [_][]const u8{ "ch2", "mni152" };
    const at = [_][]const u8{ "aal3", "hammers" };
    a.setLibrary(&t, &at);
    const tabs_y = collect(&a).find("Main", 0).?.y;
    try clickOn(&a, .{ .row = "Template", .label = ">" }); // no template shown: the first
    try tst.expectEqual(Request{ .open_template = 0 }, a.takeRequest().?);
    a.setCellTitle(0, "/lib/templates/mni152.nii.gz");
    try tst.expectEqual(@as(?u32, 1), a.templateShown());
    try clickOn(&a, .{ .row = "Template", .label = ">" }); // wraps around
    try tst.expectEqual(Request{ .open_template = 0 }, a.takeRequest().?);
    try clickOn(&a, .{ .row = "Template", .label = "<" });
    try tst.expectEqual(Request{ .open_template = 0 }, a.takeRequest().?);
    try clickLabel(&a, "Overlay", 0);
    try clickOn(&a, .{ .row = "Atlas", .label = ">" });
    try tst.expectEqual(Request{ .add_atlas = 0 }, a.takeRequest().?);
    try clickOn(&a, .{ .row = "Atlas", .label = "<" });
    try tst.expectEqual(Request{ .add_atlas = 1 }, a.takeRequest().?);
    const plain = try a.addOverlay(vol, null);
    a.setOverlayName(plain, "/data/lesion.nii.gz");
    const s_at = try a.addOverlay(vol, null);
    a.setOverlayName(s_at, "/a/rather/long/data/folder/of/the/library/atlases/hammers.nii.gz");
    a.overlayOp(plain, .select); // the selected overlay is no atlas: the first atlas overlay counts
    try tst.expectEqual(app_mod.AtlasShown{ .slot = s_at, .atlas = 1 }, a.atlasShown().?);
    try tst.expect(showsText(&a, "hammers")); // the atlas row names it
    try clickOn(&a, .{ .row = "Atlas", .label = ">" });
    try tst.expectEqual(Request{ .add_atlas = 0 }, a.takeRequest().?);
    try tst.expectEqual(@as(?Request, null), a.takeRequest());
    try tst.expect(a.liveCell().overlays[plain] != null);
    try tst.expectEqual(@as(?app_mod.AtlasShown, null), a.atlasShown());
    a.removeOverlay(plain);
    a.event(.{ .key = .save_picture }); // Cmd/Ctrl+S saves at once
    try tst.expectEqual(Request.save_picture, a.takeRequest().?);
    _ = try a.addOverlay(vol, null);
    try a.setSeries(null, 0);
    try tst.expectEqual(tabs_y, collect(&a).find("Main", 0).?.y);
}

test "UI scale: menu labels fit their cells, rows stay in the sidebar without overlap, at any scale" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 2400, 4000);
    defer a.deinit();
    _ = try a.addOverlay(vol, null);
    for ([_]f32{ 1, 1.25, 1.5, 1.75, 2, 2.5, 3 }) |s| for (std.enums.values(app_mod.Tab)) |tab| {
        a.event(.{ .ui_scale = s });
        a.tab = tab;
        try tst.expectEqual(s, a.ui);
        const c = collect(&a);
        try tst.expect(c.ctl.n >= 10);
        const right = a.sidebarW() - a.dp(4);
        for (0..c.ctl.n) |i| {
            const r = c.ctl.rects[i];
            const label = c.ctl.label(i);
            try tst.expect(r.x + r.w <= right);
            const shown = menu.buttonLabel(label, r.w, a.ui);
            try tst.expectEqualStrings(label, shown);
            try tst.expect(font.width(label, a.fontPx()) <= menu.labelRoom(r.w, a.ui));
            if (i > 0) {
                const p = c.ctl.rects[i - 1];
                if (p.y == r.y) try tst.expect(p.x + p.w <= r.x) else try tst.expect(
                    p.y + p.h <= r.y,
                );
            }
        }
    };
}

test "UI scale: the sliders fill what the tallest tab leaves free (at least `slider_block`) on every tab" {
    var a = try testApp(tst.allocator, small(), null, 2400, 4000);
    defer a.deinit();
    _ = try a.addOverlay(small(), null);
    a.event(.{ .ui_scale = 1.5 });
    try tst.expectEqual(@as(u32, 20), a.fontPx());
    const sliders = a.sidebar().sliders;
    try tst.expect(sliders.h + a.dp(4) >= app_mod.scaled(1.5, app_mod.slider_block));
    var tallest: u32 = 0;
    for (std.enums.values(app_mod.Tab)) |t| {
        a.perform(.{ .tab = t });
        try tst.expectEqual(sliders, a.sidebar().sliders);
        try tst.expectEqual(@as(u32, 0), a.menuScrollMax());
        tallest = @max(tallest, a.sidebar().rows_end);
    }
    try tst.expectEqual(sliders.y -| a.dp(4), tallest); // no gap below the tallest tab
}

test "sidebar: hides sliders in a short window so tab rows keep room" {
    var a = try testApp(tst.allocator, small(), null, 850, 360);
    defer a.deinit();
    const lib = [_][]const u8{"ch2"};
    const tools = [_][]const u8{ "Brain extraction (deepbet)", "Save brain and mask" };
    a.setLibrary(&lib, &lib);
    a.setTools(&tools);
    const sb = a.sidebar();
    try tst.expectEqual(@as(u32, 0), sb.sliders.h);
    try tst.expectEqual(sb.about.y -| a.dp(4), sb.rows_limit);
}

test "UI scale: nonsense scales fall back to 1, huge ones are capped" {
    var a = try testApp(tst.allocator, small(), null, 800, 600);
    defer a.deinit();
    a.event(.{ .ui_scale = std.math.nan(f32) });
    try tst.expectEqual(@as(f32, 1), a.ui);
    a.event(.{ .ui_scale = 0.5 });
    try tst.expectEqual(@as(f32, 1), a.ui);
    a.event(.{ .ui_scale = 50 });
    try tst.expectEqual(@as(f32, 8), a.ui);
}

test "UI scale: the glyph cache is rebuilt on a scale change and the whole window repaints" {
    var a = try testApp(tst.allocator, medium(), null, 600, 400);
    defer a.deinit();
    _ = try a.draw();
    try tst.expectEqual(@as(u32, app_mod.font_px), a.glyphs.size);
    _ = try a.draw();
    for (a.dirtyRects()) |d| try tst.expect(d.w < a.width or d.h < a.height);
    const before = try tst.allocator.dupe(u8, try a.draw());
    defer tst.allocator.free(before);
    a.event(.{ .ui_scale = 1.25 });
    const after = try a.draw();
    try tst.expectEqual(a.fontPx(), a.glyphs.size);
    try tst.expectEqual(@as(u32, 16), a.glyphs.size); // 16.25 rounded
    const d = a.dirtyRects()[0];
    try tst.expect(d.x == 0 and d.y == 0 and d.w == a.width and d.h == a.height);
    try tst.expect(!std.mem.eql(u8, before, after));
    a.event(.{ .ui_scale = 1 });
    try tst.expectEqualSlices(u8, before, try a.draw());
}

test "UI scale: hit-testing lands on the right rows at fractional scales" {
    const vol = small();
    for ([_]f32{ 1, 1.25, 1.5, 2, 2.25 }) |s| {
        var a = try testApp(
            tst.allocator,
            vol,
            null,
            @intFromFloat(800 * s),
            @intFromFloat(1200 * s),
        );
        defer a.deinit();
        a.event(.{ .ui_scale = s });
        try clickLabel(&a, "Radiological", 0);
        try tst.expect(a.radiological and a.ann.crosshair);
        try clickLabel(&a, "Annotate", 0);
        try clickLabel(&a, "Coordinates", 0);
        try tst.expect(a.ann.coordinates);
        try clickLabel(&a, "Main", 0);
        try clickOn(&a, .{ .row = "Layout", .label = ">" });
        try tst.expectEqualStrings("c|s|a", a.layout_text.slice());
        try clickOn(&a, .{ .row = "Colormap", .label = ">" });
        try tst.expect(a.cmap != .gray);
        // a row's first and last pixel row and column hit it, the gap below does not
        try clickLabel(&a, "Image", 0);
        const c = collect(&a);
        const r = c.find("Equalize histogram", 0).?;
        for ([_][2]u32{ .{ r.x, r.y }, .{ r.x + r.w - 1, r.y + r.h - 1 } }) |p| {
            clickAt(&a, p[0], p[1]);
        }
        try tst.expect(!a.equalize); // toggled twice
        clickAt(&a, r.x + 1, r.y + r.h); // the gap between rows
        try tst.expect(!a.equalize);
        const sr = a.sidebar().slider(.y);
        clickAt(&a, sr.x + sr.w - 1, menu.sliderTrack(sr, a.ui).y);
        // (drawing at 1.25: the glyph cache test)
        try tst.expectEqual(a.sliderState(.y).max, a.liveCell().pos[1]);
    }
}

test "annotations: the picture equals annotate.draw of the plain panels, colour bar padding included" {
    const annotate = nv.annotate;
    const vol = medium();
    for (std.enums.values(annotate.Side)) |side| {
        const vertical = side.vertical();
        var a = try testApp(tst.allocator, vol, null, 400, 300);
        defer a.deinit();
        a.hud = false;
        a.smooth = false;
        a.setCellTitle(0, "/data/sub-01/anat/t1.nii.gz");
        a.ann = .{
            .crosshair = true,
            .coordinates = true,
            .header = true,
            .fpath = 2,
            .fontsize = 8,
            .cbar = side,
            .cbar_pad = true,
        };
        a.ann_title.set("T_1 *w*");
        a.ann_cbar_title.set("a.u.");
        const fb = try tst.allocator.dupe(u8, try a.draw());
        defer tst.allocator.free(fb);
        // a window smaller by the padding gives the same panel sizes
        const p = a.padding();
        try tst.expect(p > 0);
        var plain = try testApp(
            tst.allocator,
            vol,
            null,
            if (vertical) 400 - p else 400,
            if (vertical) 300 else 300 - p,
        );
        defer plain.deinit();
        plain.hud = false;
        plain.smooth = false;
        plain.ann.crosshair = false;
        const nf = try plain.draw();
        const ag = a.computeGrid();
        const img = ag.image[0];
        const pimg = plain.computeGrid().image[0];
        try tst.expect(img.w == pimg.w and img.h == pimg.h);
        const o = a.annOptions();
        const base = try tst.allocator.alloc(u8, @as(usize, img.w) * img.h * 4);
        defer tst.allocator.free(base);
        for (0..img.h) |y| @memcpy(
            base[y * img.w * 4 ..][0 .. img.w * 4],
            nf[((pimg.y + y) * plain.width + pimg.x) * 4 ..][0 .. img.w * 4],
        );
        var panels: [app_mod.max_panels]annotate.PanelInfo = undefined;
        var arena: std.heap.ArenaAllocator = .init(tst.allocator);
        defer arena.deinit();
        // the plain panels at the pad offset, the padding filled, annotated in one piece
        const g = a.padFor(img);
        const out: annotate.Canvas = .{
            .rgba = try arena.allocator().alloc(u8, @as(usize, g.w) * g.h * 4),
            .w = g.w,
            .h = g.h,
        };
        for (0..img.h) |y| @memcpy(
            out.rgba[((g.offset_y + y) * g.w + g.offset_x) * 4 ..][0 .. img.w * 4],
            base[y * img.w * 4 ..][0 .. img.w * 4],
        );
        annotate.fillPad(out, img.w, img.h, o);
        try annotate.draw(
            arena.allocator(),
            out,
            0,
            0,
            img.w,
            img.h,
            o,
            a.sceneOf(&ag, 0, img, &panels),
        );
        const vx = img.x - g.offset_x;
        const vy = img.y - g.offset_y;
        for (0..out.h) |y| try tst.expectEqualSlices(
            u8,
            out.rgba[y * out.w * 4 ..][0 .. out.w * 4],
            fb[((vy + y) * a.width + vx) * 4 ..][0 .. out.w * 4],
        );
    }
}

test "annotations: cached drawing equals a full repaint after every change" {
    const vol = medium();
    var a = try testApp(tst.allocator, vol, null, 500, 300);
    defer a.deinit();
    a.setCellTitle(0, "/x/y/t1.nii.gz");
    a.tab = .annotate;
    _ = try a.draw();
    a.ann.header = true;
    try expectCachedEqualsFull(&a);
    a.event(.{ .wheel = 1 });
    try expectCachedEqualsFull(&a);
    a.ann.cbar = .right;
    try expectCachedEqualsFull(&a);
    a.ann.cbar_pad = true;
    try expectCachedEqualsFull(&a);
    a.event(.{ .key = .cmap_next });
    try expectCachedEqualsFull(&a);
    a.ann_title.set("title");
    try expectCachedEqualsFull(&a);
    a.ann.coordinates = true;
    try expectCachedEqualsFull(&a);
    a.event(.{ .pointer_down = .{ .x = 350, .y = 150 } });
    try expectCachedEqualsFull(&a);
    a.ann.cbar = .bottom;
    try expectCachedEqualsFull(&a);
    a.ann.cbar = .left;
    try expectCachedEqualsFull(&a);
    a.radiological = true; // the L/R letters appear
    try expectCachedEqualsFull(&a);
    a.setNumSetting(.fpath, 2);
    try expectCachedEqualsFull(&a);
    try tst.expect(a.setLayout("a[2]|a[5]|s"));
    try expectCachedEqualsFull(&a);
    a.event(.{ .wheel = -1 });
    try expectCachedEqualsFull(&a);
    a.ann.header = false;
    try expectCachedEqualsFull(&a);
    a.ann_cbar_title.set("a.u.");
    try expectCachedEqualsFull(&a);
}

test "annotate tab: rows act on the settings, text fields take text, config round-trips" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 800, 1200);
    defer a.deinit();
    try clickLabel(&a, "Annotate", 0);
    try clickLabel(&a, "Header", 0);
    try tst.expect(a.ann.header);
    try clickOn(&a, .{ .row = "Fontsize", .label = "+" });
    try tst.expectEqual(@as(u32, 21), a.ann.fontsize);
    try clickRow(&a, "Title"); // the empty title field
    try tst.expect(a.edit != null);
    typeText(&a, "Sub *1*");
    a.event(.{ .edit_key = .enter });
    try tst.expectEqualStrings("Sub *1*", a.ann_title.slice());
    try clickOn(&a, .{ .row = "Colorbar", .label = ">" });
    try tst.expectEqual(@as(?Side, .left), a.ann.cbar);
    try clickOn(&a, .{ .row = "Colorbar", .label = ">" });
    try tst.expectEqual(@as(?Side, .right), a.ann.cbar);
    try clickOn(&a, .{ .row = "Colorbar", .label = "<" });
    try clickOn(&a, .{ .row = "Colorbar", .label = "<" });
    try tst.expectEqual(@as(?Side, null), a.ann.cbar);
    try clickOn(&a, .{ .row = "Colorbar", .label = "<" });
    try tst.expectEqual(@as(?Side, .bottom), a.ann.cbar);
    for ([_]?Side{ null, .left, .right, .top, .bottom, null }) |want| {
        try clickOn(&a, .{ .row = "Colorbar", .label = ">" });
        try tst.expectEqual(want, a.ann.cbar);
    }
    try clickOn(&a, .{ .row = "Colorbar", .label = "<" });
    try tst.expect(a.ann.cbar_pad); // on by default
    try clickLabel(&a, "Colorbar padding", 0);
    try tst.expect(!a.ann.cbar_pad);
    try clickRow(&a, "Colorbar title");
    typeText(&a, "T_1");
    a.event(.{ .edit_key = .enter });
    try tst.expectEqualStrings("T_1", a.ann_cbar_title.slice());
    const text = try a.configText(tst.allocator);
    defer tst.allocator.free(text);
    var b = try testApp(tst.allocator, vol, null, 800, 1200);
    defer b.deinit();
    try b.applyConfig(text);
    try tst.expectEqual(a.ann.header, b.ann.header);
    try tst.expectEqual(a.ann.fontsize, b.ann.fontsize);
    try tst.expectEqual(a.ann.cbar, b.ann.cbar);
    try tst.expectEqual(a.ann.cbar_pad, b.ann.cbar_pad);
    try b.applyConfig("{\"cbar\": \"off\"}");
    try tst.expectEqual(@as(?Side, null), b.ann.cbar);
    try b.applyConfig("{\"cbar\": true}"); // as in the C library: true is the right side
    try tst.expectEqual(@as(?Side, .right), b.ann.cbar);
}

test "L/R letters: on axial and coronal panels in radiological view only, never in the saved picture" {
    const vol = medium();
    var a = try testApp(tst.allocator, vol, null, 500, 800);
    defer a.deinit();
    for ([_][]const u8{ "a", "c", "s" }) |l| for ([_]bool{ false, true }) |rad| {
        _ = a.setLayout(l);
        a.radiological = rad;
        const screen = try tst.allocator.dupe(u8, try a.draw());
        defer tst.allocator.free(screen);
        const pic = try a.picture(tst.allocator, false);
        defer tst.allocator.free(pic.rgba);
        const r = a.pictureRect(false);
        var same = true;
        for (0..r.h) |y| {
            const row = screen[((r.y + y) * a.width + r.x) * 4 ..][0 .. r.w * 4];
            same = same and std.mem.eql(u8, row, pic.rgba[y * r.w * 4 ..][0 .. r.w * 4]);
        }
        try tst.expectEqual(!(rad and l[0] != 's'), same);
    };
}

test "export size: as on screen by default; DPI scales pixels and text together; the window stays" {
    const vol = medium();
    var a = try testApp(tst.allocator, vol, null, 500, 250);
    defer a.deinit();
    a.ann_title.set("T");
    const screen = try tst.allocator.dupe(u8, try a.draw());
    defer tst.allocator.free(screen);
    const r = a.pictureRect(false);
    // by default the screen's resolution (96 dpi at UI scale 1): the picture as on screen
    try tst.expectEqual(@as(f32, 96), a.exportDpi());
    // `picturePng` encodes `picture` (deflate is most of a Debug test run; encode.zig tests it)
    const one = try a.picture(tst.allocator, false);
    defer tst.allocator.free(one.rgba);
    try tst.expectEqual([2]u32{ r.w, r.h }, [2]u32{ one.w, one.h });
    a.perform(.{ .export_dpi = 192 });
    const two = try a.picture(tst.allocator, false);
    defer tst.allocator.free(two.rgba);
    try tst.expectEqual([2]u32{ 2 * r.w, 2 * r.h }, [2]u32{ two.w, two.h });
    const svg = try a.pictureSvg(tst.allocator);
    defer tst.allocator.free(svg);
    var hb: [96]u8 = undefined;
    const mm = 25.4 / 192.0;
    try tst.expect(
        std.mem.indexOf(
            u8,
            svg,
            try std.fmt.bufPrint(
                &hb,
                "width=\"{d:.2}mm\" height=\"{d:.2}mm\" viewBox=\"0 0 {d} {d}\"",
                .{ toF64(2 * r.w) * mm, toF64(2 * r.h) * mm, 2 * r.w, 2 * r.h },
            ),
        ) != null,
    );
    try tst.expectEqual(@as(u32, 500), a.width);
    try tst.expectEqual(@as(f32, 1), a.ui);
    try tst.expectEqualSlices(u8, screen, try a.draw());
}

test "export size: a width in px is kept exactly, the height follows; it sets the dpi, clamped to the range" {
    var a = try testApp(tst.allocator, medium(), null, 500, 250);
    defer a.deinit();
    a.ann_title.set("T");
    const r = a.pictureRect(false);
    for ([_]u32{ 1000, 777, 2480 }) |w| {
        a.setNumSetting(.export_w, toF64(w));
        const p = try a.picture(tst.allocator, false);
        defer tst.allocator.free(p.rgba);
        try tst.expectEqual(w, p.w);
        try tst.expect(
            @abs(toF64(p.h) - toF64(w) * toF64(r.h) / toF64(r.w)) < 0.02 * toF64(p.h) + 2,
        );
    }
    { // many widths, without drawing: the export view's picture is that wide
        var w: u32 = 300;
        while (w < 4000) : (w += 13) {
            a.setNumSetting(.export_w, toF64(w));
            try tst.expectEqual(w, a.exportWidth());
            try tst.expectEqual(w, a.exportSize()[0]);
        }
    }
    // the print size stays: a width is a resolution, more dpi more pixels
    a.setNumSetting(.export_w, toF64(2 * r.w));
    try tst.expectApproxEqAbs(@as(f32, 192), a.exportDpi(), 1e-3);
    a.perform(.{ .export_dpi = 384 });
    try tst.expectEqual(4 * r.w, a.exportWidth());
    a.setNumSetting(.export_dpi, 5);
    try tst.expectEqual(@as(?f32, 72), a.exporter.dpi);
    a.setNumSetting(.export_w, 1);
    try tst.expectEqual(@as(?f32, 72), a.exporter.dpi);
}

test "export size: the width is lowered just enough to keep the export view within `export_max_px`" {
    var a = try testApp(tst.allocator, medium(), null, 6000, 400);
    defer a.deinit();
    a.perform(.{ .export_dpi = 600 });
    const pic = a.pictureRect(false);
    try tst.expect(toF64(a.exportWidth()) < toF64(pic.w) * 600 / 96); // lowered
    // the export view is the whole window scaled: one picture px is `view_per_px` view px
    const view_per_px = toF64(a.width) / toF64(pic.w);
    const view_w = toF64(a.exportWidth()) * view_per_px;
    try tst.expect(view_w <= app_mod.export_max_px);
    // not lowered further than needed
    try tst.expect(view_w >= app_mod.export_max_px - view_per_px - 1);
}

test "export size: px = mm / 25.4 x dpi; a typed width in px keeps the mm and sets the dpi" {
    var a = try testApp(tst.allocator, medium(), null, 500, 250);
    defer a.deinit();
    a.ann_title.set("T");
    const r = a.pictureRect(false);
    a.perform(.{ .export_dpi = 300 });
    a.perform(.{ .export_mm = 85 });
    try tst.expectEqual(@as(u32, 1004), a.exportWidth()); // 85 / 25.4 x 300 = 1003.9
    try tst.expectEqual(@as(u32, 1004), a.exportSize()[0]);
    a.perform(.{ .export_dpi = 600 });
    try tst.expectEqual(@as(?f32, 85), a.exporter.mm);
    try tst.expectEqual(@as(u32, 2008), a.exportWidth());
    a.setNumSetting(.export_w, 1500);
    try tst.expectEqual(@as(?f32, 85), a.exporter.mm);
    try tst.expectApproxEqAbs(@as(f32, 1500 * 25.4 / 85.0), a.exportDpi(), 1e-3);
    try tst.expectEqual(@as(u32, 1500), a.exportSize()[0]);
    // text keeps its print size: at 300 dpi the export's UI scale is 300 / 96, whatever the width
    a.perform(.{ .export_dpi = 300 });
    a.setNumSetting(.export_mm, 40);
    try tst.expectEqual(@as(u32, 472), a.exportSize()[0]);
    a.perform(.{ .export_mm = null });
    try tst.expectEqual(@as(?f32, null), a.exporter.mm);
    try tst.expectApproxEqAbs(toF64(r.w) / 96 * 25.4, a.exportMm(), 1e-3);
}

test "export size: saved with the other preferences; unusable values are skipped, null resets" {
    var a = try testApp(tst.allocator, small(), null, 500, 250);
    defer a.deinit();
    a.perform(.{ .export_dpi = 300 });
    a.perform(.{ .export_mm = 120 });
    const text = try a.configText(tst.allocator);
    defer tst.allocator.free(text);
    var b = try testApp(tst.allocator, small(), null, 500, 250);
    defer b.deinit();
    try b.applyConfig(text);
    try tst.expectEqual(@as(?f32, 300), b.exporter.dpi);
    try tst.expectEqual(@as(?f32, 120), b.exporter.mm);
    try b.applyConfig("{\"export_dpi\": \"high\", \"export_mm\": -3}");
    try tst.expectEqual(@as(?f32, 300), b.exporter.dpi);
    try tst.expectEqual(@as(?f32, 120), b.exporter.mm);
    try b.applyConfig("{\"export_dpi\": null, \"export_mm\": null}");
    try tst.expectEqual(@as(?f32, null), b.exporter.dpi);
    try tst.expectEqual(@as(?f32, null), b.exporter.mm);
}

test "export size: on a HiDPI screen the default is the screen's pixels" {
    const vol = medium();
    var a = try testApp(tst.allocator, vol, null, 1000, 500);
    defer a.deinit();
    a.event(.{ .ui_scale = 2 });
    const r = a.pictureRect(false);
    try tst.expectEqual(@as(f32, 192), a.exportDpi());
    try tst.expectEqual(r.w, a.exportWidth());
    a.perform(.{ .export_dpi = 96 });
    try tst.expect(@abs(toF64(a.exportWidth()) - toF64(r.w) / 2) <= 1);
}

test "export popup: dpi buttons set the dpi and show the size; Export asks for a path and closes it" {
    const vol = medium();
    var a = try testApp(tst.allocator, vol, null, 900, 500);
    defer a.deinit();
    const closed = try tst.allocator.dupe(u8, try a.draw());
    defer tst.allocator.free(closed);
    const er = a.floatRect(.export_popup);
    clickAt(&a, er.x + er.w / 2, er.y + er.h / 2);
    try tst.expect(a.exporter.open and a.takeRequest() == null);
    _ = try a.draw();
    var popup: Collect = .{};
    menu.exportRows(&a, &popup);
    clickRect(&a, popup.find("300", 0).?);
    try tst.expect(a.exporter.open);
    try tst.expectEqual(@as(?f32, 300), a.exporter.dpi);
    _ = try a.draw();
    try tst.expectEqual(a.exportWidth(), a.exporter.px[0]);
    clickRect(&a, popup.find("85", 0).?);
    try tst.expectEqual(@as(?f32, 85), a.exporter.mm);
    clickRect(&a, popup.find("Screen", 0).?);
    try tst.expectEqual(@as(?f32, null), a.exporter.mm);
    try tst.expect(a.exporter.open);
    const w0 = a.exportWidth();
    popup = .{};
    menu.exportRows(&a, &popup);
    const plus = popup.find("+", 0).?;
    a.event(
        .{
            .pointer_down = .{
                .x = @intCast(plus.x + plus.w / 2),
                .y = @intCast(plus.y + plus.h / 2),
            },
        },
    );
    a.event(.repeat);
    a.event(.repeat);
    a.event(.pointer_up);
    try tst.expectEqual(w0 + 30, a.exportWidth());
    try tst.expect(a.exporter.open and a.exportDpi() > 300);
    try tst.expectEqual(input.KeyResult.handled, a.keyDown("Escape", .{}));
    try tst.expect(!a.exporter.open);
    clickAt(&a, er.x + er.w / 2, er.y + er.h / 2);
    const fr = a.floatRect(.fullscreen);
    clickAt(&a, fr.x + fr.w / 2, fr.y + fr.h / 2);
    try tst.expect(!a.exporter.open and !a.fullscreen and a.takeRequest() == null);
    clickAt(&a, er.x + er.w / 2, er.y + er.h / 2);
    a.perform(.{ .edit = .{ .num = .export_w } });
    typeText(&a, "1234");
    clickRect(&a, popup.find("Export PNG / SVG...", 0).?);
    try tst.expectEqual(Request.save_picture, a.takeRequest().?);
    try tst.expect(!a.exporter.open);
    try tst.expectEqual(@as(u32, 1234), a.exportWidth());
    try tst.expectEqualSlices(u8, closed, try a.draw());
}

test "save: the picture is the panels and padding as on screen, without UI; PNG and SVG files" {
    const vol = medium();
    var a = try testApp(tst.allocator, vol, null, 800, 200);
    defer a.deinit(); // low: the panels reach the top, under the buttons at the top right
    a.ann.cbar = .right;
    a.ann.cbar_pad = true;
    a.ann_title.set("T");
    const fb = try tst.allocator.dupe(u8, try a.draw());
    defer tst.allocator.free(fb);
    const pic = try a.picture(tst.allocator, false);
    defer tst.allocator.free(pic.rgba);
    const r = a.pictureRect(false);
    try tst.expectEqual(r.w, pic.w);
    try tst.expectEqual(a.computeGrid().image[0].w + a.padding(), pic.w);
    // the floating buttons lie over the panel here; the window repaints with them afterwards
    const ui = [_]app_mod.Rect{
        a.floatRect(.crosshair),
        a.floatRect(.fullscreen),
        a.floatRect(.export_popup),
        a.floatRect(.sidebar),
        a.floatRect(.view),
    };
    var under: usize = 0; // buttons over the picture: the case they are left out for
    for (ui) |b| under += @intFromBool(
        b.x < r.x + r.w and r.x < b.x + b.w and b.y < r.y + r.h and r.y < b.y + b.h,
    );
    try tst.expect(under > 0);
    for (0..r.h) |y| {
        const sy = r.y + y;
        if (std.mem.eql(u8, fb[(sy * a.width + r.x) * 4 ..][0 .. r.w * 4], pic.rgba[y * r.w * 4 ..][0 .. r.w * 4]))
            continue;
        for (0..r.w) |x| { // a row under a button: equal where no button is
            const sx = r.x + x;
            const on = for (ui) |b| {
                if (sx >= b.x and sx < b.x + b.w and sy >= b.y and sy < b.y + b.h) break true;
            } else false;
            if (!on) try tst.expectEqualSlices(
                u8,
                fb[(sy * a.width + sx) * 4 ..][0..4],
                pic.rgba[(y * r.w + x) * 4 ..][0..4],
            );
        }
    }
    for (ui) |bt| { // where a button lies over the picture, its pad is not in it
        const cx = bt.x + bt.w / 2;
        const cy = bt.y + bt.h / 2;
        if (cx < r.x or cx >= r.x + r.w or cy < r.y or cy >= r.y + r.h) continue;
        try tst.expect(
            !std.mem.eql(
                u8,
                app_mod.float_bg[0..3],
                pic.rgba[((cy - r.y) * r.w + cx - r.x) * 4 ..][0..3],
            ),
        );
    }
    try tst.expectEqualSlices(u8, fb, try a.draw());
    const p = try a.picturePng(tst.allocator);
    defer tst.allocator.free(p);
    try tst.expect(std.mem.startsWith(u8, p, "\x89PNG"));
    const sv = try a.pictureSvg(tst.allocator);
    defer tst.allocator.free(sv);
    try tst.expect(
        std.mem.startsWith(u8, sv, "<svg") and std.mem.indexOf(u8, sv, "</svg>") != null,
    );
    try tst.expectEqualSlices(u8, fb, try a.draw());
}

test "open block and Overlay tab: clear overlays, the buttons, drops on Add overlay" {
    const vol = small();
    var a = try testApp(tst.allocator, vol, null, 900, 700);
    defer a.deinit();
    _ = try a.addOverlay(vol, null);
    _ = try a.addOverlay(vol, null);
    _ = try a.addOverlay(vol, null);
    a.removeOverlay(1);
    try clickLabel(&a, "Overlay", 0); // "Add overlay..." / "Clear overlays" head the Overlay tab
    try clickLabel(&a, "Clear overlays", 0);
    try tst.expectEqual(@as(?Request, null), a.takeRequest());
    for (a.liveCell().overlays) |o| try tst.expect(o == null);
    try tst.expectEqual(@as(?u8, null), a.currentView().active_overlay);

    var c = collect(&a);
    const ov = c.find("Add overlay...", 0).?;
    const im = c.find("Open or drop files...", 0).?;
    try tst.expect(a.dropAddsOverlay(@intCast(ov.x + 3), @intCast(ov.y + 3)));
    try tst.expect(!a.dropAddsOverlay(@intCast(im.x + 3), @intCast(im.y + 3)));
    try tst.expect(
        !a.dropAddsOverlay(@intCast(a.sidebarW() + a.viewAreaW() / 2), @intCast(a.height / 2)),
    );
    try clickLabel(&a, "Open or drop files...", 0);
    try tst.expectEqual(Request.open_file, a.takeRequest().?);
}

test "drop popup: at the drop point; Enter opens, Esc or a click outside discard; none on Add overlay" {
    const vol = medium();
    var a = try testApp(tst.allocator, vol, null, 900, 600);
    defer a.deinit();
    const closed = try tst.allocator.dupe(u8, try a.draw());
    defer tst.allocator.free(closed);
    const x: i32 = @intCast(a.sidebarW() + a.viewAreaW() / 2);
    a.drop(x, 200);
    try tst.expect(a.drop_at != null and a.takeRequest() == null);
    const pr = a.dropPanelRect();
    try tst.expectEqual(@as(u32, @intCast(x)), pr.x);
    try tst.expect(!std.mem.eql(u8, closed, try a.draw())); // drawn
    var popup: Collect = .{};
    menu.dropRows(&a, &popup);
    try tst.expect(
        popup.find("Open as image", 0) != null and popup.find(
            "Add to grid",
            0,
        ) != null and popup.find(
            "Add as overlay",
            0,
        ) != null,
    );
    try tst.expectEqual(input.KeyResult.ignored, a.keyDown("a", .{}));
    try tst.expectEqualStrings(app_mod.default_layout, a.layout_text.slice());
    try tst.expectEqual(input.KeyResult.handled, a.keyDown("Enter", .{}));
    try tst.expectEqual(Request{ .drop = .image }, a.takeRequest().?);
    try tst.expect(a.drop_at == null);
    try tst.expectEqualSlices(u8, closed, try a.draw());
    a.drop(x, 200);
    const pos = a.liveCell().pos;
    a.event(.{ .pointer_move = .{ .x = x, .y = 400 } });
    a.event(.{ .wheel = 1 });
    a.event(.{ .peek = true });
    try tst.expectEqual(pos, a.liveCell().pos);
    try tst.expect(!a.overlays_hidden);
    try tst.expectEqual(input.KeyResult.handled, a.keyDown("Escape", .{}));
    try tst.expectEqual(Request{ .drop = .cancel }, a.takeRequest().?);
    for ([_][]const u8{ "Add to grid", "Add as overlay" }, [_]app_mod.DropChoice{ .grid, .overlay }) |l, c| {
        a.drop(x, 200);
        clickRect(&a, popup.find(l, 0).?);
        try tst.expectEqual(Request{ .drop = c }, a.takeRequest().?);
    }
    a.drop(x, 200);
    clickAt(&a, pr.x + 1, pr.y + 1);
    try tst.expect(a.drop_at != null and a.takeRequest() == null);
    const fr = a.floatRect(.fullscreen);
    clickAt(&a, fr.x + fr.w / 2, fr.y + fr.h / 2);
    try tst.expectEqual(Request{ .drop = .cancel }, a.takeRequest().?);
    try tst.expect(a.drop_at == null and !a.fullscreen and a.takeRequest() == null);
    a.drop(@intCast(a.width - 2), @intCast(a.height - 2));
    const corner = a.dropPanelRect();
    try tst.expect(corner.x + corner.w == a.width and corner.y + corner.h == a.height);
    a.chooseDrop(.cancel);
    _ = a.takeRequest();
    try clickLabel(&a, "Overlay", 0);
    const ov = collect(&a).find("Add overlay...", 0).?;
    a.drop(@intCast(ov.x + 3), @intCast(ov.y + 3));
    try tst.expectEqual(Request{ .drop = .overlay }, a.takeRequest().?);
    try tst.expect(a.drop_at == null);
}

test "Go to path popup: natively only; Cmd/Ctrl+L or its row open it, Shift+Enter adds overlays" {
    const vol = medium();
    var a = try testApp(tst.allocator, vol, null, 900, 600);
    defer a.deinit();
    try tst.expectEqual(input.KeyResult.ignored, a.keyDown("l", .{ .ctrl = true }));
    try tst.expect(!a.pathShown());
    const browser_h = a.sidebar().input.h;
    try tst.expect(collect(&a).find(menu.go_to_path_label, 0) == null);

    a.path_open = true; // natively
    try tst.expect(a.sidebar().input.h > browser_h); // the open block gets the "type a path" row
    const closed = try tst.allocator.dupe(u8, try a.draw());
    defer tst.allocator.free(closed);
    try tst.expectEqual(input.KeyResult.handled, a.keyDown("L", .{ .ctrl = true, .shift = true }));
    try tst.expect(a.pathShown());
    _ = try a.draw();
    for ("~/data/*.nii") |c| _ = a.keyDown(&.{c}, .{});
    const pr = a.pathPanelRect();
    clickAt(&a, pr.x + 2, pr.y + 2);
    try tst.expect(a.pathShown());
    try tst.expectEqual(input.KeyResult.handled, a.keyDown("Enter", .{}));
    try tst.expectEqual(Request{ .open_path = false }, a.takeRequest().?);
    try tst.expectEqualStrings("~/data/*.nii", a.path_text.slice());
    try tst.expect(!a.pathShown());
    try tst.expectEqualSlices(u8, closed, try a.draw());
    try clickLabel(&a, menu.go_to_path_label, 0);
    try tst.expect(a.pathShown());
    try tst.expectEqualStrings("~/data/*.nii", a.edit.?.text.slice());
    _ = a.keyDown("Backspace", .{});
    try tst.expectEqual(input.KeyResult.handled, a.keyDown("Enter", .{ .shift = true }));
    try tst.expectEqual(Request{ .open_path = true }, a.takeRequest().?);
    try tst.expectEqualStrings("~/data/*.ni", a.path_text.slice());
    try tst.expect(!a.equalize); // Shift+Enter went to the field, not to the equalize key
}

test "Go to path popup: before any text, it starts with a glob of the .nii.gz files in the folder of the image shown" {
    const vol = medium();
    var a = try testApp(tst.allocator, vol, null, 900, 600);
    defer a.deinit();
    a.path_open = true;
    a.setCellTitle(0, "/data/sub-01/anat/t1.nii.gz");
    _ = a.keyDown("l", .{ .ctrl = true });
    try tst.expectEqualStrings("/data/sub-01/anat/*.nii.gz", a.edit.?.text.slice());
    _ = a.keyDown("Escape", .{});
    a.path_text = .{};
    a.setCellTitle(0, "t1.nii.gz");
    _ = a.keyDown("l", .{ .ctrl = true });
    try tst.expectEqualStrings("*.nii.gz", a.edit.?.text.slice());
    _ = a.keyDown("Backspace", .{});
    _ = a.keyDown("Enter", .{});
    a.setCellTitle(0, "/x/y.nii");
    _ = a.keyDown("l", .{ .ctrl = true });
    try tst.expectEqualStrings("*.nii.g", a.edit.?.text.slice());
}

test "Go to path popup: Esc or a click outside cancel, empty opens nothing, 255 bytes, other limits stay" {
    const vol = medium();
    var a = try testApp(tst.allocator, vol, null, 900, 600);
    defer a.deinit();
    a.path_open = true;
    a.path_text.set("x.nii");
    _ = a.keyDown("l", .{ .ctrl = true });
    _ = a.keyDown("y", .{});
    _ = a.keyDown("Escape", .{});
    try tst.expect(!a.pathShown() and a.takeRequest() == null);
    try tst.expectEqualStrings("x.nii", a.path_text.slice());
    _ = a.keyDown("l", .{ .ctrl = true });
    for (0..10) |_| _ = a.keyDown("Backspace", .{});
    _ = a.keyDown("Enter", .{});
    try tst.expect(a.takeRequest() == null);
    _ = a.keyDown("l", .{ .ctrl = true });
    clickAt(&a, 0, a.height - 1);
    try tst.expect(!a.pathShown() and a.takeRequest() == null);
    _ = a.keyDown("l", .{ .ctrl = true });
    for (0..300) |_| _ = a.keyDown("a", .{});
    _ = a.keyDown("Enter", .{});
    try tst.expectEqual(@as(usize, 255), a.path_text.len);
    a.beginEdit(.title);
    for (0..300) |_| _ = a.keyDown("a", .{});
    try tst.expectEqual(a.ann_title.buf.len, a.edit.?.text.len);
    _ = try a.draw();
}

test "request queue: keeps the order, drops what does not fit, also when it wraps around the end of its buffer" {
    var a = try testApp(tst.allocator, small(), null, 800, 600);
    defer a.deinit();
    for (0..100) |_| a.requests.push(.open_url); // more than fit: the rest is dropped
    var n: usize = 0;
    while (a.takeRequest()) |_| n += 1;
    try tst.expectEqual(a.requests.buf.len, n);
    // wrapped around the end of the buffer
    for (0..3) |i| a.requests.push(.{ .series = @intCast(i) });
    _ = a.takeRequest();
    _ = a.takeRequest();
    for (3..a.requests.buf.len + 2) |i| a.requests.push(.{ .series = @intCast(i) }); // full again
    a.requests.push(.open_url); // dropped
    for (2..a.requests.buf.len + 2) |i| try tst.expectEqual(
        Request{ .series = @intCast(i) },
        a.takeRequest().?,
    );
    try tst.expectEqual(@as(?Request, null), a.takeRequest());
}

test "cell title and overlay name setters ignore cells and slots that do not exist" {
    var a = try testApp(tst.allocator, small(), null, 800, 600);
    defer a.deinit();
    const slot = try a.addOverlay(small(), null);
    a.setCellTitle(0, "t");
    a.setCellOverlayName(slot, 0, "o");
    // none of these exists: nothing changes (and nothing is written out of bounds)
    a.setCellTitle(1, "x"); // one cell only
    a.setCellTitle(app_mod.max_cells + 1, "x");
    a.setCellOverlayName(slot, 1, "x");
    a.setCellOverlayName(slot + 1, 0, "x"); // an empty slot
    a.setCellOverlayName(app_mod.max_overlays, 0, "x");
    try tst.expectEqualStrings("t", a.currentView().cells.items[0].title.slice());
    try tst.expectEqual(@as(u8, 1), a.currentView().nCells());
    try tst.expectEqualStrings("o", a.currentView().cells.items[0].overlays[slot].?.name.slice());
    try tst.expect(a.currentView().cells.items[0].overlays[slot + 1] == null);
}

test "text fields: a cursor the arrows move; typing, Backspace and Delete act at it; the shown text keeps it visible" {
    var a = try testApp(tst.allocator, small(), null, 900, 700);
    defer a.deinit();
    a.tab = .annotate;
    a.ann_title.set("/d/*.nii");
    try clickOn(&a, .{ .row = "Title", .label = "/d/*.nii" });
    const e = &a.edit.?;
    try tst.expectEqual(@as(u8, 8), e.cursor); // at the end
    for (0..5) |_| a.event(.{ .edit_key = .left }); // "/d/|*.nii"
    a.event(.{ .text = 's' });
    try tst.expectEqualStrings("/d/s*.nii", e.text.slice());
    a.event(.{ .edit_key = .backspace });
    a.event(.{ .edit_key = .delete }); // removes "*"
    try tst.expectEqualStrings("/d/.nii", e.text.slice());
    var b: [app_mod.Edit.cap + 1]u8 = undefined;
    try tst.expectEqualStrings("/d/|.nii", e.shown(&b).s);
    a.event(.{ .edit_key = .home });
    a.event(.{ .edit_key = .left }); // stays at 0
    a.event(.{ .edit_key = .delete });
    try tst.expectEqualStrings("d/.nii", e.text.slice());
    a.event(.{ .edit_key = .end });
    a.event(.{ .edit_key = .right }); // stays at the end
    a.event(.{ .edit_key = .delete }); // nothing after the cursor
    try tst.expectEqualStrings("d/.nii_", e.shown(&b).s);
    // a long text with the cursor at the start shows the start, not the end
    e.text.set("/a/very/long/title/that/does/not/fit/in/the/field/at/all/x.nii.gz");
    e.cursor = 0;
    const c = collect(&a);
    var seen = false; // the field's label starts with the cursor
    for (0..c.ctl.n) |i| seen = seen or std.mem.startsWith(u8, c.ctl.label(i), "|/a/");
    try tst.expect(seen);
}

test "number fields open with the value selected: typing replaces it, Backspace clears it, the arrows keep it" {
    var a = try testApp(tst.allocator, small(), null, 900, 700);
    defer a.deinit();
    var b: [app_mod.Edit.cap + 1]u8 = undefined;
    a.beginEdit(.{ .num = .cells_per_page });
    const old = try tst.allocator.dupe(u8, a.edit.?.text.slice());
    defer tst.allocator.free(old);
    try tst.expect(a.edit.?.all_selected);
    try tst.expectEqualStrings(old, a.edit.?.shown(&b).s); // no cursor drawn while selected
    typeText(&a, "20");
    try tst.expectEqualStrings("20", a.edit.?.text.slice());
    try tst.expect(!a.edit.?.all_selected);
    a.event(.{ .edit_key = .cancel });
    a.beginEdit(.{ .num = .cells_per_page });
    a.event(.{ .edit_key = .backspace });
    try tst.expectEqualStrings("", a.edit.?.text.slice());
    a.event(.{ .edit_key = .cancel });
    a.beginEdit(.{ .num = .cells_per_page });
    a.event(.{ .edit_key = .left }); // the cursor at the start, the value kept
    typeText(&a, "1");
    try tst.expect(
        std.mem.startsWith(u8, a.edit.?.text.slice(), "1") and std.mem.endsWith(
            u8,
            a.edit.?.text.slice(),
            old,
        ),
    );
    a.event(.{ .edit_key = .cancel });
    a.beginEdit(.{ .num = .cells_per_page });
    a.event(.{ .edit_key = .right }); // the cursor at the end
    typeText(&a, "0");
    try tst.expect(
        std.mem.startsWith(u8, a.edit.?.text.slice(), old) and a.edit.?.text.len == old.len + 1,
    );
    a.edit.?.text.set("12");
    a.edit.?.cursor = 1;
    a.event(.{ .text = '3' });
    try tst.expectEqualStrings("132", a.edit.?.text.slice());
    a.event(.{ .edit_key = .cancel });
    a.ann_title.set("ab");
    a.beginEdit(.title);
    try tst.expect(!a.edit.?.all_selected);
    typeText(&a, "c");
    try tst.expectEqualStrings("abc", a.edit.?.text.slice());
}

// `testVolume` with another value pattern (another data range) and a voxel size
fn testVolume2(buf: []u8, nx: u32, ny: u32, nz: u32, scale: i16) niio.Volume {
    for (0..@as(usize, nx) * ny * nz) |i| std.mem.writeInt(
        i16,
        buf[i * 2 ..][0..2],
        @as(i16, @intCast((i * 13) % 97)) * scale,
        .little,
    );
    return .{ .dtype = .i16, .ndim = 3, .shape = .{ nx, ny, nz, 1, 1, 1, 1 }, .data = buf };
}

var grid_b0: [16 * 14 * 12 * 2]u8 = undefined;
var grid_b1: [20 * 18 * 10 * 2]u8 = undefined;

// 16x14x12, and 20x18x10 with another data range; shared buffers, like `small`
fn gridVolumes() [2]niio.Volume {
    return .{ testVolume(&grid_b0, 16, 14, 12), testVolume2(&grid_b1, 20, 18, 10, 10) };
}

// `a` (opened on `gridVolumes()[0]`) becomes a grid of two cells, layout c|s|a
fn addGridCell(a: *App) !void {
    try tst.expect(a.setLayout("c|s|a"));
    try tst.expectEqual(@as(u8, 1), try a.addCell(gridVolumes()[1], null));
    a.setCellTitle(1, "/d/second.nii");
    _ = try a.draw();
}

test "grid: two stacked cells, each its own window; a click focuses one, the other follows its position" {
    var a = try testApp(tst.allocator, gridVolumes()[0], null, 900, 700);
    defer a.deinit();
    try addGridCell(&a);
    try tst.expectEqual(@as(usize, 6), a.panelCount());
    try tst.expectEqual(@as(u32, 2), a.gridShape().rows);
    try tst.expect(a.panelRect(3).y >= a.panelRect(0).y + a.panelRect(0).h);
    try tst.expect(a.currentView().cells.items[1].win.hi > a.liveCell().win.hi * 2);
    const r = a.panelRect(3);
    clickAt(&a, r.x + r.w / 4, r.y + r.h / 3);
    try tst.expectEqual(@as(u8, 1), a.currentView().live);
    try tst.expectEqualStrings("/d/second.nii", a.liveCell().title.slice());
    _ = try a.draw();
    try tst.expectEqual(@as(u8, 1), a.currentView().live);
    const sys = a.coord_sys;
    const c_live = nv.coords.toCoords(a.liveCell().geom.canonicalAffine(), sys, a.liveCell().pos);
    const c_other = nv.coords.toCoords(
        a.currentView().cells.items[0].geom.canonicalAffine(),
        sys,
        a.currentView().cells.items[0].pos,
    );
    for (0..3) |i| try tst.expect(
        @abs(c_live[i] - c_other[i]) <= 0.5 or a.currentView().cells.items[0].pos[i] == 0 or
            a.currentView().cells.items[0].pos[i] + 1 == a.currentView().cells.items[0].geom.canonicalShape()[i],
    );
}

test "grid: percentiles give every image its own window, a typed window is the same everywhere" {
    const v0 = gridVolumes()[0];
    var a = try testApp(tst.allocator, v0, null, 900, 700);
    defer a.deinit();
    try addGridCell(&a);
    a.focusPanel(a.layout.count); // the second cell has the UI: the first is not the live one
    a.perform(.{ .q_step = .{ .layer = .base, .hi = true, .d = -9 } });
    _ = try a.draw();
    const q = a.q.?;
    const w0 = window.resolve(
        v0,
        .{ .quantiles = .{ .lo = @as(f64, q[0]) / 100, .hi = @as(f64, q[1]) / 100 } },
    );
    try tst.expectEqual(w0.hi, a.currentView().cells.items[0].win.hi);
    a.setLayerWindow(.base, .{ .lo = 3, .hi = 30 }, null);
    _ = try a.draw();
    try tst.expectEqual(@as(f32, 30), a.currentView().cells.items[0].win.hi);
}

test "grid: an overlay layer covers every cell (own volumes, the live cell's style); removed everywhere" {
    var b2: [16 * 14 * 12 * 2]u8 = undefined;
    var a = try testApp(tst.allocator, gridVolumes()[0], null, 900, 700);
    defer a.deinit();
    try addGridCell(&a);
    a.focusPanel(a.layout.count);
    const slot = try a.addOverlay(gridVolumes()[1], null);
    try a.setCellOverlay(slot, 0, testVolume(&b2, 16, 14, 12), null);
    a.setCellOverlayName(slot, 0, "/d/mask0.nii");
    a.overlayOp(slot, .cmap_next);
    _ = try a.draw();
    const o0 = a.currentView().cells.items[0].overlays[slot].?;
    try tst.expectEqual(a.liveCell().overlays[slot].?.style.cmap, o0.style.cmap);
    try tst.expectEqual(@intFromPtr(&b2), @intFromPtr(o0.geom.vol.data.ptr));
    try tst.expectEqualStrings("/d/mask0.nii", o0.name.slice());
    a.overlayOp(slot, .remove);
    try tst.expect(
        a.currentView().cells.items[0].overlays[slot] == null and a.liveCell().overlays[slot] == null,
    );
}

test "grid: pages of `cells_per_page` images, turned by keys and the arrows at the bottom right" {
    var a = try testApp(tst.allocator, gridVolumes()[0], null, 900, 700);
    defer a.deinit();
    try addGridCell(&a);
    a.focusPanel(a.layout.count);
    a.setNumSetting(.cells_per_page, 1);
    _ = try a.draw();
    try tst.expectEqual(@as(usize, 3), a.panelCount());
    try tst.expectEqual(@as(u8, 0), a.currentView().live);
    try tst.expectEqual(@as(u32, 2), a.pages());
    _ = try a.draw();
    const before = try tst.allocator.dupe(u8, try a.draw());
    defer tst.allocator.free(before);
    a.event(.{ .key = .page_next });
    try tst.expectEqual(@as(u32, 1), a.currentView().page);
    try tst.expectEqual(@as(u8, 1), a.currentView().live);
    _ = try a.draw();
    try tst.expectEqual(@as(usize, 3), a.panelCount());
    try tst.expectEqual(@as(u8, 1), a.first());
    try tst.expectEqual(
        @intFromPtr(a.currentView().cells.items[1].geom.vol.data.ptr),
        @intFromPtr(a.liveCell().geom.vol.data.ptr),
    );
    try tst.expect(a.panelRect(0).w > 0);
    a.event(.{ .key = .page_next }); // the last page stays
    try tst.expectEqual(@as(u32, 1), a.currentView().page);
    a.event(.{ .key = .page_prev });
    try tst.expectEqual(@as(u8, 0), a.currentView().live);
    try tst.expectEqualSlices(u8, before, try a.draw());
    try tst.expect(a.bottomBarH() > 0);
    const pg = a.pageRects();
    clickAt(&a, pg[1].x + pg[1].w / 2, pg[1].y + pg[1].h / 2);
    try tst.expectEqual(@as(u32, 1), a.currentView().page);
    clickAt(&a, pg[0].x + pg[0].w / 2, pg[0].y + pg[0].h / 2);
    try tst.expectEqual(@as(u32, 0), a.currentView().page);
    a.event(.{ .key = .page_next });
    a.setNumSetting(.cells_per_page, 3);
    _ = try a.draw();
    try tst.expectEqual(@as(u8, 2), a.shownCells());
    try tst.expectEqual(@as(u8, 0), a.first());
}

test "grid: a double click shows one image alone, paged one by one; back arrow and Escape restore the grid" {
    var a = try testApp(tst.allocator, gridVolumes()[0], null, 900, 700);
    defer a.deinit();
    try addGridCell(&a);
    const r1 = a.panelRect(a.layout.count); // the first panel of cell 1
    const x1 = r1.x + r1.w / 4; // off the crosshair: the first click moves it
    const y1 = r1.y + r1.h / 4;
    try tst.expectEqual(@as(u8, 0), a.currentView().live);
    const pos0 = a.liveCell().pos; // cell 0's: where the crosshair is before the double click
    clickAt(&a, x1, y1);
    try tst.expect(!a.currentView().solo);
    try tst.expect(!std.mem.eql(u32, &pos0, &a.liveCell().pos));
    a.event(.{ .pointer_down = .{ .x = @intCast(x1), .y = @intCast(y1), .double = true } });
    a.event(.pointer_up);
    try tst.expect(a.currentView().solo);
    try tst.expectEqual(@as(u8, 1), a.currentView().live);
    _ = try a.draw();
    try tst.expectEqualSlices(u32, &pos0, &a.currentView().cells.items[0].pos);
    try tst.expectEqual(@as(u8, 1), a.currentView().live);
    try tst.expectEqual(@as(u8, 1), a.shownCells());
    try tst.expectEqual(@as(u32, 2), a.pages());
    try tst.expectEqual(@as(u32, 1), a.currentView().page);
    _ = try a.draw();
    a.event(.{ .key = .page_prev }); // , and . step through the images one by one
    try tst.expectEqual(@as(u8, 0), a.currentView().live);
    try tst.expect(a.currentView().solo);
    _ = try a.draw();
    clickRect(&a, a.backRect());
    try tst.expect(!a.currentView().solo);
    try tst.expectEqual(@as(u8, 2), a.shownCells());
    try tst.expectEqual(@as(u8, 0), a.currentView().live);
    clickAt(&a, x1, y1);
    try tst.expect(!a.currentView().solo);
    a.event(.{ .pointer_down = .{ .x = @intCast(x1), .y = @intCast(y1), .double = true } });
    a.event(.pointer_up);
    try tst.expect(a.currentView().solo);
    try tst.expectEqual(input.KeyResult.handled, a.keyDown("Escape", .{}));
    try tst.expect(!a.currentView().solo);
    try tst.expectEqual(@as(u8, 1), a.currentView().live);
    try a.setVolume(gridVolumes()[1], null);
    try tst.expectEqual(@as(u8, 1), a.currentView().nCells());
}

test "grid: cached drawing equals a full repaint after events; number of rows; picture of all cells" {
    var b0: [16 * 14 * 12 * 2]u8 = undefined;
    var b1: [20 * 18 * 10 * 2]u8 = undefined;
    const v0 = testVolume(&b0, 16, 14, 12);
    var a = try testApp(tst.allocator, v0, null, 500, 400);
    defer a.deinit();
    _ = try a.addCell(testVolume2(&b1, 20, 18, 10, 3), null);
    _ = try a.addCell(v0, null);
    a.ann_title.set("T");
    a.ann.cbar = .right;
    a.ann.cbar_pad = true;
    _ = try a.draw();
    const r4 = a.panelRect(4);
    const events = [_]Event{
        .{ .pointer_move = .{ .x = @intCast(r4.x + 2), .y = @intCast(r4.y + 2) } }, .{ .wheel = 1 },
        .{ .pointer_down = .{ .x = @intCast(r4.x + 5), .y = @intCast(r4.y + 5) } }, .pointer_up,
        .{ .key = .cmap_next },
        .{
            .key = .toggle_equalize,
        },
        .{ .key = .cycle_layout },
        .{
            .resize = .{ .w = 560, .h = 420 },
        },
        .{ .pointer_move = .{ .x = 450, .y = 100 } },
        .{
            .key = .toggle_radiological,
        },
    };
    for (events) |e| {
        a.event(e);
        try expectCachedEqualsFull(&a);
    }
    try clickLabel(&a, "Main", 0);
    for (0..3) |_| try clickOn(&a, .{ .row = "Rows (0 = auto)", .label = "+" });
    try tst.expectEqual(@as(u32, 3), a.gridShape().rows);
    try tst.expectEqual(@as(u32, 1), a.gridShape().cols);
    _ = try a.draw();
    const pic = try a.picture(tst.allocator, false);
    defer tst.allocator.free(pic.rgba);
    const top = a.computeGrid().image[0];
    const bottom = a.computeGrid().image[2];
    try tst.expect(pic.h >= bottom.y + bottom.h - top.y);
    const sv = try a.pictureSvg(tst.allocator);
    defer tst.allocator.free(sv);
    try tst.expectEqual(@as(usize, 4), std.mem.count(u8, sv, "<svg"));
    const text = try a.configText(tst.allocator);
    defer tst.allocator.free(text);
    a.nrows = 0;
    a.cells_per_page = 2;
    try a.applyConfig(text);
    try tst.expectEqual(@as(u32, 0), a.nrows);
    try tst.expectEqual(@as(u32, 2), a.cells_per_page);
}

test "grid: a cell added after an overlay layer has the layer; focusing it keeps the layer everywhere" {
    var b0: [16 * 14 * 12 * 2]u8 = undefined;
    var b1: [20 * 18 * 10 * 2]u8 = undefined;
    const v0 = testVolume(&b0, 16, 14, 12);
    const v1 = testVolume2(&b1, 20, 18, 10, 3);
    var a = try testApp(tst.allocator, v0, null, 1200, 800);
    defer a.deinit();
    const slot = try a.addOverlay(v1, null);
    _ = try a.draw();
    const k = try a.addCell(v1, null);
    _ = try a.draw();
    a.focusPanel(@as(usize, k) * a.layout.count);
    _ = try a.draw();
    try tst.expect(a.liveCell().overlays[slot] != null);
    try tst.expect(a.currentView().cells.items[0].overlays[slot] != null);
    try clickLabel(&a, "Overlay", 0);
    try clickLabel(&a, "Clear overlays", 0);
    try tst.expectEqual(@as(?u8, null), a.currentView().active_overlay);
    try tst.expect(a.currentView().cells.items[0].overlays[slot] == null);
}

test "the Python app's keys: arrows move the planes, Shift+Down/Up the frame" {
    var buf: [8 * 6 * 4 * 3 * 2]u8 = undefined;
    for (0..8 * 6 * 4 * 3) |i| std.mem.writeInt(
        i16,
        buf[i * 2 ..][0..2],
        @intCast(i % 97),
        .little,
    );
    const vol: niio.Volume = .{
        .dtype = .i16,
        .ndim = 4,
        .shape = .{ 8, 6, 4, 3, 1, 1, 1 },
        .data = &buf,
    };
    var a = try testApp(tst.allocator, vol, null, 600, 400);
    defer a.deinit();
    try tst.expectEqualStrings("s|c/a", a.layout_text.slice());
    const p0 = a.liveCell().pos;
    for ([_]struct { []const u8, bool }{
        .{ "ArrowRight", false }, .{ "ArrowLeft", true },  .{ "ArrowUp", false },
        .{ "ArrowUp", false },    .{ "ArrowDown", false }, .{ "ArrowUp", true },
    }) |k|
        _ = a.keyDown(k[0], .{ .shift = k[1] });
    try tst.expectEqual(p0[0] + 1, a.liveCell().pos[0]);
    try tst.expectEqual(p0[1] - 1, a.liveCell().pos[1]);
    try tst.expectEqual(p0[2], a.liveCell().pos[2]); // up, up (clamped at the last of 4), down
    try tst.expectEqual(@as(u32, 1), a.liveCell().frame);
    for (0..20) |_| _ = a.keyDown("ArrowLeft", .{}); // sagittal down: clamped at the first slice
    try tst.expectEqual(@as(u32, 0), a.liveCell().pos[0]);
}

test "grid: cells packed without gaps, the grid centred in the panel area" {
    var b0: [16 * 14 * 12 * 2]u8 = undefined;
    var b1: [20 * 18 * 10 * 2]u8 = undefined;
    var a = try testApp(tst.allocator, testVolume(&b0, 16, 14, 12), null, 900, 700);
    defer a.deinit();
    try tst.expect(a.setLayout("c|s|a"));
    _ = try a.addCell(testVolume2(&b1, 20, 18, 10, 10), null);
    a.ann.cbar = null;
    a.nrows = 1; // side by side, in a wide panel area: the grid is limited by the height
    _ = try a.draw();
    try tst.expectEqual(a.panelRect(2).x + a.panelRect(2).w, a.panelRect(3).x);
    a.ann.cbar = .right; // a vertical colour bar's padding: exactly that far apart
    a.ann.cbar_pad = true;
    _ = try a.draw();
    try tst.expect(a.padding() > 0);
    try tst.expectEqual(a.panelRect(2).x + a.panelRect(2).w + a.padding(), a.panelRect(3).x);
    a.ann.cbar = null;
    a.nrows = 2; // one above the other
    _ = try a.draw();
    try tst.expectEqual(a.panelRect(0).y + a.panelRect(0).h, a.panelRect(3).y);
    const pic = a.computeGrid().image[0].join(a.computeGrid().image[1]);
    const mid_x = a.sidebarW() + a.viewAreaW() / 2;
    try tst.expect(@abs(@as(i64, pic.x + pic.w / 2) - mid_x) <= 1);
}

test "keyDown: the bindings, editing, Escape and quit" {
    var a = try testApp(tst.allocator, small(), null, 400, 300);
    defer a.deinit();
    const r0 = a.radiological;
    try tst.expectEqual(input.KeyResult.handled, a.keyDown("r", .{}));
    try tst.expect(a.radiological != r0);
    const z = a.liveCell().pos[2];
    _ = a.keyDown("ArrowUp", .{});
    try tst.expectEqual(z + 1, a.liveCell().pos[2]);
    _ = a.keyDown("ArrowUp", .{ .shift = true });
    try tst.expectEqual(z + 1, a.liveCell().pos[2]);
    const m = a.menu;
    _ = a.keyDown("B", .{ .ctrl = true, .shift = true });
    try tst.expect(a.menu != m);
    try tst.expectEqual(input.KeyResult.ignored, a.keyDown("b", .{}));
    _ = a.keyDown("o", .{});
    try tst.expect(a.takeRequest().? == .add_overlay);
    _ = a.keyDown(" ", .{});
    try tst.expect(a.overlays_hidden);
    a.event(.{ .peek = false });
    a.beginEdit(.title);
    for ("rq") |c| _ = a.keyDown(&.{c}, .{});
    _ = a.keyDown("ArrowLeft", .{});
    _ = a.keyDown("x", .{});
    try tst.expectEqualStrings("rxq", a.edit.?.text.slice());
    try tst.expectEqual(input.KeyResult.handled, a.keyDown("Escape", .{}));
    try tst.expect(a.edit == null);
    try tst.expectEqual(input.KeyResult.quit, a.keyDown("Escape", .{}));
    try tst.expectEqual(input.KeyResult.quit, a.keyDown("q", .{}));
}

test "volume owners: released when a layer or cell is gone or replaced, passed on while another cell shows the volume" {
    var b0: [6 * 5 * 4 * 2]u8 = undefined;
    var b1: [6 * 5 * 4 * 2]u8 = undefined;
    var b2: [6 * 5 * 4 * 2]u8 = undefined;
    const v0 = testVolume(&b0, 6, 5, 4);
    var cell: Count = .{};
    var layer: Count = .{};
    var own: Count = .{};
    var a = try testApp(tst.allocator, v0, null, 400, 300);
    _ = try a.addCell(testVolume(&b1, 6, 5, 4), cell.owner());
    const slot = try a.addOverlay(testVolume(&b2, 6, 5, 4), layer.owner());
    try a.setCellOverlay(slot, 0, v0, own.owner());
    try tst.expectEqual(@as(u32, 0), layer.n);
    try a.setCellOverlay(slot, 1, v0, null); // now nobody shows it
    try tst.expectEqual(@as(u32, 1), layer.n);
    a.removeOverlay(slot);
    try tst.expectEqual(@as(u32, 1), own.n);
    try a.setCellOverlay(slot, 1, v0, own.owner()); // no such layer: released at once
    try tst.expectEqual(@as(u32, 2), own.n);
    try tst.expectEqual(@as(u32, 0), cell.n);
    try a.setVolume(v0, null); // one cell again
    try tst.expectEqual(@as(u32, 1), cell.n);
    _ = try a.addCell(testVolume(&b1, 6, 5, 4), cell.owner());
    a.deinit();
    try tst.expectEqual(@as(u32, 2), cell.n);
}

test "volume owners: the base cell's, kept for another of its volumes; repeats of the base hold nothing" {
    var b0: [6 * 5 * 4 * 2]u8 = undefined;
    var b1: [8 * 6 * 4 * 2]u8 = undefined;
    const v0 = testVolume(&b0, 6, 5, 4);
    const v1 = testVolume(&b1, 8, 6, 4);
    var base: Count = .{};
    var next: Count = .{};
    var a = try testApp(tst.allocator, v0, base.owner(), 400, 300);
    a.setCellTitle(0, "dir/base.nii");
    try tst.expectEqual(@as(?*anyopaque, &base), a.baseOwner().?.ptr);
    try a.setVolume(v1, base.owner());
    try tst.expectEqual(@as(u32, 0), base.n);
    try tst.expectEqual(@as(u64, 8), a.liveCell().geom.vol.shape[0]);
    try tst.expectEqual(@as(u8, 1), try a.repeatBase());
    try tst.expectEqual(@as(u8, 2), try a.repeatBase());
    try tst.expect(
        a.currentView().cells.items[2].geom.vol.data.ptr == v1.data.ptr and
            a.currentView().cells.items[2].owner == null,
    );
    try tst.expectEqualStrings("dir/base.nii", a.currentView().cells.items[2].title.slice());
    try a.setVolume(v0, next.owner());
    try tst.expectEqual(@as(u32, 1), base.n);
    try tst.expectEqual(@as(u8, 1), a.currentView().nCells());
    a.deinit();
    try tst.expectEqual(@as(u32, 1), next.n);
    try tst.expectEqual(@as(u32, 1), base.n);
}

// the voxel of `a`'s live cell at the coordinates of voxel `pos` of cell `from`
fn samePos(a: *const App, from: *const app_mod.Cell, pos: [3]u32) [3]u32 {
    const c = a.liveCell();
    const co = nv.coords.toCoords(from.geom.canonicalAffine(), a.coord_sys, pos);
    return nv.coords.toIndex(c.geom.canonicalAffine(), c.geom.canonicalShape(), a.coord_sys, co);
}

test "views: each its own images, parked while another is shown; the position, window rule and settings carry over" {
    var b0: [16 * 14 * 12 * 2]u8 = undefined;
    var b1: [16 * 14 * 12 * 2]u8 = undefined;
    var b2: [20 * 18 * 10 * 2]u8 = undefined;
    var b3: [16 * 14 * 12 * 2]u8 = undefined;
    var base: Count = .{};
    var cell: Count = .{};
    var layer: Count = .{};
    var other: Count = .{};
    var a = try testApp(tst.allocator, testVolume(&b0, 16, 14, 12), base.owner(), 900, 700);
    defer a.deinit();
    _ = try a.addCell(testVolume2(&b1, 16, 14, 12, 3), cell.owner());
    const slot = try a.addOverlay(testVolume(&b3, 16, 14, 12), layer.owner());
    a.liveCell().pos = .{ 3, 4, 5 };
    a.setLayerWindow(.base, .{ .lo = 10, .hi = 20 }, null);
    _ = try a.draw();
    try tst.expect(!a.viewsUsed());

    // view 2 starts empty (the start screen); view 1 is parked
    try tst.expectEqual(input.KeyResult.handled, a.keyDown("2", .{}));
    try tst.expectEqual(@as(u8, 1), a.view_index);
    try tst.expect(a.viewsUsed() and a.isEmpty());
    try tst.expect(a.baseOwner() == null and a.currentView().active_overlay == null);
    try tst.expectEqual(@as(u32, 0), base.n + cell.n + layer.n);
    _ = try a.draw();

    // its first image, view 1 stays parked
    try a.setVolume(testVolume2(&b2, 20, 18, 10, 2), other.owner());
    try tst.expect(a.liveCell().overlays[slot] == null);
    try tst.expectEqual(@as(?*anyopaque, &other), a.baseOwner().?.ptr);
    try tst.expectEqual(@as(u32, 0), base.n + cell.n + layer.n);
    a.liveCell().pos = .{ 19, 2, 9 };
    _ = try a.draw();

    // view 1's grid and overlay layer as they were, at view 2's position (clamped)
    try tst.expectEqual(input.KeyResult.handled, a.keyDown("1", .{}));
    try tst.expectEqual(@as(u8, 0), a.view_index);
    try tst.expectEqual(@as(u8, 2), a.currentView().nCells());
    try tst.expectEqual(@as(?*anyopaque, &base), a.baseOwner().?.ptr);
    try tst.expect(a.liveCell().overlays[slot] != null and a.currentView().active_overlay == slot);
    try tst.expectEqual([3]u32{ 15, 2, 9 }, a.liveCell().pos);
    _ = try a.draw();
    try tst.expectEqual([3]u32{ 15, 2, 9 }, a.currentView().cells.items[1].pos);
    try a.switchView(1); // view 2 as left
    try tst.expectEqual(@as(?*anyopaque, &other), a.baseOwner().?.ptr);
    try a.switchView(app_mod.n_views); // no such view: nothing happens
    try tst.expectEqual(@as(u8, 1), a.view_index);

    // the other view's cells sort their values when shown; off frees them in every view
    a.setEqualize(true);
    try a.switchView(0);
    try tst.expect(a.liveCell().sorted != null);
    a.setEqualize(false);
    try tst.expect(a.liveCell().sorted == null and a.views[1].?.cells.items[0].sorted == null);
    _ = try a.draw();
}

test "views: the floating view button flips; the bottom bar has a button per view once a second one was shown" {
    var a = try testApp(tst.allocator, small(), null, 900, 700);
    defer a.deinit();
    a.setCellTitle(0, "dir/a.nii");
    _ = try a.draw();
    try tst.expectEqual(a.width - a.dp(6), a.pageRects()[1].x + a.pageRects()[1].w);
    clickRect(&a, a.floatRect(.view));
    try tst.expectEqual(@as(u8, 1), a.view_index);
    try tst.expect(a.isEmpty());
    _ = try a.draw();
    clickRect(&a, a.floatRect(.view)); // the start screen's way back
    try tst.expectEqual(@as(u8, 0), a.view_index);
    clickRect(&a, a.floatRect(.view));
    try tst.expectEqual(@as(u8, 1), a.view_index);
    try a.setVolume(small(), null); // the bar and its view buttons need an image
    _ = try a.draw();
    const vr = a.viewRects();
    try tst.expectEqual(a.width - a.dp(6), vr[app_mod.n_views - 1].x + vr[app_mod.n_views - 1].w);
    try tst.expect(a.pageRects()[1].x + a.pageRects()[1].w < vr[0].x);
    clickRect(&a, vr[0]);
    try tst.expectEqual(@as(u8, 0), a.view_index);
    try tst.expectEqualStrings("dir/a.nii", a.liveCell().title.slice());
    _ = try a.draw();
    try tst.expectEqualDeep(vr, a.viewRects());
    clickRect(&a, a.viewRects()[0]); // the view shown: nothing changes
    try tst.expectEqual(@as(u8, 0), a.view_index);
    clickRect(&a, a.floatRect(.view)); // the floating button flips again
    try tst.expectEqual(@as(u8, 1), a.view_index);
    _ = try a.draw();
}

test "holding -/+ repeats its step, 10 at a time after a while; pauses off the button, stops on release" {
    var a = try testApp(tst.allocator, small(), null, 800, 1200);
    defer a.deinit();
    try clickLabel(&a, "Annotate", 0);
    a.ann.fontsize = 10;
    const r = collect(&a).onRow(.{ .row = "Fontsize", .label = "+" }) orelse return error.NoSuchControl;
    const x: i32 = @intCast(r.x + r.w / 2);
    const y: i32 = @intCast(r.y + r.h / 2);
    try tst.expectEqual(@as(?u32, null), a.repeatDelay());
    a.event(.{ .pointer_down = .{ .x = x, .y = y } });
    try tst.expectEqual(@as(u32, 11), a.ann.fontsize); // the press steps once
    try tst.expectEqual(@as(?u32, input.repeat_first_ms), a.repeatDelay());
    a.event(.repeat);
    try tst.expectEqual(@as(u32, 12), a.ann.fontsize);
    try tst.expectEqual(@as(?u32, input.repeat_ms), a.repeatDelay());
    a.event(.{ .pointer_move = .{ .x = 0, .y = 0 } }); // off the button: no steps
    a.event(.repeat);
    try tst.expectEqual(@as(u32, 12), a.ann.fontsize);
    a.event(.{ .pointer_move = .{ .x = x, .y = y } });
    for (0..19) |_| a.event(.repeat); // 20 repeats in all at one step
    try tst.expectEqual(@as(u32, 31), a.ann.fontsize);
    a.event(.repeat);
    try tst.expectEqual(@as(u32, 41), a.ann.fontsize); // then 10 steps each
    a.event(.pointer_up);
    try tst.expectEqual(@as(?u32, null), a.repeatDelay());
    a.event(.repeat);
    try tst.expectEqual(@as(u32, 41), a.ann.fontsize);
    try clickLabel(&a, "Main", 0);
    a.event(.{ .pointer_down = .{ .x = 0, .y = 0 } });
    try tst.expectEqual(@as(?u32, null), a.repeatDelay());
}

test "start screen: no image, Open and a button per template; only opening works, a drop opens the image" {
    var a = try App.initEmpty(tst.allocator, 900, 700);
    defer a.deinit();
    a.menu = true; // hidden all the same
    const lib = [_][]const u8{ "T1", "ch2", "mni152" };
    a.setLibrary(&lib, &lib);
    try tst.expect(a.isEmpty() and a.sidebarW() == 0 and a.baseOwner() == null);
    _ = try a.draw();
    const p = a.startPanelRect();
    clickAt(&a, p.x + p.w / 2, p.y + a.dp(app_mod.start_open_h) / 2);
    try tst.expectEqual(app_mod.Request.open_file, a.takeRequest().?);
    const bw = p.w / 3;
    clickAt(&a, p.x + p.w - bw / 2, p.y + p.h - a.dp(app_mod.row_h) / 2);
    try tst.expectEqual(app_mod.Request{ .open_template = 2 }, a.takeRequest().?);
    // keys and gestures that need an image do nothing
    for ([_][]const u8{ "e", "m", "x", "o", "p", "ArrowUp", "," }) |k| _ = a.keyDown(k, .{});
    a.event(.{ .wheel = 1 });
    a.event(.{ .pointer_down = .{ .x = 5, .y = 5, .right = true } });
    try tst.expect(a.takeRequest() == null and !a.equalize and a.cmap == .gray);
    a.drop(100, 100);
    try tst.expectEqual(app_mod.Request{ .drop = .image }, a.takeRequest().?);
    try tst.expect(a.drop_at == null);
    // the first image, also through `addCell`, ends it
    try tst.expectEqual(@as(u8, 0), try a.addCell(small(), null));
    try tst.expect(!a.isEmpty() and a.sidebarW() > 0);
    _ = try a.draw();
}

test "the sidebar starts closed and is kept in the config" {
    var a = try App.init(tst.allocator, small(), null, 900, 700);
    defer a.deinit();
    try tst.expect(!a.menu and a.sidebarW() == 0);
    _ = a.keyDown("p", .{});
    const text = try a.configText(tst.allocator);
    defer tst.allocator.free(text);
    try tst.expect(std.mem.indexOf(u8, text, "\"sidebar\": true") != null);
    var b = try App.init(tst.allocator, small(), null, 900, 700);
    defer b.deinit();
    try b.applyConfig(text);
    try tst.expect(b.menu);
    try b.applyConfig("{\"sidebar\": false}");
    try tst.expect(!b.menu);
}
