// `App`'s methods for input (aliased in app.zig): events, keys, actions, field edits and popups
const std = @import("std");
const nv = @import("niftiview");
const view = nv.view;
const window = nv.window;
const colormap = nv.colormap;
const layout = nv.layout;
const coords = nv.coords;
const annotate = nv.annotate;
const app = @import("app.zig");
const menu = @import("menu.zig");
const save = @import("save.zig");
const App = app.App;
const Action = app.Action;
const DropChoice = app.DropChoice;
const Edit = app.Edit;
const EditTarget = app.EditTarget;
const Grid = app.Grid;
const HitTester = app.HitTester;
const Key = app.Key;
const OverlayOp = app.OverlayOp;
const Request = app.Request;
const StepList = app.StepList;
const BoundedText = app.BoundedText;
const coord_systems = app.coord_systems;
const defaultQ = app.defaultQ;
const default_layout = app.default_layout;
const toF64 = app.toF64;
const max_overlays = app.max_overlays;
const n_views = app.n_views;
const row_gap = app.row_gap;
const row_h = app.row_h;
const wrapIndex = app.wrapIndex;

pub const Event = union(enum) {
    resize: struct { w: u32, h: u32 },
    ui_scale: f32, // clamped to 1..8
    // `double`: on a grid's image it shows that image alone
    pointer_down: struct { x: i32, y: i32, right: bool = false, double: bool = false },
    pointer_move: struct { x: i32, y: i32 },
    pointer_up,
    wheel: i32, // positive: towards higher slice numbers
    key: Key,
    edit_key: EditKey,
    text: u8, // only while a field is being edited
    peek: bool, // overlays are hidden while it is held
    repeat, // `App.repeatDelay()` ms after the press or the last repeat
};

// Shift+Enter applies too; in the "Go to path" field it adds the matches as overlays
pub const EditKey = enum { enter, enter_shift, cancel, backspace, delete, left, right, home, end };

// by `KeyboardEvent.key` name; Up and Down jump to the start and the end
const edit_keys = [_]struct { name: []const u8, key: EditKey }{
    .{ .name = "Enter", .key = .enter },
    .{ .name = "Escape", .key = .cancel },
    .{ .name = "Backspace", .key = .backspace },
    .{ .name = "Delete", .key = .delete },
    .{ .name = "ArrowLeft", .key = .left },
    .{ .name = "ArrowRight", .key = .right },
    .{ .name = "ArrowUp", .key = .home },
    .{ .name = "Home", .key = .home },
    .{ .name = "ArrowDown", .key = .end },
    .{ .name = "End", .key = .end },
};

pub const Mods = struct { shift: bool = false, ctrl: bool = false }; // `ctrl` is Cmd on macOS

pub const KeyResult = enum { ignored, handled, quit }; // quit: `q`, or Escape with nothing to close

