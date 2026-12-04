// Freestanding wasm exports of the viewer. JS allocates input files with `malloc`; pointers are
// 32-bit offsets into `memory`. One viewer: h = nv_app_start(w, h), then nv_app_open(h, ...) or for
// DICOM nv_dicom_add per file, nv_dicom_convert and nv_app_open_dicom(h, series). After input:
// nv_app_event / nv_app_key, nv_app_request until 0, nv_app_draw with nv_app_dirty. A call that
// takes a file buffer owns it only on success; buffers returned "in `malloc` memory" are JS's to
// `free`. Error codes: 1 unreadable file, 2 empty or truncated volume, 3 out of memory, 6 bad
// argument, 7 no free overlay slot.
const std = @import("std");
const niio = @import("niio");
const nv = @import("niftiview");
const nva = @import("niftiview_app");

const gpa = std.heap.wasm_allocator;

pub const PlaneInfo = extern struct {
    width: u32, //  0
    height: u32, // 4
    count: u32, //  8
    aspect: f32, // 12
};

pub const Info = extern struct {
    frames: u32, //          0
    ndim: u32, //            4
    planes: [3]PlaneInfo, // 8
};

const Instance = struct {
    app: nva.App, // holds the files it shows (`OwnedSource`)
    library: Library = .{},
    tools: Library = .{}, // only its `templates` (the names)
};

// libzstd (inside niio) links against malloc/calloc/free; the 16 bytes in front hold the size

export fn malloc(n: usize) ?[*]u8 {
    const raw = gpa.alignedAlloc(u8, .@"16", n + 16) catch return null;
    std.mem.writeInt(usize, raw[0..@sizeOf(usize)], n, .little);
    return raw.ptr + 16;
}

export fn calloc(a: usize, b: usize) ?[*]u8 {
    const n = std.math.mul(usize, a, b) catch return null;
    const p = malloc(n) orelse return null;
    @memset(p[0..n], 0);
    return p;
}

export fn free(p: ?[*]u8) void {
    const q = p orelse return;
    const raw = (q - 16)[0..16];
    const n = std.mem.readInt(usize, raw[0..@sizeOf(usize)], .little);
    gpa.free(@as([*]align(16) u8, @alignCast(raw.ptr))[0 .. n + 16]);
}

fn mallocCopy(data: []const u8, len: *u32) ?[*]u8 {
    const p = malloc(data.len) orelse return null;
    @memcpy(p[0..data.len], data);
    len.* = @intCast(data.len);
    return p;
}

// `data/templates/<name>.nii.gz`, `data/atlases/<name>.nii.gz`: newline-separated lists, copied
export fn nv_app_set_library(
    s: *Instance,
    tp: [*]const u8,
    tn: usize,
    ap: [*]const u8,
    an: usize,
) i32 {
    const app = &s.app;
    const new = Library.init(tp[0..tn], ap[0..an]) catch return 3;
    app.setLibrary(new.templates, new.atlases);
    s.library.deinit();
    s.library = new;
    return 0;
}

const Library = struct {
    text: []u8 = &.{},
    templates: [][]const u8 = &.{},
    atlases: [][]const u8 = &.{},

    fn init(templates: []const u8, atlases: []const u8) !Library {
        const text = try gpa.alloc(u8, templates.len + atlases.len);
        errdefer gpa.free(text);
        @memcpy(text[0..templates.len], templates);
        @memcpy(text[templates.len..], atlases);
        const t = try split(text[0..templates.len]);
        errdefer gpa.free(t);
        return .{ .text = text, .templates = t, .atlases = try split(text[templates.len..]) };
    }

    fn split(text: []const u8) ![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(gpa);
        var it = std.mem.tokenizeScalar(u8, text, '\n');
        while (it.next()) |n| try out.append(gpa, n);
        return out.toOwnedSlice(gpa);
    }

    fn deinit(l: Library) void {
        gpa.free(l.text);
        gpa.free(l.templates);
        gpa.free(l.atlases);
    }
};

// the page's tools (plugins): a newline-separated list of button labels, copied. A click is the request
// "tool" with the index
export fn nv_app_set_tools(s: *Instance, p: [*]const u8, n: usize) i32 {
    const new = Library.init(p[0..n], "") catch return 3;
    s.app.setTools(new.templates);
    s.tools.deinit();
    s.tools = new;
    return 0;
}

