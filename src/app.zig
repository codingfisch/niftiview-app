// Platform-free viewer: events in, one RGBA framebuffer out, no I/O. `App`'s methods also live in
// input.zig, render.zig and save.zig (aliased here); menu.zig lays out the sidebar's rows.
const std = @import("std");
const nv = @import("niftiview");
const view = nv.view;
const window = nv.window;
const colormap = nv.colormap;
const layout = nv.layout;
const coords = nv.coords;
const resample = nv.resample;
const font = nv.font;
const annotate = nv.annotate;
const options = nv.options;
const niio = @import("niio");
pub const menu = @import("menu.zig"); // pub: tests/gif.zig finds the drop panel's rows
pub const input = @import("input.zig");
const render = @import("render.zig");
const save = @import("save.zig");

// logical px (scale 1); `App.dp` scales them by `ui` and rounds to whole device px
pub const font_px = 13;
pub const row_h = 19;
pub const row_gap = 2;
pub const cell_unit = 8; // about one digit (`menu.Cursor.cell`)
pub const menu_cells = 34;
pub const label_cells = 16;
pub const tab_h = 22;
pub const bar_h = 30;
pub const start_open_h = 34; // the start screen's Open button
pub const start_gap = 18; // between it and the templates
pub const page_h = 26;
pub const slider_block = 121;
pub const homepage = "https://github.com/codingfisch/niftiview-app"; // the sidebar's version link
pub const version = @import("build_options").version;

pub const bg = [4]u8{ 0, 0, 0, 255 };
pub const accent = [4]u8{ 77, 163, 255, 255 };
pub const track = [4]u8{ 40, 40, 40, 255 };
pub const fill = [4]u8{ 90, 90, 90, 255 };
pub const label_color = [4]u8{ 235, 235, 235, 255 };
pub const dim_color = [4]u8{ 150, 200, 255, 255 };
pub const menu_bg = [4]u8{ 24, 24, 24, 255 };
pub const btn_bg = [4]u8{ 52, 52, 52, 255 };
pub const btn_on = [4]u8{ 30, 90, 150, 255 };
// idle and under the pointer; `tab_idle` is also the spinner arrows' ink
pub const tab_line = [4]u8{ 52, 52, 56, 255 };
pub const tab_idle = [4]u8{ 150, 150, 158, 255 };
pub const tab_hover = [4]u8{ 210, 210, 215, 255 };
pub const check_line = [4]u8{ 100, 100, 106, 255 };
pub const check_line_hover = [4]u8{ 150, 150, 158, 255 };
pub const float_bg = [4]u8{ 36, 36, 40, 255 };
pub const float_hover = [4]u8{ 70, 70, 74, 255 };
pub const float_ink = [4]u8{ 225, 225, 225, 255 };
pub const float_ink_hover = [4]u8{ 255, 255, 255, 255 };
pub const arrow_hover_bg = [4]u8{ 44, 44, 48, 255 };

// with no current index the first step goes to the first entry (`d` > 0) or the last
pub fn wrapIndex(i: ?usize, d: i32, n: usize) usize {
    const len: i64 = @intCast(n);
    const cur: i64 = if (i) |x| @intCast(x) else if (d > 0) -1 else len;
    return @intCast(@mod(cur + (if (i == null) std.math.sign(d) else d), len));
}

pub fn scaled(ui: f32, n: f32) u32 {
    return @intFromFloat(@round(@max(n * ui, 0)));
}

pub fn toF64(x: anytype) f64 {
    return @floatFromInt(x);
}

// `set` keeps the start of a longer text, `setTail` its end (for paths)
pub fn BoundedText(comptime cap: usize) type {
    if (cap > std.math.maxInt(u8)) @compileError("BoundedText keeps its length in a u8");
    return struct {
        buf: [cap]u8 = undefined,
        len: u8 = 0,
        pub const is_text = {}; // only the used bytes are hashed (`hashAny`)

        pub fn from(s: []const u8) @This() {
            var t: @This() = .{};
            t.set(s);
            return t;
        }
        pub fn slice(t: *const @This()) []const u8 {
            return t.buf[0..t.len];
        }
        pub fn set(t: *@This(), s: []const u8) void {
            const n = @min(s.len, cap);
            @memcpy(t.buf[0..n], s[0..n]);
            t.len = @intCast(n);
        }
        pub fn setTail(t: *@This(), s: []const u8) void {
            t.set(s[s.len -| cap..]);
        }
        pub fn push(t: *@This(), c: u8) void {
            if (t.len >= cap) return;
            t.buf[t.len] = c;
            t.len += 1;
        }
    };
}

// `std.hash.autoHash` plus floats (by bit pattern), nested structs, arrays, optionals and enums
pub fn hashAny(h: *std.hash.Wyhash, x: anytype) void {
    const T = @TypeOf(x);
    switch (@typeInfo(T)) {
        .float => hashAny(h, @as(@Int(.unsigned, @bitSizeOf(T)), @bitCast(x))),
        .@"struct" => |st| if (@hasDecl(T, "is_text")) {
            hashAny(h, x.len);
            h.update(x.slice());
        } else inline for (st.field_names) |f| hashAny(h, @field(x, f)),
        .array => for (x) |e| hashAny(h, e),
        .pointer => |p| if (p.size == .slice) {
            hashAny(h, x.len);
            h.update(std.mem.sliceAsBytes(x));
        } else std.hash.autoHash(h, x),
        .optional => if (x) |v| {
            hashAny(h, true);
            hashAny(h, v);
        } else hashAny(h, false),
        .@"enum" => hashAny(h, @backingInt(x)),
        else => std.hash.autoHash(h, x),
    }
}

// a file's name without extension is its library name
fn libIndex(names: []const []const u8, path: []const u8) ?u32 {
    const stem = nv.stem(path);
    for (names, 0..) |t, i| if (std.mem.eql(u8, t, stem)) return @intCast(i);
    return null;
}

// `show_all` (re)enters `default_layout`; `cycle_layout` steps through `menu_layouts`
pub const Key = enum {
    plane_axial,
    plane_coronal,
    plane_sagittal,
    toggle_radiological,
    toggle_crosshair,
    toggle_coordinates,
    toggle_header,
    toggle_cbar_pad,
    toggle_fullscreen,
    clear_overlays,
    reset_settings,
    show_all,
    cmap_next,
    cmap_prev,
    // act on the active overlay (the last added or selected)
    overlay_toggle,
    overlay_cmap_next,
    overlay_remove,
    add_overlay,
    toggle_hud,
    toggle_menu,
    cycle_layout,
    toggle_equalize,
    peek_toggle, // overlays hidden while on (`Event.peek`: a held key)
    toggle_smooth,
    page_prev,
    page_next,
    save_picture,
    go_to_path, // natively only
};
// things only the platform layer can do; it polls `takeRequest` until it returns null
pub const Request = union(enum) {
    open_file, // several: a grid; a DICOM file opens its folder
    add_overlay,
    series: u32,
    open_template: u32, // as the image / as an overlay (atlas)
    add_atlas: u32,
    // the platform asks where (PNG or SVG) and writes `picturePng` or `pictureSvg`
    save_picture,
    fullscreen: bool,
    open_url,
    drop: DropChoice, // the platform holds the files until this answers
    open_path: bool, // natively: `App.path_text` as the image (false) or as overlays (true)
    tool: u32, // one of `App.tools`, which the platform runs (the browser's plugins)
};

pub const DropChoice = enum { image, grid, overlay, cancel };

pub const NumSetting = enum { fpath, fontsize, linewidth, cells_per_page, nrows, export_w, export_mm, export_dpi };

pub const OverlayOp = enum { select, show, cmap_prev, cmap_next, alpha_down, alpha_up, transp, atlas, remove };
pub const Layer = union(enum) { base, overlay: u8 };
pub const Tab = enum { main, image, overlay, annotate };
pub const tab_names = [_][]const u8{ "Main", "Image", "Overlay", "Annotate" };
pub const StepList = enum { layout, series, template, atlas, cbar, coord_sys };
pub const WindowEnd = struct { layer: Layer, hi: bool };

pub const SliderId = enum { x, y, z, t }; // canonical voxel indices and the frame
pub const Action = union(enum) {
    key: Key,
    layer_reset: Layer, // the header range, else the default percentiles
    request: Request,
    overlay: struct { slot: u8, op: OverlayOp },
    edit: EditTarget,
    layout: []const u8,
    step: struct { list: StepList, d: i32 },
    // by `d` % of a percentile range, or `d` steps of a value range (`winStep`)
    q_step: struct { layer: Layer, hi: bool, d: f32 },
    win_step: struct { layer: Layer, hi: bool, d: f32 },
    slice_step: struct { id: SliderId, d: i32 },
    tab: Tab,
    num_step: struct { n: NumSetting, d: f32 },
    export_dpi: u16,
    export_mm: ?u16, // null: "Screen"
    view: u8, // 0-based
    solo: bool,
    export_popup,
};

pub const EditTarget = union(enum) {
    win: WindowEnd,
    q: WindowEnd,
    thr: u8,
    num: NumSetting,
    layout,
    title,
    cbar_title,
    path,
};

pub const Edit = struct {
    pub const cap = 255; // the longest text field (`App.path_text`)
    target: EditTarget,
    text: BoundedText(cap) = .{},
    cursor: u8 = 0, // typing and Backspace act before `text[cursor]`
    all_selected: bool = false, // just opened: typing replaces it, Backspace and Delete clear it

    pub fn remove(e: *Edit, i: u8) void {
        const t = &e.text;
        std.mem.copyForwards(u8, t.buf[i .. t.len - 1], t.buf[i + 1 .. t.len]);
        t.len -= 1;
    }

    // the cursor drawn in (`_` at the end, `|` inside); just the text while all is selected
    pub fn shown(e: *const Edit, buf: []u8) struct { s: []const u8, end: usize } {
        const t = e.text.slice();
        if (e.all_selected) {
            @memcpy(buf[0..t.len], t);
            return .{ .s = buf[0..t.len], .end = t.len };
        }
        @memcpy(buf[0..e.cursor], t[0..e.cursor]);
        buf[e.cursor] = if (e.cursor == t.len) '_' else '|';
        @memcpy(buf[e.cursor + 1 .. t.len + 1], t[e.cursor..]);
        return .{ .s = buf[0 .. t.len + 1], .end = e.cursor + 1 };
    }
};

