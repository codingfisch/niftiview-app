// `zig build gif` renders the README gif (gif-todo.md): the viewer of src/app.zig driven by a script of
// events, without a window, every frame piped to ffmpeg. The script plays like a person with a mouse: a drawn
// pointer drags the files in from a drawn file explorer, moves to the controls (found by their labels) and
// clicks them; gestures (wheel, right-drag, double-click) are named at the bottom left, each part has a
// caption in a band above the window. Data, downloaded once to zig-out/gif-data: six T1s of OpenNeuro
// ds000001, and the templates and atlases the script picks (on demand, like the viewer). ds000001 is in
// scanner space, so the atlas part switches to the mni152 template, in MNI space like aal3.
// options: --out file.avif|.gif|.mp4 (default tests/niftiview.avif, the README's), --width px (default 800), --fps n (default 15),
// --frames dir (also write every frame as a PNG there)
const std = @import("std");
const Io = std.Io;
const niio = @import("niio");
const nv = @import("niftiview");
const nva = @import("niftiview_app");
const Source = @import("niftiview_files").Source;
const datadir = @import("datadir");
const App = nva.App;
const Rect = nva.Rect;
const font = nv.font;

const data_dir = "zig-out/gif-data";
const subjects = [_][]const u8{ "01", "02", "03", "05", "06", "07" }; // sub-04 is cropped to the brain
const solo_cell = 1; // the image shown alone in part 2 (sub-02)
const openneuro = "https://s3.amazonaws.com/openneuro.org/ds000001";

// rendered at twice the gif's size (UI scale 2), then scaled down: crisp text and edges
const ui = 2;
const render_w = 1600;
const render_h = 1000;
const band_h = 84; // the caption band above the app
const out_h = render_h + band_h;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var out: []const u8 = "tests/niftiview.avif";
    var width: u32 = 800;
    var fps: u32 = 15;
    var frames_dir: ?[]const u8 = null;
    var i: usize = 1;
    while (i + 1 < args.len) : (i += 2) {
        const v = args[i + 1];
        if (std.mem.eql(u8, args[i], "--out")) out = v else if (std.mem.eql(u8, args[i], "--width"))
            width = try std.fmt.parseInt(u32, v, 10)
        else if (std.mem.eql(u8, args[i], "--fps"))
            fps = try std.fmt.parseInt(u32, v, 10)
        else if (std.mem.eql(u8, args[i], "--frames"))
            frames_dir = v
        else
            return usage();
    }
    if (i != args.len) return usage();

    const t1s = try fetchData(io, arena);
    var d: Director = try .init(gpa, io, arena, init.environ_map, t1s, out, width, fps, frames_dir);
    try d.start();
    defer d.deinit();
    try script(&d);
    try d.finish();
    std.debug.print("{s}: {d} frames, {d:.1} s\n", .{ out, d.frame, @as(f32, @floatFromInt(d.frame)) / d.fpsF() });
}

fn usage() error{Usage} {
    std.debug.print("usage: gif [--out file.avif|.gif|.mp4] [--width px] [--fps n] [--frames dir]\n", .{});
    return error.Usage;
}

// ---------------------------------------------------------------------------------------------------------
// the script (gif-todo.md); times in seconds

