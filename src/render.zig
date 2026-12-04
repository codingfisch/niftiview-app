// `App`'s methods for drawing (aliased in app.zig): `draw` redraws only the panels whose signature
// changed
const std = @import("std");
const nv = @import("niftiview");
const view = nv.view;
const colormap = nv.colormap;
const layout = nv.layout;
const coords = nv.coords;
const resample = nv.resample;
const annotate = nv.annotate;
const app = @import("app.zig");
const menu = @import("menu.zig");
const input = @import("input.zig");
const App = app.App;
const Button = app.Button;
const Grid = app.Grid;
const Icon = app.Icon;
const Layer = app.Layer;
const Rect = app.Rect;
const Scratch = app.Scratch;
const accent = app.accent;
const bg = app.bg;
const btn_on = app.btn_on;
const coord_label = app.coord_label;
const float_bg = app.float_bg;
const float_hover = app.float_hover;
const float_ink = app.float_ink;
const float_ink_hover = app.float_ink_hover;
const hashAny = app.hashAny;
const label_color = app.label_color;
const menu_bg = app.menu_bg;
const view_label = app.view_label;

// valid until the next `draw`; unchanged panels are not redrawn, `dirtyRects()` lists what was.
// Bottom bar and sidebar are always redrawn
pub fn draw(a: *App) (view.Error || error{OutOfMemory})![]const u8 {
    try Scratch.grow(a.gpa, &a.scratch.fb, @as(usize, a.width) * a.height * 4);
    const fb = a.scratch.fb[0 .. @as(usize, a.width) * a.height * 4];
    try a.glyphs.ensure(a.gpa, a.fontPx());
    if (a.isEmpty()) return drawStart(a, fb);
    if (a.currentView().live < a.first() or a.currentView().live >= a.first() + a.shownCells()) a.bindCell(a.first());
    a.syncCells();
    const g = a.computeGrid();
    a.cache.dirty_n = 0;
    const gs = globalSig(a);
    const full = gs != a.cache.global_sig;
    if (full) {
        a.cache.global_sig = gs;
        a.cache.panel_sig = @splat(0);
        const whole: Rect = .{ .x = 0, .y = 0, .w = a.width, .h = a.height };
        menu.fillRect(fb, a.width, whole, bg);
        a.cache.markDirty(whole);
    } else {
        menu.fillRect(fb, a.width, a.barRect(), bg);
    }

    for (a.first()..a.first() + g.n) |k| try drawCell(a, &g, k, fb); // all cells are in sync now
    if (a.hud) drawBar(a, &g, fb);
    a.cache.markDirty(a.barRect());
    if (a.sidebarW() > 0) {
        const mr: Rect = .{ .x = 0, .y = 0, .w = a.sidebarW(), .h = a.height };
        menu.fillRect(fb, a.width, mr, menu_bg);
        var dc = drawer(a, fb, a.pointer.x, a.pointer.y);
        const sb = a.sidebar();
        const max = sb.scrollMax();
        a.menu_scroll = @min(a.menu_scroll, max);
        a.walkSidebar(sb, &dc);
        if (max > 0) {
            const trk = mr.h;
            const total = trk + max;
            const th = @min(trk, @max(a.dp(4), trk * trk / total));
            const ty = mr.y + (trk - th) * a.menu_scroll / max;
            menu.fillRect(
                fb,
                a.width,
                .{ .x = mr.x + mr.w - a.dp(2), .y = ty, .w = a.dp(2), .h = th },
                btn_on,
            );
        }
        a.cache.markDirty(mr);
    }
    for (a.buttons().slice()) |b| {
        drawButton(a, fb, b);
        if (!b.in_bar) a.cache.markDirty(b.rect); // the bar is marked as a whole
    }
    if (a.hud and !a.exporting and a.exporter.open) {
        var h = std.hash.Wyhash.init(3);
        hashAny(&h, .{ gs, a.exporter.dpi, a.exporter.mm });
        if (h.final() != a.exporter.px_key) {
            a.exporter.px = a.exportSize(); // what `picturePng` writes
            a.exporter.px_key = h.final();
        }
        drawPopup(a, fb, a.exportPanelRect(), menu.exportRows);
    }
    if (!a.exporting) { // also without `hud`
        if (a.drop_at != null) drawPopup(a, fb, a.dropPanelRect(), menu.dropRows);
        if (a.pathShown()) drawPopup(a, fb, a.pathPanelRect(), menu.pathRows);
    }
    return fb;
}