// `array_idx` and `array_mm` stay for the CLI and the bindings
pub const coord_systems = [_]coords.System{ .scanner_mm, .voxel };

pub fn sysName(s: coords.System) []const u8 {
    return switch (s) {
        .scanner_mm => "mm",
        .voxel => "voxel",
        .array_idx => "voxel offset",
        .array_mm => "mm offset",
    };
}

// a config file may name any system: indices stay indices, mm stays mm
fn appSystem(s: coords.System) coords.System {
    return switch (s) {
        .voxel, .array_idx => .voxel,
        .scanner_mm, .array_mm => .scanner_mm,
    };
}

pub const default_layout = "s|c/a"; // `sagittal++`
pub const layout_presets = [_][]const u8{ default_layout, "c|s|a", "c|s/a", "a|c/s" };
pub const menu_layouts = layout_presets ++ [_][]const u8{ "s", "c", "a" };

// text and UI sizes are those of a 96 dpi screen printed at that dpi (`App.exportUi`)
pub const export_dpis = [_]u16{ 96, 150, 300, 600 };
pub const export_dpi_range = [2]u16{ 72, 1200 };
// besides "Screen": a journal's single, 1.5 and double column (Elsevier 90/140/190 mm, Nature
// 89/120-136/183 mm, Cell 85/114/174 mm)
pub const export_mms = [_]u16{ 85, 120, 180 };
pub const export_mm_range = [2]f32{ 5, 2000 };
const export_rows = 7;
pub const export_max_px = 16384; // the width is lowered to stay within it

const config_keys = [_]options.Key{ // besides the export scale (`App.configText`)
    .cmap,
    .crosshair,
    .radiological,
    .coord_sys,
    .coordinates,
    .header,
    .fpath,
    .fontsize,
    .linewidth,
    .linecolor,
    .cbar,
    .cbar_pad,
};

pub const Rect = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,

    pub const empty: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };

    pub fn isEmpty(r: Rect) bool {
        return r.w == 0 or r.h == 0;
    }

    pub fn contains(r: Rect, x: i32, y: i32) bool {
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }

    pub fn leftOf(r: Rect, gap: u32) Rect {
        return .{ .x = r.x -| r.w -| gap, .y = r.y, .w = r.w, .h = r.h };
    }

    pub fn join(r: Rect, o: Rect) Rect { // an empty rectangle adds nothing
        if (o.isEmpty()) return r;
        if (r.isEmpty()) return o;
        const x0 = @min(r.x, o.x);
        const y0 = @min(r.y, o.y);
        return .{
            .x = x0,
            .y = y0,
            .w = @max(r.x + r.w, o.x + o.w) - x0,
            .h = @max(r.y + r.h, o.y + o.h) - y0,
        };
    }
};

// the panels (`panels_per_cell` each), their bounding box and the colour bar's padding beside it
pub const Grid = struct {
    n: usize,
    panels_per_cell: usize,
    panels: [max_grid_panels]Rect,
    image: [max_shown]Rect,
    pad: [max_shown]Rect,

    pub fn cellPanels(g: *const Grid, pos: usize) []const Rect {
        return g.panels[pos * g.panels_per_cell ..][0..g.panels_per_cell];
    }
};

// per panel height: fine enough that the padding, whole px, is exact to well below a px
const cell_units = 1 << 16;

// top to bottom: the open block, the tabs, the open tab's rows, the slice sliders (they give way to
// the tabs in a low window) and the version
pub const Sidebar = struct {
    input: Rect,
    tabs: Rect,
    sliders: Rect,
    about: Rect,
    // unscrolled end of the open tab's rows, and where they may end (above the sliders)
    rows_end: u32,
    rows_limit: u32,

    pub fn scrollMax(sb: Sidebar) u32 { // 0 when everything fits
        return sb.rows_end -| sb.rows_limit;
    }

    // only when `sliders` is at least three rows high
    pub fn slider(sb: Sidebar, id: SliderId) Rect {
        const k: u32 = @backingInt(id);
        const x0 = sb.sliders.x + sb.sliders.w * k / 4;
        const x1 = sb.sliders.x + sb.sliders.w * (k + 1) / 4;
        return .{ .x = x0, .y = sb.sliders.y, .w = x1 - x0, .h = sb.sliders.h };
    }
};

pub const ArrowGlyph = enum { prev, next, minus, plus };

// laid out by `walkMenu` for `menu.Drawer`, `HitTester` and `MenuDumper`
pub const Control = struct {
    // `selection`: the highlight behind a field's selected text; `header`: a tab
    kind: enum { text, selection, button, header, check, link, arrow, slider },
    rect: Rect,
    label: []const u8 = "",
    action: ?Action = null, // none for `text`, `selection` and `slider`
    on: bool = false,
    color: [4]u8 = label_color,
    glyph: ArrowGlyph = .prev,
    // position 0 to 1
    slider: SliderId = .x,
    t: f32 = 0,

    pub fn name(k: Control) []const u8 {
        if (k.kind != .arrow) return k.label;
        return switch (k.glyph) {
            .prev => "<",
            .next => ">",
            .minus => "-",
            .plus => "+",
        };
    }
};
pub const chevrons = [2]ArrowGlyph{ .prev, .next };
pub const minus_plus = [2]ArrowGlyph{ .minus, .plus };

pub const Icon = enum { chevron_left, chevron_right, expand, shrink, sidebar, download, crosshair, back };

// at the top right, right to left (`App.floatRect`)
pub const FloatingButton = enum { fullscreen, crosshair, export_popup, sidebar, view };

pub const Button = struct {
    rect: Rect,
    action: Action,
    face: union(enum) { icon: Icon, label: []const u8 },
    on: bool = false, // accent colour: the crosshair while shown, the view shown
    in_bar: bool = false, // repainted with the bottom bar
};

const Buttons = struct { // in the order a click tests them
    // sidebar, view, back, coordinate system, 2 page arrows, fullscreen, crosshair, export, one per
    // view
    items: [9 + n_views]Button = undefined,
    n: usize = 0,

    fn add(bs: *Buttons, b: Button) void {
        bs.items[bs.n] = b;
        bs.n += 1;
    }

    pub fn slice(bs: *const Buttons) []const Button {
        return bs.items[0..bs.n];
    }
};

// static text: a `Button` outlives the call that made it
fn viewDigit(k: usize) []const u8 {
    comptime std.debug.assert(n_views <= 9);
    return "123456789"[k..][0..1];
}

pub const view_label = "View";

pub const coord_label = "Coordinates";

pub const max_overlays = 8;
const max_requests = 8; // taken every frame; one frame's events can make a few
pub const max_panels = layout.max_panels;
pub const max_cells = 64; // files in the grid, `cells_per_page` of them shown
pub const max_shown = 16; // per page
pub const max_grid_panels = max_shown * layout.max_panels;

// a grid cell's image and its own overlay volumes. The UI edits the live cell; `syncCells` brings
// over what the cells share: position, frame, window rule, equalisation and overlay styles
pub const Cell = struct {
    geom: view.Geometry,
    data_range: window.Range,
    win: window.Range,
    pos: [3]u32,
    frame: u32 = 0,
    eq: window.Equalizer = .{ .knots = @splat(0) },
    sorted: ?window.Sorted = null, // sorted while equalising (`App.sortCell`)
    title: BoundedText(255) = .{}, // the path natively, the file name in the browser
    // added and removed in all cells at once; the live cell's styles are the layers' styles
    overlays: [max_overlays]?Overlay = @splat(null),
    synced_gen: u64 = 0, // 0: never synced
    // none for a cell repeating cell 0's image (`repeatBase`); per overlay layer where this cell
    // holds its own volume (a layer from one file: cell 0 holds it)
    owner: ?Owner = null,
    overlay_owners: [max_overlays]?Owner = @splat(null),
};

fn newCell(g: view.Geometry, title: BoundedText(255)) Cell {
    const shape = g.canonicalShape();
    return .{
        .geom = g,
        .data_range = window.quantileWindow(g.vol, .{ .lo = 0, .hi = 1 }),
        .win = window.resolve(g.vol, .auto),
        .pos = .{ shape[0] >> 1, shape[1] >> 1, shape[2] >> 1 },
        .title = title,
    };
}

// `release` is called once the volume is no longer shown; a null owner: the platform keeps it
pub const Owner = struct {
    ptr: *anyopaque,
    release: *const fn (*anyopaque) void,
};

fn release(o: *?Owner) void {
    if (o.*) |x| x.release(x.ptr);
    o.* = null;
}

pub const Overlay = struct { // drawn at the base grid's resolution, like the CLI's `--overlay`
    geom: view.Geometry,
    style: colormap.OverlayStyle,
    visible: bool = true,
    name: BoundedText(255) = .{},
    q: ?[2]f32 = null, // null when the header range or a typed window
    win: window.Range, // kept up to date by `restyle`

    pub fn init(geom: view.Geometry) Overlay {
        var o: Overlay = .{ .geom = geom, .style = .{}, .win = undefined };
        o.restyle();
        return o;
    }

    // after the style's colormap, label mode or window changed
    pub fn restyle(o: *Overlay) void {
        o.win = o.style.windowFor(o.geom.vol, null);
    }
};

// grids of images to switch between (keys 1, 2, the view buttons)
pub const n_views = 2;

// the rest (layout, colormap, window rule, ...) is shared by all views
pub const ViewState = struct {
    // at most `max_cells`; none: the start screen (`App.isEmpty`). `live` is always on the page shown
    cells: std.ArrayList(Cell) = .empty,
    live: u8 = 0,
    page: u32 = 0,
    // the live cell alone (double click): pages of one cell, the page arrows step through the
    // images
    solo: bool = false,
    active_overlay: ?u8 = null,
    series: [][]u8 = &.{}, // names owned
    series_current: u32 = 0,

    fn create(gpa: std.mem.Allocator) error{OutOfMemory}!*ViewState {
        const im = try gpa.create(ViewState);
        im.* = .{};
        return im;
    }

    pub fn nCells(im: *const ViewState) u8 {
        return @intCast(im.cells.items.len);
    }
};