fn script(d: *Director) !void {
    const a = &d.app;
    // part 1: six files dragged from the explorer onto the window become a grid
    d.caption("Open multiple images in a grid");
    d.cursor = .{ render_w * 0.55, render_h * 0.6 };
    try d.hold(0.5);
    try d.moveTo(Explorer.rowCenter(0), 0.5);
    d.explorer.selected = 1;
    try d.hold(0.25);
    try d.moveTo(Explorer.rowCenter(subjects.len - 1), 0.35);
    d.explorer.selected = subjects.len; // shift-click: all six
    try d.hold(0.3);
    try d.moveTo(Explorer.rowCenter(2), 0.25);
    d.badge = "6 files";
    try d.moveTo(.{ 560, 430 }, 0.8);
    d.dropped = true;
    a.drop(d.ix(), d.iy()); // on the start screen they open as the images
    d.badge = null;
    d.explorer.hide_at = d.frame; // the viewer comes to the front
    try d.hold(0.5);
    try d.moveTo(d.center(cellRect(a, 2)), 0.4);
    // every pixel of the grid changes while it slices: the gif's most expensive second, kept short
    try d.wheel(-10, 0.7);
    try d.hold(0.2);
    try d.wheel(5, 0.4);

    // part 2: contrast
    d.caption("Adjust the contrast");
    try d.moveTo(d.center(cellRect(a, solo_cell)), 0.5);
    try d.doubleClick();
    try d.hold(0.4);
    const c = d.cursor;
    try d.rightDrag(&.{ .{ c[0] - 140, c[1] + 100 }, .{ c[0] - 70, c[1] + 50 } }, 0.9);
    try d.hold(0.3);
    try d.clickOn(try d.floating(.sidebar), 0.3);
    try d.hold(0.2);
    try d.clickOn(try d.control(.header, "Image"), 0.3);
    try d.clickOn(try d.checkBox("Equalize histogram"), 0.3);
    if (!a.equalize) return error.ClickMissed;
    try d.hold(0.7);
    try d.clickOn(try d.control(.header, "Main"), 0.3);
    try d.stepUntil("Colormap", .next, "turbo", 0.4);
    try d.stepUntil("Colormap", .prev, "gray", 0.15);

    // part 3: template, atlas, annotations, export
    d.caption("Add an atlas and annotations, save as SVG");
    try d.stepUntil("Template", .prev, "mni152", 0.15); // in MNI space, like aal3
    try d.hold(0.4);
    try d.clickOn(try d.control(.header, "Overlay"), 0.3);
    try d.stepUntil("Atlas", .next, "aal3", 0.15);
    try d.hold(0.4);
    try d.clickOn(try d.floating(.crosshair), 0.3);
    try d.hold(0.2);
    try d.clickOn(try d.control(.header, "Annotate"), 0.3);
    try d.stepUntil("Colorbar", .next, "right", 0.15);
    try d.hold(0.3);
    try d.clickOn(try d.floating(.sidebar), 0.3);
    try d.clickOn(try d.floating(.download), 0.3);
    try d.hold(0.3);
    try d.clickOn(try d.exportRow("Export PNG / SVG..."), 0.3);
    try d.hold(1.3);
}

fn cellRect(a: *const App, k: usize) Rect { // the panels of grid cell `k`, joined
    const per = a.panelCount() / a.shownCells();
    var r = a.panelRect(k * per);
    for (1..per) |j| r = r.join(a.panelRect(k * per + j));
    return r;
}

// ---------------------------------------------------------------------------------------------------------
// data

fn fetchData(io: Io, arena: std.mem.Allocator) ![]const []const u8 {
    var t1s: [subjects.len][]const u8 = undefined;
    for (subjects, &t1s) |s, *p| {
        const name = try std.fmt.allocPrint(arena, "sub-{s}/anat/sub-{s}_T1w.nii.gz", .{ s, s });
        p.* = try std.fs.path.join(arena, &.{ data_dir, "ds000001", name });
        if (exists(io, p.*)) continue;
        std.debug.print("downloading ds000001/{s}\n", .{name});
        const url = try std.fmt.allocPrint(arena, "{s}/{s}", .{ openneuro, name });
        const tmp = try std.fmt.allocPrint(arena, "{s}.part", .{p.*});
        const argv = [_][]const u8{ "curl", "-fsSL", "--create-dirs", "-o", tmp, url };
        const res = try std.process.run(arena, io, .{ .argv = &argv });
        if (res.term != .exited or res.term.exited != 0) return error.DownloadFailed;
        try Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), p.*, io);
    }
    return try arena.dupe([]const u8, &t1s);
}

