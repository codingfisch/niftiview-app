// the sidebar's and the popups' rows, laid out by `Cursor` and walked by a context that draws them
// (`Drawer`) or hit-tests them (`HitTester`, `MenuDumper` in app.zig)
const std = @import("std");
const builtin = @import("builtin");
const nv = @import("niftiview");
const font = nv.font;
const app = @import("app.zig");
const App = app.App;
const Rect = app.Rect;
const Action = app.Action;
const Control = app.Control;
const ArrowGlyph = app.ArrowGlyph;
const StepList = app.StepList;
const Edit = app.Edit;
const EditTarget = app.EditTarget;
const Layer = app.Layer;
const NumSetting = app.NumSetting;
const OverlayOp = app.OverlayOp;
const SliderId = app.SliderId;
const Tab = app.Tab;
const scaled = app.scaled;
const toF64 = app.toF64;
const chevrons = app.chevrons;
const minus_plus = app.minus_plus;
const font_px = app.font_px;
const row_h = app.row_h;
const row_gap = app.row_gap;
const cell_unit = app.cell_unit;
const label_cells = app.label_cells;
const accent = app.accent;
const track = app.track;
const fill = app.fill;
const label_color = app.label_color;
const dim_color = app.dim_color;
const menu_bg = app.menu_bg;
const btn_bg = app.btn_bg;
const btn_on = app.btn_on;
const tab_line = app.tab_line;
const tab_idle = app.tab_idle;
const tab_hover = app.tab_hover;
const check_line = app.check_line;
const check_line_hover = app.check_line_hover;
const arrow_hover_bg = app.arrow_hover_bg;

pub fn textW(gc: *const font.GlyphCache, s: []const u8) i32 {
    return @intFromFloat(@round(font.width(s, gc.size)));
}

pub fn canvas(a: *const App, fb: []u8) font.Canvas {
    return .{ .rgba = fb, .w = a.width, .h = a.height };
}

pub fn baselineIn(gc: *const font.GlyphCache, y: u32, h: u32) i32 {
    return @as(i32, @intCast(y)) + @divFloor(@as(i32, @intCast(h)) + gc.cap + 1, 2);
}

pub fn fillRect(fb: []u8, stride: u32, r: Rect, c: [4]u8) void {
    for (r.y..r.y + r.h) |y| for (r.x..r.x + r.w) |x| {
        fb[(y * stride + x) * 4 ..][0..4].* = c;
    };
}

// antialiased, round caps; pixel centres at +0.5; clipped to the framebuffer
fn stroke(fb: []u8, stride: u32, x0: f64, y0: f64, x1: f64, y1: f64, t: f64, c: [4]u8) void {
    const rows = fb.len / 4 / stride;
    const h = t / 2;
    const xa: usize = @intFromFloat(@max(0, @floor(@min(x0, x1) - h - 1)));
    const ya: usize = @intFromFloat(@max(0, @floor(@min(y0, y1) - h - 1)));
    const xb: usize = @min(stride, @as(usize, @intFromFloat(@max(0, @ceil(@max(x0, x1) + h + 1)))));
    const yb: usize = @min(rows, @as(usize, @intFromFloat(@max(0, @ceil(@max(y0, y1) + h + 1)))));
    const dx = x1 - x0;
    const dy = y1 - y0;
    const len2 = dx * dx + dy * dy;
    for (ya..yb) |y| for (xa..xb) |x| {
        const px = toF64(x) + 0.5 - x0;
        const py = toF64(y) + 0.5 - y0;
        const u = if (len2 == 0) 0 else std.math.clamp((px * dx + py * dy) / len2, 0, 1);
        const ex = px - u * dx;
        const ey = py - u * dy;
        const cov = std.math.clamp(h + 0.5 - @sqrt(ex * ex + ey * ey), 0, 1);
        if (cov <= 0) continue;
        const a: u16 = @intFromFloat(@round(cov * 255));
        const p = fb[(y * stride + x) * 4 ..][0..3];
        for (p, c[0..3]) |*q, v| q.* = @intCast(
            (@as(u16, q.*) * (255 - a) + @as(u16, v) * a + 127) / 255,
        );
    };
}

fn arrowIcon(fb: []u8, stride: u32, r: Rect, g: ArrowGlyph, ui: f32, c: [4]u8) void {
    const k: f64 = ui;
    const t = @max(1.0, 1.5 * k);
    const cx = toF64(r.x) + toF64(r.w) / 2;
    const cy = toF64(r.y) + toF64(r.h) / 2;
    const n = 4.5 * k; // half the chevron's height (its width is half of that: 45 degree legs)
    const m = 4.5 * k; // half the minus / plus
    switch (g) {
        .prev, .next => {
            const d: f64 = if (g == .next) 1 else -1;
            stroke(fb, stride, cx - d * n / 2, cy - n, cx + d * n / 2, cy, t, c);
            stroke(fb, stride, cx + d * n / 2, cy, cx - d * n / 2, cy + n, t, c);
        },
        .minus, .plus => {
            stroke(fb, stride, cx - m, cy, cx + m, cy, t, c);
            if (g == .plus) stroke(fb, stride, cx, cy - m, cx, cy + m, t, c);
        },
    }
}