// names as the DOM's `KeyboardEvent.key`. Space is the peek key: the browser holds it
// (`Event.peek`), natively it toggles. Keep `key_help` in step
pub const KeyBinding = struct { name: []const u8, shift: bool = false, ctrl: bool = false, action: Action };
pub const key_bindings = [_]KeyBinding{
    .{ .name = "a", .action = .{ .key = .plane_axial } },
    .{ .name = "c", .action = .{ .key = .plane_coronal } },
    .{ .name = "s", .action = .{ .key = .plane_sagittal } },
    .{ .name = "v", .action = .{ .key = .show_all } },
    .{ .name = "l", .action = .{ .key = .cycle_layout } },
    .{ .name = "r", .action = .{ .key = .toggle_radiological } },
    .{ .name = "x", .action = .{ .key = .toggle_crosshair } },
    .{ .name = "e", .action = .{ .key = .toggle_equalize } },
    .{ .name = "Enter", .shift = true, .action = .{ .key = .toggle_equalize } },
    .{ .name = "f", .action = .{ .key = .toggle_smooth } },
    .{ .name = "h", .action = .{ .key = .toggle_hud } },
    .{ .name = "p", .action = .{ .key = .toggle_menu } },
    .{ .name = "b", .ctrl = true, .action = .{ .key = .toggle_menu } },
    .{ .name = "s", .ctrl = true, .action = .{ .key = .save_picture } },
    .{ .name = "l", .ctrl = true, .action = .{ .key = .go_to_path } },
    .{ .name = "m", .action = .{ .key = .cmap_next } },
    .{ .name = "M", .action = .{ .key = .cmap_prev } },
    .{ .name = "o", .action = .{ .key = .add_overlay } },
    .{ .name = "O", .action = .{ .key = .overlay_remove } },
    .{ .name = "t", .action = .{ .key = .overlay_toggle } },
    .{ .name = "n", .action = .{ .key = .overlay_cmap_next } },
    .{ .name = " ", .action = .{ .key = .peek_toggle } },
    // Shift+A/D: lower bound -5/+5 %, Shift+S/W: upper bound -1/+1 %
    .{ .name = "A", .action = .{ .q_step = .{ .layer = .base, .hi = false, .d = -5 } } },
    .{ .name = "D", .action = .{ .q_step = .{ .layer = .base, .hi = false, .d = 5 } } },
    .{ .name = "S", .action = .{ .q_step = .{ .layer = .base, .hi = true, .d = -1 } } },
    .{ .name = "W", .action = .{ .q_step = .{ .layer = .base, .hi = true, .d = 1 } } },
    .{ .name = "ArrowLeft", .action = .{ .slice_step = .{ .id = .x, .d = -1 } } },
    .{ .name = "ArrowRight", .action = .{ .slice_step = .{ .id = .x, .d = 1 } } },
    .{ .name = "ArrowLeft", .shift = true, .action = .{ .slice_step = .{ .id = .y, .d = -1 } } },
    .{ .name = "ArrowRight", .shift = true, .action = .{ .slice_step = .{ .id = .y, .d = 1 } } },
    .{ .name = "ArrowDown", .action = .{ .slice_step = .{ .id = .z, .d = -1 } } },
    .{ .name = "ArrowUp", .action = .{ .slice_step = .{ .id = .z, .d = 1 } } },
    .{ .name = "ArrowDown", .shift = true, .action = .{ .slice_step = .{ .id = .t, .d = -1 } } },
    .{ .name = "ArrowUp", .shift = true, .action = .{ .slice_step = .{ .id = .t, .d = 1 } } },
    .{ .name = ",", .action = .{ .key = .page_prev } },
    .{ .name = ".", .action = .{ .key = .page_next } },
} ++ view_keys;

const view_keys = blk: {
    var keys: [n_views]KeyBinding = undefined;
    for (&keys, 0..) |*k, i| k.* = .{ .name = &[_]u8{'1' + i}, .action = .{ .view = i } };
    break :blk keys;
};

// the native `--help`
pub const key_help =
    \\a/c/s one plane, v default layout, l next layout, r radiological, x crosshair, e or
    \\Shift+Enter equalize, f interpolation, h text, p or Cmd/Ctrl+B sidebar, Cmd/Ctrl+S export
    \\the picture, m/M colormap, o add overlay, O remove it, t show/hide it, n its colormap,
    \\Shift+A/D and Shift+S/W the percentile range, arrows sagittal (left/right) and axial
    \\(down/up), Shift+arrows coronal and frame, space peek at the image without overlays, , and .
    \\previous/next page of the grid, 1/2 view 1/2 (each its own images, the same position and
    \\settings; files open into the view shown), double click an image of the grid to show it
    \\alone, wheel = slice, Esc leaves fullscreen (then the image shown alone), q quits. Click a
    \\number in the sidebar to type it (Enter applies, Esc cancels). Cmd/Ctrl+L types a path or
    \\glob (Enter opens it, Shift+Enter adds it as overlays). Dropped files ask how to open them
    \\(Enter: as the image).
;

// past `repeat_fast_after` repeats (about 2 s) each repeat takes 10 steps
pub const repeat_first_ms = 400;
pub const repeat_ms = 80;
const repeat_fast_after = 20;

fn repeats(act: Action) bool {
    return switch (act) {
        .q_step, .win_step, .num_step => true,
        .overlay => |o| o.op == .alpha_down or o.op == .alpha_up,
        else => false,
    };
}

fn fastStep(act: Action) Action {
    var x = act;
    switch (x) {
        .q_step => |*st| st.d *= 10,
        .win_step => |*st| st.d *= 10,
        .num_step => |*st| st.d *= 10,
        else => {},
    }
    return x;
}

// a drag frame slower than this switches the rest of the drag to bilinear: about 40 frames/s
pub const slow_frame_ms = 25;

pub fn takeRequest(a: *App) ?Request {
    return a.requests.take();
}