// a template or atlas of the viewer's library, downloaded when missing
fn library(
    io: Io,
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    sub: []const u8,
    name: []const u8,
) ![]const u8 {
    const rel = try std.fmt.allocPrint(arena, "{s}/{s}.nii.gz", .{ sub, name });
    const path = try std.fs.path.join(arena, &.{ data_dir, rel });
    if (!exists(io, path)) {
        std.debug.print("downloading {s}\n", .{rel});
        try datadir.fetchOne(io, arena, env, data_dir, rel);
    }
    return path;
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

// ---------------------------------------------------------------------------------------------------------
// the director: the app, its requests answered like src/gui.zig does, the drawn extras and the encoder

const Held = struct { // a file the app shows; closed when the app lets go of it
    d: *Director,
    src: Source,

    fn owner(h: *Held) nva.Owner {
        return .{ .ptr = h, .release = release };
    }
    fn release(p: *anyopaque) void {
        const h: *Held = @ptrCast(@alignCast(p));
        h.src.close(h.d.io, h.d.gpa);
        h.d.gpa.destroy(h);
    }
};

const Kind = enum { header, arrow, button, check };
const Vec = [2]f32;
const Flash = struct { text: []const u8, at: u32 }; // shown from frame `at`

const Director = struct {
    gpa: std.mem.Allocator,
    io: Io,
    arena: std.mem.Allocator,
    app: App,
    env: *const std.process.Environ.Map,
    t1s: []const []const u8,
    ffmpeg: std.process.Child,
    pipe_buf: [1 << 16]u8 = undefined,
    pipe: Io.File.Writer = undefined,
    frames_dir: ?[]const u8,
    comp: []u8, // the app's frame plus the drawn extras
    frame: u32 = 0,
    fps: u32,
    cursor: Vec = .{ 0, 0 },
    badge: ?[]const u8 = null, // next to the pointer while files are dragged in
    dropped: bool = false, // the drop panel is open: its choice opens `t1s`
    cap: ?Flash = null,
    keycap: ?Flash = null, // a gesture's name
    toast: ?Flash = null,
    explorer: Explorer = .{},

    const template_names = [_][]const u8{ "T1", "ch2", "mni152" }; // as src/gui.zig sorts them
    const atlas_names = [_][]const u8{
        "Schaefer2018_100Parcels_17Networks_order",
        "aal3",
        "hammers",
        "ibsr",
        "julichbrain",
        "lpba40",
        "mori",
        "neuromorphometrics",
        "suit",
    };

    fn init(
        gpa: std.mem.Allocator,
        io: Io,
        arena: std.mem.Allocator,
        env: *const std.process.Environ.Map,
        t1s: []const []const u8,
        out: []const u8,
        width: u32,
        fps: u32,
        frames_dir: ?[]const u8,
    ) !Director {
        var d: Director = .{
            .gpa = gpa,
            .io = io,
            .arena = arena,
            .app = undefined,
            .env = env,
            .t1s = t1s,
            .ffmpeg = undefined,
            .frames_dir = frames_dir,
            .comp = try gpa.alloc(u8, render_w * out_h * 4),
            .fps = fps,
        };
        errdefer gpa.free(d.comp);
        if (frames_dir) |fd| try Io.Dir.cwd().createDirPath(io, fd);
        d.ffmpeg = try std.process.spawn(io, .{ .argv = try ffmpegArgs(arena, out, width, fps), .stdin = .pipe });
        return d;
    }

    // the `Held`s point to their director: the app is set up after `init` returned the struct
    fn start(d: *Director) !void {
        d.app = try App.initEmpty(d.gpa, render_w, render_h); // the start screen
        d.app.scratch.rs.io = d.io;
        d.app.event(.{ .ui_scale = ui });
        d.app.setLibrary(&template_names, &atlas_names);
        d.app.ann.crosshair = false; // and turns on the crosshair
        d.app.cells_per_page = subjects.len; // the whole grid on one page
        d.app.setNumSetting(.nrows, 2); // 2 x 3 fills a wide window better than 3 x 2
        d.pipe = d.ffmpeg.stdin.?.writer(d.io, &d.pipe_buf);
    }

    fn deinit(d: *Director) void {
        d.app.deinit();
        d.gpa.free(d.comp);
    }

    fn finish(d: *Director) !void {
        try d.pipe.interface.flush();
        d.ffmpeg.stdin.?.close(d.io);
        d.ffmpeg.stdin = null;
        const term = try d.ffmpeg.wait(d.io);
        if (term != .exited or term.exited != 0) return error.FfmpegFailed;
    }

    fn fpsF(d: *const Director) f32 {
        return @floatFromInt(d.fps);
    }

    fn frames(d: *const Director, secs: f32) u32 {
        return @max(1, @as(u32, @intFromFloat(@round(secs * d.fpsF()))));
    }

    fn ix(d: *const Director) i32 {
        return @intFromFloat(@round(d.cursor[0]));
    }

    fn iy(d: *const Director) i32 {
        return @intFromFloat(@round(d.cursor[1]));
    }

    fn center(_: *const Director, r: Rect) Vec {
        return .{
            @as(f32, @floatFromInt(r.x)) + @as(f32, @floatFromInt(r.w)) / 2,
            @as(f32, @floatFromInt(r.y)) + @as(f32, @floatFromInt(r.h)) / 2,
        };
    }

    fn open(d: *Director, path: []const u8) !*Held {
        var src = try Source.open(d.io, d.gpa, path, 0, false);
        errdefer src.close(d.io, d.gpa);
        const h = try d.gpa.create(Held);
        h.* = .{ .d = d, .src = src };
        return h;
    }

    fn setBase(d: *Director, path: []const u8) !void {
        const h = try d.open(path);
        errdefer Held.release(h);
        try d.app.setVolume(h.src.volume, h.owner());
        d.app.setCellTitle(0, titleOf(path));
    }

    fn serveRequests(d: *Director) !void {
        const a = &d.app;
        while (a.takeRequest()) |r| switch (r) {
            .drop => |c| if (d.dropped) {
                d.dropped = false;
                if (c != .image) return error.UnexpectedDrop;
                try d.setBase(d.t1s[0]);
                for (d.t1s[1..]) |p| {
                    const h = try d.open(p);
                    errdefer Held.release(h);
                    const k = try a.addCell(h.src.volume, h.owner());
                    a.setCellTitle(k, titleOf(p));
                }
            },
            .open_template => |i| try d.setBase(try library(d.io, d.arena, d.env, "templates", template_names[i])),
            .add_atlas => |i| {
                const p = try library(d.io, d.arena, d.env, "atlases", atlas_names[i]);
                const h = try d.open(p);
                errdefer Held.release(h);
                const slot = try a.addOverlay(h.src.volume, h.owner());
                a.setOverlayName(slot, std.fs.path.basename(p));
                a.overlayOp(slot, .atlas);
            },
            .save_picture => {
                const svg = try a.pictureSvg(d.gpa);
                defer d.gpa.free(svg);
                try Io.Dir.cwd().writeFile(d.io, .{ .sub_path = "zig-out/figure.svg", .data = svg });
                d.toast = .{ .text = "Saved figure.svg", .at = d.frame };
            },
            else => return error.UnexpectedRequest,
        };
    }

    // one frame of the gif: the app's picture with the extras on top
    fn emit(d: *Director) !void {
        try d.serveRequests();
        d.app.event(.{ .pointer_move = .{ .x = d.ix(), .y = d.iy() } });
        const fb = try d.app.draw();
        const band = band_h * render_w * 4;
        for (0..band / 4) |k| d.comp[k * 4 ..][0..4].* = .{ 18, 18, 20, 255 };
        @memcpy(d.comp[band..], fb[0 .. render_w * render_h * 4]);
        d.drawExtras();
        try d.pipe.interface.writeAll(d.comp);
        if (d.frames_dir) |fd| {
            const name = try std.fmt.allocPrint(d.arena, "{s}/{d:0>4}.png", .{ fd, d.frame });
            var f = try Io.Dir.cwd().createFile(d.io, name, .{});
            defer f.close(d.io);
            var buf: [4096]u8 = undefined;
            var fw = f.writer(d.io, &buf);
            try nv.encode.writePng(d.gpa, &fw.interface, d.comp, render_w, out_h, null);
            try fw.interface.flush();
        }
        d.frame += 1;
    }

    // ---- actions

    fn hold(d: *Director, secs: f32) !void {
        for (0..d.frames(secs)) |_| try d.emit();
    }

    fn caption(d: *Director, text: []const u8) void {
        d.cap = .{ .text = text, .at = d.frame };
    }

    fn moveTo(d: *Director, to: Vec, secs: f32) !void {
        const from = d.cursor;
        const n = d.frames(secs);
        for (1..n + 1) |k| {
            const t = ease(@as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n)));
            d.cursor = .{ from[0] + (to[0] - from[0]) * t, from[1] + (to[1] - from[1]) * t };
            try d.emit();
        }
    }

    fn press(d: *Director, double: bool) void {
        d.app.event(.{ .pointer_down = .{ .x = d.ix(), .y = d.iy(), .double = double } });
        d.app.event(.pointer_up);
    }

    fn clickOn(d: *Director, r: Rect, secs: f32) !void {
        try d.moveTo(d.center(r), secs);
        d.press(false);
        try d.hold(0.15);
    }

    fn doubleClick(d: *Director) !void {
        d.press(false);
        d.press(true);
        d.keycap = .{ .text = "Double-click: show image alone", .at = d.frame };
        try d.hold(0.1);
    }

    fn rightDrag(d: *Director, path: []const Vec, secs: f32) !void {
        d.app.event(.{ .pointer_down = .{ .x = d.ix(), .y = d.iy(), .right = true } });
        d.keycap = .{ .text = "Right-drag: adjust intensity window", .at = d.frame };
        for (path) |p| try d.moveTo(p, secs / @as(f32, @floatFromInt(path.len)));
        d.app.event(.pointer_up);
    }

    fn wheel(d: *Director, steps: i32, secs: f32) !void {
        d.keycap = .{ .text = "Mouse wheel: change slice", .at = d.frame };
        const n = d.frames(secs);
        const total: u32 = @abs(steps);
        var done: u32 = 0;
        for (1..n + 1) |k| {
            const due: u32 = @intCast(k * total / n);
            while (done < due) : (done += 1) d.app.event(.{ .wheel = std.math.sign(steps) });
            try d.emit();
        }
    }

    // click a row's arrow until the row shows `want`, `pause` s after each click
    fn stepUntil(d: *Director, label: []const u8, glyph: nva.ArrowGlyph, want: []const u8, pause: f32) !void {
        for (0..12) |_| {
            if (std.mem.eql(u8, try d.rowText(label), want)) return;
            try d.clickOn(try d.rowControl(label, .arrow, glyph), 0.2);
            try d.hold(pause);
        }
        return error.NeverShown;
    }

    // ---- finding controls by the labels the sidebar draws

    fn control(d: *Director, kind: Kind, label: []const u8) !Rect {
        var f: Finder = .{ .kind = kind, .label = label };
        d.app.walkMenu(&f);
        return f.found orelse error.NoSuchControl;
    }

    fn rowControl(d: *Director, row: []const u8, kind: Kind, glyph: nva.ArrowGlyph) !Rect {
        var f: Finder = .{ .row = row, .kind = kind, .glyph = glyph };
        d.app.walkMenu(&f);
        return f.found orelse error.NoSuchControl;
    }

    // the box at the right end of a check row
    fn checkBox(d: *Director, label: []const u8) !Rect {
        const r = try d.control(.check, label);
        const s: u32 = 14 * ui;
        return .{ .x = r.x + r.w -| s, .y = r.y + (r.h -| s) / 2, .w = s, .h = s };
    }

    // a floating button at the top right, by its icon
    fn floating(d: *Director, icon: nva.Icon) !Rect {
        const bs = d.app.buttons();
        for (bs.slice()) |b| if (b.face == .icon and b.face.icon == icon) return b.rect;
        return error.NoSuchControl;
    }

    fn exportRow(d: *Director, label: []const u8) !Rect {
        var f: Finder = .{ .kind = .button, .label = label };
        nva.menu.exportRows(&d.app, &f);
        return f.found orelse error.NoSuchControl;
    }

    fn rowText(d: *Director, row: []const u8) ![]const u8 {
        var f: Finder = .{ .row = row, .want_text = true };
        d.app.walkMenu(&f);
        return f.text orelse error.NoSuchControl;
    }

    // ---- the extras

    fn age(d: *const Director, at: u32) f32 {
        return @as(f32, @floatFromInt(d.frame - at)) / d.fpsF();
    }

    fn drawExtras(d: *Director) void {
        if (d.cap) |c| { // fades in, stays until the next
            const band: font.Canvas = .{ .rgba = d.comp, .w = render_w, .h = band_h };
            const a8: u8 = @intFromFloat(@round(255 * @min(1, d.age(c.at) / 0.3)));
            const white: [4]u8 = .{ 255, 255, 255, a8 };
            font.draw(band, render_w / 2, band_h / 2, .{ .x = 'm', .y = 'm' }, 40, c.text, white, false);
        }
        const cv: font.Canvas = .{ .rgba = d.comp[band_h * render_w * 4 ..], .w = render_w, .h = render_h };
        if (d.keycap) |k| if (d.age(k.at) < 1.4) {
            const al = std.math.clamp((1.4 - d.age(k.at)) / 0.3, 0, 1);
            pill(cv, render_w / 2, render_h - 130, 44, k.text, al, 'm'); // a subtitle above the bottom bar
        };
        if (d.toast) |t| if (d.age(t.at) < 1.5) {
            const al = std.math.clamp((1.5 - d.age(t.at)) / 0.3, 0, 1);
            pill(cv, render_w / 2, render_h / 2, 36, t.text, al, 'm');
        };
        const shown: f32 = if (d.explorer.hide_at) |at| 1 - @min(1, d.age(at) / 0.25) else 1;
        d.explorer.draw(cv, shown);
        if (d.badge) |b| pill(cv, d.ix() + 44, d.iy() + 70, 26, b, 0.95, 'l');
        pointer(cv, d.cursor);
    }
};