// no image: the start screen, redrawn whole; the first image is then drawn in full
fn drawStart(a: *App, fb: []u8) []const u8 {
    a.cache.global_sig = 0;
    a.cache.dirty_n = 0;
    const whole: Rect = .{ .x = 0, .y = 0, .w = a.width, .h = a.height };
    menu.fillRect(fb, a.width, whole, bg);
    a.cache.markDirty(whole);
    var dc = drawer(a, fb, a.pointer.x, a.pointer.y);
    menu.startRows(a, &dc);
    for (a.buttons().slice()) |b| drawButton(a, fb, b);
    if (a.pathShown()) drawPopup(a, fb, a.pathPanelRect(), menu.pathRows);
    return fb;
}

// `menu.exportRows`, `dropRows` or `pathRows`
fn drawPopup(a: *App, fb: []u8, r: Rect, comptime rows: anytype) void {
    menu.fillRect(fb, a.width, r, menu_bg);
    var pc = drawer(a, fb, -1, -1);
    rows(a, &pc);
    a.cache.markDirty(r);
}

fn drawer(a: *const App, fb: []u8, px: i32, py: i32) menu.Drawer {
    return .{
        .fb = fb,
        .stride = a.width,
        .rows = a.height,
        .ui = a.ui,
        .glyphs = &a.glyphs,
        .px = px,
        .py = py,
    };
}

fn drawBar(a: *const App, g: *const Grid, fb: []u8) void {
    const bar = a.barRect();
    var right: i32 = @intCast(a.barEnd());
    if (a.viewsShown()) {
        const x = @as(i32, @intCast(a.viewRects()[0].x -| a.dp(6))) - menu.textW(
            &a.glyphs,
            view_label,
        );
        a.glyphs.draw(
            menu.canvas(a, fb),
            x,
            menu.baselineIn(&a.glyphs, bar.y, bar.h),
            view_label,
            label_color,
        );
    }
    if (a.pagesShown()) {
        const pg = a.pageRects();
        var buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(
            &buf,
            "{d} / {d}",
            .{ a.currentView().page + 1, a.pages() },
        ) catch "";
        var dc = drawer(a, fb, -1, -1);
        dc.centred(
            .{ .x = pg[0].x + pg[0].w, .y = bar.y, .w = pg[1].x - pg[0].x - pg[0].w, .h = bar.h },
            text,
            label_color,
        );
        right = @as(i32, @intCast(pg[0].x)) - @as(i32, @intCast(a.dp(10)));
    }
    const name = std.fs.path.basename(a.liveCell().title.slice());
    a.glyphs.draw(
        menu.canvas(a, fb),
        right - menu.textW(&a.glyphs, name),
        menu.baselineIn(&a.glyphs, bar.y, bar.h),
        name,
        label_color,
    );
    var left: u32 = bar.x + a.dp(8);
    if (!a.exporting) { // the coordinate system button's label
        const cr = a.coordRect();
        a.glyphs.draw(
            menu.canvas(a, fb),
            @intCast(left),
            menu.baselineIn(&a.glyphs, bar.y, bar.h),
            coord_label,
            label_color,
        );
        left = cr.x + cr.w + a.dp(8);
    }
    var buf: [96]u8 = undefined;
    if (a.pointer.hover) a.glyphs.draw(
        menu.canvas(a, fb),
        @intCast(left),
        menu.baselineIn(&a.glyphs, bar.y, bar.h),
        pointerText(a, g, &buf),
        label_color,
    );
}

pub fn pointerText(a: *const App, g: *const Grid, buf: []u8) []const u8 {
    const c = a.liveCell();
    const v = input.voxelAt(a, g, a.pointer.x, a.pointer.y);
    const p = coords.toCoords(c.geom.canonicalAffine(), a.coord_sys, v);
    const value: f32 = @floatCast(c.geom.voxelValue(v, c.frame));
    return std.fmt.bufPrint(
        buf,
        "{d:.0} {d:.0} {d:.0}   {d}",
        .{ p[0], p[1], p[2], value },
    ) catch "";
}