pub fn dropAddsOverlay(a: *const App, x: i32, y: i32) bool {
    if (!a.overMenu(x)) return false;
    var hit: HitTester = .{ .px = x, .py = y };
    a.walkMenu(&hit);
    const act = hit.found orelse return false;
    return act == .request and act.request == .add_overlay;
}

// the platform holds the last drop's files until `Request.drop` says what to do
pub fn drop(a: *App, x: i32, y: i32) void {
    if (a.isEmpty()) return a.requests.push(.{ .drop = .image }); // nothing to add them to
    if (dropAddsOverlay(a, x, y)) {
        a.drop_at = null;
        return a.requests.push(.{ .drop = .overlay });
    }
    a.edit = null;
    a.exporter.open = false;
    a.drop_at = .{ .x = x, .y = y };
}

pub fn chooseDrop(a: *App, c: DropChoice) void {
    if (a.drop_at == null) return;
    a.drop_at = null;
    a.requests.push(.{ .drop = c });
}

// natively only. Starts with the text last applied, else a glob of the .nii.gz files next to the
// image
pub fn goToPath(a: *App) void {
    a.exporter.open = false;
    if (a.path_text.len == 0 and !a.isEmpty()) a.path_text = defaultPathGlob(a.liveCell().title.slice());
    beginEdit(a, .path);
}

pub fn pathShown(a: *const App) bool {
    const e = a.edit orelse return false;
    return e.target == .path;
}

fn applyPath(a: *App, text: []const u8, overlay: bool) void {
    a.path_text.set(text);
    // no image to lay them over: opened as the images
    if (std.mem.trim(u8, text, " \t").len > 0) a.requests.push(.{ .open_path = overlay and !a.isEmpty() });
}

pub fn event(a: *App, e: Event) void {
    if (a.isEmpty()) switch (e) { // the start screen: its buttons and the floating ones
        .pointer_down => |p| return pressStart(a, p.x, p.y),
        .pointer_move => |p| {
            a.pointer.x = p.x;
            a.pointer.y = p.y;
            return;
        },
        .wheel, .repeat, .peek => return,
        else => {},
    };
    switch (e) {
        .ui_scale => |n| a.ui = if (n >= 1) @min(n, 8) else 1, // NaN -> 1
        .resize => |s| {
            a.width = s.w;
            a.height = s.h;
        },
        .text => |c| editText(a, c),
        .edit_key => |k| editKey(a, k),
        // a release still ends a peek
        .peek => |on| a.overlays_hidden = on and a.drop_at == null,
        .pointer_down => |p| pointerDown(a, p),
        .pointer_move => |p| pointerMove(a, p.x, p.y),
        .pointer_up => {
            a.press.drag = .none;
            a.fast_filter = false;
            a.press.held = null;
        },
        .repeat => if (a.press.held) |*h| {
            if (!h.rect.contains(a.pointer.x, a.pointer.y)) return; // paused until it is back on it
            h.n += 1;
            perform(a, if (h.n > repeat_fast_after) fastStep(h.action) else h.action);
        },
        .wheel => |d| wheel(a, d),
        .key => |k| if (a.edit == null) command(a, k), // ignored while a field is being edited
    }
}

fn pressStart(a: *App, x: i32, y: i32) void {
    a.pointer.x = x;
    a.pointer.y = y;
    if (pathShown(a) and a.pathPanelRect().contains(x, y)) return;
    a.edit = null;
    for (a.buttons().slice()) |b| if (b.rect.contains(x, y)) return perform(a, b.action);
    var hit: HitTester = .{ .px = x, .py = y };
    menu.startRows(a, &hit);
    if (hit.found) |act| perform(a, act);
}

// what works without an image: opening one, the views, fullscreen
fn worksEmpty(act: Action) bool {
    return switch (act) {
        .request => |r| r == .open_file or r == .open_template,
        .view => true,
        .key => |k| k == .go_to_path or k == .toggle_fullscreen,
        else => false,
    };
}