// the titles as a user's paths would read, not zig-out/...
fn titleOf(path: []const u8) []const u8 {
    const i = std.mem.indexOf(u8, path, "ds000001") orelse return std.fs.path.basename(path);
    return path[i..];
}

fn ease(t: f32) f32 { // smoothstep
    return t * t * (3 - 2 * t);
}

fn ffmpegArgs(arena: std.mem.Allocator, out: []const u8, width: u32, fps: u32) ![]const []const u8 {
    const size = try std.fmt.allocPrint(arena, "{d}x{d}", .{ render_w, out_h });
    const rate = try std.fmt.allocPrint(arena, "{d}", .{fps});
    const head = [_][]const u8{
        "ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgba",
        "-s",     size,           "-r",        rate,    "-i", "-",
    };
    const vf = if (std.mem.endsWith(u8, out, ".gif")) try std.fmt.allocPrint(
        arena,
        "scale={d}:-1:flags=lanczos,split[a][b];[a]palettegen=stats_mode=diff[p];" ++
            "[b][p]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle",
        .{width},
    ) else try std.fmt.allocPrint(arena, "scale={d}:-2:flags=lanczos,format=yuv420p", .{width});
    // AVIF: AV1 frames (SVT-AV1), looping like the gif, a fraction of its size at full colour. A key
    // frame every second (`-g` = fps): macOS's decoder (ImageIO, Safari) pays for every frame since
    // the last one; with the default ~160 apart it took ~120 ms a frame on an M1, too slow for 15 fps
    const tail = if (std.mem.endsWith(u8, out, ".gif"))
        &[_][]const u8{ "-vf", vf, "-loop", "0", out }
    else if (std.mem.endsWith(u8, out, ".avif"))
        &[_][]const u8{ "-vf", vf, "-c:v", "libsvtav1", "-crf", "32", "-preset", "6", "-g", rate, "-loop", "0", out }
    else
        &[_][]const u8{ "-vf", vf, "-c:v", "libx264", "-crf", "18", "-movflags", "+faststart", out };
    return std.mem.concat(arena, []const u8, &.{ &head, tail });
}