pub const Drawer = struct {
    fb: []u8,
    stride: u32,
    rows: u32,
    ui: f32,
    glyphs: *const font.GlyphCache,
    px: i32 = -1,
    py: i32 = -1,
    pub fn control(c: *Drawer, k: Control) void {
        switch (k.kind) {
            .text => c.text(k.rect, k.label, k.color),
            .selection => c.selection(k.rect, k.label),
            .button => c.button(k.rect, k.label, k.on),
            .header => c.header(k.rect, k.label, k.on),
            .check => c.check(k.rect, k.label, k.on),
            .link => c.link(k.rect, k.label),
            .arrow => c.arrow(k.rect, k.glyph),
            .slider => c.slider(k.rect, k.t, k.label, k.slider),
        }
    }
    fn cv(c: *Drawer) font.Canvas {
        return .{ .rgba = c.fb, .w = c.stride, .h = c.rows };
    }
    pub fn text(c: *Drawer, r: Rect, s: []const u8, color: [4]u8) void {
        c.glyphs.draw(c.cv(), @intCast(r.x), baselineIn(c.glyphs, r.y, r.h), s, color);
    }
    fn button(c: *Drawer, r: Rect, s: []const u8, on: bool) void { // cut from the left to fit
        fillRect(c.fb, c.stride, r, if (on) btn_on else btn_bg);
        c.centred(r, buttonLabel(s, r.w, c.ui), label_color);
    }
    fn selection(c: *Drawer, r: Rect, s: []const u8) void {
        const l = buttonLabel(s, r.w, c.ui);
        const tw: u32 = @intFromFloat(@round(font.width(l, c.glyphs.size)));
        const pad = scaled(c.ui, 1);
        const h = @min(r.h, c.glyphs.size + 2 * pad);
        const x = if (tw < r.w) r.x + (r.w - tw) / 2 else r.x;
        fillRect(
            c.fb,
            c.stride,
            .{ .x = x -| pad, .y = r.y + (r.h - h) / 2, .w = @min(tw + 2 * pad, r.w), .h = h },
            accent,
        );
        c.centred(r, l, label_color);
    }
    pub fn centred(c: *Drawer, r: Rect, s: []const u8, color: [4]u8) void {
        const tw: u32 = @intFromFloat(@round(font.width(s, c.glyphs.size)));
        c.text(
            .{ .x = if (tw < r.w) r.x + (r.w - tw) / 2 else r.x, .y = r.y, .w = r.w, .h = r.h },
            s,
            color,
        );
    }
    fn header(c: *Drawer, r: Rect, s: []const u8, open: bool) void {
        // the 1 px gap right of the tab gets the line too, so it runs unbroken
        const gap = scaled(c.ui, 1);
        fillRect(
            c.fb,
            c.stride,
            .{ .x = r.x, .y = r.y, .w = @min(r.w + gap, c.stride -| r.x), .h = r.h },
            menu_bg,
        );
        const base = @max(1, scaled(c.ui, 1));
        fillRect(
            c.fb,
            c.stride,
            .{ .x = r.x, .y = r.y + r.h -| base, .w = @min(r.w + gap, c.stride -| r.x), .h = base },
            tab_line,
        );
        const hover = r.contains(c.px, c.py);
        c.centred(
            r,
            buttonLabel(s, r.w, c.ui),
            if (open) label_color else if (hover) tab_hover else tab_idle,
        );
        if (open) {
            const ul = @max(1, scaled(c.ui, 2));
            fillRect(
                c.fb,
                c.stride,
                .{ .x = r.x, .y = r.y + r.h -| ul, .w = r.w, .h = ul },
                accent,
            );
        }
    }
    fn arrow(c: *Drawer, r: Rect, g: ArrowGlyph) void {
        const hover = r.contains(c.px, c.py);
        if (hover) fillRect(c.fb, c.stride, r, arrow_hover_bg);
        arrowIcon(c.fb, c.stride, r, g, c.ui, if (hover) label_color else tab_idle);
    }
    fn link(c: *Drawer, r: Rect, s: []const u8) void {
        c.centred(r, s, if (r.contains(c.px, c.py)) label_color else dim_color);
    }
    fn check(c: *Drawer, r: Rect, s: []const u8, on: bool) void {
        c.text(r, s, label_color);
        const bs = @min(r.h, scaled(c.ui, 14));
        const box: Rect = .{ .x = r.x + r.w -| bs, .y = r.y + (r.h - bs) / 2, .w = bs, .h = bs };
        if (bs < 4) return fillRect(c.fb, c.stride, box, if (on) accent else check_line);
        const hover = r.contains(c.px, c.py);
        if (on) {
            fillRect(c.fb, c.stride, box, accent);
            const t = @max(1.0, 1.75 * @as(f64, c.ui));
            const b = toF64(bs);
            const bx = toF64(box.x);
            const by = toF64(box.y);
            stroke(
                c.fb,
                c.stride,
                bx + 0.22 * b,
                by + 0.50 * b,
                bx + 0.42 * b,
                by + 0.70 * b,
                t,
                label_color,
            );
            stroke(
                c.fb,
                c.stride,
                bx + 0.42 * b,
                by + 0.70 * b,
                bx + 0.78 * b,
                by + 0.30 * b,
                t,
                label_color,
            );
        } else {
            const lw = @max(1, scaled(c.ui, 1));
            const col = if (hover) check_line_hover else check_line;
            fillRect(c.fb, c.stride, .{ .x = box.x, .y = box.y, .w = box.w, .h = lw }, col);
            fillRect(
                c.fb,
                c.stride,
                .{ .x = box.x, .y = box.y + box.h - lw, .w = box.w, .h = lw },
                col,
            );
            fillRect(c.fb, c.stride, .{ .x = box.x, .y = box.y, .w = lw, .h = box.h }, col);
            fillRect(
                c.fb,
                c.stride,
                .{ .x = box.x + box.w - lw, .y = box.y, .w = lw, .h = box.h },
                col,
            );
        }
    }
    // the track's top is the last slice
    fn slider(c: *Drawer, r: Rect, t: f32, s: []const u8, id: SliderId) void {
        const band = scaled(c.ui, row_h);
        const name = switch (id) {
            .x => "Sagittal",
            .y => "Coronal",
            .z => "Axial",
            .t => "Time",
        };
        c.centred(
            .{ .x = r.x, .y = r.y, .w = r.w, .h = band },
            buttonLabel(name, r.w, c.ui),
            dim_color,
        );
        c.centred(.{ .x = r.x, .y = r.y + r.h -| band, .w = r.w, .h = band }, s, label_color);
        const tr = sliderTrack(r, c.ui);
        if (tr.h < 2) return;
        const tw = @max(1, scaled(c.ui, 4));
        const cx = r.x + r.w / 2;
        const hh = @max(1, scaled(c.ui, 4));
        const hy = tr.y + @as(u32, @intFromFloat(@round((1 - t) * toF64(tr.h -| hh))));
        fillRect(c.fb, c.stride, .{ .x = cx -| tw / 2, .y = tr.y, .w = tw, .h = tr.h }, track);
        fillRect(
            c.fb,
            c.stride,
            .{ .x = cx -| tw / 2, .y = hy, .w = tw, .h = tr.y + tr.h - hy },
            fill,
        );
        const hw = @min(scaled(c.ui, 16), r.w);
        fillRect(c.fb, c.stride, .{ .x = cx -| hw / 2, .y = hy, .w = hw, .h = hh }, accent);
    }
};