pub const AtlasShown = struct { slot: u8, atlas: u32 };

fn percentToQuantiles(q: [2]f32) window.Quantiles {
    return .{ .lo = @as(f64, q[0]) / 100, .hi = @as(f64, q[1]) / 100 };
}

fn percentileWindow(vol: niio.Volume, q: [2]f32) window.Range {
    return window.resolve(vol, .{ .quantiles = percentToQuantiles(q) });
}

fn cellPercentileWindow(c: *const Cell, q: [2]f32) window.Range {
    return if (c.sorted) |s| s.window(percentToQuantiles(q)) else percentileWindow(c.geom.vol, q);
}

pub fn defaultQ(vol: niio.Volume) ?[2]f32 { // none when the header holds one
    return if (window.headerRange(vol) != null) null else .{ 0, 99 };
}

// "#<series number> <name> <nx>x<ny>x<nz>x<frames>"; `se`: an element of `niio.dicom.Result.series`
pub fn seriesName(buf: []u8, se: anytype) []const u8 {
    const sh = se.volume.shape;
    return std.fmt.bufPrint(
        buf,
        "#{d} {s} {d}x{d}x{d}x{d}",
        .{ se.series_number, se.description, sh[0], sh[1], sh[2], sh[3] },
    ) catch buf;
}

// `over_panel`: the live cell gets a frame when there are several
pub const Pointer = struct {
    x: i32 = 0,
    y: i32 = 0,
    hover: bool = false,
};

pub const Press = struct {
    drag: enum { none, plane, slider, window } = .none,
    from: struct { x: i32, y: i32, win: window.Range } = .{
        .x = 0,
        .y = 0,
        .win = .{ .lo = 0, .hi = 1 },
    },
    // the sliders are pinned: the column stays put while dragging
    slider: SliderId = .x,
    slider_rect: Rect = .empty,
    // before the last press on a panel: a double click puts it back (its first click moved it)
    pos: [3]u32 = @splat(0),
    // a held -/+ button: `Event.repeat` steps it again while the pointer stays on it
    held: ?struct { action: Action, rect: Rect, n: u32 = 0 } = null,
};

// a ring of `n` from `first` on, oldest first; a full queue drops new ones
pub const RequestQueue = struct {
    buf: [max_requests]Request = undefined,
    first: u8 = 0,
    n: u8 = 0,

    pub fn push(q: *RequestQueue, r: Request) void {
        if (q.n == max_requests) return;
        q.buf[(@as(usize, q.first) + q.n) % max_requests] = r;
        q.n += 1;
    }

    pub fn take(q: *RequestQueue) ?Request {
        if (q.n == 0) return null;
        const r = q.buf[q.first];
        q.first = @intCast((@as(usize, q.first) + 1) % max_requests);
        q.n -= 1;
        return r;
    }
};

pub const Export = struct {
    // null: the screen's, 96 x `ui`; typing a width sets it (a fraction, for that exact width)
    dpi: ?f32 = null,
    mm: ?f32 = null, // null: the picture on screen at 96 dpi
    open: bool = false,
    px: [2]u32 = .{ 0, 0 }, // updated by `draw` while the popup is open
    // `exportSize` lays out the picture several times; `draw` recomputes `px` only when this
    // changes
    px_key: u64 = 0,
};

pub const RedrawCache = struct {
    gen: u32 = 0, // bumped when the volume changes: part of every signature
    // everything that is not one panel's content; a change repaints the whole window
    // gotcha: new state that changes pixels must go into `globalSig` / `panelSig` (render.zig), or nothing repaints
    global_sig: u64 = 0,
    panel_sig: [max_grid_panels]u64 = @splat(0), // what each panel was drawn from (0: to be drawn)
    // set by the last `draw`, the platform may present only these; `dirty_n` 0: nothing changed
    dirty: [max_grid_panels + max_shown + 5]Rect = undefined,
    dirty_n: u16 = 0,

    pub fn markDirty(c: *RedrawCache, r: Rect) void {
        if (r.isEmpty() or c.dirty_n >= c.dirty.len) return;
        c.dirty[c.dirty_n] = r;
        c.dirty_n += 1;
    }
};

// for the largest plane, its overlay values, the framebuffer and the resampler; never shrunk
pub const Scratch = struct {
    values: []f32 = &.{},
    tile: []u8 = &.{},
    ov_values: []f32 = &.{},
    fb: []u8 = &.{},
    rs: resample.Scratch = .{},

    fn deinit(s: *Scratch, gpa: std.mem.Allocator) void {
        s.rs.deinit(gpa);
        gpa.free(s.values);
        gpa.free(s.ov_values);
        gpa.free(s.tile);
        gpa.free(s.fb);
    }

    fn fit(s: *Scratch, gpa: std.mem.Allocator, g: view.Geometry) error{OutOfMemory}!void {
        var n: usize = 0;
        for (view.planes) |p| {
            const info = g.planeInfo(p);
            n = @max(n, @as(usize, info.width) * info.height);
        }
        try grow(gpa, &s.values, n);
        try grow(gpa, &s.tile, n * 4);
        try grow(gpa, &s.ov_values, n);
    }

    // `buf` points to a slice field
    pub fn grow(gpa: std.mem.Allocator, buf: anytype, n: usize) error{OutOfMemory}!void {
        if (buf.len < n) buf.* = try gpa.realloc(buf.*, n);
    }
};