// the line under the tool buttons (progress, a result); empty hides it
export fn nv_app_tool_status(s: *Instance, p: [*]const u8, n: usize) void {
    s.app.tool_status.set(p[0..n]);
}

// 1 when `x` is over a scrollable sidebar (touch uses one-finger drag to scroll it)
export fn nv_app_sidebar_scrolls(s: *Instance, x: i32) u32 {
    return if (s.app.overMenu(x) and s.app.menuScrollMax() > 0) 1 else 0;
}

// cell `k` (negative: the one shown or last clicked) as an uncompressed NIfTI-1 file in `malloc`
// memory, as stored (orientation, data type, all volumes); null when out of memory or no such cell
export fn nv_app_cell_nifti(s: *Instance, k: i32, len: *u32) ?[*]u8 {
    const cell = cellAt(&s.app, k) orelse return null;
    const raw = niio.nifti.serializeWith(gpa, cell.geom.vol, .{}) catch return null;
    defer gpa.free(raw);
    return mallocCopy(raw, len);
}

// the title of cell `k` (negative: as in nv_app_cell_nifti); valid until the cell changes
export fn nv_app_cell_name(s: *Instance, k: i32, len: *u32) ?[*]const u8 {
    const cell = cellAt(&s.app, k) orelse return null;
    const t = cell.title.slice();
    len.* = @intCast(t.len);
    return t.ptr;
}

// the shown or last clicked cell: what the tools work on
export fn nv_app_live(s: *Instance) u32 {
    return @intCast(s.app.currentView().live);
}

fn cellAt(app: *const nva.App, k: i32) ?*nva.Cell {
    if (k < 0) return if (app.isEmpty()) null else app.liveCell();
    const cells = app.currentView().cells.items;
    return if (k < cells.len) &cells[@intCast(k)] else null;
}

// labels: one colour per value, as the native viewer does for its library's atlases
export fn nv_app_overlay_atlas(s: *Instance, slot: u32) void {
    const app = &s.app;
    if (slot < nva.max_overlays) app.overlayOp(@intCast(slot), .atlas);
}

// the .hdr of a NIfTI pair / Analyze image for the next load only, whose file is then the .img (JS
// frees it after the call)
var next_hdr: ?[]const u8 = null;

export fn nv_set_hdr(p: [*]const u8, n: usize) void {
    next_hdr = p[0..n];
}

fn load(p: [*]const u8, n: usize) !niio.Loaded {
    defer next_hdr = null;
    return niio.loadWith(gpa, p[0..n], .{ .hdr = next_hdr });
}

// released by the app (`nva.Owner`): a file buffer and its volume, the placeholder, or a converted
// DICOM folder and its file buffers
const OwnedSource = struct {
    loaded: niio.Loaded,
    buf: ?[*]u8 = null,
    dicom: ?Dicom = null,

    const Dicom = struct { result: niio.dicom.Result, files: []const []const u8 };

    fn owner(h: *OwnedSource) nva.Owner {
        return .{ .ptr = h, .release = release };
    }
    fn release(p: *anyopaque) void {
        const h: *OwnedSource = @ptrCast(@alignCast(p));
        h.loaded.deinit(gpa);
        if (h.buf) |b| free(b);
        if (h.dicom) |d| {
            d.result.deinit(gpa);
            for (d.files) |f| free(@constCast(f.ptr));
            gpa.free(d.files);
        }
        gpa.destroy(h);
    }
    // every owner the app gets here is an `OwnedSource`
    fn base(a: *const nva.App) ?*OwnedSource {
        const o = a.baseOwner() orelse return null;
        return @ptrCast(@alignCast(o.ptr));
    }
};

// on an error the caller keeps `p`
fn loadOwned(p: [*]const u8, n: usize) !*OwnedSource {
    const l = try load(p, n);
    errdefer l.deinit(gpa);
    const h = try gpa.create(OwnedSource);
    h.* = .{ .loaded = l, .buf = @constCast(p) };
    return h;
}

var dicom_files: std.ArrayList([]const u8) = .empty;
var dicom_result: ?niio.dicom.Result = null;
var name_buf: [129]u8 = undefined; // a series name and its NUL

// any mix of series; 0, or -1 when out of memory
export fn nv_dicom_add(p: [*]const u8, n: usize) i32 {
    dicom_files.append(gpa, p[0..n]) catch return -1;
    return 0;
}