pub fn sliderTrack(r: Rect, ui: f32) Rect {
    const band = scaled(ui, row_h + 4);
    return .{ .x = r.x, .y = r.y + band, .w = r.w, .h = r.h -| 2 * band };
}

pub const Cursor = struct {
    x: u32,
    y: u32,
    w: u32,
    limit: u32,
    ui: f32,
    top: u32 = 0, // rows above `top` (after scrolling) are skipped like rows below `limit`
    scroll: u32 = 0,
    r: Rect = undefined,
    cx: u32 = 0,
    rx: u32 = 0,

    pub fn row(m: *Cursor) ?Rect { // null once it no longer fits the window
        const h = scaled(m.ui, row_h);
        const sy = @as(i64, m.y) - m.scroll; // m.y is the unscrolled position
        m.r = .{ .x = m.x, .y = @intCast(@max(sy, 0)), .w = m.w, .h = h };
        m.cx = m.x;
        m.rx = m.x + m.w;
        m.y += h + scaled(m.ui, row_gap);
        return if (sy >= m.top and sy + h <= m.limit) m.r else null;
    }
    fn cell(m: *Cursor, chars: u32) Rect {
        const w = scaled(m.ui, @floatFromInt(chars * cell_unit + 6));
        defer m.cx += w + scaled(m.ui, 2);
        return .{ .x = m.cx, .y = m.r.y, .w = w, .h = m.r.h };
    }
    fn cellRight(m: *Cursor, chars: u32) Rect {
        const w = scaled(m.ui, @floatFromInt(chars * cell_unit + 6));
        m.rx -|= w;
        defer m.rx -|= scaled(m.ui, 2);
        return .{ .x = m.rx, .y = m.r.y, .w = w, .h = m.r.h };
    }
    fn rest(m: Cursor) Rect {
        return .{ .x = m.cx, .y = m.r.y, .w = m.rx -| m.cx, .h = m.r.h };
    }
};

// `chars` cells wide, 0 = the rest of the row
fn editField(
    a: *const App,
    ctx: anytype,
    m: *Cursor,
    chars: u32,
    tg: EditTarget,
    idle: []const u8,
) void {
    // while typing the end (at the cursor) is shown, otherwise the start
    const r = if (chars == 0) m.rest() else m.cell(chars);
    var b: [Edit.cap + 1]u8 = undefined;
    const typing = editShown(a, tg, &b, labelRoom(r.w, a.ui));
    ctx.control(
        .{
            .kind = .button,
            .rect = r,
            .label = typing orelse idle,
            .action = .{ .edit = tg },
            .on = typing != null,
        },
    );
    if (typing) |s| if (a.edit.?.all_selected) ctx.control(.{
        .kind = .selection,
        .rect = r,
        .label = s,
    });
}