// walks the sidebar like `App.dumpMenu`: a control by its label, or the controls of a labelled row
const Finder = struct {
    kind: Kind = .button,
    label: ?[]const u8 = null,
    row: ?[]const u8 = null,
    glyph: nva.ArrowGlyph = .prev,
    want_text: bool = false,
    row_y: ?u32 = null, // the y of the row whose label was seen
    found: ?Rect = null,
    text: ?[]const u8 = null,

    pub fn control(f: *Finder, c: nva.Control) void {
        if (f.label) |l| {
            if (f.found == null and kindOf(c) == f.kind and std.mem.eql(u8, c.label, l)) f.found = c.rect;
            return;
        }
        if (c.kind == .text and std.mem.eql(u8, c.label, f.row.?)) {
            f.row_y = c.rect.y;
            return;
        }
        const y = f.row_y orelse return;
        if (c.rect.y != y) return;
        if (f.want_text) {
            if (c.kind == .text and c.label.len > 0 and f.text == null) f.text = c.label;
        } else if (f.found == null and kindOf(c) == f.kind and (f.kind != .arrow or c.glyph == f.glyph)) {
            f.found = c.rect;
        }
    }

    fn kindOf(c: nva.Control) ?Kind {
        return switch (c.kind) {
            .header => .header,
            .arrow => .arrow,
            .button => .button,
            .check => .check,
            else => null,
        };
    }
};