fn drawCell(a: *App, g: *const Grid, k: usize, fb: []u8) (view.Error || error{OutOfMemory})!void {
    const pos = a.onPage(k);
    const ann_sig = annSig(a, g, k);
    var redrawn = false;
    for (g.cellPanels(pos), 0..) |r, i| {
        const gi = pos * a.layout.count + i;
        const sig = panelSig(a, k, i, r, ann_sig);
        if (a.cache.panel_sig[gi] != sig) {
            try drawPanel(a, g, k, i, fb);
            a.cache.panel_sig[gi] = sig;
            a.cache.markDirty(r);
            redrawn = true;
        }
    }
    const pr = g.pad[pos]; // follows the panels' window and colormap
    if (redrawn and !pr.isEmpty()) {
        menu.fillRect(fb, a.width, pr, annotate.pad_color);
        if (!a.drawing_plain) annotateClip(a, g, k, fb, pr);
        a.cache.markDirty(pr);
    }
}

fn drawPanel(a: *App, g: *const Grid, k: usize, panel: usize, fb: []u8) view.Error!void {
    const lc = &a.currentView().cells.items[k];
    const plane = a.layout.panels[panel].plane;
    const info = lc.geom.planeInfo(plane);
    const n = @as(usize, info.width) * info.height;
    const idx = a.sliceOf(k, panel);
    try lc.geom.extract(plane, idx, lc.frame, a.radiological, a.scratch.values[0..n]);
    const r = g.cellPanels(a.onPage(k))[panel];
    // no overlay, a colormap ramp and smoothing: resize the 8-bit palette indices (a quarter of the
    // bytes), then apply the colormap, as the picture pipeline does
    const overlay_shown = !a.overlays_hidden and for (a.currentView().cells.items[k].overlays) |maybe| {
        if (maybe) |o| if (o.visible) break true;
    } else false;
    const resized = r.w != info.width or r.h != info.height;
    const ramp = if (filter(a) != null and !overlay_shown and resized) a.cmap.ramp() else null;
    if (ramp) |palette| {
        const it = a.scratch.tile[0..n];
        colormap.toPaletteIndex(
            a.scratch.values[0..n],
            .of(lc.win, if (a.equalize) lc.eq else null),
            it,
        );
        const dst = fb[(@as(usize, r.y) * a.width + r.x) * 4 ..];
        if (resample.resizeIndexed(
            &a.scratch.rs,
            a.gpa,
            it,
            info.width,
            info.height,
            dst,
            @as(usize, a.width) * 4,
            r.w,
            r.h,
            palette,
            filter(a).?,
        )) |_| {
            return finishPanel(a, g, k, panel, r, fb);
        } else |_| {} // out of memory: the general path below
    }
    const tile = a.scratch.tile[0 .. n * 4];
    colormap.toRgba(
        a.scratch.values[0..n],
        .of(lc.win, if (a.equalize) lc.eq else null),
        a.cmap.lut(),
        tile,
    );
    for (lc.overlays) |maybe| if (maybe) |o| {
        if (!o.visible or a.overlays_hidden) continue;
        const values = a.scratch.ov_values[0..n];
        try lc.geom.extractOnto(
            o.geom,
            plane,
            idx,
            if (lc.frame < o.geom.frameCount()) lc.frame else 0,
            a.radiological,
            values,
        );
        o.style.blender(o.win).onto(values, tile);
    };

    blitScaled(a, fb, r, tile, info.width, info.height);
    finishPanel(a, g, k, panel, r, fb);
}

// the image is already in `fb` at `r`
fn finishPanel(a: *App, g: *const Grid, k: usize, panel: usize, r: Rect, fb: []u8) void {
    if (annotating(a) and !a.drawing_plain) annotateClip(a, g, k, fb, r);
    if (a.hud and a.radiological and !a.exporting) drawSideLabels(a, panel, r, fb);
    if (isFramed(a, k)) {
        const ext = g.image[a.onPage(k)];
        const t = @min(@max(1, a.dp(1)), r.w / 2, r.h / 2);
        if (r.y == ext.y) menu.fillRect(
            fb,
            a.width,
            .{ .x = r.x, .y = r.y, .w = r.w, .h = t },
            accent,
        );
        if (r.y + r.h == ext.y + ext.h) menu.fillRect(
            fb,
            a.width,
            .{ .x = r.x, .y = r.y + r.h - t, .w = r.w, .h = t },
            accent,
        );
        if (r.x == ext.x) menu.fillRect(
            fb,
            a.width,
            .{ .x = r.x, .y = r.y, .w = t, .h = r.h },
            accent,
        );
        if (r.x + r.w == ext.x + ext.w) menu.fillRect(
            fb,
            a.width,
            .{ .x = r.x + r.w - t, .y = r.y, .w = t, .h = r.h },
            accent,
        );
    }
}