// null while `tg` is not edited
pub fn editShown(a: *const App, tg: EditTarget, b: *[Edit.cap + 1]u8, room: f64) ?[]const u8 {
    const e = a.edit orelse return null;
    if (!std.meta.eql(e.target, tg)) return null;
    const v = e.shown(b);
    return editView(v.s, v.end, a.fontPx(), room);
}

pub fn labelRoom(w: u32, ui: f32) f64 { // cells already have room around their text
    return toF64(w) - toF64(scaled(ui, 2));
}

pub fn buttonLabel(s: []const u8, w: u32, ui: f32) []const u8 {
    return s[0..font.fitPrefix(s, @max(1, scaled(ui, font_px)), labelRoom(w, ui))];
}

fn labeled(ctx: anytype, m: *Cursor, label: []const u8) bool { // false when the row is not shown
    const r = m.row() orelse return false;
    ctx.control(
        .{ .kind = .text, .rect = .{ .x = r.x, .y = r.y, .w = 0, .h = r.h }, .label = label },
    );
    m.cx = r.x + scaled(m.ui, label_cells * cell_unit);
    return true;
}

fn arrowField(
    a: *const App,
    ctx: anytype,
    m: *Cursor,
    text: []const u8,
    tg: ?EditTarget,
    glyphs: [2]ArrowGlyph,
    acts: [2]Action,
) void {
    ctx.control(.{ .kind = .arrow, .rect = m.cell(1), .glyph = glyphs[0], .action = acts[0] });
    const plus = m.cellRight(1);
    if (tg) |t| editField(a, ctx, m, 0, t, text) else {
        const mid = m.rest();
        const s = buttonLabel(text, mid.w, m.ui);
        const tw: u32 = @intFromFloat(@round(font.width(s, a.fontPx())));
        ctx.control(
            .{
                .kind = .text,
                .rect = .{ .x = mid.x + (mid.w -| tw) / 2, .y = mid.y, .w = mid.w, .h = mid.h },
                .label = s,
            },
        );
    }
    ctx.control(.{ .kind = .arrow, .rect = plus, .glyph = glyphs[1], .action = acts[1] });
}

fn checkRow(ctx: anytype, m: *Cursor, label: []const u8, act: Action, on: bool) void {
    const r = m.row() orelse return;
    ctx.control(.{ .kind = .check, .rect = r, .label = label, .action = act, .on = on });
}

// as many decimals as `step` (10 -> "1234", 0.01 -> "0.37"), no trailing zeros; beyond 1e6
// scientific
fn fmtNum(b: []u8, v: f32, step: f32) []const u8 {
    if (!(@abs(v) < 1e6)) return std.fmt.bufPrint(b, "{e:.3}", .{v}) catch "";
    const dec: usize = if (step > 0 and std.math.isFinite(step)) @intFromFloat(
        std.math.clamp(-@floor(std.math.log10(step) + 1e-3), 0, 8),
    ) else 4;
    return trimTrailingZeros(std.fmt.bufPrint(b, "{[0]d:.[1]}", .{ v, dec }) catch "");
}

pub fn tabRows(a: *const App, t: Tab, ctx: anytype, m: *Cursor) void {
    switch (t) {
        .main => mainRows(a, ctx, m),
        .image => imageRows(a, ctx, m),
        .overlay => overlayRows(a, ctx, m),
        .annotate => annotateRows(a, ctx, m),
    }
}

fn mainRows(a: *const App, ctx: anytype, m: *Cursor) void {
    if (labeled(ctx, m, "Layout")) arrowField(
        a,
        ctx,
        m,
        a.layout_text.slice(),
        .layout,
        chevrons,
        stepActs(.layout),
    );
    if (labeled(ctx, m, "Colormap")) arrowField(
        a,
        ctx,
        m,
        @tagName(a.cmap),
        null,
        chevrons,
        .{ .{ .key = .cmap_prev }, .{ .key = .cmap_next } },
    );
    checkRow(ctx, m, "Radiological", .{ .key = .toggle_radiological }, a.radiological);
    numSettingRow(a, ctx, m, "Max samples", .cells_per_page);
    numSettingRow(a, ctx, m, "Rows (0 = auto)", .nrows);
}

fn stepActs(list: StepList) [2]Action {
    return .{ .{ .step = .{ .list = list, .d = -1 } }, .{ .step = .{ .list = list, .d = 1 } } };
}