// ---------------------------------------------------------------------------------------------------------
// drawing on the RGBA frame

// a small file explorer window at the right, showing the T1s; its rows are selected by the script
const Explorer = struct {
    selected: usize = 0, // the first `selected` rows
    hide_at: ?u32 = null, // the frame from which it fades out (the viewer came to the front)

    const x = 1150; // right of the start screen's block
    const y = 400;
    const w = 420;
    const title_h = 58;
    const row_h = 50;
    const pad = 10;
    const h = title_h + 2 * pad + subjects.len * row_h;

    fn rowCenter(i: usize) Vec {
        return .{ x + 170, @floatFromInt(y + title_h + pad + i * row_h + row_h / 2) };
    }

    fn draw(e: *const Explorer, cv: font.Canvas, al: f32) void {
        if (al <= 0) return;
        box(cv, x - 6, y - 4, w + 12, h + 14, .{ 0, 0, 0 }, 0.35 * al); // shadow
        box(cv, x, y, w, h, .{ 34, 34, 38 }, al);
        box(cv, x, y, w, title_h, .{ 52, 52, 58 }, al);
        box(cv, x, y + title_h - 1, w, 1, .{ 70, 70, 76 }, al);
        const a8: u8 = @intFromFloat(@round(255 * al));
        folder(cv, x + 22, y + 17, al);
        font.draw(cv, x + 64, y + title_h / 2, .{ .y = 'm' }, 26, "ds000001", .{ 235, 235, 235, a8 }, false);
        for (subjects, 0..) |s, i| {
            const ry = y + title_h + pad + @as(i32, @intCast(i * row_h));
            if (i < e.selected) box(cv, x + pad, ry, w - 2 * pad, row_h, .{ 38, 98, 180 }, al);
            document(cv, x + 26, ry + 10, al);
            var b: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&b, "sub-{s}_T1w.nii.gz", .{s}) catch unreachable;
            font.draw(cv, x + 66, ry + row_h / 2, .{ .y = 'm' }, 24, name, .{ 230, 230, 230, a8 }, false);
        }
    }

    fn document(cv: font.Canvas, dx: i32, dy: i32, al: f32) void { // a page with a folded corner
        box(cv, dx, dy, 22, 30, .{ 215, 218, 225 }, al);
        box(cv, dx + 15, dy, 7, 7, .{ 150, 155, 165 }, al);
        box(cv, dx + 4, dy + 14, 14, 2, .{ 120, 160, 220 }, al);
        box(cv, dx + 4, dy + 20, 14, 2, .{ 120, 160, 220 }, al);
    }

    fn folder(cv: font.Canvas, fx: i32, fy: i32, al: f32) void {
        box(cv, fx, fy, 14, 6, .{ 110, 165, 235 }, al);
        box(cv, fx, fy + 4, 30, 20, .{ 110, 165, 235 }, al);
    }
};