fn isFramed(a: *const App, k: usize) bool { // the live cell, under the pointer, all its panels
    return k == a.currentView().live and a.panelCount() > 1 and a.pointer.hover;
}

fn crosshairPixel(a: *const App, k: usize, plane: view.Plane) struct { col: u32, row: u32 } {
    const c = &a.currentView().cells.items[k];
    const ax = view.planeAxes(plane);
    const info = c.geom.planeInfo(plane);
    const col = c.pos[ax.col];
    return .{
        .col = if (a.radiological and ax.col == 0) info.width - 1 - col else col,
        .row = info.height - 1 - c.pos[ax.row],
    };
}

// null (nearest) without smoothing, bilinear while a drag draws too slowly, else Lanczos-3
pub fn filter(a: *const App) ?resample.Filter {
    if (!a.smooth) return null;
    return if (a.fast_filter and a.press.drag != .none and !a.exporting) .bilinear else .lanczos3;
}

fn blitScaled(a: *App, fb: []u8, r: Rect, tile: []const u8, sw: u32, sh: u32) void {
    if (r.w == sw and r.h == sh) {
        for (0..r.h) |y| @memcpy(
            fb[((r.y + y) * a.width + r.x) * 4 ..][0 .. r.w * 4],
            tile[y * r.w * 4 ..][0 .. r.w * 4],
        );
        return;
    }
    const dst = fb[(@as(usize, r.y) * a.width + r.x) * 4 ..];
    const stride = @as(usize, a.width) * 4;
    (if (filter(a)) |f| resample.resizeRgba( // out of memory: nearest needs less
        &a.scratch.rs,
        a.gpa,
        tile,
        sw,
        sh,
        dst,
        stride,
        r.w,
        r.h,
        f,
    ) else resample.resizeNearest(
        &a.scratch.rs,
        a.gpa,
        tile,
        sw,
        sh,
        dst,
        stride,
        r.w,
        r.h,
    )) catch
        // two small index tables, else the panel keeps its old pixels
        resample.resizeNearest(&a.scratch.rs, a.gpa, tile, sw, sh, dst, stride, r.w, r.h) catch {};
}

fn drawSideLabels(a: *const App, panel: usize, r: Rect, fb: []u8) void { // radiological
    if (a.layout.panels[panel].plane == .sagittal) return;
    const cv = menu.canvas(a, fb);
    const gc = &a.glyphs;
    const off: i32 = @intCast(@max(1, a.dp(1)));
    const m: i32 = @intCast(a.dp(3));
    const rx: i32 = @intCast(r.x);
    const mid = @as(i32, @intCast(r.y)) + @divTrunc(@as(i32, @intCast(r.h)) + gc.cap, 2);
    const white: [4]u8 = .{ 255, 255, 255, 255 };
    gc.drawShadow(cv, rx + m, mid, "R", white, off);
    gc.drawShadow(cv, rx + @as(i32, @intCast(r.w)) - m - menu.textW(gc, "L"), mid, "L", white, off);
}

fn drawButton(a: *const App, fb: []u8, b: Button) void {
    switch (b.face) {
        .icon => |icon| iconButton(a, fb, b.rect, icon, b.on),
        .label => |s| labelButton(a, fb, b.rect, s, b.on),
    }
}

fn iconButton(a: *const App, fb: []u8, r: Rect, icon: Icon, on: bool) void {
    const hover = drawFloatBackground(a, fb, r, on);
    const t = a.dp(2);
    const cx = r.x + r.w / 2;
    const cy = r.y + r.h / 2;
    const ink = if (hover) float_ink_hover else float_ink;
    drawIcon(a, fb, icon, cx, cy, t, ink);
}

fn labelButton(a: *const App, fb: []u8, r: Rect, text: []const u8, on: bool) void {
    const hover = drawFloatBackground(a, fb, r, on);
    const x = @as(i32, @intCast(r.x + r.w / 2)) - @divTrunc(menu.textW(&a.glyphs, text), 2);
    a.glyphs.draw(
        menu.canvas(a, fb),
        x,
        menu.baselineIn(&a.glyphs, r.y, r.h),
        text,
        if (hover) float_ink_hover else float_ink,
    );
}