// the topmost thing under the pointer takes it: a popup, a button, the sidebar, a panel
fn pointerDown(a: *App, p: @FieldType(Event, "pointer_down")) void {
    a.pointer.x = p.x;
    a.pointer.y = p.y;
    if (a.drop_at != null) {
        if (!a.dropPanelRect().contains(p.x, p.y)) return chooseDrop(a, .cancel);
        var hit: HitTester = .{ .px = p.x, .py = p.y };
        menu.dropRows(a, &hit);
        if (hit.found) |act| chooseDrop(a, act.request.drop);
        return;
    }
    if (pathShown(a) and a.pathPanelRect().contains(p.x, p.y)) return;
    // a click elsewhere cancels an edit, in the export popup it applies it (its Export button would
    // lose it)
    if (a.exporter.open and save.exportEditing(a) and a.exportPanelRect().contains(p.x, p.y)) commitEdit(a, false);
    a.edit = null;
    a.press.held = null;
    if (p.right) {
        if (panelAt(&a.computeGrid(), p.x, p.y)) |i| {
            a.focusPanel(i);
            a.press.drag = .window;
            a.press.from = .{ .x = p.x, .y = p.y, .win = a.liveCell().win };
        }
        return;
    }
    if (a.exporter.open) {
        var hit: HitTester = .{ .px = p.x, .py = p.y };
        if (a.exportPanelRect().contains(p.x, p.y)) menu.exportRows(a, &hit) else a.exporter.open = false;
        if (hit.found) |act| {
            perform(a, act);
            if (act == .request) a.exporter.open = false;
            if (repeats(act)) a.press.held = .{ .action = act, .rect = hit.rect };
        }
        return;
    }
    for (a.buttons().slice()) |b| if (b.rect.contains(p.x, p.y)) return perform(a, b.action);
    if (a.overMenu(p.x)) return pressSidebar(a, p.x, p.y);
    pressPanel(a, p.x, p.y, p.double);
}

fn pressSidebar(a: *App, x: i32, y: i32) void {
    const sb = a.sidebar();
    a.menu_scroll = @min(a.menu_scroll, sb.scrollMax());
    var hit: HitTester = .{ .px = x, .py = y };
    a.walkSidebar(sb, &hit);
    if (hit.on_slider) |id| {
        a.press.drag = .slider;
        a.press.slider = id;
        a.press.slider_rect = hit.rect;
        a.setSliderValue(id, hit.rect, y);
    } else if (hit.found) |act| {
        perform(a, act);
        if (repeats(act)) a.press.held = .{ .action = act, .rect = hit.rect };
    }
}

// a double click on a grid's image shows it alone, at the position before its first click
fn pressPanel(a: *App, x: i32, y: i32, double: bool) void {
    const g = a.computeGrid();
    const i = panelAt(&g, x, y) orelse return;
    a.focusPanel(i);
    if (double and !a.currentView().solo and a.currentView().nCells() > 1) {
        a.liveCell().pos = a.press.pos;
        a.pos_changed = true;
        return a.setSolo(true);
    }
    a.press.pos = a.liveCell().pos;
    a.pointer.hover = true;
    a.press.drag = .plane;
    moveToPanelPoint(a, &g, x, y);
}

fn pointerMove(a: *App, x: i32, y: i32) void {
    a.pointer.x = x;
    a.pointer.y = y;
    switch (a.press.drag) {
        .none => if (panelAt(&a.computeGrid(), x, y)) |i| {
            a.focusPanel(i);
            a.pointer.hover = true;
        } else {
            a.pointer.hover = false;
        },
        .plane => moveToPanelPoint(a, &a.computeGrid(), x, y),
        .slider => a.setSliderValue(a.press.slider, a.press.slider_rect, y),
        .window => dragWindow(a, x, y),
    }
}

fn wheel(a: *App, d: i32) void {
    if (a.drop_at != null) return;
    if (!a.overMenu(a.pointer.x)) return a.stepSlice(std.math.sign(d));
    const sb = a.sidebar();
    var hit: HitTester = .{ .px = a.pointer.x, .py = a.pointer.y };
    a.walkSidebar(sb, &hit);
    // wheel up = higher, as the slider points
    if (hit.on_slider) |id| return a.stepSlider(id, std.math.sign(d));
    const step: i64 = a.dp(3 * (row_h + row_gap));
    a.menu_scroll = @intCast(
        std.math.clamp(@as(i64, a.menu_scroll) + std.math.sign(d) * step, 0, sb.scrollMax()),
    );
}