pub const App = struct {
    gpa: std.mem.Allocator,
    width: u32,
    height: u32,
    ui: f32 = 1, // the device pixel ratio (fractional)

    // null: a view not shown yet; `cells_per_page` cells per page in `nrows` rows (0: about square)
    views: [n_views]?*ViewState = @splat(null),
    view_index: u8 = 0,
    cells_per_page: u32 = 4,
    nrows: u32 = 0,
    pos_changed: bool = false, // since the last `syncCells`: the other cells follow
    // counts changes of the settings the cells share; a cell whose `synced_gen` differs takes them
    // over at the next `syncCells`
    share_gen: u64 = 1,

    cmap: colormap.Colormap = .gray,
    radiological: bool = false,
    layout: layout.Layout = layout.parse(default_layout) catch unreachable,
    layout_text: BoundedText(64) = .from(default_layout),
    active_panel: u8 = 0, // the wheel's target
    equalize: bool = false,
    win_auto: bool = true, // each cell then takes its own
    q: ?[2]f32 = null, // null: the header range or a typed window (the fields show "-")
    // the annotation, the pointer readout and the cells' shared position
    coord_sys: coords.System = .scanner_mm,
    overlays_hidden: bool = false,
    smooth: bool = true, // else nearest
    // until the drag ends, panels are scaled bilinear (`filter`)
    fast_filter: bool = false,
    // logical px, scaled by `ui` in `annOptions`
    ann: annotate.Options = .{ .crosshair = true, .cbar_pad = true, .linewidth = 1 },
    ann_title: BoundedText(64) = .{},
    ann_cbar_title: BoundedText(64) = .{},

    hud: bool = true,
    menu: bool = false, // the sidebar: closed at first, the images get the window; kept in the config
    tab: Tab = .main,
    menu_scroll: u32 = 0, // clamped when the sidebar is laid out
    fullscreen: bool = false,
    edit: ?Edit = null,
    glyphs: font.GlyphCache = .{}, // rebuilt by `draw` when the size changes
    templates: []const []const u8 = &.{}, // the strings belong to the caller
    atlases: []const []const u8 = &.{},
    tools: []const []const u8 = &.{}, // the platform's tools: one button each; the strings belong to the caller
    tool_status: BoundedText(96) = .{}, // a line under them, set by the platform (progress, a result)
    // the drop popup is open; the platform holds the files
    drop_at: ?struct { x: i32, y: i32 } = null,
    path_open: bool = false, // natively: the "Go to path" popup is offered
    path_text: BoundedText(255) = .{}, // as last applied; the popup starts with it
    pointer: Pointer = .{},
    press: Press = .{},
    requests: RequestQueue = .{},

    exporter: Export = .{},
    // sidebar, floating buttons and L/R letters are left out of the picture
    exporting: bool = false,
    drawing_plain: bool = false, // for SVG, where the annotations are vectors

    cache: RedrawCache = .{},
    scratch: Scratch = .{},

    // no image: the start screen, until `setVolume` or `addCell`
    pub fn initEmpty(gpa: std.mem.Allocator, width: u32, height: u32) error{OutOfMemory}!App {
        var a: App = .{ .gpa = gpa, .width = width, .height = height };
        a.views[0] = try ViewState.create(gpa);
        return a;
    }

    // on an error the caller still holds `owner`
    pub fn init(
        gpa: std.mem.Allocator,
        vol: niio.Volume,
        owner: ?Owner,
        width: u32,
        height: u32,
    ) (view.Error || error{OutOfMemory})!App {
        var a = try initEmpty(gpa, width, height);
        errdefer a.deinit();
        try a.setVolume(vol, owner);
        return a;
    }

    pub fn isEmpty(a: *const App) bool { // the view shown has no image: the start screen
        return a.currentView().nCells() == 0;
    }

    pub fn deinit(a: *App) void {
        for (a.views) |v| if (v) |im| a.dropImages(im);
        a.glyphs.deinit(a.gpa);
        a.scratch.deinit(a.gpa);
    }

    pub fn currentView(a: *const App) *ViewState {
        return a.views[a.view_index].?;
    }

    pub fn liveCell(a: *const App) *Cell {
        return &a.currentView().cells.items[a.currentView().live];
    }

    // as the only cell, keeping the display settings; on an error the caller still holds `owner`.
    // The other cells, overlays and equalisation go, their volumes released unless `owner` is cell
    // 0's (the next series of a DICOM folder)
    pub fn setVolume(
        a: *App,
        vol: niio.Volume,
        owner: ?Owner,
    ) (view.Error || error{OutOfMemory})!void {
        const g = try view.Geometry.init(vol);
        try a.scratch.fit(a.gpa, g);
        const cells = &a.currentView().cells;
        try cells.ensureTotalCapacity(a.gpa, 1);
        // a DICOM folder's next series keeps the folder's name
        var title: BoundedText(255) = .{};
        if (cells.items.len > 0) {
            title = cells.items[0].title;
            if (owner) |o| if (cells.items[0].owner) |c| if (c.ptr == o.ptr) {
                cells.items[0].owner = null;
            };
        }
        a.releaseCells(a.currentView());
        cells.items.len = 1; // back to one cell
        a.currentView().page = 0;
        a.currentView().solo = false;
        a.currentView().live = 0;
        a.active_panel = 0;
        a.win_auto = true;
        a.cache.gen +%= 1;
        a.currentView().cells.items[0] = newCell(g, title);
        a.currentView().cells.items[0].owner = owner;
        a.q = defaultQ(vol);
        a.currentView().active_overlay = null;
        a.equalize = false;
    }

    fn dropImages(a: *App, im: *ViewState) void {
        a.releaseCells(im);
        a.freeSeries(im);
        im.cells.deinit(a.gpa);
        a.gpa.destroy(im);
    }

    fn releaseCells(a: *App, im: *ViewState) void {
        a.unsortCells(im);
        for (im.cells.items) |*c| {
            release(&c.owner);
            for (&c.overlay_owners) |*o| release(o);
        }
    }

    fn sortCell(a: *App, c: *Cell) bool { // false when out of memory
        if (c.sorted == null) c.sorted = window.Sorted.init(a.gpa, c.geom.vol) catch return false;
        return true;
    }

    fn unsortCells(a: *App, im: *ViewState) void {
        for (im.cells.items) |*c| if (c.sorted) |*s| {
            s.deinit(a.gpa);
            c.sorted = null;
        };
    }

    // with its window as the limits; kept when its values could not be sorted
    fn equalizeCell(a: *const App, c: *Cell) void {
        const s = c.sorted orelse return;
        c.eq = s.equalizerFor(c.win, if (a.q) |q| percentToQuantiles(q) else null);
    }

    // default style: glasbey, alpha .5, 0 transparent; `vol` in every cell (`setCellOverlay` gives
    // a cell its own). On an error the caller still holds `owner`
    pub fn addOverlay(
        a: *App,
        vol: niio.Volume,
        owner: ?Owner,
    ) (view.Error || error{NoFreeSlot})!u8 {
        const slot: u8 = for (a.liveCell().overlays, 0..) |o, i| {
            if (o == null) break @intCast(i);
        } else return error.NoFreeSlot;
        const o: Overlay = .init(try view.Geometry.init(vol));
        for (a.currentView().cells.items) |*c| {
            c.overlays[slot] = o;
            c.synced_gen = 0;
        }
        a.currentView().cells.items[0].overlay_owners[slot] = owner;
        a.currentView().active_overlay = slot;
        return slot;
    }

    // n overlay files pair with n images; the layer keeps its style, a percentile window is taken
    // from this volume. The app holds `owner` unless an error is returned (it is released right
    // away without such a layer or cell)
    pub fn setCellOverlay(
        a: *App,
        slot: u8,
        k: u8,
        vol: niio.Volume,
        owner: ?Owner,
    ) view.Error!void {
        var own = owner;
        if (slot >= max_overlays or k >= a.currentView().nCells() or a.liveCell().overlays[slot] == null)
            return release(&own);
        var o = a.liveCell().overlays[slot].?; // the layer's style
        o.geom = try view.Geometry.init(vol);
        o.name = .{};
        const old = a.currentView().cells.items[k].overlays[slot];
        a.currentView().cells.items[k].overlays[slot] = o;
        // passed to another cell that shows it too (a layer from one file), else released
        if (a.currentView().cells.items[k].overlay_owners[slot] != null)
            if (old) |ov| for (a.currentView().cells.items) |*c| {
                const other = c.overlays[slot] orelse continue;
                if (other.geom.vol.data.ptr == ov.geom.vol.data.ptr and c.overlay_owners[slot] == null) {
                    c.overlay_owners[slot] = a.currentView().cells.items[k].overlay_owners[slot];
                    a.currentView().cells.items[k].overlay_owners[slot] = null;
                    break;
                }
            };
        release(&a.currentView().cells.items[k].overlay_owners[slot]);
        a.currentView().cells.items[k].overlay_owners[slot] = own;
        // a cell that is not live takes its window from the new volume at the next `syncCells`
        a.currentView().cells.items[k].synced_gen = 0;
        if (k == a.currentView().live) {
            if (o.q) |q| a.setLayerQ(.{ .overlay = slot }, q) else a.liveCell().overlays[slot].?.restyle();
        }
    }

    pub fn removeOverlay(a: *App, slot: u8) void {
        if (slot >= max_overlays) return;
        for (a.currentView().cells.items) |*c| {
            c.overlays[slot] = null;
            release(&c.overlay_owners[slot]);
        }
        if (a.currentView().active_overlay == slot) {
            a.currentView().active_overlay = null; // the last remaining overlay takes over
            for (a.liveCell().overlays, 0..) |o, i| if (o != null) {
                a.currentView().active_overlay = @intCast(i);
            };
        }
    }

    pub fn setCellTitle(a: *App, k: usize, s: []const u8) void {
        if (k < a.currentView().nCells()) a.currentView().cells.items[k].title.setTail(s);
    }

    pub fn setCellOverlayName(a: *App, slot: usize, k: usize, name: []const u8) void {
        if (k >= a.currentView().nCells() or slot >= max_overlays) return;
        if (a.currentView().cells.items[k].overlays[slot]) |*ov| ov.name.setTail(name);
    }

    pub fn setOverlayName(a: *App, slot: u8, name: []const u8) void {
        for (0..a.currentView().nCells()) |k| a.setCellOverlayName(slot, k, name);
    }

    // on an error the caller still holds `owner`. Its overlay layers show cell 0's volumes until it
    // gets its own (`setCellOverlay`)
    pub fn addCell(
        a: *App,
        vol: niio.Volume,
        owner: ?Owner,
    ) (view.Error || error{ OutOfMemory, TooManyCells })!u8 {
        if (a.isEmpty()) { // the first image
            try a.setVolume(vol, owner);
            return 0;
        }
        if (a.currentView().nCells() == max_cells) return error.TooManyCells;
        const g = try view.Geometry.init(vol);
        try a.scratch.fit(a.gpa, g);
        const k = a.currentView().nCells();
        var c = newCell(g, .{});
        c.overlays = a.currentView().cells.items[0].overlays;
        c.owner = owner;
        try a.currentView().cells.append(a.gpa, c);
        a.cache.gen +%= 1;
        a.pos_changed = true; // the new cell takes the live cell's position at the next `syncCells`
        return k;
    }

    // one image, several overlay files: one cell per file. Cell 0 keeps the volume: cells go only
    // all at once
    pub fn repeatBase(a: *App) (view.Error || error{ OutOfMemory, TooManyCells })!u8 {
        const k = try a.addCell(a.currentView().cells.items[0].geom.vol, null);
        a.currentView().cells.items[k].title = a.currentView().cells.items[0].title;
        return k;
    }

    // as the platform handed it, e.g. to reach the DICOM folder whose other series it opens
    pub fn baseOwner(a: *const App) ?Owner {
        if (a.isEmpty()) return null;
        return a.currentView().cells.items[0].owner;
    }

    // a view not shown before starts empty (the start screen); files opened from now on go into
    // it. Shown again, its live cell takes the other's position, frame and window rule
    pub fn switchView(a: *App, k: u8) (view.Error || error{OutOfMemory})!void {
        // `cells_per_page` may have changed while the view was not shown
        defer a.currentView().page = @min(a.currentView().page, a.pages() - 1);
        if (k == a.view_index or k >= n_views) return;
        const next = a.views[k] orelse try ViewState.create(a.gpa);
        const from: ?*Cell = if (a.isEmpty()) null else a.liveCell();
        a.views[k] = next;
        a.view_index = k;
        a.pointer.hover = false;
        a.edit = null;
        a.cache.gen +%= 1;
        const f = from orelse return;
        if (a.isEmpty()) return;
        const c = a.liveCell();
        const co = coords.toCoords(f.geom.canonicalAffine(), a.coord_sys, f.pos);
        c.pos = coords.toIndex(c.geom.canonicalAffine(), c.geom.canonicalShape(), a.coord_sys, co);
        c.frame = @min(f.frame, c.geom.frameCount() -| 1);
        a.takeWindow(c, f.win);
        a.pos_changed = true; // the view's other cells follow its live one
        a.share_gen += 1;
    }

    pub fn viewsUsed(a: *const App) bool { // it was shown once
        for (a.views, 0..) |v, k| if (v != null and k != a.view_index) return true;
        return false;
    }

    fn nextView(a: *const App) u8 {
        return @intCast((a.view_index + 1) % n_views);
    }

    fn pageSize(a: *const App) u8 {
        return if (a.currentView().solo) 1 else @intCast(
            std.math.clamp(a.cells_per_page, 1, max_shown),
        );
    }

    pub fn setSolo(a: *App, on: bool) void { // at the page holding the live cell
        a.currentView().solo = on;
        a.currentView().page = a.currentView().live / a.pageSize();
        a.pointer.hover = false;
    }

    pub fn pages(a: *const App) u32 { // at least 1, also on the start screen
        return @max(1, (a.currentView().nCells() + a.pageSize() - 1) / a.pageSize());
    }

    pub fn first(a: *const App) u8 {
        return @intCast(a.currentView().page * a.pageSize());
    }

    pub fn shownCells(a: *const App) u8 {
        return @min(a.currentView().nCells() - a.first(), a.pageSize());
    }

    pub fn setPage(a: *App, p: u32) void { // its first cell becomes the live one
        a.currentView().page = @min(p, a.pages() - 1);
        a.pointer.hover = false;
        a.bindCell(a.first());
    }

    // what the grid geometry and the panel caches are indexed by
    pub fn onPage(a: *const App, k: usize) usize {
        return k -| a.first();
    }

    // names are copied; null clears the list
    pub fn setSeries(a: *App, res: ?niio.dicom.Result, current: u32) error{OutOfMemory}!void {
        a.freeSeries(a.currentView());
        a.currentView().series_current = current;
        const r = res orelse return;
        const names = try a.gpa.alloc([]u8, r.series.len);
        var done: usize = 0;
        errdefer {
            for (names[0..done]) |n| a.gpa.free(n);
            a.gpa.free(names);
        }
        var buf: [128]u8 = undefined;
        for (r.series, names) |se, *n| {
            n.* = try a.gpa.dupe(u8, seriesName(&buf, se));
            done += 1;
        }
        a.currentView().series = names;
    }

    fn freeSeries(a: *App, im: *ViewState) void {
        for (im.series) |n| a.gpa.free(n);
        a.gpa.free(im.series);
        im.series = &.{};
    }

    // the strings are not copied: keep them alive while they are set
    pub fn setTools(a: *App, tools: []const []const u8) void {
        if (a.tools.len == 0 and tools.len > 0) a.menu = true;
        a.tools = tools;
    }

    pub fn setLibrary(a: *App, templates: []const []const u8, atlases: []const []const u8) void {
        a.templates = templates;
        a.atlases = atlases;
    }

    pub fn templateShown(a: *const App) ?u32 {
        return libIndex(a.templates, a.liveCell().title.slice());
    }

    // the selected overlay if it is one, else the first
    pub fn atlasShown(a: *const App) ?AtlasShown {
        const ovs = &a.liveCell().overlays;
        if (a.currentView().active_overlay) |s|
            if (ovs[s]) |o| if (libIndex(a.atlases, o.name.slice())) |i| return .{
                .slot = s,
                .atlas = i,
            };
        for (ovs, 0..) |maybe, s|
            if (maybe) |o| if (libIndex(a.atlases, o.name.slice())) |i| return .{
                .slot = @intCast(s),
                .atlas = i,
            };
        return null;
    }

    // the shared rule: automatic, a percentile range of its own values, or `win`, a typed window
    fn takeWindow(a: *App, c: *Cell, win: window.Range) void {
        if (a.equalize) _ = a.sortCell(c);
        c.win = if (a.win_auto) window.resolve(c.geom.vol, .auto) else if (a.q) |q| cellPercentileWindow(c, q) else win;
        if (a.equalize) a.equalizeCell(c);
    }

    // the position (clamped) and frame, and after a shared setting changed, window, equaliser and
    // overlay styles, each from the cell's own volumes
    pub fn syncCells(a: *App) void {
        if (a.currentView().nCells() <= 1) return;
        const follow = a.pos_changed;
        a.pos_changed = false;
        const ss = a.share_gen;
        const lc = a.liveCell().*;
        const co = coords.toCoords(lc.geom.canonicalAffine(), a.coord_sys, lc.pos);
        for (a.currentView().cells.items, 0..) |*c, k| {
            if (k == a.currentView().live) continue;
            if (follow) {
                c.pos = coords.toIndex(
                    c.geom.canonicalAffine(),
                    c.geom.canonicalShape(),
                    a.coord_sys,
                    co,
                );
                c.frame = @min(lc.frame, c.geom.frameCount() -| 1);
            }
            if (c.synced_gen == ss) continue;
            c.synced_gen = ss;
            a.takeWindow(c, lc.win);
            // layers are added and removed in all cells at once (`addOverlay`, `removeOverlay`)
            for (&c.overlays, lc.overlays) |*mc, lo| {
                const l = lo orelse continue;
                const o = &(mc.* orelse continue);
                // all but the cell's own volume and name; a percentile window comes from that
                // volume
                const geom, const name = .{ o.geom, o.name };
                o.* = l;
                o.geom, o.name = .{ geom, name };
                if (l.q) |q| o.style.vrange = percentileWindow(geom.vol, q);
                o.restyle();
            }
        }
    }

    // after bringing the others up to date with the current one
    pub fn bindCell(a: *App, k: u8) void {
        if (k == a.currentView().live or k >= a.currentView().nCells()) return;
        a.syncCells();
        const old = a.liveCell(); // the source of that sync: up to date
        old.synced_gen = a.share_gen;
        a.currentView().live = k;
        a.pos_changed = false;
    }

    pub fn focusPanel(a: *App, gi: usize) void { // `gi` of all shown cells
        a.bindCell(@intCast(a.first() + gi / a.layout.count));
        a.active_panel = @intCast(gi % a.layout.count);
    }

    pub fn layerWin(a: *const App, l: Layer) ?window.Range {
        return switch (l) {
            .base => a.liveCell().win,
            .overlay => |s| (a.liveCell().overlays[s] orelse return null).win,
        };
    }

    pub fn layerQ(a: *const App, l: Layer) ?[2]f32 {
        return switch (l) {
            .base => a.q,
            .overlay => |s| (a.liveCell().overlays[s] orelse return null).q,
        };
    }

    // when the window is not from percentiles: the image's default range (`defaultQ`), an overlay's
    // whole range
    pub fn layerQOrStart(a: *const App, l: Layer) [2]f32 {
        return a.layerQ(l) orelse if (l == .base) .{ 0, 99 } else .{ 0, 100 };
    }

    // `q` null for a typed window; `w` null: the volume's automatic window
    pub fn setLayerWindow(a: *App, l: Layer, w: ?window.Range, q: ?[2]f32) void {
        a.share_gen += 1;
        switch (l) {
            .base => {
                a.liveCell().win = w orelse window.resolve(a.liveCell().geom.vol, .auto);
                a.q = q;
                a.win_auto = w == null;
                if (a.equalize) a.setEqualize(true); // its limits follow the window
            },
            .overlay => |s| {
                const o = &(a.liveCell().overlays[s] orelse return);
                o.style.vrange = w;
                o.style.atlas = false;
                o.q = q;
                o.restyle();
            },
        }
    }

    pub fn setLayerQ(a: *App, l: Layer, q: [2]f32) void { // the value fields follow
        const w = switch (l) {
            .base => cellPercentileWindow(a.liveCell(), q),
            .overlay => |s| percentileWindow((a.liveCell().overlays[s] orelse return).geom.vol, q),
        };
        a.setLayerWindow(l, w, q);
    }

    // a round number about 1/100 of the data range (the window's span for an overlay)
    pub fn winStep(a: *const App, l: Layer) f32 {
        const span: f32 = switch (l) {
            .base => a.liveCell().data_range.hi - a.liveCell().data_range.lo,
            .overlay => blk: {
                const w = a.layerWin(l) orelse break :blk 1;
                break :blk w.hi - w.lo;
            },
        };
        if (!(span > 0) or !std.math.isFinite(span)) return 1;
        return std.math.pow(f32, 10, @floor(std.math.log10(span / 100)));
    }

    // limits: the current window; stays off when out of memory. The values are sorted once when
    // turned on, so a window change is then cheap
    pub fn setEqualize(a: *App, on: bool) void {
        a.share_gen += 1;
        a.equalize = on and a.sortCell(a.liveCell());
        if (!a.equalize) { // the views not shown sort theirs again when shown
            for (a.views) |v| if (v) |im| a.unsortCells(im);
        } else a.equalizeCell(a.liveCell());
    }

    pub fn numSetting(a: *const App, n: NumSetting) f64 { // as shown (fractions in %)
        const r = a.ann;
        return switch (n) {
            .fpath => toF64(r.fpath),
            .fontsize => toF64(r.fontsize),
            .linewidth => toF64(r.linewidth),
            .cells_per_page => toF64(a.cells_per_page),
            .nrows => toF64(a.nrows),
            .export_w => toF64(a.exportWidth()),
            .export_mm => a.exportMm(),
            .export_dpi => a.exportDpi(),
        };
    }

    pub fn setNumSetting(a: *App, n: NumSetting, v: f64) void {
        if (!std.math.isFinite(v)) return;
        const r = &a.ann;
        const int = struct {
            fn of(x: f64, lo: f64, hi: f64) u32 {
                return @intFromFloat(std.math.clamp(@round(x), lo, hi));
            }
        }.of;
        switch (n) {
            .fpath => r.fpath = int(v, 0, 16),
            .fontsize => r.fontsize = int(v, 1, 100),
            .linewidth => r.linewidth = int(v, 1, 20),
            .cells_per_page => {
                a.cells_per_page = int(v, 1, max_shown);
                // keeps the page in range, the focus on it
                if (a.currentView().solo) a.setSolo(false) else a.setPage(a.currentView().page);
            },
            .nrows => a.nrows = int(v, 0, 8),
            // px = mm / 25.4 x dpi: a width in px keeps the print width and sets the resolution
            .export_w => a.setNumSetting(.export_dpi, @round(v) * 25.4 / a.exportMm()),
            .export_mm => a.exporter.mm = @floatCast(
                std.math.clamp(v, export_mm_range[0], export_mm_range[1]),
            ),
            .export_dpi => a.exporter.dpi = @floatCast(
                std.math.clamp(v, toF64(export_dpi_range[0]), toF64(export_dpi_range[1])),
            ),
        }
    }

    // a preset name or a layout string; false if it does not parse
    pub fn setLayout(a: *App, text: []const u8) bool {
        const s = layout.parse(text) catch return false;
        const shown = std.mem.trim(u8, text, " ");
        if (shown.len > a.layout_text.buf.len) return false;
        a.layout = s;
        a.layout_text.set(shown);
        a.active_panel = 0;
        return true;
    }

    pub fn stepLayout(a: *App, d: i32) void {
        const cur = for (menu_layouts, 0..) |l, i| {
            if (std.mem.eql(u8, a.layout_text.slice(), l)) break i;
        } else null;
        _ = a.setLayout(menu_layouts[wrapIndex(cur, d, menu_layouts.len)]);
    }

    pub fn activePlane(a: *const App) view.Plane {
        return a.layout.panels[a.active_panel].plane;
    }

    // its own `[n]` (clamped), else the crosshair position
    pub fn sliceOf(a: *const App, k: usize, i: usize) u32 {
        const p = a.layout.panels[i];
        const c = &a.currentView().cells.items[k];
        const n = c.geom.planeInfo(p.plane).slices;
        if (p.slice) |s| return @intCast(std.math.clamp(s, 0, @as(i32, @intCast(n)) - 1));
        return c.pos[view.planeAxes(p.plane).depth];
    }

    // the active panel's own fixed slice, or the shared crosshair position
    pub fn stepSlice(a: *App, d: i32) void {
        const pl = &a.layout.panels[a.active_panel];
        const n: i64 = a.liveCell().geom.planeInfo(pl.plane).slices;
        const next: u32 = @intCast(
            std.math.clamp(@as(i64, a.sliceOf(a.currentView().live, a.active_panel)) + d, 0, n - 1),
        );
        if (pl.slice != null) pl.slice = @intCast(next) else {
            a.liveCell().pos[view.planeAxes(pl.plane).depth] = next;
            a.pos_changed = true;
        }
    }

    pub fn sliderState(a: *const App, id: SliderId) struct { v: u32, max: u32 } {
        const lc = a.liveCell();
        const shape = lc.geom.canonicalShape();
        return switch (id) {
            .x, .y, .z => .{ .v = lc.pos[@backingInt(id)], .max = shape[@backingInt(id)] -| 1 },
            .t => .{ .v = lc.frame, .max = lc.geom.frameCount() -| 1 },
        };
    }

    // the top of the track is the last slice
    pub fn setSliderValue(a: *App, id: SliderId, r: Rect, y: i32) void {
        const max = a.sliderState(id).max;
        const tr = menu.sliderTrack(r, a.ui);
        const t = 1 - std.math.clamp(toF64(@as(i64, y) - tr.y) / toF64(@max(tr.h, 2) - 1), 0, 1);
        a.setSliderTo(id, @intFromFloat(@round(t * toF64(max))));
    }

    fn setSliderTo(a: *App, id: SliderId, v: u32) void {
        switch (id) {
            .x, .y, .z => a.liveCell().pos[@backingInt(id)] = v,
            .t => a.liveCell().frame = v,
        }
        a.pos_changed = true;
    }

    pub fn stepSlider(a: *App, id: SliderId, d: i32) void {
        const st = a.sliderState(id);
        a.setSliderTo(id, @intCast(std.math.clamp(@as(i64, st.v) + d, 0, st.max)));
    }

    // by itself: the browser's Escape, a window manager key
    pub fn setFullscreen(a: *App, on: bool) void {
        a.fullscreen = on;
    }

    pub fn requestFullscreen(a: *App, on: bool) void {
        a.fullscreen = on;
        a.requests.push(.{ .fullscreen = on });
    }

    // caller frees; what carries over from file to file: not the layout, windows, overlays or
    // titles
    pub fn configText(a: *const App, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const an = &a.ann;
        var color: [7]u8 = undefined;
        const cfg = .{
            .cmap = @tagName(a.cmap),
            .crosshair = an.crosshair,
            .radiological = a.radiological,
            .coord_sys = @tagName(a.coord_sys),
            .export_dpi = a.exporter.dpi,
            .export_mm = a.exporter.mm,
            .coordinates = an.coordinates,
            .header = an.header,
            .fpath = an.fpath,
            .fontsize = an.fontsize,
            .linewidth = an.linewidth,
            .linecolor = std.fmt.bufPrint(
                &color,
                "#{x:0>2}{x:0>2}{x:0>2}",
                .{ an.linecolor[0], an.linecolor[1], an.linecolor[2] },
            ) catch "",
            .cbar = if (an.cbar) |sd| @tagName(sd) else "off",
            .cbar_pad = an.cbar_pad,
            .sidebar = a.menu,
        };
        comptime for (std.meta.fieldNames(@TypeOf(cfg))) |f| { // what `applyConfig` reads back
            if (!std.mem.startsWith(u8, f, "export_") and !std.mem.eql(u8, f, "sidebar") and
                std.mem.indexOfScalar(options.Key, &config_keys, @field(options.Key, f)) == null)
                @compileError(f ++ " is not in config_keys");
        };
        return std.json.Stringify.valueAlloc(gpa, cfg, .{ .whitespace = .indent_2 });
    }

    // to `App`'s field defaults; the view of the file stays
    pub fn resetSettings(a: *App) void {
        const d: App = comptime .{ .gpa = undefined, .width = 0, .height = 0 };
        a.cmap, a.radiological, a.coord_sys = .{ d.cmap, d.radiological, d.coord_sys };
        a.exporter.dpi, a.exporter.mm = .{ d.exporter.dpi, d.exporter.mm };
        inline for (config_keys) |k| switch (k) {
            .cmap, .radiological, .coord_sys => {},
            inline else => |f| @field(a.ann, @tagName(f)) = @field(d.ann, @tagName(f)),
        };
        a.pos_changed = true;
    }

    // read like `nv.options`; `exporter.dpi` and `exporter.mm` are numbers or null. Other keys and
    // unusable values are skipped; a text that is not a JSON object is an error
    pub fn applyConfig(a: *App, text: []const u8) error{ BadConfig, OutOfMemory }!void {
        const parsed = std.json.parseFromSlice(std.json.Value, a.gpa, text, .{}) catch |e|
            return if (e == error.OutOfMemory) error.OutOfMemory else error.BadConfig;
        defer parsed.deinit();
        if (parsed.value != .object) return error.BadConfig;
        var it = parsed.value.object.iterator();
        while (it.next()) |e| {
            const j: options.Json = .{ .v = e.value_ptr.*, .key = e.key_ptr.*, .diag = null };
            if (std.mem.eql(u8, j.key, "sidebar")) { // the viewer's own, not a picture option
                if (j.v == .bool) a.menu = j.v.bool;
                continue;
            }
            if (std.meta.stringToEnum(enum { export_dpi, export_mm }, j.key)) |n| {
                if (j.v == .null) (if (n == .export_dpi) &a.exporter.dpi else &a.exporter.mm).* = null;
                const x = j.float() catch continue;
                if (x > 0 and std.math.isFinite(x)) a.setNumSetting(
                    if (n == .export_dpi) .export_dpi else .export_mm,
                    x,
                );
                continue;
            }
            const key = std.meta.stringToEnum(options.Key, j.key) orelse continue;
            if (std.mem.indexOfScalar(options.Key, &config_keys, key) == null) continue;
            var o: nv.picture.Options = .{};
            options.set(&o, key, j) catch continue;
            switch (key) {
                .cmap => a.cmap = o.cmap,
                .radiological => a.radiological = o.radiological,
                .coord_sys => {
                    a.coord_sys = appSystem(o.coord_sys);
                    a.pos_changed = true;
                },
                .fpath => a.setNumSetting(.fpath, toF64(o.ann.fpath)),
                .fontsize => a.setNumSetting(.fontsize, toF64(o.ann.fontsize)),
                .linewidth => a.setNumSetting(.linewidth, toF64(o.ann.linewidth)),
                inline .crosshair, .coordinates, .header, .linecolor, .cbar, .cbar_pad => |k| @field(
                    a.ann,
                    @tagName(k),
                ) = @field(o.ann, @tagName(k)),
                else => unreachable,
            }
        }
    }

    pub const takeRequest = input.takeRequest;
    pub const dropAddsOverlay = input.dropAddsOverlay;
    pub const drop = input.drop;
    pub const chooseDrop = input.chooseDrop;
    pub const goToPath = input.goToPath;
    pub const pathShown = input.pathShown;
    pub const event = input.event;
    pub const command = input.command;
    pub const perform = input.perform;
    pub const overlayOp = input.overlayOp;
    pub const keyDown = input.keyDown;
    pub const repeatDelay = input.repeatDelay;
    pub const frameTook = input.frameTook;
    pub const beginEdit = input.beginEdit;

    pub fn dp(a: *const App, n: f32) u32 {
        return scaled(a.ui, n);
    }
    pub fn fontPx(a: *const App) u32 {
        return @max(1, a.dp(font_px));
    }
    pub fn sidebarW(a: *const App) u32 { // 0 when hidden or the window is narrow
        return if (a.menu and a.menuFits() and !a.isEmpty()) a.dp(menu_cells * cell_unit) else 0;
    }
    // with text, in a window of at least 2.5 sidebar widths
    fn menuFits(a: *const App) bool {
        return a.hud and a.width >= 5 * a.dp(menu_cells * cell_unit) / 2;
    }
    pub fn viewAreaW(a: *const App) u32 {
        return a.width - a.sidebarW();
    }
    pub fn bottomBarH(a: *const App) u32 {
        return if (a.hud) a.dp(bar_h) else 0;
    }

    pub fn overMenu(a: *const App, x: i32) bool {
        return x >= 0 and x < a.sidebarW();
    }

    // `nrows`, or `layout.optimalShape` like the CLI
    pub fn gridShape(a: *const App) layout.GridShape {
        const n: u32 = a.shownCells();
        if (a.nrows > 0) {
            const r = @min(a.nrows, n);
            return .{ .rows = r, .cols = (n + r - 1) / r };
        }
        return layout.optimalShape(n, a.layout.gridWidth());
    }

    pub fn panelCount(a: *const App) usize {
        return @as(usize, a.shownCells()) * a.layout.count;
    }

    // packed like the CLI's grid, scaled to fit and centred; computed once per draw or event
    pub fn computeGrid(a: *const App) Grid {
        const gs = a.gridShape();
        const n = a.shownCells();
        var g: Grid = .{
            .n = n,
            .panels_per_cell = a.layout.count,
            .panels = undefined,
            .image = undefined,
            .pad = undefined,
        };
        var sizes: [max_shown]layout.Size = undefined;
        var panels: [max_shown][layout.max_panels]layout.Box = undefined;
        for (sizes[0..n], panels[0..n], 0..) |*sz, *p, i| sz.* = layout.boxesForGeometry(
            a.currentView().cells.items[a.first() + i].geom,
            &a.layout,
            cell_units,
            p,
        );
        var boxes: [max_shown]layout.Box = undefined;
        const bare = layout.gridBoxes(sizes[0..n], gs.cols, &boxes);
        // the padding is in px, the same for every cell: the scale is what is left after the
        // paddings of the fullest row (the first) and of all rows, and the padding in units follows
        // from it
        const pg = annotate.Pad.init(a.annOptions(), 0, 0);
        const pad_w = toF64(pg.w);
        const pad_h = toF64(pg.h);
        const aw = toF64(a.viewAreaW());
        const ah = toF64(a.height -| a.bottomBarH());
        const s = @max(
            0,
            @min(
                (aw - toF64(@min(n, gs.cols)) * pad_w) / toF64(@max(bare.w, 1)),
                (ah - toF64(gs.rows) * pad_h) / toF64(@max(bare.h, 1)),
            ),
        );
        const grid = if (pg.w + pg.h == 0 or s == 0) bare else blk: {
            for (sizes[0..n]) |*sz| {
                sz.w += @intFromFloat(@round(pad_w / s));
                sz.h += @intFromFloat(@round(pad_h / s));
            }
            break :blk layout.gridBoxes(sizes[0..n], gs.cols, &boxes);
        };
        const x0 = toF64(a.sidebarW()) + (aw - toF64(grid.w) * s) / 2;
        const y0 = (ah - toF64(grid.h) * s) / 2;
        for (0..n) |k| {
            // the panels move by the padding when it is on their left or above them
            const ox = x0 + toF64(boxes[k].x) * s + toF64(pg.offset_x);
            const oy = y0 + toF64(boxes[k].y) * s + toF64(pg.offset_y);
            var img: Rect = .empty;
            for (panels[k][0..a.layout.count], g.panels[k * a.layout.count ..][0..a.layout.count]) |b, *r| {
                const px0: u32 = @intFromFloat(@round(ox + toF64(b.x) * s));
                const px1: u32 = @intFromFloat(@round(ox + toF64(b.x + b.w) * s));
                const py0: u32 = @intFromFloat(@round(oy + toF64(b.y) * s));
                const py1: u32 = @intFromFloat(@round(oy + toF64(b.y + b.h) * s));
                r.* = .{ .x = px0, .y = py0, .w = @max(1, px1 -| px0), .h = @max(1, py1 -| py0) };
                img = img.join(r.*);
            }
            g.image[k] = img;
            g.pad[k] = a.padBeside(img);
        }
        return g;
    }

    pub fn panelRect(a: *const App, i: usize) Rect { // cell `i / layout.count`
        return a.computeGrid().panels[i];
    }

    pub fn barRect(a: *const App) Rect {
        const h = a.bottomBarH();
        return .{ .x = a.sidebarW(), .y = a.height -| h, .w = a.viewAreaW(), .h = h };
    }
    pub fn pagesShown(a: *const App) bool {
        return a.hud and !a.exporting and a.pages() > 1;
    }
    pub fn viewsShown(a: *const App) bool { // once a second view was shown
        return a.hud and !a.exporting and a.viewsUsed();
    }
    fn barButton(a: *const App, right: u32) Rect {
        const w = a.dp(20);
        const h = a.dp(page_h);
        return .{
            .x = right -| w,
            .y = a.height -| a.bottomBarH() + (a.bottomBarH() -| h) / 2,
            .w = w,
            .h = h,
        };
    }
    // "View" left of them. Rightmost, so they stay put while flipping between views
    pub fn viewRects(a: *const App) [n_views]Rect {
        var r: [n_views]Rect = undefined;
        var right = a.width -| a.dp(6);
        var k: usize = n_views;
        while (k > 0) {
            k -= 1;
            r[k] = a.barButton(right);
            right = r[k].x -| a.dp(2);
        }
        return r;
    }
    // left of the view buttons and their label, or at the right edge
    pub fn barEnd(a: *const App) u32 {
        if (!a.viewsShown()) return a.width -| a.dp(6);
        return a.viewRects()[0].x -| a.dp(6) -| @as(
            u32,
            @intCast(menu.textW(&a.glyphs, view_label)),
        ) -| a.dp(14);
    }

    // as wide as the widest name, so that it stays put
    pub fn coordRect(a: *const App) Rect {
        var w: i32 = 0;
        for (coord_systems) |s| w = @max(w, menu.textW(&a.glyphs, sysName(s)));
        const h = a.dp(page_h);
        const x = a.sidebarW() + a.dp(8) + @as(
            u32,
            @intCast(menu.textW(&a.glyphs, coord_label)),
        ) + a.dp(6);
        return .{
            .x = x,
            .y = a.height -| a.bottomBarH() + (a.bottomBarH() -| h) / 2,
            .w = @as(u32, @intCast(w)) + a.dp(14),
            .h = h,
        };
    }

    // with room for "page / pages" between them
    pub fn pageRects(a: *const App) [2]Rect {
        const next = a.barButton(a.barEnd());
        // the text with the last page twice, plus a margin
        var buf: [32]u8 = undefined;
        const widest = std.fmt.bufPrint(&buf, "{d} / {d}", .{ a.pages(), a.pages() }) catch "";
        const text_w = @as(u32, @intCast(menu.textW(&a.glyphs, widest))) + a.dp(12);
        return .{ a.barButton(next.x -| text_w), next };
    }
    pub fn floatRect(a: *const App, f: FloatingButton) Rect {
        const s = a.dp(26);
        return .{
            .x = a.width -| (@as(u32, @backingInt(f)) + 1) * (s + a.dp(6)),
            .y = a.dp(6),
            .w = s,
            .h = s,
        };
    }

    pub fn backRect(a: *const App) Rect { // while a grid's image is shown alone
        const s = a.dp(26);
        return .{ .x = a.sidebarW() + a.dp(6), .y = a.dp(6), .w = s, .h = s };
    }

    // clicks test them in this order (`pointerDown`) and `draw` draws them, so the two always agree
    pub fn buttons(a: *const App) Buttons {
        var bs: Buttons = .{};
        if (a.isEmpty()) { // the start screen: back to the other view, fullscreen
            if (a.viewsUsed()) bs.add(.{
                .rect = a.floatRect(.view),
                .action = .{ .view = a.nextView() },
                .face = .{ .label = viewDigit(a.view_index) },
            });
            bs.add(.{
                .rect = a.floatRect(.fullscreen),
                .action = .{ .key = .toggle_fullscreen },
                .face = .{ .icon = if (a.fullscreen) .shrink else .expand },
            });
            return bs;
        }
        // they may lie over a panel: not in the saved picture
        const floating = a.hud and !a.exporting;
        if (a.menuFits() and !a.exporting) bs.add(.{
            .rect = a.floatRect(.sidebar),
            .action = .{ .key = .toggle_menu },
            .face = .{ .icon = .sidebar },
        });
        if (floating) bs.add(.{
            .rect = a.floatRect(.view),
            .action = .{ .view = a.nextView() },
            .face = .{ .label = viewDigit(a.view_index) },
        });
        if (a.viewsShown()) for (a.viewRects(), 0..) |r, k|
            bs.add(
                .{
                    .rect = r,
                    .action = .{ .view = @intCast(k) },
                    .face = .{ .label = viewDigit(k) },
                    .on = k == a.view_index,
                    .in_bar = true,
                },
            );
        if (floating and a.currentView().solo) bs.add(.{
            .rect = a.backRect(),
            .action = .{ .solo = false },
            .face = .{ .icon = .back },
        });
        if (floating) bs.add(.{
            .rect = a.coordRect(),
            .action = .{ .step = .{ .list = .coord_sys, .d = 1 } },
            .face = .{ .label = sysName(a.coord_sys) },
            .in_bar = true,
        });
        if (a.pagesShown()) {
            const pg = a.pageRects();
            bs.add(
                .{
                    .rect = pg[0],
                    .action = .{ .key = .page_prev },
                    .face = .{ .icon = .chevron_left },
                    .in_bar = true,
                },
            );
            bs.add(
                .{
                    .rect = pg[1],
                    .action = .{ .key = .page_next },
                    .face = .{ .icon = .chevron_right },
                    .in_bar = true,
                },
            );
        }
        if (floating) {
            bs.add(
                .{
                    .rect = a.floatRect(.fullscreen),
                    .action = .{ .key = .toggle_fullscreen },
                    .face = .{ .icon = if (a.fullscreen) .shrink else .expand },
                },
            );
            bs.add(
                .{
                    .rect = a.floatRect(.crosshair),
                    .action = .{ .key = .toggle_crosshair },
                    .face = .{ .icon = .crosshair },
                    .on = a.ann.crosshair,
                },
            );
            bs.add(
                .{
                    .rect = a.floatRect(.export_popup),
                    .action = .export_popup,
                    .face = .{ .icon = .download },
                },
            );
        }
        return bs;
    }

    fn fitIn(a: *const App, x: i64, y: i64, w: u32, h: u32) Rect {
        const fw = @min(w, a.width);
        const fh = @min(h, a.height);
        return .{
            .x = @intCast(std.math.clamp(x, 0, a.width - fw)),
            .y = @intCast(std.math.clamp(y, 0, a.height - fh)),
            .w = fw,
            .h = fh,
        };
    }

    // its right edge at the floating buttons'
    pub fn exportPanelRect(a: *const App) Rect {
        const b = a.floatRect(.export_popup);
        const f = a.floatRect(.fullscreen);
        const w = a.dp(232);
        const h = 2 * a.dp(8) + export_rows * a.dp(row_h) + (export_rows - 1) * a.dp(row_gap);
        return .{ .x = (f.x + f.w) -| w, .y = b.y + b.h + a.dp(6), .w = w, .h = h };
    }

    pub fn dropPanelRect(a: *const App) Rect { // at the drop point; empty while closed
        const at = a.drop_at orelse return .empty;
        return a.fitIn(at.x, at.y, a.dp(170), 2 * a.dp(8) + 3 * a.dp(row_h) + 2 * a.dp(4));
    }

    // the start screen's block, in the window's middle: an Open button over one button per template
    pub fn startPanelRect(a: *const App) Rect {
        const w = @min(a.dp(320), a.width -| a.dp(16));
        const h = a.dp(start_open_h) + if (a.templates.len > 0) a.dp(start_gap + 2 * row_h + 4) else 0;
        return a.fitIn((a.width -| w) / 2, (a.height -| h) / 2, w, h);
    }

    pub fn pathPanelRect(a: *const App) Rect {
        const w = @min(a.dp(480), a.viewAreaW() -| a.dp(16));
        const x = a.sidebarW() + (a.viewAreaW() -| w) / 2;
        return a.fitIn(x, a.dp(48), w, 2 * a.dp(8) + 2 * a.dp(row_h) + a.dp(row_gap));
    }

    pub fn padding(a: *const App) u32 {
        return a.annOptions().padding();
    }

    pub fn padFor(a: *const App, img: Rect) annotate.Pad {
        return annotate.Pad.init(a.annOptions(), img.w, img.h);
    }

    fn padBeside(a: *const App, img: Rect) Rect {
        const g = a.padFor(img);
        // the padded picture minus the panels: one strip beside them
        if (g.w > img.w) return .{
            .x = if (g.offset_x > 0) img.x -| g.offset_x else img.x + img.w,
            .y = img.y,
            .w = g.w - img.w,
            .h = img.h,
        };
        if (g.h > img.h) return .{
            .x = img.x,
            .y = if (g.offset_y > 0) img.y -| g.offset_y else img.y + img.h,
            .w = img.w,
            .h = g.h - img.h,
        };
        return .empty;
    }

    pub fn sidebar(a: *const App) Sidebar {
        const x = a.dp(4);
        const w = a.sidebarW() -| a.dp(8);
        // depends only on the platform, the library, the tools and whether a DICOM folder is open
        const y = a.dp(4);
        var m: menu.Cursor = .{ .x = x, .y = y, .w = w, .limit = std.math.maxInt(u32), .ui = a.ui };
        var none: HitTester = .{ .px = -1, .py = -1 };
        menu.openRows(a, &none, &m);
        const open: Rect = .{ .x = x, .y = y, .w = w, .h = m.y - y };
        const tabs: Rect = .{ .x = x, .y = open.y + open.h + a.dp(4), .w = w, .h = a.dp(tab_h) };
        const about: Rect = .{ .x = x, .y = a.height -| a.dp(row_h), .w = w, .h = a.dp(row_h) };
        const rows_top = tabs.y + tabs.h + a.dp(4);
        // the sliders take the room the tallest tab's rows leave free: at least `slider_block` (the
        // rows scroll then), at most everything below the tabs
        const ends = a.tabRowsEnd(x, w, rows_top);
        const free = about.y -| (ends.tallest + a.dp(4));
        const avail = about.y -| rows_top;
        // hide the sliders when they would leave fewer than four rows for the open tab
        const sh = if (avail < a.dp(slider_block + 4 * (row_h + row_gap))) 0 else @min(@max(free, a.dp(slider_block)), avail);
        const sliders: Rect = .{ .x = x, .y = about.y - sh, .w = w, .h = sh -| a.dp(4) };
        return .{
            .input = open,
            .tabs = tabs,
            .sliders = sliders,
            .about = about,
            .rows_end = ends.open,
            .rows_limit = sliders.y -| a.dp(4),
        };
    }

    // unscrolled, the rows laid out without a bottom limit
    fn tabRowsEnd(a: *const App, x: u32, w: u32, top: u32) struct { tallest: u32, open: u32 } {
        var tallest: u32 = 0;
        var open: u32 = 0;
        for (std.enums.values(Tab)) |t| {
            var none: HitTester = .{ .px = -1, .py = -1 };
            var m: menu.Cursor = .{
                .x = x,
                .y = top + a.dp(2),
                .w = w,
                .limit = std.math.maxInt(u32),
                .ui = a.ui,
                .top = top,
            };
            menu.tabRows(a, t, &none, &m);
            tallest = @max(tallest, m.y);
            if (t == a.tab) open = m.y;
        }
        return .{ .tallest = tallest, .open = open };
    }

    // the open tab's rows are scrolled up by `menu_scroll` px
    pub fn walkMenu(a: *const App, ctx: anytype) void {
        a.walkSidebar(a.sidebar(), ctx);
    }

    pub fn walkSidebar(a: *const App, sb: Sidebar, ctx: anytype) void {
        const tabs = sb.tabs;
        const sl = sb.sliders;
        if (tabs.y + tabs.h <= sl.y) { // the open block (it gives way to the sliders like the tabs)
            const in = sb.input;
            var im: menu.Cursor = .{
                .x = in.x,
                .y = in.y,
                .w = in.w,
                .limit = in.y + in.h,
                .ui = a.ui,
            };
            menu.openRows(a, ctx, &im);
        }
        var widths: [tab_names.len]f64 = undefined;
        var total: f64 = 0;
        for (tab_names, &widths) |name, *w| {
            w.* = font.width(name, a.fontPx()) + toF64(a.dp(3));
            total += w.*;
        }
        const extra = (toF64(tabs.w) - total) / toF64(tab_names.len);
        var acc: f64 = 0;
        for (tab_names, widths, 0..) |name, w, i| {
            const x0 = tabs.x + @as(u32, @intFromFloat(@max(0, @round(acc))));
            acc += w + extra;
            const x1 = if (i + 1 == tab_names.len) tabs.x + tabs.w else tabs.x + @as(
                u32,
                @intFromFloat(@max(0, @round(acc))),
            );
            const t: Tab = @fromBackingInt(@intCast(i));
            if (tabs.y + tabs.h <= sl.y) ctx.control(.{
                .kind = .header,
                .rect = .{ .x = x0, .y = tabs.y, .w = x1 -| x0 -| a.dp(1), .h = tabs.h },
                .label = name,
                .action = .{ .tab = t },
                .on = a.tab == t,
            });
        }

        const top = tabs.y + tabs.h + a.dp(4);
        var m: menu.Cursor = .{
            .x = tabs.x,
            .y = top + a.dp(2),
            .w = tabs.w,
            .limit = sb.rows_limit,
            .ui = a.ui,
            .top = top,
            .scroll = a.menu_scroll,
        };
        menu.tabRows(a, a.tab, ctx, &m);

        if (sl.h >= a.dp(3 * row_h)) for (std.enums.values(SliderId)) |id| {
            const st = a.sliderState(id);
            var b: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&b, "{d}/{d}", .{ st.v + 1, st.max + 1 }) catch "";
            ctx.control(
                .{
                    .kind = .slider,
                    .rect = sb.slider(id),
                    .t = if (st.max > 0) @as(f32, @floatCast(toF64(st.v) / toF64(st.max))) else 0,
                    .label = text,
                    .slider = id,
                },
            );
        };
        const about = sb.about;
        if (about.y >= tabs.y + tabs.h) ctx.control(.{
            .kind = .link,
            .rect = about,
            .label = "niftiview " ++ version,
            .action = .{ .request = .open_url },
        });
    }

    pub fn menuScrollMax(a: *const App) u32 {
        return if (a.sidebarW() == 0) 0 else a.sidebar().scrollMax();
    }

    // one control per line, `kind x y w h label`, tab-separated, in framebuffer px: lets
    // `tests/viewer_test.py gui` find controls by label
    pub fn dumpMenu(a: *const App, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var c: MenuDumper = .{ .w = w };
        a.walkMenu(&c);
        return c.err orelse {};
    }

    pub const draw = render.draw;
    pub const pointerText = render.pointerText;
    pub const filter = render.filter;
    pub const annOptions = render.annOptions;
    pub const sceneOf = render.sceneOf;
    pub const dirtyRects = render.dirtyRects;

    pub const pictureRect = save.pictureRect;
    pub const picture = save.picture;
    pub const exportDpi = save.exportDpi;
    pub const exportMm = save.exportMm;
    pub const exportWidth = save.exportWidth;
    pub const exportSize = save.exportSize;
    pub const picturePng = save.picturePng;
    pub const pictureSvg = save.pictureSvg;
};