fn box(cv: font.Canvas, x: i32, y: i32, w: i32, h: i32, rgb: [3]u8, al: f32) void {
    var py = y;
    while (py < y + h) : (py += 1) {
        var px = x;
        while (px < x + w) : (px += 1) blend(cv, px, py, rgb, al);
    }
}

fn blend(cv: font.Canvas, x: i32, y: i32, rgb: [3]u8, al: f32) void {
    if (x < 0 or y < 0 or x >= cv.w or y >= cv.h or al <= 0) return;
    const o = (@as(usize, @intCast(y)) * cv.w + @as(usize, @intCast(x))) * 4;
    const k = @min(al, 1);
    for (0..3) |ch| {
        const v: f32 = @floatFromInt(cv.rgba[o + ch]);
        cv.rgba[o + ch] = @intFromFloat(@round(v + (@as(f32, @floatFromInt(rgb[ch])) - v) * k));
    }
}

// a rounded box with text, `x` its left edge ('l') or its middle ('m'), `y` its middle
fn pill(cv: font.Canvas, x: i32, y: i32, size: u32, text: []const u8, al: f32, anchor: u8) void {
    if (al <= 0) return;
    const tw: i32 = @intFromFloat(@round(font.width(text, size)));
    const pad: i32 = @intCast(size * 2 / 3);
    const h: i32 = @intCast(size * 2);
    const w = tw + 2 * pad;
    const x0 = if (anchor == 'm') x - @divFloor(w, 2) else x;
    const y0 = y - @divFloor(h, 2);
    const r: f32 = @floatFromInt(@divFloor(h, 2));
    var py: i32 = 0;
    while (py < h) : (py += 1) {
        var px: i32 = 0;
        while (px < w) : (px += 1) {
            // distance outside the rounded box, for an anti-aliased edge
            const fx: f32 = @as(f32, @floatFromInt(px)) + 0.5;
            const fy: f32 = @as(f32, @floatFromInt(py)) + 0.5;
            const cx = std.math.clamp(fx, r, @as(f32, @floatFromInt(w)) - r);
            const cy = std.math.clamp(fy, r, @as(f32, @floatFromInt(h)) - r);
            const dist = @sqrt((fx - cx) * (fx - cx) + (fy - cy) * (fy - cy)) - r;
            const cov = std.math.clamp(0.5 - dist, 0, 1);
            blend(cv, x0 + px, y0 + py, .{ 20, 20, 24 }, 0.78 * al * cov);
        }
    }
    const a8: u8 = @intFromFloat(@round(255 * @min(al, 1)));
    font.draw(cv, x0 + pad, y, .{ .x = 'l', .y = 'm' }, size, text, .{ 255, 255, 255, a8 }, false);
}