pub fn command(a: *App, k: Key) void {
    if (a.isEmpty() and !worksEmpty(.{ .key = k })) return;
    switch (k) {
        .page_prev => a.setPage(a.currentView().page -| 1),
        .page_next => a.setPage(a.currentView().page + 1),
        .plane_axial => _ = a.setLayout("axial"),
        .plane_coronal => _ = a.setLayout("coronal"),
        .plane_sagittal => _ = a.setLayout("sagittal"),
        .show_all => _ = a.setLayout(default_layout),
        .cycle_layout => a.stepLayout(1),
        .cmap_next => a.cmap = nextEnum(colormap.Colormap, a.cmap, 1),
        .cmap_prev => a.cmap = nextEnum(colormap.Colormap, a.cmap, -1),
        .overlay_toggle => overlayOp(a, a.currentView().active_overlay, .show),
        .overlay_cmap_next => overlayOp(a, a.currentView().active_overlay, .cmap_next),
        .overlay_remove => overlayOp(a, a.currentView().active_overlay, .remove),
        .add_overlay => a.requests.push(.add_overlay),
        .toggle_equalize => a.setEqualize(!a.equalize),
        .peek_toggle => a.overlays_hidden = !a.overlays_hidden,
        .toggle_smooth => a.smooth = !a.smooth,
        .toggle_hud => a.hud = !a.hud,
        .toggle_menu => a.menu = !a.menu,
        .save_picture => {
            if (save.exportEditing(a)) commitEdit(a, false);
            a.requests.push(.save_picture);
        },
        .go_to_path => goToPath(a),
        .toggle_radiological => a.radiological = !a.radiological,
        .toggle_crosshair => a.ann.crosshair = !a.ann.crosshair,
        .toggle_coordinates => a.ann.coordinates = !a.ann.coordinates,
        .toggle_header => a.ann.header = !a.ann.header,
        .toggle_cbar_pad => a.ann.cbar_pad = !a.ann.cbar_pad,
        .toggle_fullscreen => a.requestFullscreen(!a.fullscreen),
        .clear_overlays => for (0..max_overlays) |i| if (a.liveCell().overlays[i] != null) overlayOp(
            a,
            @intCast(i),
            .remove,
        ),
        .reset_settings => a.resetSettings(),
    }
}

pub fn perform(a: *App, action: Action) void {
    if (a.isEmpty() and !worksEmpty(action)) return;
    switch (action) {
        .key => |k| command(a, k),
        .layer_reset => |l| a.setLayerWindow(
            l,
            null,
            if (l == .base) defaultQ(a.liveCell().geom.vol) else null,
        ),
        .tab => |t| {
            a.tab = t;
            a.menu_scroll = 0;
        },
        .step => |st| stepList(a, st.list, st.d),
        .q_step => |st| {
            var q = a.layerQOrStart(st.layer);
            const i = @intFromBool(st.hi);
            q[i] = std.math.clamp(q[i] + st.d, if (st.hi) q[0] else 0, if (st.hi) 100 else q[1]);
            a.setLayerQ(st.layer, q);
        },
        .win_step => |st| {
            const w = a.layerWin(st.layer) orelse return;
            const v = (if (st.hi) w.hi else w.lo) + st.d * a.winStep(st.layer);
            a.setLayerWindow(
                st.layer,
                withEnd(w, st.hi, if (st.hi) @max(v, w.lo) else @min(v, w.hi)),
                null,
            );
        },
        .slice_step => |st| a.stepSlider(st.id, st.d),
        .edit => |tg| beginEdit(a, tg),
        .layout => |text| _ = a.setLayout(text),
        .request => |r| a.requests.push(r),
        .overlay => |o| overlayOp(a, o.slot, o.op),
        .num_step => |st| a.setNumSetting(st.n, a.numSetting(st.n) + st.d),
        .export_dpi => |d| a.setNumSetting(.export_dpi, toF64(d)),
        .export_mm => |v| if (v) |x| a.setNumSetting(.export_mm, toF64(x)) else {
            a.exporter.mm = null;
        },
        .view => |k| a.switchView(k) catch {}, // out of memory for a new view: the view shown stays
        .solo => |on| a.setSolo(on),
        .export_popup => a.exporter.open = true,
    }
}

