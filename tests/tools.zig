// `zig build bench -Doptimize=ReleaseFast` times `app.draw` at 3840x2160 on a 256^3 volume with an
// overlay. `zig-out/bin/tools shot out.png` draws the viewer with a synthetic volume into a PNG;
// options: --size WxH, --scale s, --tab name, --config file.json, --overlay (the volume again as an
// overlay), --grid n (n cells), --solo (the first alone), --pointer XxY, --export (the exported
// picture), --popup (the export popup)
const std = @import("std");
const niio = @import("niio");
const nv = @import("niftiview");
const nva = @import("niftiview_app");
const app = nva;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const what = if (args.len > 1) args[1] else "";
    if (std.mem.eql(u8, what, "bench")) return bench(init);
    if (std.mem.eql(u8, what, "shot")) return screenshot(init, args[1..]);
    std.debug.print("usage: tools bench | tools shot out.png [options]\n", .{});
    return error.Usage;
}

fn syntheticVolume(gpa: std.mem.Allocator, n: u32, salt: usize) !niio.Volume {
    const data = try gpa.alloc(u8, @as(usize, n) * n * n * 2);
    for (0..@as(usize, n) * n * n) |i| std.mem.writeInt(
        i16,
        data[i * 2 ..][0..2],
        @intCast((i * 7 + salt) % 1000),
        .little,
    );
    return .{ .dtype = .i16, .ndim = 3, .shape = .{ n, n, n, 1, 1, 1, 1 }, .data = data };
}

fn ms(io: std.Io, t0: std.Io.Timestamp) f64 {
    return @as(f64, @floatFromInt(t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds)) / 1e6;
}