// independent of what is loaded (`sidebar`)
pub fn openRows(a: *const App, ctx: anytype, m: *Cursor) void {
    if (a.currentView().series.len > 0) {
        if (labeled(ctx, m, "DICOM series")) {
            const cv = a.currentView();
            const name: []const u8 = if (cv.series_current < cv.series.len) cv.series[cv.series_current] else "";
            arrowField(a, ctx, m, name, null, chevrons, stepActs(.series));
        }
    }
    if (m.row()) |r| ctx.control(.{
        .kind = .button,
        .rect = r,
        .label = "Open or drop files...",
        .action = .{ .request = .open_file },
    });
    if (a.path_open) if (m.row()) |r| ctx.control(.{
        .kind = .link,
        .rect = r,
        .label = buttonLabel(go_to_path_label, r.w, m.ui),
        .action = .{ .key = .go_to_path },
    });
    if (a.templates.len > 0 and labeled(ctx, m, "Template")) {
        const name: []const u8 = if (a.templateShown()) |i| a.templates[i] else "-";
        arrowField(a, ctx, m, name, null, chevrons, stepActs(.template));
    }
    for (a.tools, 0..) |name, i| if (m.row()) |r| ctx.control(.{
        .kind = .button,
        .rect = r,
        .label = buttonLabel(name, r.w, m.ui),
        .action = .{ .request = .{ .tool = @intCast(i) } },
    });
    if (a.tool_status.len > 0) if (m.row()) |r| ctx.control(.{
        .kind = .text,
        .rect = r,
        .label = buttonLabel(a.tool_status.slice(), r.w, m.ui),
    });
    if (m.row()) |r| ctx.control(.{
        .kind = .button,
        .rect = r,
        .label = "Reset settings",
        .action = .{ .key = .reset_settings },
    });
}

pub const go_to_path_label = "or type a path (" ++ (if (builtin.os.tag == .macos) "Cmd" else "Ctrl") ++ "+L)";

// all of `s`, else its end while that shows the cursor, else from where the cursor just fits on
pub fn editView(s: []const u8, end: usize, size: u32, max_w: f64) []const u8 {
    if (font.width(s, size) <= max_w) return s;
    const tail = font.fitSuffix(s, size, max_w);
    if (tail < end) return s[tail..];
    const lo = font.fitSuffix(s[0..end], size, max_w);
    return s[lo..][0..font.fitPrefix(s[lo..], size, max_w)];
}

fn buttonPair(ctx: anytype, m: *Cursor, labels: [2][]const u8, acts: [2]Action) void {
    const r = m.rest();
    const gap = scaled(m.ui, 2);
    const w0 = (r.w -| gap) / 2;
    ctx.control(
        .{
            .kind = .button,
            .rect = .{ .x = r.x, .y = r.y, .w = w0, .h = r.h },
            .label = labels[0],
            .action = acts[0],
        },
    );
    ctx.control(
        .{
            .kind = .button,
            .rect = .{ .x = r.x + w0 + gap, .y = r.y, .w = r.w -| w0 -| gap, .h = r.h },
            .label = labels[1],
            .action = acts[1],
        },
    );
}

// the crosshair is a floating button (`App.floatRect`)
fn annotateRows(a: *const App, ctx: anytype, m: *Cursor) void {
    checkRow(ctx, m, "Coordinates", .{ .key = .toggle_coordinates }, a.ann.coordinates);
    checkRow(ctx, m, "Header", .{ .key = .toggle_header }, a.ann.header);
    numSettingRow(a, ctx, m, "Filepath", .fpath);
    if (labeled(ctx, m, "Title")) editField(a, ctx, m, 0, .title, a.ann_title.slice());
    numSettingRow(a, ctx, m, "Fontsize", .fontsize);
    if (labeled(ctx, m, "Colorbar")) arrowField(
        a,
        ctx,
        m,
        if (a.ann.cbar) |s| @tagName(s) else "off",
        null,
        chevrons,
        stepActs(.cbar),
    );
    checkRow(ctx, m, "Colorbar padding", .{ .key = .toggle_cbar_pad }, a.ann.cbar_pad);
    if (labeled(ctx, m, "Colorbar title")) editField(
        a,
        ctx,
        m,
        0,
        .cbar_title,
        a.ann_cbar_title.slice(),
    );
}

fn exportSettingRow(
    a: *const App,
    ctx: anytype,
    m: *Cursor,
    lw: u32,
    label: []const u8,
    n: NumSetting,
    d: f32,
    comptime dec: u8,
) void {
    const r = m.row().?;
    ctx.control(
        .{ .kind = .text, .rect = .{ .x = r.x, .y = r.y, .w = lw, .h = r.h }, .label = label },
    );
    m.cx = r.x + lw;
    numSettingField(a, ctx, m, n, d, dec);
}

fn numSettingRow(a: *const App, ctx: anytype, m: *Cursor, label: []const u8, n: NumSetting) void {
    if (labeled(ctx, m, label)) numSettingField(a, ctx, m, n, 1, 2);
}

fn numSettingField(
    a: *const App,
    ctx: anytype,
    m: *Cursor,
    n: NumSetting,
    d: f32,
    comptime dec: u8,
) void {
    var b: [32]u8 = undefined;
    const v = trimTrailingZeros(
        std.fmt.bufPrint(
            &b,
            "{d:." ++ std.fmt.comptimePrint("{d}", .{dec}) ++ "}",
            .{a.numSetting(n)},
        ) catch "",
    );
    arrowField(
        a,
        ctx,
        m,
        v,
        .{ .num = n },
        minus_plus,
        .{ .{ .num_step = .{ .n = n, .d = -d } }, .{ .num_step = .{ .n = n, .d = d } } },
    );
}

