// Native viewer: loads data, runs the event loop of `native/platform.zig` and answers the app's
// requests (file dialogs: Windows / macOS ones, elsewhere `zenity` if installed)
const std = @import("std");
const Io = std.Io;
const niio = @import("niio");
const nv = @import("niftiview");
const nva = @import("niftiview_app");
const glob = @import("niftiview_files").expandGlob;
const Source = @import("niftiview_files").Source;
const builtin = @import("builtin");
const platform = @import("native/platform.zig");
const install = @import("native/install.zig");
const cli = @import("niftiview_cli");
const fail = install.fail;
const datadir = @import("native/datadir.zig");

const App = nva.App;

const usage =
    \\usage: niftiview-gui [<file.nii[.gz|.zst] | dicom-dir>...] [options]
    \\  several files (or a quoted glob like 'sub-*/anat/*T1w.nii.gz') form a grid of pages of 4
    \\  images (Max samples; , and . turn the page)
    \\  --overlay <file>   an overlay layer (repeatable); a quoted glob gives one file per image
    \\  --series <n>       series of a DICOM directory to start with (default: 0)
    \\  --config <file>    preferences (JSON, see below) from this file instead of the default one;
    \\                     the changes made in the window are not saved
    \\  --install          copy this binary to ~/.local/bin (Linux) or
    \\                     %LOCALAPPDATA%\\Programs\\NiftiView (Windows, added to the PATH) and add
    \\                     NiftiView to the application / Start menu; .nii files open with it. Also
    \\                     installs the command line tool `niftiview`: this binary, which runs as
    \\                     the CLI when called by that name (a symlink on Linux, a copy on Windows)
    \\  --uninstall        remove all of that again
    \\  --scale <n>        UI scale for text and controls, may be fractional, e.g. 1.5 (default:
    \\                     from the system: Xft.dpi / 96, Retina factor, monitor DPI)
    \\  --fetch-data       download the templates and atlases (about 15 MB) to the data directory
    \\                     (see below)
    \\Without a path a start screen offers to open files and the templates (each downloaded when
    \\first chosen).
    \\Preferences (colormap, annotations, ...) are kept between runs in
    \\~/.config/niftiview/config.json (%APPDATA%\\niftiview\\config.json on Windows,
    \\~/Library/Application Support/niftiview/config.json on macOS): written when the window
    \\closes, edit it freely; "Reset settings" in the sidebar's open block puts them back to the
    \\defaults.
    \\Templates and atlases (templates/*.nii.gz, atlases/*.nii.gz) are listed in the sidebar
    \\(templates in the open block, atlases in the Overlay tab) and downloaded when first chosen.
    \\They are looked up in $NIFTIVIEW_DATA, else in ~/.local/share/niftiview
    \\(%LOCALAPPDATA%\\niftiview on Windows, ~/Library/Application Support/niftiview on macOS);
    \\NIFTIVIEW_DATA_URL changes where --fetch-data downloads from.
;

const start_width: u32 = 1000; // later sizes arrive as resize events
const start_height: u32 = 700;

// display names are file names without extension, slices of the paths
const Library = struct { paths: [][]const u8 = &.{}, names: [][]const u8 = &.{} };

const native_dialogs = builtin.os.tag == .windows or builtin.os.tag == .macos;

// released by the app (`nva.Owner`) when it no longer shows it; the viewer keeps none
const OwnedSource = struct {
    v: *Viewer,
    src: Source,

    fn owner(h: *OwnedSource) nva.Owner {
        return .{ .ptr = h, .release = release };
    }
    fn base(a: *const App) ?*OwnedSource {
        const o = a.baseOwner() orelse return null;
        return @ptrCast(@alignCast(o.ptr));
    }
    fn release(p: *anyopaque) void {
        const h: *OwnedSource = @ptrCast(@alignCast(p));
        h.src.close(h.v.process.io, h.v.gpa);
        h.v.gpa.destroy(h);
    }
};

const Viewer = struct {
    process: std.process.Init,
    gpa: std.mem.Allocator,
    app: ?App = null,
    dropped: ?[]u8 = null, // owned; held until `Request.drop` answers
    templates: Library = .{}, // also those not downloaded yet
    atlases: Library = .{},
    data_dir: ?[]const u8 = null, // also the download target; owned by main's arena
    home: ?[]const u8 = null, // not on Windows: `~/` in the "Go to path" popup

    fn freeAll(v: *Viewer, list: [][]const u8) void {
        for (list) |x| v.gpa.free(x);
        v.gpa.free(list);
    }

    fn scanLibrary(v: *Viewer, dir: []const u8, sub: []const u8) Library {
        var pl: std.ArrayList([]const u8) = .empty;
        defer pl.deinit(v.gpa);
        list: {
            const full = std.fs.path.join(v.gpa, &.{ dir, sub }) catch break :list;
            defer v.gpa.free(full);
            if (Io.Dir.cwd().openDir(v.process.io, full, .{ .iterate = true })) |d_| {
                var d = d_;
                defer d.close(v.process.io);
                var it = d.iterate();
                while (it.next(v.process.io) catch null) |e| {
                    if (e.kind == .directory or !std.mem.endsWith(u8, e.name, ".nii.gz")) continue;
                    const path = std.fs.path.join(v.gpa, &.{ full, e.name }) catch continue;
                    pl.append(v.gpa, path) catch v.gpa.free(path);
                }
            } else |_| {}
            for (datadir.files) |rel| { // `ensureLocal` fetches it when chosen
                if (!std.mem.startsWith(u8, rel, sub) or rel.len <= sub.len or rel[sub.len] != '/') continue;
                const path = std.fs.path.join(
                    v.gpa,
                    &.{ full, rel[sub.len + 1 ..] },
                ) catch continue;
                const dup = for (pl.items) |q| {
                    if (std.mem.eql(u8, q, path)) break true;
                } else false;
                if (dup) {
                    v.gpa.free(path);
                    continue;
                }
                pl.append(v.gpa, path) catch v.gpa.free(path);
            }
        }
        std.mem.sort([]const u8, pl.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                // one directory: sorting the paths sorts the names
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        const paths = pl.toOwnedSlice(v.gpa) catch {
            for (pl.items) |p| v.gpa.free(p);
            return .{};
        };
        const names = v.gpa.alloc([]const u8, paths.len) catch {
            v.freeAll(paths);
            return .{};
        };
        for (paths, names) |p, *n| n.* = nv.stem(p);
        return .{ .paths = paths, .names = names };
    }

    // fetched when first chosen; the window waits
    fn ensureLocal(v: *Viewer, path: []const u8) bool {
        if (Io.Dir.cwd().access(v.process.io, path, .{})) |_| return true else |_| {}
        const dir = v.data_dir orelse return false;
        if (!std.mem.startsWith(u8, path, dir) or path.len <= dir.len or
            std.mem.indexOfScalar(u8, "/\\", path[dir.len]) == null)
            return false;
        const rel = std.mem.trimStart(u8, path[dir.len..], "/\\");
        var arena: std.heap.ArenaAllocator = .init(v.gpa);
        defer arena.deinit();
        const rel_slash = arena.allocator().dupe(u8, rel) catch return false;
        for (rel_slash) |*c| if (c.* == '\\') {
            c.* = '/';
        };
        std.debug.print("downloading {s} to {s}\n", .{ rel_slash, dir });
        datadir.fetchOne(
            v.process.io,
            arena.allocator(),
            v.process.environ_map,
            dir,
            rel_slash,
        ) catch |e| {
            std.debug.print(
                "note: cannot download {s}: {s} (needs curl and a network)\n",
                .{ rel_slash, @errorName(e) },
            );
            return false;
        };
        return true;
    }

    // the system dialog or, without one, `name` in the working directory. `exts`: without dots, the
    // first is `name`'s
    fn pickSave(
        v: *Viewer,
        name: []const u8,
        title: []const u8,
        comptime exts: []const [:0]const u8,
    ) ?[]u8 {
        if (native_dialogs) return platform.pickSave(v.gpa, name, title, exts);
        const filters = comptime blk: {
            var f: [exts.len][]const u8 = undefined;
            for (exts, &f) |e, *s| {
                var up: [e.len]u8 = undefined;
                const name_up = std.ascii.upperString(&up, e)[0..e.len].*;
                s.* = "--file-filter=" ++ &name_up ++ " | *." ++ e;
            }
            break :blk f;
        };
        return v.zenity(
            &[_][]const u8{
                "--save",
                "--confirm-overwrite",
                "--filename",
                name,
                "--title",
                title,
            } ++ filters,
        ) catch @as(
            ?[]u8,
            v.gpa.dupe(u8, name) catch null,
        );
    }

    // separated by '\n' (`multi`: several, on macOS also folders); null when cancelled or there is
    // no dialog
    fn pickOpen(v: *Viewer, title: []const u8, multi: bool) ?[]u8 {
        if (native_dialogs) return platform.pickOpen(v.gpa, title, multi);
        const args: []const []const u8 = if (multi) &.{
            "--multiple",
            "--separator=\n",
            "--title",
            title,
        } else &.{ "--title", title };
        return v.zenity(args) catch {
            std.debug.print(
                "note: no file dialog available (zenity); pass paths on the command line\n",
                .{},
            );
            return null;
        };
    }

    // a DICOM file stands for its folder; several files of one folder open it once
    fn openPicked(v: *Viewer) void {
        const chosen = v.pickOpen("Image(s) or a DICOM file", true) orelse return;
        defer v.gpa.free(chosen);
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(v.gpa);
        var it = std.mem.splitScalar(u8, chosen, '\n');
        while (it.next()) |x| if (x.len > 0) {
            const p = if (isDicomFile(v.process.io, x)) std.fs.path.dirname(x) orelse x else x;
            for (list.items) |q| {
                if (std.mem.eql(u8, p, q)) break;
            } else list.append(v.gpa, p) catch {};
        };
        v.openImages(list.items, 0) catch |e| std.debug.print("open: {s}\n", .{@errorName(e)});
    }

    // null when cancelled; an error when zenity cannot be run
    fn zenity(v: *Viewer, args: []const []const u8) !?[]u8 {
        var argv: [16][]const u8 = undefined;
        argv[0..2].* = .{ "zenity", "--file-selection" };
        @memcpy(argv[2..][0..args.len], args);
        const res = try std.process.run(v.gpa, v.process.io, .{ .argv = argv[0 .. 2 + args.len] });
        defer v.gpa.free(res.stderr);
        defer v.gpa.free(res.stdout);
        const out = std.mem.trim(u8, res.stdout, " \r\n");
        if (res.term != .exited or res.term.exited != 0 or out.len == 0) return null;
        return try v.gpa.dupe(u8, out);
    }

    fn loadPrefs(v: *Viewer, path: []const u8) void {
        const text = Io.Dir.cwd().readFileAlloc(
            v.process.io,
            path,
            v.gpa,
            .limited(1 << 20),
        ) catch |e| {
            if (e != error.FileNotFound) std.debug.print("{s}: {s}\n", .{ path, @errorName(e) });
            return;
        };
        defer v.gpa.free(text);
        v.app.?.applyConfig(text) catch |e| std.debug.print("{s}: {s}\n", .{ path, @errorName(e) });
    }

    fn savePrefs(v: *Viewer, path: []const u8) void {
        const a = &(v.app orelse return);
        const text = a.configText(v.gpa) catch return;
        defer v.gpa.free(text);
        const io = v.process.io;
        if (std.fs.path.dirname(path)) |d| Io.Dir.cwd().createDirPath(io, d) catch return;
        Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text }) catch |e| std.debug.print(
            "{s}: {s}\n",
            .{ path, @errorName(e) },
        );
    }

    // made after the dialog (encoding takes a while): SVG for a .svg name, else PNG
    fn savePicture(v: *Viewer) void {
        const chosen = v.pickSave(
            "niftiview.png",
            "Export image",
            &.{ "png", "svg" },
        ) orelse return;
        const ext = std.fs.path.extension(chosen);
        const svg = std.ascii.eqlIgnoreCase(ext, ".svg");
        const path = if (svg or std.ascii.eqlIgnoreCase(ext, ".png")) chosen else blk: {
            defer v.gpa.free(chosen);
            break :blk std.mem.concat(v.gpa, u8, &.{ chosen, ".png" }) catch return;
        };
        defer v.gpa.free(path);
        const a = &v.app.?;
        const data = (if (svg) a.pictureSvg(v.gpa) else a.picturePng(v.gpa)) catch |e| return std.debug.print(
            "save image: {s}\n",
            .{@errorName(e)},
        );
        defer v.gpa.free(data);
        v.write(path, data);
    }

    fn write(v: *Viewer, path: []const u8, data: []const u8) void {
        Io.Dir.cwd().writeFile(v.process.io, .{ .sub_path = path, .data = data }) catch |e| return std.debug.print(
            "{s}: {s}\n",
            .{ path, @errorName(e) },
        );
        std.debug.print("saved {s}\n", .{path});
    }

    fn openUrl(v: *Viewer, url: []const u8) void {
        const argv: []const []const u8 = switch (builtin.os.tag) {
            .windows => &.{ "rundll32", "url.dll,FileProtocolHandler", url },
            .macos => &.{ "open", url },
            else => &.{ "xdg-open", url },
        };
        const res = std.process.run(v.gpa, v.process.io, .{ .argv = argv }) catch |e| return std.debug.print(
            "{s}: {s}\n",
            .{ url, @errorName(e) },
        );
        v.gpa.free(res.stdout);
        v.gpa.free(res.stderr);
    }

    fn openOwned(v: *Viewer, path: []const u8, series: usize) !*OwnedSource {
        return v.ownSource(try Source.open(v.process.io, v.gpa, path, series, false));
    }

    fn ownSource(v: *Viewer, src: Source) !*OwnedSource { // closed on an error
        var s = src;
        errdefer s.close(v.process.io, v.gpa);
        const h = try v.gpa.create(OwnedSource);
        h.* = .{ .v = v, .src = s };
        return h;
    }

    // nothing changes when the first cannot be opened
    fn openImages(v: *Viewer, paths: []const []const u8, series: usize) !void {
        if (paths.len == 0) return;
        try v.setBase(try v.openOwned(paths[0], series), paths[0], series);
        try v.addCells(paths[1..]);
    }

    // on an error `h` is released and nothing changed
    fn setBase(v: *Viewer, h: *OwnedSource, path: []const u8, series: usize) !void {
        errdefer OwnedSource.release(h);
        try v.showBase(h, h.src.volume, series);
        v.app.?.setCellTitle(0, path);
    }

    // `h` may be the base already (another series of its DICOM folder). Fails only before the app
    // shows `vol`; the caller then still holds `h`
    fn showBase(v: *Viewer, h: *OwnedSource, vol: niio.Volume, series: usize) !void {
        try v.app.?.setVolume(vol, h.owner());
        v.app.?.setSeries(h.src.dicom, @intCast(series)) catch std.debug.print(
            "note: out of memory for the DICOM series list\n",
            .{},
        );
    }

    fn openDropped(v: *Viewer, c: nva.DropChoice) void {
        const paths = v.dropped orelse return;
        defer v.gpa.free(paths);
        v.dropped = null;
        if (c == .cancel) return;
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(v.gpa);
        var it = std.mem.splitScalar(u8, paths, '\n');
        while (it.next()) |x| if (x.len > 0) list.append(v.gpa, x) catch {};
        (switch (c) {
            .image => v.openImages(list.items, 0),
            .grid => v.addCells(list.items),
            .overlay => v.addOverlays(list.items),
            .cancel => unreachable,
        }) catch |e| std.debug.print("drop: {s}\n", .{@errorName(e)});
    }

    fn openPath(v: *Viewer, overlay: bool) void {
        var arena: std.heap.ArenaAllocator = .init(v.gpa);
        defer arena.deinit();
        const text = v.app.?.path_text.slice();
        const files = glob(v.process.io, arena.allocator(), text, v.home) catch |e| return std.debug.print(
            "{s}: {s}\n",
            .{ text, @errorName(e) },
        );
        if (files.len == 0) return std.debug.print("{s}: no match\n", .{text});
        (if (overlay) v.addOverlays(files) else v.openImages(files, 0)) catch |e| std.debug.print(
            "{s}: {s}\n",
            .{ text, @errorName(e) },
        );
    }

    fn addCells(v: *Viewer, paths: []const []const u8) !void {
        const a = &v.app.?;
        const room = nva.max_cells - a.currentView().nCells();
        if (paths.len > room) std.debug.print(
            "{d} images left out (at most {d} in the grid)\n",
            .{ paths.len - room, nva.max_cells },
        );
        for (paths[0..@min(paths.len, room)]) |p| {
            const h = try v.openOwned(p, 0);
            errdefer OwnedSource.release(h);
            const k = try a.addCell(h.src.volume, h.owner());
            a.setCellTitle(k, p);
        }
    }

    fn openCellOverlay(v: *Viewer, slot: u8, k: u8, path: []const u8) !void {
        const h = try v.openOwned(path, 0);
        errdefer OwnedSource.release(h);
        const a = &v.app.?;
        try a.setCellOverlay(slot, k, h.src.volume, h.owner());
        a.setCellOverlayName(slot, k, path);
    }

    // one file goes over every image, n files pair with n images, one image with several files is
    // repeated once per file
    fn addOverlays(v: *Viewer, paths: []const []const u8) !void {
        if (paths.len == 0) return;
        const a = &v.app.?;
        const n_images = if (a.currentView().nCells() == 1) @min( // at most `max_cells` times
            paths.len,
            nva.max_cells,
        ) else a.currentView().nCells();
        if (paths.len != 1 and paths.len != n_images) {
            std.debug.print(
                "{d} overlay files for {d} images: give one, or one per image\n",
                .{ paths.len, n_images },
            );
            return error.OverlayCount;
        }
        while (a.currentView().nCells() < n_images) _ = try a.repeatBase();
        const h = try v.openOwned(paths[0], 0);
        errdefer OwnedSource.release(h);
        const slot = try a.addOverlay(h.src.volume, h.owner());
        a.setOverlayName(slot, paths[0]);
        if (paths.len > 1) for (1..a.currentView().nCells()) |k| {
            v.openCellOverlay(slot, @intCast(k), paths[k]) catch |e| std.debug.print(
                "{s}: {s}\n",
                .{ paths[k], @errorName(e) },
            );
        };
    }

    fn serveRequests(v: *Viewer, win: *platform.Window) void {
        while (v.app.?.takeRequest()) |r| switch (r) {
            .series => |i| if (OwnedSource.base(&v.app.?)) |h| if (h.src.dicom) |res| {
                if (i < res.series.len)
                    v.showBase(h, res.series[i].volume, i) catch |e| std.debug.print(
                        "series {d}: {s}\n",
                        .{ i, @errorName(e) },
                    );
            },
            .open_file => v.openPicked(),
            .add_overlay => {
                const p = v.pickOpen("Add overlay", false) orelse continue;
                defer v.gpa.free(p);
                v.addOverlays(&.{p}) catch |e| std.debug.print("{s}: {s}\n", .{ p, @errorName(e) });
            },
            .open_template => |i| if (i < v.templates.paths.len) {
                const p = v.templates.paths[i];
                if (!v.ensureLocal(p)) continue;
                v.openImages(&.{p}, 0) catch |e| std.debug.print(
                    "{s}: {s}\n",
                    .{ p, @errorName(e) },
                );
            },
            .add_atlas => |i| if (i < v.atlases.paths.len) {
                const p = v.atlases.paths[i];
                if (!v.ensureLocal(p)) continue;
                v.addOverlays(&.{p}) catch |e| {
                    std.debug.print("{s}: {s}\n", .{ p, @errorName(e) });
                    continue; // the other requests are still answered
                };
                if (v.app.?.currentView().active_overlay) |slot| v.app.?.overlayOp(slot, .atlas);
            },
            .save_picture => v.savePicture(),
            .fullscreen => |on| win.setFullscreen(on),
            .open_url => v.openUrl(nva.homepage),
            .drop => |c| v.openDropped(c),
            .open_path => |overlay| v.openPath(overlay),
            .tool => {}, // natively there are none
        };
    }

    fn handleEvent(v: *Viewer, ev: platform.Event) bool {
        const app = &v.app.?;
        switch (ev) {
            .close => return false,
            .expose => {},
            .drop => |d| {
                const paths = v.gpa.dupe(u8, d.paths) catch return true;
                if (v.dropped) |old| v.gpa.free(old);
                v.dropped = paths;
                app.drop(d.x, d.y);
            },
            .ui_scale => |n| app.event(.{ .ui_scale = n }),
            .resize => |s| app.event(.{ .resize = .{ .w = s.w, .h = s.h } }),
            .pointer_down => |p| app.event(
                .{ .pointer_down = .{ .x = p.x, .y = p.y, .right = p.right, .double = p.double } },
            ),
            .pointer_move => |p| app.event(.{ .pointer_move = .{ .x = p.x, .y = p.y } }),
            .pointer_up => app.event(.pointer_up),
            .wheel => |d| app.event(.{ .wheel = d }),
            .special => |s| return app.keyDown(
                specialKeyName(s.key),
                .{ .shift = s.shift, .ctrl = s.ctrl },
            ) != .quit,
            .char => |ch| return app.keyDown(&.{ch}, .{}) != .quit,
        }
        return true;
    }
};

// .dcm / .ima, or "DICM" after the 128-byte preamble
fn isDicomFile(io: Io, path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".dcm") or std.ascii.eqlIgnoreCase(ext, ".ima")) return true;
    var m = niio.Mapped.open(io, path) catch return false; // a folder (macOS) is no file
    defer m.close(io);
    return m.bytes.len >= 132 and std.mem.eql(u8, m.bytes[128..132], "DICM");
}

const ValueOption = enum { overlay, series, scale, config };

fn specialKeyName(k: platform.SpecialKey) []const u8 {
    return switch (k) {
        .enter => "Enter",
        .escape => "Escape",
        .backspace => "Backspace",
        .delete => "Delete",
        .home => "Home",
        .end => "End",
        .left => "ArrowLeft",
        .right => "ArrowRight",
        .up => "ArrowUp",
        .down => "ArrowDown",
        .b => "b",
        .s => "s",
        .l => "l",
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len > 0 and install.calledAsCli(argv[0])) return cli.main(init);

    var series: usize = 0;
    var scale: f32 = 0; // 0 = from the platform (Xft.dpi, backing scale, DPI)
    var config_path: ?[]const u8 = null; // replaces the preferences file, which is then not written
    var ov_paths: std.ArrayList([]const u8) = .empty;
    var paths: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            std.debug.print("{s}keys: {s}\n", .{ usage, nva.input.key_help });
            return;
        } else if (std.mem.eql(u8, a, "--install") or std.mem.eql(u8, a, "--uninstall")) {
            return install.run(init, std.mem.eql(u8, a, "--install"));
        } else if (std.mem.eql(u8, a, "--fetch-data")) {
            const dir = datadir.dir(arena, init.environ_map) orelse return fail(
                "no data directory: set NIFTIVIEW_DATA",
                .{},
            );
            datadir.fetchAll(init.io, arena, init.environ_map, dir) catch |e| return fail(
                "download to {s}: {s} (needs curl and a network)",
                .{ dir, @errorName(e) },
            );
            std.debug.print("templates and atlases are in {s}\n", .{dir});
            return;
        } else if (if (std.mem.startsWith(u8, a, "--")) std.meta.stringToEnum(ValueOption, a[2..]) else null) |opt| {
            i += 1;
            if (i >= argv.len) return fail("{s} needs a value", .{a});
            const value = argv[i];
            switch (opt) {
                .overlay => try ov_paths.append(arena, value),
                .config => config_path = value,
                .series => series = std.fmt.parseInt(u32, value, 10) catch return fail(
                    "{s}: not a number: {s}",
                    .{ a, value },
                ),
                .scale => {
                    scale = std.fmt.parseFloat(f32, value) catch return fail(
                        "{s}: not a number: {s}",
                        .{ a, value },
                    );
                    if (!(scale > 0 and scale <= 8)) return fail(
                        "{s}: must be in (0, 8]: {s}",
                        .{ a, value },
                    );
                },
            }
        } else if (a.len > 0 and a[0] == '-') {
            return fail("unknown option {s}\n{s}", .{ a, usage });
        } else {
            // a quoted glob is expanded here
            const files = glob(init.io, arena, a, null) catch &.{};
            if (files.len == 0) return fail("{s}: no such file", .{a});
            try paths.appendSlice(arena, files);
        }
    }

    const home: ?[]const u8 = if (builtin.os.tag == .windows) null else init.environ_map.get("HOME");
    var v: Viewer = .{ .process = init, .gpa = gpa, .home = home };
    defer {
        if (v.dropped) |d| gpa.free(d);
        if (v.app) |*a| a.deinit(); // releases the files it holds
        for ([_]Library{ v.templates, v.atlases }) |l| {
            v.freeAll(l.paths);
            gpa.free(l.names);
        }
    }
    const data_dir = datadir.dir(arena, init.environ_map);
    var title_buf: [256]u8 = undefined;
    var title_shown: [256]u8 = undefined; // the window's title, to set it only when it changes
    var title_len: usize = 0;
    const start_path = if (paths.items.len > 0) paths.items[0] else "";

    var win = platform.Window.open(
        gpa,
        start_width,
        start_height,
        windowTitle(&title_buf, start_path, null),
    ) catch |e| return fail(
        "cannot open a window: {s} (is DISPLAY set?)",
        .{@errorName(e)},
    );
    defer win.close();

    v.app = App.initEmpty(gpa, start_width, start_height) catch |e| return fail("{s}", .{@errorName(e)});
    const app = &v.app.?;
    app.scratch.rs.io = init.io; // the panel resize runs in bands on the worker threads
    app.path_open = true; // Cmd/Ctrl+L: the "Go to path" popup
    // no path: the start screen
    if (paths.items.len > 0) v.openImages(paths.items, series) catch |e| return fail(
        "{s}: {s}",
        .{ paths.items[0], @errorName(e) },
    );
    const prefs = config_path orelse if (datadir.userDir(
        arena,
        init.environ_map,
        .config,
    )) |d| std.fs.path.join(
        arena,
        &.{ d, "config.json" },
    ) catch null else null;
    if (prefs) |p| v.loadPrefs(p);
    defer if (config_path == null) if (prefs) |p| v.savePrefs(p);
    if (data_dir) |d| {
        v.data_dir = d;
        v.templates = v.scanLibrary(d, "templates");
        v.atlases = v.scanLibrary(d, "atlases");
    }
    app.setLibrary(v.templates.names, v.atlases.names);
    for (ov_paths.items) |p| { // a quoted glob: one file per image (see `addOverlays`)
        const files = glob(init.io, arena, p, null) catch &.{};
        if (files.len == 0) return fail("overlay {s}: no such file", .{p});
        v.addOverlays(files) catch |e| return fail("overlay {s}: {s}", .{ p, @errorName(e) });
    }
    app.event(.{ .ui_scale = if (scale == 0) win.uiScale() else scale });
    const menu_dump = init.environ_map.get("NV_MENU_DUMP");

    var repeat_from: Io.Timestamp = .now(init.io, .awake);
    while (true) {
        var repaint_all = false; // the server lost the window contents
        while (true) { // wait for an event, then take every pending one before drawing
            if (app.repeatDelay()) |d| { // a -/+ button held: wake up for its next step
                const since = repeat_from.untilNow(init.io, .awake).toMilliseconds();
                if (since >= d) {
                    app.event(.repeat);
                    repeat_from = .now(init.io, .awake);
                    break;
                }
                if (!win.wait(@intCast(@as(i64, d) - since))) continue;
            }
            const ev = win.next();
            repaint_all = repaint_all or ev == .expose;
            if (ev == .pointer_down) repeat_from = .now(init.io, .awake);
            if (!v.handleEvent(ev)) return;
            if (!win.pending()) break;
        }
        v.serveRequests(&win);
        { // the base image of the view shown (another file, another view)
            const t = windowTitle(
                &title_buf,
                if (app.isEmpty()) "" else app.currentView().cells.items[0].title.slice(),
                if (app.viewsUsed()) app.view_index else null,
            );
            if (!std.mem.eql(u8, t, title_shown[0..title_len])) {
                win.setTitle(t);
                @memcpy(title_shown[0..t.len], t);
                title_len = t.len;
            }
        }
        const t0: Io.Timestamp = .now(init.io, .awake);
        const fb = app.draw() catch |e| {
            std.debug.print("draw: {s}\n", .{@errorName(e)});
            continue;
        };
        app.frameTook(@floatFromInt(t0.untilNow(init.io, .awake).toMilliseconds()));
        if (menu_dump) |p| dumpMenu(init.io, gpa, app, p);
        var rects: [app.cache.dirty.len]platform.Rect = undefined;
        const dirty = app.dirtyRects();
        for (dirty, rects[0..dirty.len]) |r, *o| o.* = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
        win.present(fb, if (repaint_all) null else rects[0..dirty.len]) catch |e| std.debug.print(
            "present: {s}\n",
            .{@errorName(e)},
        );
    }
}

// through a temporary file renamed over `path`: a reader never sees half of it
fn dumpMenu(io: Io, gpa: std.mem.Allocator, app: *const App, path: []const u8) void {
    var w: Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    app.dumpMenu(&w.writer) catch return;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrint(&b, "{s}.tmp", .{path}) catch return;
    const cwd = Io.Dir.cwd();
    cwd.writeFile(io, .{ .sub_path = tmp, .data = w.written() }) catch |e| return std.debug.print(
        "{s}: {s}\n",
        .{ tmp, @errorName(e) },
    );
    cwd.rename(tmp, cwd, path, io) catch |e| std.debug.print(
        "{s}: {s}\n",
        .{ path, @errorName(e) },
    );
}

// "niftiview" when the name does not fit or there is none (the start screen)
fn windowTitle(buf: []u8, path: []const u8, view: ?u8) [:0]const u8 {
    const name = std.fs.path.basename(path);
    if (name.len == 0) return if (view) |k| std.fmt.bufPrintSentinel(
        buf,
        "niftiview - View {d}",
        .{k + 1},
        0,
    ) catch "niftiview" else "niftiview";
    return (if (view) |k| std.fmt.bufPrintSentinel(
        buf,
        "niftiview - View {d}: {s}",
        .{ k + 1, name },
        0,
    ) else std.fmt.bufPrintSentinel(
        buf,
        "niftiview - {s}",
        .{name},
        0,
    )) catch "niftiview";
}