// the number of series, -1 on error, -2 when out of memory
export fn nv_dicom_convert() i32 {
    releaseResults();
    const res = niio.dicom.convert(gpa, dicom_files.items, .{}) catch |e| return if (e == error.OutOfMemory) -2 else -1;
    dicom_result = res;
    return @intCast(res.series.len);
}

// `App.seriesName` of series `i`; null when there is none
export fn nv_dicom_name(i: u32) ?[*:0]const u8 {
    const res = dicom_result orelse return null;
    if (i >= res.series.len) return null;
    const name = nva.seriesName(name_buf[0..128], res.series[i]);
    name_buf[name.len] = 0;
    return @ptrCast(&name_buf);
}

fn releaseResults() void {
    if (dicom_result) |r| r.deinit(gpa);
    dicom_result = null;
}

export fn nv_dicom_release() void {
    releaseResults();
    dicom_files.clearRetainingCapacity();
}

export fn nv_close(s: ?*Instance) void {
    const st = s orelse return;
    st.app.deinit(); // releases the files it holds
    st.library.deinit();
    st.tools.deinit();
    gpa.destroy(st);
}

export fn nv_info(s: *Instance, out: *Info) void {
    const app = &s.app;
    out.* = std.mem.zeroes(Info);
    if (app.isEmpty()) return; // the start screen of a second view
    const g = app.currentView().cells.items[0].geom;
    out.frames = g.frameCount();
    out.ndim = g.vol.ndim;
    for (&out.planes, nv.view.planes) |*d, plane| {
        const info = g.planeInfo(plane);
        d.* = .{
            .width = info.width,
            .height = info.height,
            .count = info.slices,
            .aspect = info.aspect,
        };
    }
}

// on the placeholder volume until the first `nv_app_open`; null when out of memory
export fn nv_app_start(w: u32, h: u32) ?*Instance {
    const l = nva.placeholder(gpa) catch return null;
    const held = gpa.create(OwnedSource) catch {
        l.deinit(gpa);
        return null;
    };
    held.* = .{ .loaded = l };
    const s = gpa.create(Instance) catch {
        OwnedSource.release(held);
        return null;
    };
    s.* = .{ .app = nva.App.init(gpa, l.volume, held.owner(), w, h) catch {
        OwnedSource.release(held);
        gpa.destroy(s);
        return null;
    } };
    return s;
}

// as the only cell (wasm owns `p` on success): 0 or an error code. The files shown before are
// released; on an error nothing changed
export fn nv_app_open(s: *Instance, p: [*]const u8, n: usize) i32 {
    const app = &s.app;
    const h = loadOwned(p, n) catch |e| return if (e == error.OutOfMemory) 3 else 1;
    app.setVolume(h.loaded.volume, h.owner()) catch |e| {
        releaseOwned(h);
        return if (e == error.OutOfMemory) 3 else 2;
    };
    app.setSeries(null, 0) catch unreachable; // clearing the list allocates nothing
    return 0;
}

// as the only cell: 0 or an error code. On success the result and the `nv_dicom_add` buffers are
// the viewer's (do not nv_dicom_release or free them); on an error nothing changed
export fn nv_app_open_dicom(s: *Instance, i: u32) i32 {
    const app = &s.app;
    const res = dicom_result orelse return 6;
    if (i >= res.series.len) return 6;
    const h = gpa.create(OwnedSource) catch return 3;
    const files = dicom_files.toOwnedSlice(gpa) catch {
        gpa.destroy(h);
        return 3;
    };
    h.* = .{
        .loaded = .{ .volume = res.series[i].volume, .owned = null },
        .dicom = .{ .result = res, .files = files },
    };
    const code = showSeries(app, h, i);
    if (code != 0) { // back to the caller
        dicom_files = .fromOwnedSlice(@constCast(files));
        gpa.destroy(h);
        return code;
    }
    dicom_result = null;
    return 0;
}

// of the base image's DICOM folder: 0, or 6 (no such series, or no DICOM base)
export fn nv_app_series(s: *Instance, i: u32) i32 {
    const app = &s.app;
    const h = OwnedSource.base(app) orelse return 6;
    const d = h.dicom orelse return 6;
    if (i >= d.result.series.len) return 6;
    return showSeries(app, h, i);
}