// the shown atlas overlay is replaced, else the first or last is added
fn stepList(a: *App, list: StepList, d: i32) void {
    switch (list) {
        .layout => a.stepLayout(d),
        .series => if (a.currentView().series.len > 0)
            a.requests.push(
                .{
                    .series = @intCast(
                        wrapIndex(a.currentView().series_current, d, a.currentView().series.len),
                    ),
                },
            ),
        .template => if (a.templates.len > 0) {
            a.requests.push(
                .{
                    .open_template = @intCast(
                        wrapIndex(
                            if (a.templateShown()) |c| @as(usize, c) else null,
                            d,
                            a.templates.len,
                        ),
                    ),
                },
            );
        },
        .atlas => if (a.atlases.len > 0) {
            const cur = a.atlasShown();
            const i: u32 = @intCast(
                wrapIndex(if (cur) |c| @as(usize, c.atlas) else null, d, a.atlases.len),
            );
            if (cur) |c| {
                if (c.atlas == i) return; // the only atlas: nothing to switch to
                overlayOp(a, c.slot, .remove);
            }
            a.requests.push(.{ .add_atlas = i });
        },
        .cbar => a.ann.cbar = nextEnum(?annotate.Side, a.ann.cbar, d),
        .coord_sys => {
            const i = std.mem.indexOfScalar(coords.System, &coord_systems, a.coord_sys) orelse 0;
            a.coord_sys = coord_systems[wrapIndex(i, d, coord_systems.len)];
            a.pos_changed = true;
        },
    }
}

pub fn overlayOp(a: *App, slot_or_null: ?u8, op: OverlayOp) void {
    const slot = slot_or_null orelse return;
    const ov = &(a.liveCell().overlays[slot] orelse return);
    const st = &ov.style;
    a.currentView().active_overlay = slot;
    a.share_gen += 1;
    switch (op) {
        .select => {},
        .show => ov.visible = !ov.visible,
        .cmap_prev, .cmap_next => {
            st.cmap = nextEnum(colormap.Colormap, st.cmap, if (op == .cmap_next) 1 else -1);
            ov.restyle();
        },
        .atlas => {
            st.atlas = !st.atlas;
            ov.q = null;
            ov.restyle();
        },
        .alpha_down => st.alpha = @max(0, st.alpha - 0.1),
        .alpha_up => st.alpha = @min(1, st.alpha + 0.1),
        .transp => {
            const v = if (st.transp) |tr| tr.v else 0;
            st.transp = if (st.transp) |tr| switch (tr.op) {
                .eq => .{ .op = .lt, .v = v },
                .lt => .{ .op = .abs_lt, .v = v },
                .abs_lt => null,
            } else .{ .op = .eq, .v = v };
        },
        .remove => a.removeOverlay(slot),
    }
}

pub fn keyDown(a: *App, name: []const u8, mods: Mods) KeyResult {
    const eql = std.mem.eql;
    if (a.drop_at != null) { // Enter: as the image, Escape: discarded, other keys wait
        if (eql(u8, name, "Enter"))
            chooseDrop(a, .image)
        else if (eql(u8, name, "Escape"))
            chooseDrop(a, .cancel)
        else
            return .ignored;
        return .handled;
    }
    if (a.edit != null and !mods.ctrl) {
        const k = for (edit_keys) |b| {
            if (eql(u8, b.name, name)) break b.key;
        } else null;
        if (k) |ek|
            editKey(a, if (ek == .enter and mods.shift) .enter_shift else ek)
        else if (name.len == 1)
            editText(a, name[0])
        else
            return .ignored;
        return .handled;
    }
    if (eql(u8, name, "Escape")) {
        a.edit = null;
        return if (escape(a)) .handled else .quit;
    }
    if (eql(u8, name, "q") and !mods.ctrl) return .quit;
    // Shift is part of a character's name ("A"); it only selects among the named keys
    const shift = mods.shift and name.len > 1;
    // with Ctrl the case does not matter (Ctrl+Shift+B is Ctrl+B)
    for (key_bindings) |b|
        if (b.shift == shift and b.ctrl == mods.ctrl and
            (if (mods.ctrl) std.ascii.eqlIgnoreCase(b.name, name) else eql(u8, b.name, name)))
        {
            // where paths cannot be typed (the browser) Cmd/Ctrl+L stays the address bar's
            if (!a.path_open and b.action == .key and b.action.key == .go_to_path) return .ignored;
            perform(a, b.action);
            return .handled;
        };
    return .ignored;
}

// false when there was nothing to do
fn escape(a: *App) bool {
    if (a.exporter.open) {
        a.exporter.open = false;
        return true;
    }
    if (a.fullscreen) {
        a.requestFullscreen(false);
        return true;
    }
    if (a.currentView().solo) {
        a.setSolo(false);
        return true;
    }
    return false;
}