// returns whether the pointer is over it
fn drawFloatBackground(a: *const App, fb: []u8, r: Rect, on: bool) bool {
    const hover = r.contains(a.pointer.x, a.pointer.y);
    const rad = a.dp(6);
    const pad = if (on) btn_on else if (hover) float_hover else float_bg;
    for (r.y..@min(r.y + r.h, a.height)) |y| for (r.x..@min(r.x + r.w, a.width)) |x| {
        const dx = @min(x - r.x, r.x + r.w - 1 - x);
        const dy = @min(y - r.y, r.y + r.h - 1 - y);
        if (dx < rad and dy < rad) {
            const ex = rad - dx - 1;
            const ey = rad - dy - 1;
            if (ex * ex + ey * ey > rad * rad) continue;
        }
        fb[(y * a.width + x) * 4 ..][0..4].* = pad;
    };
    return hover;
}

fn drawIcon(a: *const App, fb: []u8, icon: Icon, cx: u32, cy: u32, t: u32, ink: [4]u8) void {
    switch (icon) {
        .chevron_left, .chevron_right => {
            const n = a.dp(5);
            for (0..n + 1) |i_| {
                const i: u32 = @intCast(i_);
                const x = if (icon == .chevron_right) cx - n / 2 + i else cx + n / 2 -| i;
                menu.fillRect(
                    fb,
                    a.width,
                    .{ .x = x -| t / 2, .y = cy -| n + i, .w = t, .h = t },
                    ink,
                );
                menu.fillRect(
                    fb,
                    a.width,
                    .{ .x = x -| t / 2, .y = cy + n - i, .w = t, .h = t },
                    ink,
                );
            }
        },
        .back => { // the left chevron, its tip moved left, with a shaft to the right
            const n = a.dp(5);
            drawIcon(a, fb, .chevron_left, cx -| n / 2, cy, t, ink);
            menu.fillRect(
                fb,
                a.width,
                .{ .x = cx -| n, .y = cy -| t / 2, .w = 2 * n, .h = t },
                ink,
            );
        },
        .expand, .shrink => {
            const arm: i32 = @intCast(a.dp(3));
            const k: i32 = @intCast(if (icon == .expand) a.dp(5) else a.dp(2));
            const ti: i32 = @intCast(t);
            // towards (-1) or away from (+1) the centre
            const d: i32 = if (icon == .expand) -1 else 1;
            for ([_]i32{ -1, 1 }) |sx| for ([_]i32{ -1, 1 }) |sy| {
                const px = @as(i32, @intCast(cx)) + sx * k;
                const py = @as(i32, @intCast(cy)) + sy * k;
                const ex = px + d * sx * arm; // far ends of the two arms
                const ey = py + d * sy * arm;
                const x0 = @min(px, ex);
                const y0 = @min(py, ey);
                const hy = if (d * sy > 0) py else py - ti;
                const vx = if (d * sx > 0) px else px - ti;
                menu.fillRect(
                    fb,
                    a.width,
                    .{ .x = @intCast(x0), .y = @intCast(hy), .w = @intCast(arm), .h = t },
                    ink,
                );
                menu.fillRect(
                    fb,
                    a.width,
                    .{ .x = @intCast(vx), .y = @intCast(y0), .w = t, .h = @intCast(arm) },
                    ink,
                );
            };
        },
        .sidebar => {
            const bw = a.dp(16);
            const bh = a.dp(12);
            const b: Rect = .{ .x = cx - bw / 2, .y = cy - bh / 2, .w = bw, .h = bh };
            menu.fillRect(fb, a.width, .{ .x = b.x, .y = b.y, .w = b.w, .h = t }, ink);
            menu.fillRect(fb, a.width, .{ .x = b.x, .y = b.y + b.h - t, .w = b.w, .h = t }, ink);
            menu.fillRect(fb, a.width, .{ .x = b.x + b.w - t, .y = b.y, .w = t, .h = b.h }, ink);
            menu.fillRect(fb, a.width, .{ .x = b.x, .y = b.y, .w = b.w * 3 / 8, .h = b.h }, ink);
        },
        .download => {
            const tip = cy + a.dp(2); // the arrow's point
            const n = a.dp(4);
            menu.fillRect(
                fb,
                a.width,
                .{ .x = cx -| t / 2, .y = cy -| a.dp(7), .w = t, .h = a.dp(9) },
                ink,
            );
            for (0..n + 1) |i_| { // head: two arms up and out from the point
                const i: u32 = @intCast(i_);
                menu.fillRect(
                    fb,
                    a.width,
                    .{ .x = cx -| t / 2 -| i, .y = tip -| t -| i, .w = t, .h = t },
                    ink,
                );
                menu.fillRect(
                    fb,
                    a.width,
                    .{ .x = cx -| t / 2 + i, .y = tip -| t -| i, .w = t, .h = t },
                    ink,
                );
            }
            const w = a.dp(14);
            const by = cy + a.dp(6); // the tray: a bottom bar with short sides
            menu.fillRect(fb, a.width, .{ .x = cx -| w / 2, .y = by, .w = w, .h = t }, ink);
            menu.fillRect(
                fb,
                a.width,
                .{ .x = cx -| w / 2, .y = by -| a.dp(4), .w = t, .h = a.dp(4) },
                ink,
            );
            menu.fillRect(
                fb,
                a.width,
                .{ .x = cx -| w / 2 + w -| t, .y = by -| a.dp(4), .w = t, .h = a.dp(4) },
                ink,
            );
        },
        .crosshair => {
            const gap = a.dp(3); // from the centre to the arms' inner ends
            const arm = a.dp(5);
            const h = t / 2;
            menu.fillRect(
                fb,
                a.width,
                .{ .x = cx -| gap -| arm, .y = cy -| h, .w = arm, .h = t },
                ink,
            );
            menu.fillRect(fb, a.width, .{ .x = cx + gap, .y = cy -| h, .w = arm, .h = t }, ink);
            menu.fillRect(
                fb,
                a.width,
                .{ .x = cx -| h, .y = cy -| gap -| arm, .w = t, .h = arm },
                ink,
            );
            menu.fillRect(fb, a.width, .{ .x = cx -| h, .y = cy + gap, .w = t, .h = arm }, ink);
        },
    }
}