// the arrow pointer, tip at `p`: white with a dark outline, in units of `s` px
fn pointer(cv: font.Canvas, p: Vec) void {
    const s: f32 = 2.2;
    const pts = [_]Vec{ .{ 0, 0 }, .{ 0, 17 }, .{ 4, 13 }, .{ 7, 20 }, .{ 10, 19 }, .{ 7, 12 }, .{ 12, 12 } };
    const x0: i32 = @intFromFloat(@floor(p[0] - 3));
    const y0: i32 = @intFromFloat(@floor(p[1] - 3));
    var y: i32 = 0;
    while (y < @as(i32, @intFromFloat(23 * s))) : (y += 1) {
        var x: i32 = 0;
        while (x < @as(i32, @intFromFloat(16 * s))) : (x += 1) {
            const q: Vec = .{
                (@as(f32, @floatFromInt(x0 + x)) + 0.5 - p[0]) / s,
                (@as(f32, @floatFromInt(y0 + y)) + 0.5 - p[1]) / s,
            };
            const dist = edgeDistance(&pts, q) * s; // in px
            const inside = contains(&pts, q);
            const outline: f32 = 1.6;
            if (inside) {
                const white = std.math.clamp(dist - outline + 0.5, 0, 1);
                blend(cv, x0 + x, y0 + y, .{ 0, 0, 0 }, 1);
                blend(cv, x0 + x, y0 + y, .{ 255, 255, 255 }, white);
            } else blend(cv, x0 + x, y0 + y, .{ 0, 0, 0 }, std.math.clamp(0.5 - dist, 0, 1));
        }
    }
}

fn contains(pts: []const Vec, q: Vec) bool {
    var in = false;
    var j = pts.len - 1;
    for (pts, 0..) |a, i| {
        const b = pts[j];
        if ((a[1] > q[1]) != (b[1] > q[1]) and q[0] < (b[0] - a[0]) * (q[1] - a[1]) / (b[1] - a[1]) + a[0]) in = !in;
        j = i;
    }
    return in;
}

fn edgeDistance(pts: []const Vec, q: Vec) f32 {
    var best: f32 = std.math.inf(f32);
    var j = pts.len - 1;
    for (pts, 0..) |a, i| {
        const b = pts[j];
        const e: Vec = .{ b[0] - a[0], b[1] - a[1] };
        const t = std.math.clamp(((q[0] - a[0]) * e[0] + (q[1] - a[1]) * e[1]) / (e[0] * e[0] + e[1] * e[1]), 0, 1);
        const dx = q[0] - (a[0] + e[0] * t);
        const dy = q[1] - (a[1] + e[1] * t);
        best = @min(best, @sqrt(dx * dx + dy * dy));
        j = i;
    }
    return best;
}