// right widens the window, down raises its centre (darker), by the data range per 500 logical px
fn dragWindow(a: *App, x: i32, y: i32) void {
    const f = a.press.from;
    const full = a.liveCell().data_range;
    const k = (full.hi - full.lo) / @as(f32, @floatFromInt(a.dp(500)));
    if (!(k > 0) or !std.math.isFinite(k)) return;
    const w = @max(f.win.hi - f.win.lo + k * @as(f32, @floatFromInt(x - f.x)), k);
    const c = (f.win.lo + f.win.hi) / 2 + k * @as(f32, @floatFromInt(y - f.y));
    a.setLayerWindow(.base, .{ .lo = c - w / 2, .hi = c + w / 2 }, null);
}

fn moveToPanelPoint(a: *App, g: *const Grid, x: i32, y: i32) void {
    const v = voxelAt(a, g, x, y);
    const ax = view.planeAxes(a.activePlane());
    a.liveCell().pos[ax.col], a.liveCell().pos[ax.row] = .{ v[ax.col], v[ax.row] };
    a.pos_changed = true;
}

pub fn voxelAt(a: *const App, g: *const Grid, x: i32, y: i32) [3]u32 {
    const r = g.cellPanels(a.onPage(a.currentView().live))[a.active_panel];
    const plane = a.activePlane();
    const info = a.liveCell().geom.planeInfo(plane);
    const ax = view.planeAxes(plane);
    const col = indexAt(x, r.x, r.w, info.width);
    var v = a.liveCell().pos;
    v[ax.col] = if (a.radiological and ax.col == 0) info.width - 1 - col else col;
    v[ax.row] = info.height - 1 - indexAt(y, r.y, r.h, info.height);
    v[ax.depth] = a.sliceOf(a.currentView().live, a.active_panel);
    return v;
}

pub fn repeatDelay(a: *const App) ?u32 {
    const h = a.press.held orelse return null;
    return if (h.n == 0) repeat_first_ms else repeat_ms;
}

// sticky until the drag ends, so the filter does not flip back and forth
pub fn frameTook(a: *App, ms: f64) void {
    if (a.press.drag != .none and ms > slow_frame_ms) a.fast_filter = true;
}

fn editValue(a: *const App, tg: EditTarget) ?f32 {
    return switch (tg) {
        .win => |b| {
            const w = a.layerWin(b.layer) orelse return null;
            return if (b.hi) w.hi else w.lo;
        },
        .q => |b| a.layerQOrStart(b.layer)[@intFromBool(b.hi)],
        // only exists while a rule is set
        .thr => |s| (a.liveCell().overlays[s] orelse return null).style.transp.?.v,
        .num => |n| @floatCast(a.numSetting(n)),
        .layout, .title, .cbar_title, .path => null,
    };
}

// null for a number field (it takes all of `Edit.cap`)
fn textField(a: *const App, tg: EditTarget) ?struct { s: []const u8, cap: usize } {
    return switch (tg) {
        .layout => .{ .s = a.layout_text.slice(), .cap = a.layout_text.buf.len },
        .title => .{ .s = a.ann_title.slice(), .cap = a.ann_title.buf.len },
        .cbar_title => .{ .s = a.ann_cbar_title.slice(), .cap = a.ann_cbar_title.buf.len },
        .path => .{ .s = a.path_text.slice(), .cap = a.path_text.buf.len },
        else => null,
    };
}

pub fn beginEdit(a: *App, tg: EditTarget) void {
    var e: Edit = .{ .target = tg };
    if (textField(a, tg)) |f| {
        e.text.set(f.s);
    } else {
        const v = editValue(a, tg) orelse return;
        var b: [32]u8 = undefined;
        e.text.set(menu.trimTrailingZeros(std.fmt.bufPrint(&b, "{d:.6}", .{v}) catch ""));
    }
    e.cursor = e.text.len;
    e.all_selected = textField(a, tg) == null;
    a.edit = e;
}