pub const HitTester = struct {
    px: i32,
    py: i32,
    found: ?Action = null,
    // it acts on the pointer's position, not through an `Action`
    on_slider: ?SliderId = null,
    rect: Rect = undefined,

    pub fn control(c: *HitTester, k: Control) void {
        if (!k.rect.contains(c.px, c.py)) return;
        switch (k.kind) {
            .text, .selection => return,
            .slider => c.on_slider = k.slider,
            else => c.found = k.action,
        }
        c.rect = k.rect;
    }
};

const MenuDumper = struct {
    w: *std.Io.Writer,
    err: ?std.Io.Writer.Error = null,

    pub fn control(c: *MenuDumper, k: Control) void {
        if (k.kind == .selection or c.err != null) return;
        // a slider by its axis (`x`, `y`, `z`, `t`), not by the position it shows
        c.write(
            @tagName(k.kind),
            k.rect,
            if (k.kind == .slider) @tagName(k.slider) else k.name(),
        ) catch |e| {
            c.err = e;
        };
    }

    fn write(c: *MenuDumper, kind: []const u8, r: Rect, s: []const u8) std.Io.Writer.Error!void {
        try c.w.print("{s}\t{d}\t{d}\t{d}\t{d}\t", .{ kind, r.x, r.y, r.w, r.h });
        for (s) |ch| try c.w.writeByte(if (ch == '\t' or ch == '\n') ' ' else ch);
        try c.w.writeByte('\n');
    }
};