fn annotating(a: *const App) bool {
    const n = &a.ann;
    return n.crosshair or n.coordinates or n.header or n.fpath > 0 or a.ann_title.len > 0 or n.cbar != null;
}

// the selected overlay while shown, else the image (the CLI takes the last layer)
fn annLayer(a: *const App, k: usize) Layer {
    if (a.overlays_hidden) return .base;
    const s = a.currentView().active_overlay orelse return .base;
    const o = a.currentView().cells.items[k].overlays[s] orelse return .base;
    return if (o.visible) .{ .overlay = s } else .base;
}

fn layerPath(a: *const App, k: usize, l: Layer) []const u8 {
    const c = &a.currentView().cells.items[k];
    return switch (l) {
        .base => c.title.slice(),
        .overlay => |s| if (c.overlays[s]) |*o| o.name.slice() else "",
    };
}

pub fn annOptions(a: *const App) annotate.Options {
    var o = a.ann;
    o.title = if (a.ann_title.len > 0) a.ann_title.slice() else null;
    o.cbar_title = if (a.ann_cbar_title.len > 0) a.ann_cbar_title.slice() else null;
    o.fontsize = @max(1, a.dp(@floatFromInt(o.fontsize)));
    o.linewidth = @max(1, a.dp(@floatFromInt(o.linewidth)));
    return o;
}

pub fn sceneOf(
    a: *const App,
    g: *const Grid,
    k: usize,
    img: Rect,
    panels: *[layout.max_panels]annotate.PanelInfo,
) annotate.Scene {
    const lc = &a.currentView().cells.items[k];
    const r = g.cellPanels(a.onPage(k));
    for (0..a.layout.count) |i| {
        const plane = a.layout.panels[i].plane;
        var idx = lc.pos;
        idx[view.planeAxes(plane).depth] = a.sliceOf(k, i);
        panels[i] = .{
            .plane = plane,
            .box = .{ .x = r[i].x - img.x, .y = r[i].y - img.y, .w = r[i].w, .h = r[i].h },
            .voxel = idx,
        };
    }
    const l = annLayer(a, k);
    const lg = switch (l) { // the described layer's geometry
        .base => lc.geom,
        .overlay => |s| lc.overlays[s].?.geom,
    };
    const map: annotate.ColorbarMap = switch (l) {
        .base => .ofBase(a.cmap, lc.win, if (a.equalize) lc.eq else null),
        .overlay => |s| .ofOverlay(lc.overlays[s].?.style, lc.overlays[s].?.win),
    };
    const affine = lc.geom.canonicalAffine();
    return .{
        .panels = panels[0..a.layout.count],
        .shape = lc.geom.canonicalShape(),
        .affine = coords.affineFor(affine, a.coord_sys), // only the coordinates annotation uses it
        .radiological = a.radiological,
        .layer = .of(layerPath(a, k, l), lg, affine, map),
    };
}

