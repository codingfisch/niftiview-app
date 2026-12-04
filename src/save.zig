const std = @import("std");
const nv = @import("niftiview");
const layout = nv.layout;
const annotate = nv.annotate;
const encode = nv.encode;
const app = @import("app.zig");
const App = app.App;
const Grid = app.Grid;
const Rect = app.Rect;
const export_max_px = app.export_max_px;
const toF64 = app.toF64;

pub fn pictureRect(a: *const App, plain: bool) Rect {
    return boundingBox(&a.computeGrid(), plain);
}

// with `plain` only the panels; RGBA allocated with `gpa`, the next `draw` repaints the window
pub fn picture(a: *App, gpa: std.mem.Allocator, plain: bool) !Picture {
    const saved = beginExport(a, true);
    defer endExport(a, saved, true);
    return drawPicture(a, gpa, plain);
}

fn drawPicture(a: *App, gpa: std.mem.Allocator, plain: bool) !Picture {
    a.drawing_plain = plain;
    const fb = try a.draw();
    const r = pictureRect(a, plain);
    const out = try gpa.alloc(u8, @as(usize, r.w) * r.h * 4);
    for (0..r.h) |y| @memcpy(
        out[y * r.w * 4 ..][0 .. r.w * 4],
        fb[((r.y + y) * a.width + r.x) * 4 ..][0 .. r.w * 4],
    );
    for (0..@as(usize, r.w) * r.h) |i| out[i * 4 + 3] = 255;
    return .{ .rgba = out, .w = r.w, .h = r.h };
}

pub fn exportDpi(a: *const App) f32 {
    return a.exporter.dpi orelse @round(96 * a.ui);
}

fn exportUi(a: *const App) f32 { // a 96 dpi screen printed at `exportDpi`
    return exportDpi(a) / 96;
}

pub fn exportEditing(a: *const App) bool {
    const e = a.edit orelse return false;
    return e.target == .num and
        (e.target.num == .export_w or e.target.num == .export_mm or e.target.num == .export_dpi);
}

// called on the window, not in the export view
pub fn exportMm(a: *const App) f32 {
    if (a.exporter.mm) |v| return v;
    const r = pictureRect(a, false);
    return @floatCast(@max(1, toF64(r.w)) / a.ui / 96 * 25.4);
}

// lowered while a side would exceed `export_max_px`; called on the window, not in the export view
pub fn exportWidth(a: *const App) u32 {
    const r = pictureRect(a, false);
    if (r.isEmpty()) return 1;
    const want: u32 = @intFromFloat(@max(1, @round(exportMm(a) / 25.4 * exportDpi(a))));
    // the export view is the window scaled by about want / r.w: its longer side within the limit
    const most = toF64(r.w) * export_max_px / toF64(@max(a.width, a.height));
    return @intFromFloat(@max(1, @min(toF64(want), @floor(most))));
}

// text and UI at `exportUi`, the window scaled to `exportWidth` (a few passes, the paddings do not
// scale with it). `drawing`: the next `draw` repaints everything
fn beginExport(a: *App, drawing: bool) ExportState {
    const saved: ExportState = .{
        .w = a.width,
        .h = a.height,
        .ui = a.ui,
        .hover = a.pointer.hover,
        .exporting = a.exporting,
    };
    const target = exportWidth(a);
    const base = pictureRect(a, false).w;
    a.ui = exportUi(a);
    a.pointer.hover = false;
    a.exporting = true;
    var k = if (base > 0) toF64(target) / toF64(base) else 1;
    var got: u32 = 0;
    for (0..6) |_| {
        setExportSize(a, saved, k);
        got = pictureRect(a, false).w;
        if (got == target or got == 0) break;
        k *= toF64(target) / toF64(got);
    }
    // rounding to whole px can skip the width: the nearest window around it that gives it, else the
    // closest
    if (got != target and got != 0) {
        const k0 = k;
        var best = k;
        var off: u32 = @intCast(@abs(@as(i64, got) - target));
        search: for (1..17) |d| for ([2]f64{ -1, 1 }) |sg| {
            const kk = k0 + sg * toF64(d) / toF64(saved.w);
            setExportSize(a, saved, kk);
            const g = pictureRect(a, false).w;
            const o: u32 = @intCast(@abs(@as(i64, g) - target));
            if (o < off) {
                off = o;
                best = kk;
                if (o == 0) break :search;
            }
        };
        setExportSize(a, saved, best);
    }
    if (drawing) a.cache.global_sig +%= 1;
    return saved;
}