// `h` may be the base already (the app then keeps it). 0, or an error code (the caller still holds
// `h`)
fn showSeries(app: *nva.App, h: *OwnedSource, i: u32) i32 {
    const res = h.dicom.?.result;
    app.setVolume(res.series[i].volume, h.owner()) catch |e| return if (e == error.OutOfMemory) 3 else 2;
    app.setSeries(res, i) catch {}; // out of memory: the menu lists no series
    return 0;
}

// `kind`: 0 resize(w, h), 1 pointer down(x, y), 2 pointer move(x, y), 3 pointer up, 4 wheel(dy), 5
// ui scale(device pixel ratio x 100), 6 peek key held (a = 1) or released, 7 secondary button
// down(x, y), 8 repeat, 9 double click's second down(x, y). 0, or 6 for an unknown kind
export fn nv_app_event(s: *Instance, kind: u32, a: i32, b: i32) i32 {
    const app = &s.app;
    app.event(switch (kind) {
        0 => .{ .resize = .{ .w = @intCast(@max(a, 1)), .h = @intCast(@max(b, 1)) } },
        1 => .{ .pointer_down = .{ .x = a, .y = b } },
        2 => .{ .pointer_move = .{ .x = a, .y = b } },
        3 => .pointer_up,
        4 => .{ .wheel = a },
        5 => .{ .ui_scale = @as(f32, @floatFromInt(a)) / 100 },
        6 => .{ .peek = a != 0 },
        7 => .{ .pointer_down = .{ .x = a, .y = b, .right = true } },
        8 => .repeat,
        9 => .{ .pointer_down = .{ .x = a, .y = b, .double = true } },
        else => return 6,
    });
    return 0;
}

export fn nv_app_repeat_ms(s: *Instance) i32 {
    const app = &s.app;
    return if (app.repeatDelay()) |d| @intCast(d) else -1;
}

// `KeyboardEvent.key` name in UTF-8; `mods` bit 0 Shift, bit 1 Ctrl/Cmd. 0 ignored, 1 handled, 2
// quit
export fn nv_app_key(s: *Instance, p: [*]const u8, n: usize, mods: u32) u32 {
    const app = &s.app;
    return @backingInt(app.keyDown(p[0..n], .{ .shift = mods & 1 != 0, .ctrl = mods & 2 != 0 }));
}

export fn nv_app_draw(s: *Instance) ?[*]const u8 {
    const app = &s.app;
    return (app.draw() catch return null).ptr;
}

export fn nv_app_frame_ms(s: *Instance, ms: f64) void {
    s.app.frameTook(ms);
}

// {x, y, w, h} u32 quadruples at `out`: their count, or -1 for all of it (more than `max`)
export fn nv_app_dirty(s: *Instance, out: [*]u32, max: u32) i32 {
    const app = &s.app;
    const d = app.dirtyRects();
    if (d.len > max) return -1;
    for (d, 0..) |r, k| out[k * 4 ..][0..4].* = .{ r.x, r.y, r.w, r.h };
    return @intCast(d.len);
}

// its slot, or -(error code)
export fn nv_app_overlay_add(s: *Instance, p: [*]const u8, n: usize) i32 {
    const app = &s.app;
    const h = loadOwned(p, n) catch |e| return if (e == error.OutOfMemory) -3 else -1;
    return app.addOverlay(h.loaded.volume, h.owner()) catch |e| {
        releaseOwned(h);
        return if (e == error.NoFreeSlot) -7 else -2;
    };
}

fn releaseOwned(h: *OwnedSource) void {
    h.loaded.deinit(gpa);
    gpa.destroy(h);
}

// wasm owns `p` on success: 0, or -(error code)
export fn nv_app_overlay_cell(s: *Instance, slot: u32, k: u32, p: [*]const u8, n: usize) i32 {
    const app = &s.app;
    if (slot >= nva.max_overlays or k == 0 or k >= app.currentView().nCells() or app.liveCell().overlays[slot] == null)
        return -6;
    const h = loadOwned(p, n) catch |e| return if (e == error.OutOfMemory) -3 else -1;
    app.setCellOverlay(@intCast(slot), @intCast(k), h.loaded.volume, h.owner()) catch {
        releaseOwned(h);
        return -2;
    };
    return 0;
}