// `alt` (Shift+Enter): the "Go to path" field adds the matches as overlays
fn commitEdit(a: *App, alt: bool) void {
    const e = a.edit orelse return;
    a.edit = null;
    switch (e.target) {
        .layout => {
            _ = a.setLayout(e.text.slice()); // an unparsable layout is ignored
            return;
        },
        .title => return a.ann_title.set(e.text.slice()),
        .cbar_title => return a.ann_cbar_title.set(e.text.slice()),
        .path => return applyPath(a, e.text.slice(), alt),
        else => {},
    }
    const v = std.fmt.parseFloat(f32, e.text.slice()) catch return;
    if (!std.math.isFinite(v)) return;
    switch (e.target) {
        .win => |b| {
            const w = a.layerWin(b.layer) orelse return;
            a.setLayerWindow(b.layer, withEnd(w, b.hi, v), null);
        },
        .q => |b| {
            var q = a.layerQOrStart(b.layer);
            q[@intFromBool(b.hi)] = std.math.clamp(v, 0, 100);
            if (q[0] > q[1]) std.mem.swap(f32, &q[0], &q[1]);
            a.setLayerQ(b.layer, q);
        },
        .thr => |s| {
            const o = &(a.liveCell().overlays[s] orelse return);
            if (o.style.transp) |*tr| tr.v = v;
        },
        .num => |n| a.setNumSetting(n, v),
        .layout, .title, .cbar_title, .path => unreachable,
    }
}

fn editKey(a: *App, k: EditKey) void {
    var e = &(a.edit orelse return);
    if (e.all_selected) switch (k) {
        .backspace, .delete => {
            e.all_selected = false;
            e.text.len = 0;
            e.cursor = 0;
            return;
        },
        .left, .home => {
            e.all_selected = false;
            e.cursor = 0;
            return;
        },
        .right, .end => e.all_selected = false,
        .enter, .enter_shift, .cancel => {},
    };
    switch (k) {
        .enter, .enter_shift => commitEdit(a, k == .enter_shift),
        .cancel => a.edit = null,
        .backspace => if (e.cursor > 0) {
            e.cursor -= 1;
            e.remove(e.cursor);
        },
        .delete => if (e.cursor < e.text.len) e.remove(e.cursor),
        .left => e.cursor -|= 1,
        .right => e.cursor = @min(e.cursor + 1, e.text.len),
        .home => e.cursor = 0,
        .end => e.cursor = e.text.len,
    }
}

fn editText(a: *App, c: u8) void {
    const e = &(a.edit orelse return);
    const field = textField(a, e.target);
    const allowed = if (field != null)
        c >= 32 and c <= 126
    else
        std.ascii.isDigit(c) or std.mem.indexOfScalar(u8, ".-+eE", c) != null;
    if (!allowed) return;
    if (e.all_selected) { // the selected text is replaced
        e.all_selected = false;
        e.text.len = 0;
        e.cursor = 0;
    }
    if (e.text.len >= if (field) |f| f.cap else Edit.cap) return;
    const t = &e.text;
    std.mem.copyBackwards(u8, t.buf[e.cursor + 1 .. t.len + 1], t.buf[e.cursor..t.len]);
    t.buf[e.cursor] = c;
    t.len += 1;
    e.cursor += 1;
}

// for an optional enum null comes first
fn nextEnum(comptime T: type, x: T, d: i32) T {
    const vals: []const T = comptime switch (@typeInfo(T)) {
        .optional => |o| blk: {
            const all = std.enums.values(o.child);
            var v: [all.len + 1]T = undefined;
            v[0] = null;
            for (all, v[1..]) |e, *slot| slot.* = e;
            const final = v;
            break :blk &final;
        },
        else => std.enums.values(T),
    };
    const i = std.mem.indexOfScalar(T, vals, x).?;
    return vals[wrapIndex(i, d, vals.len)];
}

fn withEnd(w: window.Range, hi: bool, v: f32) window.Range {
    var r = w;
    if (hi) r.hi = v else r.lo = v;
    if (r.lo > r.hi) std.mem.swap(f32, &r.lo, &r.hi);
    return r;
}

fn panelAt(g: *const Grid, x: i32, y: i32) ?usize {
    for (g.panels[0 .. g.n * g.panels_per_cell], 0..) |r, i| if (r.contains(x, y)) return i;
    return null;
}

fn indexAt(p: i32, origin: u32, size: u32, n: u32) u32 {
    const rel: i64 = @as(i64, p) - origin;
    const c = @divFloor(rel * n, @as(i64, size));
    return @intCast(std.math.clamp(c, 0, @as(i64, n) - 1));
}

// empty without a path or for one cut to fit (its folder is unknown)
fn defaultPathGlob(path: []const u8) BoundedText(255) {
    const pattern = "*.nii.gz";
    var t: BoundedText(255) = .{};
    if (path.len == 0 or path.len >= t.buf.len) return t;
    const dir = path[0 .. path.len - std.fs.path.basename(path).len];
    if (dir.len + pattern.len > t.buf.len) return t;
    t.set(dir);
    for (pattern) |c| t.push(c);
    return t;
}