pub fn trimTrailingZeros(s0: []const u8) []const u8 {
    var s = s0;
    if (std.mem.indexOfScalar(u8, s, '.') != null) {
        while (s[s.len - 1] == '0') s = s[0 .. s.len - 1];
        if (s[s.len - 1] == '.') s = s[0 .. s.len - 1];
    }
    return if (std.mem.eql(u8, s, "-0")) "0" else s;
}

fn imageRows(a: *const App, ctx: anytype, m: *Cursor) void {
    checkRow(ctx, m, "Equalize histogram", .{ .key = .toggle_equalize }, a.equalize);
    layerRows(a, ctx, m, .base);
    checkRow(ctx, m, "Interpolate", .{ .key = .toggle_smooth }, a.smooth);
}

fn overlayRows(a: *const App, ctx: anytype, m: *Cursor) void {
    if (m.row() != null) buttonPair(
        ctx,
        m,
        .{ "Add overlay...", "Clear overlays" },
        .{ .{ .request = .add_overlay }, .{ .key = .clear_overlays } },
    );
    if (a.atlases.len > 0 and labeled(ctx, m, "Atlas")) {
        const name: []const u8 = if (a.atlasShown()) |s| a.atlases[s.atlas] else "-";
        arrowField(a, ctx, m, name, null, chevrons, stepActs(.atlas));
    }
    _ = m.row();
    for (a.liveCell().overlays, 0..) |maybe, i| if (maybe) |o| {
        const slot: u8 = @intCast(i);
        if (m.row() != null) {
            ctx.control(
                .{
                    .kind = .button,
                    .rect = m.cell(4),
                    .label = if (o.visible) "show" else "hide",
                    .action = overlayAction(slot, .show),
                    .on = o.visible,
                },
            );
            const x = m.cellRight(1);
            ctx.control(
                .{
                    .kind = .button,
                    .rect = m.rest(),
                    .label = std.fs.path.basename(o.name.slice()),
                    .action = overlayAction(slot, .select),
                    .on = a.currentView().active_overlay == slot,
                },
            );
            ctx.control(
                .{
                    .kind = .button,
                    .rect = x,
                    .label = "x",
                    .action = overlayAction(slot, .remove),
                },
            );
        }
    };
    const slot = a.currentView().active_overlay orelse return;
    const o = a.liveCell().overlays[slot] orelse return;
    const st = o.style;
    _ = m.row();
    var buf: [32]u8 = undefined;
    if (labeled(ctx, m, "Opacity [%]")) arrowField(
        a,
        ctx,
        m,
        std.fmt.bufPrint(&buf, "{d:.0}", .{st.alpha * 100}) catch "",
        null,
        minus_plus,
        .{ overlayAction(slot, .alpha_down), overlayAction(slot, .alpha_up) },
    );
    if (labeled(ctx, m, "Colormap")) arrowField(
        a,
        ctx,
        m,
        @tagName(st.cmap),
        null,
        chevrons,
        .{ overlayAction(slot, .cmap_prev), overlayAction(slot, .cmap_next) },
    );
    layerRows(a, ctx, m, .{ .overlay = slot });
    if (labeled(ctx, m, "Transparent if")) {
        const rule: []const u8 = if (st.transp) |tr| switch (tr.op) {
            .eq => "=",
            .lt => "<",
            .abs_lt => "|x|<",
        } else "never";
        ctx.control(
            .{
                .kind = .button,
                .rect = m.cell(5),
                .label = rule,
                .action = overlayAction(slot, .transp),
            },
        );
        var nb: [32]u8 = undefined;
        if (st.transp) |tr| editField(
            a,
            ctx,
            m,
            0,
            .{ .thr = slot },
            fmtNum(&nb, tr.v, a.winStep(.{ .overlay = slot })),
        );
    }
    checkRow(ctx, m, "Is atlas", overlayAction(slot, .atlas), st.atlas);
}

// an overlay (a statistical map, a mask, an atlas) is windowed by value: no percentile rows, its
// automatic window is the whole range
fn layerRows(a: *const App, ctx: anytype, m: *Cursor, l: Layer) void {
    const q = a.layerQ(l);
    var b: [32]u8 = undefined;
    if (l == .base) for ([_]bool{ false, true }) |hi| if (labeled(
        ctx,
        m,
        if (hi) "" else "Percentile range",
    )) {
        const v: ?f32 = if (q) |x| x[@intFromBool(hi)] else null;
        const text = if (v) |x| std.fmt.bufPrint(&b, "{d:.1}", .{x}) catch "" else "-";
        arrowField(
            a,
            ctx,
            m,
            text,
            .{ .q = .{ .layer = l, .hi = hi } },
            minus_plus,
            .{
                .{ .q_step = .{ .layer = l, .hi = hi, .d = -1 } },
                .{ .q_step = .{ .layer = l, .hi = hi, .d = 1 } },
            },
        );
    };
    const w = a.layerWin(l) orelse return;
    for ([_]bool{ false, true }) |hi| if (labeled(ctx, m, if (hi) "" else "Value range")) {
        arrowField(
            a,
            ctx,
            m,
            fmtNum(&b, if (hi) w.hi else w.lo, a.winStep(l)),
            .{ .win = .{ .layer = l, .hi = hi } },
            minus_plus,
            .{
                .{ .win_step = .{ .layer = l, .hi = hi, .d = -1 } },
                .{ .win_step = .{ .layer = l, .hi = hi, .d = 1 } },
            },
        );
    };
    if (m.row()) |r| ctx.control(.{
        .kind = .button,
        .rect = r,
        .label = "Reset range",
        .action = .{ .layer_reset = l },
    });
}