pub fn exportSize(a: *App) [2]u32 {
    const saved = beginExport(a, false);
    defer endExport(a, saved, false);
    const r = pictureRect(a, false);
    return .{ r.w, r.h };
}

fn setExportSize(a: *App, saved: ExportState, k: f64) void {
    a.width = @intFromFloat(std.math.clamp(@round(toF64(saved.w) * k), 1, export_max_px));
    a.height = @intFromFloat(std.math.clamp(@round(toF64(saved.h) * k), 1, export_max_px));
}

// after drawing (`drew`) the export's framebuffer is released and the next `draw` repaints the
// window
fn endExport(a: *App, saved: ExportState, drew: bool) void {
    a.width, a.height, a.ui, a.pointer.hover, a.exporting = .{
        saved.w,
        saved.h,
        saved.ui,
        saved.hover,
        saved.exporting,
    };
    if (!drew) return;
    a.drawing_plain = false;
    a.gpa.free(a.scratch.fb);
    a.scratch.fb = &.{};
    a.cache.global_sig +%= 1;
}

pub fn picturePng(a: *App, gpa: std.mem.Allocator) ![]u8 {
    const dpi = exportDpi(a);
    const pic = try picture(a, gpa, false);
    defer gpa.free(pic.rgba);
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    try encode.writePng(gpa, &w.writer, pic.rgba, pic.w, pic.h, dpi);
    return w.toOwnedSlice();
}

// panels as images, annotations as vectors (like the CLI's `-o x.svg`), each cell a nested `<svg>`;
// its size is the print size at `exportDpi`
pub fn pictureSvg(a: *App, gpa: std.mem.Allocator) ![]u8 {
    const dpi = exportDpi(a);
    const saved = beginExport(a, true);
    defer endExport(a, saved, true);
    const base = try drawPicture(a, gpa, true);
    defer gpa.free(base.rgba);
    const g = a.computeGrid();
    const all = boundingBox(&g, false);
    const br = boundingBox(&g, true);
    const o = a.annOptions();
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    const doc: encode.Svg = .{ .gpa = gpa, .out = &w.writer };
    try doc.begin(all.w, all.h, dpi);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..g.n) |pos| { // `drawPicture` has just synced the cells
        const img = g.image[pos];
        const crop = try arena.allocator().alloc(u8, @as(usize, img.w) * img.h * 4);
        for (0..img.h) |y| @memcpy(
            crop[y * img.w * 4 ..][0 .. img.w * 4],
            base.rgba[((img.y - br.y + y) * base.w + (img.x - br.x)) * 4 ..][0 .. img.w * 4],
        );
        var panels: [layout.max_panels]annotate.PanelInfo = undefined;
        const sc = a.sceneOf(&g, a.first() + pos, img, &panels);
        const pg = a.padFor(img);
        try w.writer.print(
            "<svg x=\"{d}\" y=\"{d}\" width=\"{d}\" height=\"{d}\">\n",
            .{
                @as(i64, img.x) - pg.offset_x - all.x,
                @as(i64, img.y) - pg.offset_y - all.y,
                pg.w,
                pg.h,
            },
        );
        _ = try annotate.drawSvg(
            arena.allocator(),
            &w.writer,
            .{ .rgba = crop, .w = img.w, .h = img.h },
            o,
            sc,
        );
        try w.writer.writeAll("</svg>\n");
    }
    try doc.end();
    return w.toOwnedSlice();
}

pub const Picture = struct { rgba: []u8, w: u32, h: u32 };

const ExportState = struct { w: u32, h: u32, ui: f32, hover: bool, exporting: bool };

fn boundingBox(g: *const Grid, plain: bool) Rect {
    var box: Rect = .empty;
    for (g.image[0..g.n], g.pad[0..g.n]) |img, pad| box = box.join(
        if (plain) img else img.join(pad),
    );
    return box;
}