// a shaded ellipsoid with a darker core, 2 mm voxels: shown when no image is given and no template
// is available, and drawn by tests/tools.zig
pub fn placeholder(gpa: std.mem.Allocator) !niio.Loaded {
    const nx = 91;
    const ny = 109;
    const nz = 91;
    const data = try gpa.alloc(u8, nx * ny * nz);
    errdefer gpa.free(data);
    for (0..nz) |z| for (0..ny) |y| for (0..nx) |x| {
        const dx = (@as(f32, @floatFromInt(x)) - 45) / 40;
        const dy = (@as(f32, @floatFromInt(y)) - 54) / 50;
        const dz = (@as(f32, @floatFromInt(z)) - 45) / 38;
        const r = @sqrt(dx * dx + dy * dy + dz * dz);
        const v: f32 = if (r > 1) 0 else if (r > 0.9) 90 else 150 + 80 * @sin(r * 14) * (1 - r);
        data[(z * ny + y) * nx + x] = @intFromFloat(std.math.clamp(v, 0, 255));
    };
    var v: niio.Volume = .{ .dtype = .u8, .ndim = 3, .data = data };
    v.shape[0..3].* = .{ nx, ny, nz };
    v.affine = niio.Volume.identity;
    const org = [3]f64{ -90, -126, -72 };
    for (0..3) |i| {
        v.spacing[i] = 2;
        v.affine[i][i] = 2;
        v.affine[i][3] = org[i];
    }
    return .{ .volume = v, .owned = data };
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("app_test.zig");
    std.testing.refAllDecls(menu);
    std.testing.refAllDecls(input);
    std.testing.refAllDecls(render);
    std.testing.refAllDecls(save);
}