fn overlayAction(slot: u8, op: OverlayOp) Action {
    return .{ .overlay = .{ .slot = slot, .op = op } };
}

// the file type (PNG or SVG) is chosen in the platform's save dialog
pub fn exportRows(a: *const App, ctx: anytype) void {
    const p = a.exportPanelRect();
    const pad = a.dp(8);
    var m: Cursor = .{
        .x = p.x + pad,
        .y = p.y + pad,
        .w = p.w -| 2 * pad,
        .limit = std.math.maxInt(u32),
        .ui = a.ui,
    };
    const lw = a.dp(74);
    var b: [48]u8 = undefined;
    exportSettingRow(a, ctx, &m, lw, "Width px", .export_w, 10, 0);
    exportSettingRow(a, ctx, &m, lw, "Width mm", .export_mm, 1, 1);
    {
        const r = m.row().?;
        var labels: [app.export_mms.len + 1][8]u8 = undefined;
        var bs: [app.export_mms.len + 1]struct { s: []const u8, action: Action, on: bool } = undefined;
        bs[0] = .{ .s = "Screen", .action = .{ .export_mm = null }, .on = a.exporter.mm == null };
        for (app.export_mms, 1..) |v, i| bs[i] = .{
            .s = std.fmt.bufPrint(&labels[i], "{d}", .{v}) catch "",
            .action = .{ .export_mm = v },
            .on = a.exporter.mm == @as(f32, @floatFromInt(v)),
        };
        const gap = a.dp(2);
        const sw = a.dp(52); // "Screen" is wider than the numbers
        const n: u32 = app.export_mms.len;
        const bw = (r.w -| lw -| sw -| n * gap) / n;
        ctx.control(
            .{
                .kind = .button,
                .rect = .{ .x = r.x + lw, .y = r.y, .w = sw, .h = r.h },
                .label = bs[0].s,
                .action = bs[0].action,
                .on = bs[0].on,
            },
        );
        for (bs[1..], 0..) |bt, i| ctx.control(.{
            .kind = .button,
            .rect = .{
                .x = r.x + lw + sw + gap + @as(u32, @intCast(i)) * (bw + gap),
                .y = r.y,
                .w = bw,
                .h = r.h,
            },
            .label = bt.s,
            .action = bt.action,
            .on = bt.on,
        });
    }
    exportSettingRow(a, ctx, &m, lw, "DPI", .export_dpi, 10, 0);
    {
        const r = m.row().?;
        const gap = a.dp(2);
        const n: u32 = app.export_dpis.len;
        const bw = (r.w -| lw -| (n - 1) * gap) / n;
        const dpi = a.exportDpi();
        for (app.export_dpis, 0..) |d, i| {
            const bx = r.x + lw + @as(u32, @intCast(i)) * (bw + gap);
            var lb: [8]u8 = undefined;
            ctx.control(
                .{
                    .kind = .button,
                    .rect = .{ .x = bx, .y = r.y, .w = bw, .h = r.h },
                    .label = std.fmt.bufPrint(&lb, "{d}", .{d}) catch "",
                    .action = .{ .export_dpi = d },
                    .on = dpi == toF64(d),
                },
            );
        }
    }
    var r = m.row().?;
    const mm = 25.4 / a.exportDpi();
    ctx.control(
        .{
            .kind = .text,
            .rect = r,
            .label = std.fmt.bufPrint(
                &b,
                "Height {d} px, {d:.1} mm",
                .{ a.exporter.px[1], toF64(a.exporter.px[1]) * mm },
            ) catch "",
            .color = dim_color,
        },
    );
    r = m.row().?;
    ctx.control(
        .{
            .kind = .button,
            .rect = r,
            .label = "Export PNG / SVG...",
            .action = .{ .request = .save_picture },
        },
    );
}

// the start screen (no image): Open, then the templates side by side (`App.startPanelRect`)
pub fn startRows(a: *const App, ctx: anytype) void {
    const p = a.startPanelRect();
    ctx.control(.{
        .kind = .button,
        .rect = .{ .x = p.x, .y = p.y, .w = p.w, .h = a.dp(app.start_open_h) },
        .label = "Open or drop files...",
        .action = .{ .request = .open_file },
        .on = true,
    });
    const n: u32 = @intCast(a.templates.len);
    if (n == 0) return;
    const rh = a.dp(row_h);
    const y = p.y + a.dp(app.start_open_h + app.start_gap);
    const hint = "or start with a template";
    const tw: u32 = @intFromFloat(@round(font.width(hint, a.fontPx())));
    ctx.control(.{
        .kind = .text,
        .rect = .{ .x = p.x + (p.w -| tw) / 2, .y = y, .w = tw, .h = rh },
        .label = hint,
        .color = dim_color,
    });
    const gap = a.dp(4);
    const bw = (p.w -| (n - 1) * gap) / n;
    for (a.templates, 0..) |name, i| {
        const k: u32 = @intCast(i);
        ctx.control(.{
            .kind = .button,
            .rect = .{ .x = p.x + k * (bw + gap), .y = y + rh + a.dp(4), .w = bw, .h = rh },
            .label = buttonLabel(name, bw, a.ui),
            .action = .{ .request = .{ .open_template = k } },
        });
    }
}