fn bench(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    { // start-up on the placeholder volume: decode, then App.init + first draw at 1280x800
        var t = std.Io.Clock.awake.now(io);
        const l = try nva.placeholder(gpa);
        defer l.deinit(gpa);
        const t_dec = ms(io, t);
        t = std.Io.Clock.awake.now(io);
        var a = try app.App.init(gpa, l.volume, null, 1280, 800);
        defer a.deinit();
        const t_init = ms(io, t);
        t = std.Io.Clock.awake.now(io);
        _ = try a.draw();
        var out: [512]u8 = undefined;
        var w = std.Io.File.stdout().writer(io, &out);
        try w.interface.print(
            "placeholder: decode {d:.1} ms, App.init {d:.1} ms, first draw {d:.1} ms\n",
            .{ t_dec, t_init, ms(io, t) },
        );
        try w.interface.flush();
    }
    const vol = try syntheticVolume(gpa, 256, 0);
    defer gpa.free(vol.data);
    const ov = try syntheticVolume(gpa, 256, 3);
    defer gpa.free(ov.data);
    var a = try app.App.init(gpa, vol, null, 3840, 2160);
    defer a.deinit();
    a.scratch.rs.io = io; // as in the GUI: the resize runs in bands on the worker threads
    _ = try a.addOverlay(ov, null);
    var out: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &out);
    const o = &w.interface;
    try o.print("3840x2160, 256^3 i16 + overlay, layout {s}\n", .{a.layout_text.slice()});

    const reps = 20;
    var t0 = std.Io.Clock.awake.now(io);
    _ = try a.draw();
    try o.print("first draw (everything):            {d:8.2} ms\n", .{ms(io, t0)});

    t0 = std.Io.Clock.awake.now(io);
    for (0..reps) |_| {
        a.event(.{ .key = .toggle_crosshair });
        a.event(.{ .key = .toggle_crosshair });
        a.cache.global_sig +%= 1; // forces a full repaint
        _ = try a.draw();
    }
    try o.print("full redraw:                        {d:8.2} ms\n", .{ms(io, t0) / reps});

    _ = a.setLayout("c|s|a");
    t0 = std.Io.Clock.awake.now(io);
    for (0..reps) |_| {
        a.cache.global_sig +%= 1;
        _ = try a.draw();
    }
    try o.print("full redraw, layout c|s|a:          {d:8.2} ms\n", .{ms(io, t0) / reps});
    _ = a.setLayout(app.default_layout);
    _ = try a.draw();

    t0 = std.Io.Clock.awake.now(io);
    for (0..reps) |_| _ = try a.draw();
    try o.print("idle redraw (nothing changed):      {d:8.2} ms\n", .{ms(io, t0) / reps});

    // the sidebar's layout without drawing: what one pointer event or `draw` spends on laying out
    // the rows
    t0 = std.Io.Clock.awake.now(io);
    for (0..reps * 50) |_| {
        a.menu_scroll = @min(a.menu_scroll, a.menuScrollMax());
        a.event(.{ .pointer_move = .{ .x = 10, .y = 10 } });
        std.mem.doNotOptimizeAway(a.menuScrollMax());
    }
    try o.print("sidebar layout (no drawing):        {d:8.3} ms\n", .{ms(io, t0) / (reps * 50)});

    // the text is redrawn every frame: its cost at a fractional UI scale (glyph cache rebuilt once)
    a.event(.{ .ui_scale = 1.5 });
    t0 = std.Io.Clock.awake.now(io);
    _ = try a.draw();
    try o.print("UI scale 1 -> 1.5 (full repaint):   {d:8.2} ms\n", .{ms(io, t0)});
    t0 = std.Io.Clock.awake.now(io);
    for (0..reps) |_| _ = try a.draw();
    try o.print("idle redraw at UI scale 1.5:        {d:8.2} ms\n", .{ms(io, t0) / reps});
    a.event(.{ .ui_scale = 1 });
    _ = try a.draw();

    const pr = a.panelRect(0);
    a.event(
        .{ .pointer_move = .{ .x = @intCast(pr.x + pr.w / 2), .y = @intCast(pr.y + pr.h / 2) } },
    );
    _ = try a.draw();
    t0 = std.Io.Clock.awake.now(io);
    for (0..reps) |i| {
        a.event(.{ .wheel = if (i % 2 == 0) 1 else -1 });
        _ = try a.draw();
    }
    try o.print(
        "slice scroll (active panel):        {d:8.2} ms  ({d} rects)\n",
        .{ ms(io, t0) / reps, a.dirtyRects().len },
    );
    a.scratch.rs.io = null;
    t0 = std.Io.Clock.awake.now(io);
    for (0..reps) |i| {
        a.event(.{ .wheel = if (i % 2 == 0) 1 else -1 });
        _ = try a.draw();
    }
    try o.print("slice scroll, one thread:           {d:8.2} ms\n", .{ms(io, t0) / reps});
    a.scratch.rs.io = io;

    // annotations across panels: every panel repaints with them
    a.ann.header = true;
    a.ann.coordinates = true;
    a.ann.cbar = .right;
    a.ann.cbar_pad = true;
    a.ann_title.set("Subject 01");
    _ = try a.draw();
    t0 = std.Io.Clock.awake.now(io);
    for (0..reps) |i| {
        a.event(.{ .wheel = if (i % 2 == 0) 1 else -1 });
        _ = try a.draw();
    }
    try o.print(
        "slice scroll, annotations + bar:    {d:8.2} ms  ({d} rects)\n",
        .{ ms(io, t0) / reps, a.dirtyRects().len },
    );
    a.ann = .{ .crosshair = true };
    a.ann_title = .{};
    _ = try a.draw();

    t0 = std.Io.Clock.awake.now(io);
    for (0..reps) |i| {
        a.liveCell().win.hi -= if (i % 2 == 0) 5 else -5;
        _ = try a.draw();
    }
    try o.print("window change (all panels):         {d:8.2} ms\n", .{ms(io, t0) / reps});

    t0 = std.Io.Clock.awake.now(io);
    for (0..reps) |_| {
        a.event(.{ .key = .cmap_next });
        _ = try a.draw();
    }
    try o.print("colormap change (all panels):       {d:8.2} ms\n", .{ms(io, t0) / reps});

    // a repaint of all panels with each filter (crosshair drag / window change cost)
    for ([_]bool{ false, true }) |smooth| {
        a.smooth = smooth;
        _ = try a.draw();
        t0 = std.Io.Clock.awake.now(io);
        for (0..reps) |i| {
            a.liveCell().win.hi -= if (i % 2 == 0) 5 else -5;
            _ = try a.draw();
        }
        try o.print(
            "window change, interp {s:<9}:       {d:8.2} ms\n",
            .{ if (smooth) "lanczos3" else "nearest", ms(io, t0) / reps },
        );
    }

    // the palette-index path of `drawPanel`
    a.cmap = .gray;
    for (&a.liveCell().overlays) |*m| if (m.*) |*ovl| {
        ovl.visible = false;
    };
    a.share_gen += 1; // the other cells of the grid below too
    a.smooth = true;
    _ = try a.draw();
    t0 = std.Io.Clock.awake.now(io);
    for (0..reps) |i| {
        a.liveCell().win.hi -= if (i % 2 == 0) 5 else -5;
        _ = try a.draw();
    }
    try o.print("window change, gray, no overlay, lanczos3 : {d:8.2} ms\n", .{ms(io, t0) / reps});
    // the palette-index path, with and without the worker threads
    a.cmap = .turbo;
    _ = try a.draw();
    for ([_]?std.Io{ io, null }) |rio| {
        a.scratch.rs.io = rio;
        t0 = std.Io.Clock.awake.now(io);
        for (0..reps) |i| {
            a.liveCell().win.hi -= if (i % 2 == 0) 5 else -5;
            _ = try a.draw();
        }
        try o.print(
            "window change, turbo, no overlay, lanczos3{s}: {d:8.2} ms\n",
            .{ if (rio == null) ", one thread" else "", ms(io, t0) / reps },
        );
    }
    a.scratch.rs.io = io;
    a.cmap = .gray;

    // a grid of 4 cells: scrolling repaints the active panel of every cell (they share the
    // position)
    for (0..3) |_| _ = try a.addCell(vol, null);
    a.smooth = true;
    _ = try a.draw();
    const gr = a.panelRect(0);
    a.event(
        .{ .pointer_move = .{ .x = @intCast(gr.x + gr.w / 2), .y = @intCast(gr.y + gr.h / 2) } },
    );
    _ = try a.draw();
    t0 = std.Io.Clock.awake.now(io);
    for (0..reps) |i| {
        a.event(.{ .wheel = if (i % 2 == 0) 1 else -1 });
        _ = try a.draw();
    }
    try o.print(
        "grid of 4, slice scroll, gray:      {d:8.2} ms  ({d} rects)\n",
        .{ ms(io, t0) / reps, a.dirtyRects().len },
    );

    // the kernel alone: one 256x256 tile into a 1280x1280 and a 1000x700 area of a 4K framebuffer,
    // and a 256 -> 200 shrink
    const fbuf = try gpa.alloc(u8, 3840 * 2160 * 4);
    defer gpa.free(fbuf);
    const tile = try gpa.alloc(u8, 256 * 256 * 4);
    defer gpa.free(tile);
    for (tile, 0..) |*b, i| b.* = @truncate(i *% 2654435761 >> 13);
    var rs: nv.resample.Scratch = .{};
    defer rs.deinit(gpa);
    for ([_][2]u32{ .{ 1280, 1280 }, .{ 1000, 700 }, .{ 200, 200 } }) |d| {
        try nv.resample.resizeRgba(&rs, gpa, tile, 256, 256, fbuf, 3840 * 4, d[0], d[1], .lanczos3);
        t0 = std.Io.Clock.awake.now(io);
        for (0..reps) |_| try nv.resample.resizeRgba(
            &rs,
            gpa,
            tile,
            256,
            256,
            fbuf,
            3840 * 4,
            d[0],
            d[1],
            .lanczos3,
        );
        const t = ms(io, t0) / reps;
        try o.print(
            "resize 256x256 -> {d}x{d} lanczos3 :    {d:8.3} ms  ({d:.2} ns/px)\n",
            .{ d[0], d[1], t, t * 1e6 / @as(f64, @floatFromInt(d[0] * d[1])) },
        );
        const pal = nv.colormap.Colormap.turbo.ramp().?;
        try nv.resample.resizeIndexed(
            &rs,
            gpa,
            tile[0 .. 256 * 256],
            256,
            256,
            fbuf,
            3840 * 4,
            d[0],
            d[1],
            pal,
            .lanczos3,
        );
        t0 = std.Io.Clock.awake.now(io);
        for (0..reps) |_| try nv.resample.resizeIndexed(
            &rs,
            gpa,
            tile[0 .. 256 * 256],
            256,
            256,
            fbuf,
            3840 * 4,
            d[0],
            d[1],
            pal,
            .lanczos3,
        );
        const tg = ms(io, t0) / reps;
        try o.print(
            "  index tile (1 byte/px)   lanczos3 :    {d:8.3} ms  ({d:.2} ns/px)\n",
            .{ tg, tg * 1e6 / @as(f64, @floatFromInt(d[0] * d[1])) },
        );
    }
    // the floor: just storing the pixels
    t0 = std.Io.Clock.awake.now(io);
    for (0..reps) |_| for (0..1280) |y| @memset(fbuf[y * 3840 * 4 ..][0 .. 1280 * 4], @truncate(y));
    try o.print("store only 1280x1280 RGBA:             {d:8.3} ms\n", .{ms(io, t0) / reps});
    try o.flush();
}