export fn nv_app_overlay_cell_name(s: *Instance, slot: u32, k: u32, p: [*]const u8, n: usize) void {
    s.app.setCellOverlayName(slot, k, p[0..n]);
}

// wasm owns `p` on success: its index, or -(error code). It shows cell 0's layer volumes until it
// gets its own (`nv_app_overlay_cell`)
export fn nv_app_cell_add(s: *Instance, p: [*]const u8, n: usize) i32 {
    const app = &s.app;
    const h = loadOwned(p, n) catch |e| return if (e == error.OutOfMemory) -3 else -1;
    return app.addCell(h.loaded.volume, h.owner()) catch |e| {
        releaseOwned(h);
        return cellError(e);
    };
}

// -3 out of memory, -7 no room for another cell, -2 an unusable volume
fn cellError(e: anyerror) i32 {
    return switch (e) {
        error.OutOfMemory => -3,
        error.TooManyCells => -7,
        else => -2,
    };
}

// one image, several overlay files: one cell per file. Its index, or -(error code)
export fn nv_app_cell_dup(s: *Instance) i32 {
    const app = &s.app;
    return app.repeatBase() catch |e| cellError(e);
}

export fn nv_app_cell_title(s: *Instance, k: u32, p: [*]const u8, n: usize) void {
    s.app.setCellTitle(k, p[0..n]);
}

export fn nv_app_cells(s: *Instance) u32 {
    return s.app.currentView().nCells();
}

export fn nv_app_max_cells(_: *Instance) u32 {
    return nva.max_cells;
}

export fn nv_app_overlay_remove(s: *Instance, slot: u32) void {
    const app = &s.app;
    if (slot < nva.max_overlays) app.removeOverlay(@intCast(slot));
}

// panels, colour bar padding and annotations as PNG (`svg` = 0) or SVG in `malloc` memory
export fn nv_app_picture(s: *Instance, svg: u32, len: *u32) ?[*]u8 {
    const app = &s.app;
    const data = (if (svg != 0) app.pictureSvg(gpa) else app.picturePng(gpa)) catch return null;
    defer gpa.free(data);
    return mallocCopy(data, len);
}

export fn nv_app_set_fullscreen(s: *Instance, on: u32) void { // by itself
    s.app.setFullscreen(on != 0);
}

// the page holds them; the answer is a request "drop_<choice>" (`App.drop`)
export fn nv_app_drop_pending(s: *Instance, x: i32, y: i32) void {
    s.app.drop(x, y);
}

export fn nv_app_homepage(len: *u32) [*]const u8 {
    len.* = nva.homepage.len;
    return nva.homepage.ptr;
}

export fn nv_app_config(s: *Instance, len: *u32) ?[*]u8 {
    const app = &s.app;
    const text = app.configText(gpa) catch return null;
    defer gpa.free(text);
    return mallocCopy(text, len);
}

// `App.dumpMenu`, in `malloc` memory: the browser tests find controls by label
export fn nv_app_menu_dump(s: *Instance, len: *u32) ?[*]u8 {
    const app = &s.app;
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    app.dumpMenu(&w.writer) catch return null;
    return mallocCopy(w.written(), len);
}

// 0, 1 bad text, 3 out of memory
export fn nv_app_config_apply(s: *Instance, p: [*]const u8, n: usize) i32 {
    const app = &s.app;
    app.applyConfig(p[0..n]) catch |e| return if (e == error.OutOfMemory) 3 else 1;
    return 0;
}

// consumed: its tag name ("open_file", "series", ...) and value in `arg` (a series or library
// index, 1/0 for fullscreen); null when none
export fn nv_app_request(s: *Instance, arg: *u32) ?[*:0]const u8 {
    const app = &s.app;
    const r = app.takeRequest() orelse return null;
    arg.* = switch (r) {
        .series, .open_template, .add_atlas, .tool => |i| i,
        .fullscreen => |on| @intFromBool(on),
        else => 0,
    };
    return switch (r) { // a drop's answer is named after the choice
        .drop => |c| switch (c) {
            inline else => |t| "drop_" ++ @tagName(t),
        },
        else => @tagName(r),
    };
}

export fn nv_app_overlay_name(s: *Instance, slot: u32, p: [*]const u8, n: usize) void {
    const app = &s.app;
    if (slot < nva.max_overlays) app.setOverlayName(@intCast(slot), p[0..n]);
}