pub fn dropRows(a: *const App, ctx: anytype) void {
    const p = a.dropPanelRect();
    const pad = a.dp(8);
    const rh = a.dp(row_h);
    const rows = [_]struct { label: []const u8, choice: app.DropChoice }{
        .{ .label = "Open as image", .choice = .image },
        .{ .label = "Add to grid", .choice = .grid },
        .{ .label = "Add as overlay", .choice = .overlay },
    };
    for (rows, 0..) |row, i| {
        const y = p.y + pad + @as(u32, @intCast(i)) * (rh + a.dp(4));
        ctx.control(
            .{
                .kind = .button,
                .rect = .{ .x = p.x + pad, .y = y, .w = p.w -| 2 * pad, .h = rh },
                .label = row.label,
                .action = .{ .request = .{ .drop = row.choice } },
                .on = row.choice == .image,
            },
        );
    }
}

pub fn pathRows(a: *const App, ctx: anytype) void {
    const p = a.pathPanelRect();
    const pad = a.dp(8);
    var m: Cursor = .{
        .x = p.x + pad,
        .y = p.y + pad,
        .w = p.w -| 2 * pad,
        .limit = std.math.maxInt(u32),
        .ui = a.ui,
    };
    if (m.row()) |r| {
        const inset = a.dp(4);
        var b: [Edit.cap + 1]u8 = undefined;
        ctx.control(
            .{ .kind = .button, .rect = r, .label = "", .action = .{ .edit = .path }, .on = true },
        );
        const s = editShown(a, .path, &b, toF64(r.w -| 2 * inset)) orelse "";
        ctx.control(
            .{
                .kind = .text,
                .rect = .{ .x = r.x + inset, .y = r.y, .w = r.w -| 2 * inset, .h = r.h },
                .label = s,
            },
        );
    }
    if (m.row()) |r| ctx.control(.{
        .kind = .text,
        .rect = r,
        .label = buttonLabel("Esc: cancel   Enter: open   Shift+Enter: add as overlay", r.w, a.ui),
        .color = dim_color,
    });
}

test "editView: a long text keeps the cursor in view: at the end the end, at the start the start, inside around it" {
    const tst = std.testing;
    const room = font.width("/cccc/dddd/eeee/f", 12);
    const p = "/aaaa/bbbb/cccc/dddd/eeee/ffff/gggg_";
    try tst.expect(std.mem.endsWith(u8, editView(p, p.len, 12, room), "/gggg_"));
    try tst.expect(
        std.mem.startsWith(
            u8,
            editView("|/aaaa/bbbb/cccc/dddd/eeee/ffff/gggg", 1, 12, room),
            "|/aaaa/",
        ),
    );
    try tst.expectEqualStrings("/a/b|c", editView("/a/b|c", 5, 12, room)); // fits: whole
    const v = editView("/aaaa/bbbb/cccc/dd|dd/eeee/ffff/gggg", 19, 12, room);
    try tst.expect(std.mem.indexOf(u8, v, "dd|") != null and font.width(v, 12) <= room);
}

test "buttonLabel: a long name is cut to the button, from the left, as much as fits" {
    const tst = std.testing;
    const name = "a_very_long_overlay_file_name.nii.gz";
    for ([_]f32{ 1, 1.5, 2 }) |s| {
        const w = scaled(s, 100);
        const px = scaled(s, font_px);
        const shown = buttonLabel(name, w, s);
        try tst.expect(shown.len < name.len and shown.len > 3);
        try tst.expect(std.mem.startsWith(u8, name, shown));
        try tst.expect(font.width(shown, px) <= labelRoom(w, s));
        try tst.expect(font.width(name[0 .. shown.len + 1], px) > labelRoom(w, s));
    }
}

test "fmtNum: the decimals of the step, no trailing zeros" {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1235", fmtNum(&b, 1234.5678, 10));
    try std.testing.expectEqualStrings("37.5", fmtNum(&b, 37.5, 0.1));
    try std.testing.expectEqualStrings("0.37", fmtNum(&b, 0.371234, 0.01));
    try std.testing.expectEqualStrings("0.0037", fmtNum(&b, 0.003712, 0.0001));
    try std.testing.expectEqualStrings("-2.4", fmtNum(&b, -2.4, 0.1));
    try std.testing.expectEqualStrings("0", fmtNum(&b, -0.001, 1));
    try std.testing.expectEqualStrings("3", fmtNum(&b, 3, 1));
}