fn screenshot(init: std.process.Init, args: []const []const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    // `shot --help` would write a file named --help
    if (args.len < 2 or args[1][0] == '-') return error.Usage;
    var w: u32 = 2560;
    var h: u32 = 1600;
    var scale: f32 = 2;
    var tab: app.Tab = .main;
    var config: ?[]const u8 = null;
    var overlay = false;
    var grid: u32 = 1;
    var exported = false;
    var popup = false;
    var solo = false;
    var pointer: ?[2]i32 = null;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const next = if (i + 1 < args.len) args[i + 1] else "";
        if (std.mem.eql(u8, a, "--size")) {
            var it = std.mem.splitScalar(u8, next, 'x');
            w = try std.fmt.parseInt(u32, it.next() orelse "", 10);
            h = try std.fmt.parseInt(u32, it.next() orelse "", 10);
            i += 1;
        } else if (std.mem.eql(u8, a, "--scale")) {
            scale = try std.fmt.parseFloat(f32, next);
            i += 1;
        } else if (std.mem.eql(u8, a, "--tab")) {
            tab = std.meta.stringToEnum(app.Tab, next) orelse return error.Usage;
            i += 1;
        } else if (std.mem.eql(u8, a, "--config")) {
            config = try std.Io.Dir.cwd().readFileAlloc(
                io,
                next,
                init.arena.allocator(),
                .limited(1 << 20),
            );
            i += 1;
        } else if (std.mem.eql(u8, a, "--grid")) {
            grid = std.fmt.parseInt(u32, next, 10) catch return error.Usage;
            i += 1;
        } else if (std.mem.eql(u8, a, "--overlay")) {
            overlay = true;
        } else if (std.mem.eql(u8, a, "--export")) {
            exported = true;
        } else if (std.mem.eql(u8, a, "--solo")) {
            solo = true;
        } else if (std.mem.eql(u8, a, "--popup")) {
            popup = true;
        } else if (std.mem.eql(u8, a, "--pointer")) {
            var it = std.mem.splitScalar(u8, next, 'x');
            pointer = .{
                try std.fmt.parseInt(i32, it.next() orelse "", 10),
                try std.fmt.parseInt(i32, it.next() orelse "", 10),
            };
            i += 1;
        } else return error.Usage;
    }
    const l = try nva.placeholder(gpa);
    defer l.deinit(gpa);
    var a = try app.App.init(gpa, l.volume, null, w, h);
    defer a.deinit();
    a.setCellTitle(0, "/data/example/brain.nii.gz");
    for (1..grid) |k| { // the brain again in more cells (titles sub-02, ...)
        const c = try a.addCell(l.volume, null);
        var b: [64]u8 = undefined;
        a.setCellTitle(c, try std.fmt.bufPrint(&b, "/data/sub-{d:0>2}/brain.nii.gz", .{k + 1}));
    }
    if (overlay) {
        const s = try a.addOverlay(l.volume, null);
        a.setOverlayName(s, "/data/example/brain.nii.gz");
    }
    a.event(.{ .ui_scale = scale });
    a.tab = tab;
    if (config) |c| try a.applyConfig(c);
    const lib = [_][]const u8{ "mni152", "ch2", "T1" };
    a.setLibrary(&lib, &lib);
    if (pointer) |p| a.event(.{ .pointer_move = .{ .x = p[0], .y = p[1] } });
    a.exporter.open = popup;
    a.setSolo(solo);
    const fb = try a.draw();
    var buf: [4096]u8 = undefined;
    var f = try std.Io.Dir.cwd().createFile(io, args[1], .{});
    defer f.close(io);
    var fw = f.writer(io, &buf);
    if (exported) {
        const data = try a.picturePng(gpa);
        defer gpa.free(data);
        try fw.interface.writeAll(data);
    } else try nv.encode.writePng(gpa, &fw.interface, fb, w, h, null);
    try fw.interface.flush();
}