// only into `clip` (a panel or the padding)
fn annotateClip(a: *App, g: *const Grid, k: usize, fb: []u8, clip: Rect) void {
    if (clip.isEmpty()) return;
    const o = annOptions(a);
    const img = g.image[a.onPage(k)];
    var panels: [layout.max_panels]annotate.PanelInfo = undefined;
    const sc = sceneOf(a, g, k, img, &panels);
    const pg = a.padFor(img);
    const cv: annotate.Canvas = .{
        .rgba = fb[(@as(usize, clip.y) * a.width + clip.x) * 4 ..],
        .w = clip.w,
        .h = clip.h,
        .stride = a.width,
    };
    const vx = @as(i64, img.x) - pg.offset_x - clip.x;
    const vy = @as(i64, img.y) - pg.offset_y - clip.y;
    // out of memory: no bar
    annotate.draw(a.gpa, cv, @intCast(vx), @intCast(vy), img.w, img.h, o, sc) catch {};
}

// part of every panel's signature: a title or a colour bar spans several panels
fn annSig(a: *const App, g: *const Grid, k: usize) u64 {
    var h = std.hash.Wyhash.init(2);
    const on = annotating(a);
    hashAny(&h, .{ on, annOptions(a), a.coord_sys });
    if (!on) return h.final();
    const l = annLayer(a, k);
    hashAny(&h, .{ l, g.image[a.onPage(k)], a.padding() });
    h.update(layerPath(a, k, l));
    // a layout that shows one plane twice draws the crosshair from all panels' slices
    hashAny(&h, a.currentView().cells.items[k].pos);
    for (0..a.layout.count) |i| hashAny(&h, a.sliceOf(k, i));
    return h.final();
}

pub fn dirtyRects(a: *const App) []const Rect {
    return a.cache.dirty[0..a.cache.dirty_n];
}

fn globalSig(a: *const App) u64 {
    var h = std.hash.Wyhash.init(0);
    hashAny(
        &h,
        .{
            a.width,
            a.height,
            a.ui,
            a.hud,
            a.menu,
            a.cache.gen,
            a.layout.count,
            a.currentView().series.len,
            a.padding(),
            a.ann.cbar,
            a.drawing_plain,
            a.exporter.open,
            a.drop_at,
            a.pathShown(),
        },
    );
    hashAny(&h, .{ a.first(), a.shownCells(), a.gridShape() });
    h.update(a.layout_text.slice());
    return h.final();
}

fn panelSig(a: *const App, k: usize, i: usize, r: Rect, ann_sig: u64) u64 {
    const lc = &a.currentView().cells.items[k];
    const plane = a.layout.panels[i].plane;
    const cross = crosshairPixel(a, k, plane);
    var h = std.hash.Wyhash.init(1);
    hashAny(
        &h,
        .{
            plane,
            a.sliceOf(k, i),
            lc.frame,
            lc.win,
            a.cmap,
            a.equalize,
            a.radiological,
            cross.col,
            cross.row,
            a.hud,
            a.ui,
            r,
            ann_sig,
            isFramed(a, k),
            k,
            @intFromPtr(lc.geom.vol.data.ptr),
            a.overlays_hidden,
            filter(a),
        },
    );
    if (a.equalize) hashAny(&h, lc.eq.knots);
    for (lc.overlays) |maybe| if (maybe) |o| {
        hashAny(
            &h,
            .{ o.visible, o.style, o.win, @intFromPtr(o.geom.vol.data.ptr), o.geom.vol.data.len },
        );
    } else hashAny(&h, false);
    return h.final() | 1; // never 0: a panel that must be drawn
}
