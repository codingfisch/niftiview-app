// `--install` / `--uninstall` puts the binary into the desktop's menu, per user. The viewer links
// in src/cli.zig and runs it when called as `niftiview` (`calledAsCli`); `--install` puts that name
// next to the viewer
const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");
const icon = @import("platform.zig").icon;
const datadir = @import("datadir.zig");

pub fn run(init: std.process.Init, add: bool) !void { // `add` false: uninstall
    const arena = init.arena.allocator();
    if (builtin.os.tag == .windows) {
        if (!add) {
            windows.uninstall(init.io, arena, init.environ_map) catch |e| return fail(
                "uninstall: {s}",
                .{@errorName(e)},
            );
            return std.debug.print(
                "NiftiView removed from the Start menu and Settings > Apps\n",
                .{},
            );
        }
        const self_exe = std.process.executablePathAlloc(init.io, arena) catch |e| return fail(
            "cannot find this executable: {s}",
            .{@errorName(e)},
        );
        const exe = windows.install(
            init.io,
            arena,
            self_exe,
            init.environ_map,
        ) catch |e| return fail(
            "install: {s}",
            .{@errorName(e)},
        );
        return std.debug.print(
            "NiftiView is in the Start menu ({s}); the command line tool niftiview works in new " ++
                "terminals; uninstall it in Settings > Apps\n",
            .{exe},
        );
    }
    if (builtin.os.tag != .linux) return fail(
        "--install and --uninstall are Linux and Windows only for now",
        .{},
    );
    const p = linux.Paths.fromEnv(arena, init.environ_map) catch return fail(
        "$HOME is not set",
        .{},
    );
    if (!add) {
        linux.uninstall(init.io, arena, p) catch |e| return fail(
            "uninstall: {s}",
            .{@errorName(e)},
        );
        return std.debug.print(
            "NiftiView removed from the application menu and {s}\n",
            .{p.bin_dir},
        );
    }
    const self_exe = std.process.executablePathAlloc(init.io, arena) catch |e| return fail(
        "cannot find this executable: {s}",
        .{@errorName(e)},
    );
    linux.install(init.io, arena, self_exe, p) catch |e| return fail(
        "install: {s}",
        .{@errorName(e)},
    );
    std.debug.print(
        "NiftiView is in the application menu; {s}/{s} and {s} (the command line tool) installed\n",
        .{ p.bin_dir, linux.exe_name, cli_name },
    );
    if (!linux.onPath(init.environ_map, p.bin_dir)) std.debug.print(
        "note: {s} is not on your PATH, so a terminal does not find {s} and {s} by name\n",
        .{ p.bin_dir, linux.exe_name, cli_name },
    );
}

pub const cli_name = "niftiview"; // without ".exe"

// `niftiview`, `/x/niftiview`, `C:\x\NIFTIVIEW.EXE`
pub fn calledAsCli(arg0: []const u8) bool {
    var name = arg0[if (std.mem.lastIndexOfAny(u8, arg0, "/\\")) |i| i + 1 else 0..];
    if (std.ascii.endsWithIgnoreCase(name, ".exe")) name = name[0 .. name.len - 4];
    return std.ascii.eqlIgnoreCase(name, cli_name);
}

test calledAsCli {
    const names = [_][]const u8{
        "niftiview", "/home/u/.local/bin/niftiview", "C:\\P\\NiftiView\\niftiview.exe", "NIFTIVIEW.EXE",
    };
    for (names) |a|
        try std.testing.expect(calledAsCli(a));
    for ([_][]const u8{ "niftiview-gui", "/x/niftiview-gui", "niftiview-gui.exe", "", "/niftiview/x" }) |a|
        try std.testing.expect(!calledAsCli(a));
}

// gui.zig's command line uses it too
pub fn fail(comptime fmt: []const u8, args: anytype) error{Failed} {
    std.debug.print("error: " ++ fmt ++ "\n", args);
    return error.Failed;
}

// Linux, per user, following the freedesktop specs ($XDG_DATA_HOME defaults to ~/.local/share),
// then update-mime-database / update-desktop-database if installed. Plain std, so tested on any
// host:
//   ~/.local/bin/niftiview-gui, and niftiview as a symlink to it (`calledAsCli`)
//   $XDG_DATA_HOME/applications/niftiview.desktop: the menu entry (app id "niftiview")
//   $XDG_DATA_HOME/icons/hicolor/256x256/apps/niftiview.png
//   $XDG_DATA_HOME/mime/packages/niftiview.xml: application/x-nifti (*.nii, *.nii.gz, *.nii.zst,
//     *.hdr; not *.img, the disk image extension)
pub const linux = struct {
    pub const exe_name = "niftiview-gui";
    const app_id = "niftiview";

    pub const Paths = struct {
        bin_dir: []const u8,
        data_dir: []const u8, // $XDG_DATA_HOME or ~/.local/share

        pub fn fromEnv(arena: std.mem.Allocator, env: *const std.process.Environ.Map) !Paths {
            const home = env.get("HOME") orelse return error.NoHome;
            if (home.len == 0 or home[0] != '/') return error.NoHome;
            // $HOME is set: only the join can fail
            const data_dir = datadir.userBase(arena, env, .data, .linux) orelse return error.OutOfMemory;
            return .{
                .bin_dir = try std.fs.path.join(arena, &.{ home, ".local", "bin" }),
                .data_dir = data_dir,
            };
        }

        fn exe(p: Paths, arena: std.mem.Allocator) ![]u8 {
            return std.fs.path.join(arena, &.{ p.bin_dir, exe_name });
        }
        fn cli(p: Paths, arena: std.mem.Allocator) ![]u8 {
            return std.fs.path.join(arena, &.{ p.bin_dir, cli_name });
        }
        fn desktop(p: Paths, arena: std.mem.Allocator) ![]u8 {
            return std.fs.path.join(arena, &.{ p.data_dir, "applications", app_id ++ ".desktop" });
        }
        fn iconFile(p: Paths, arena: std.mem.Allocator) ![]u8 {
            return std.fs.path.join(
                arena,
                &.{ p.data_dir, "icons", "hicolor", "256x256", "apps", app_id ++ ".png" },
            );
        }
        fn mime(p: Paths, arena: std.mem.Allocator) ![]u8 {
            return std.fs.path.join(arena, &.{ p.data_dir, "mime", "packages", app_id ++ ".xml" });
        }
    };

    const mime_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">
        \\  <mime-type type="application/x-nifti">
        \\    <comment>NIfTI neuroimage</comment>
        \\    <icon name="niftiview"/>
        \\    <glob pattern="*.nii"/>
        \\    <glob pattern="*.nii.gz"/>
        \\    <glob pattern="*.nii.zst"/>
        \\    <glob pattern="*.hdr"/>
        \\  </mime-type>
        \\</mime-info>
        \\
    ;

    // `exe` is absolute: ~/.local/bin is often not on the PATH of the desktop session
    fn desktopEntry(arena: std.mem.Allocator, exe: []const u8) ![]u8 {
        return std.fmt.allocPrint(arena,
            \\[Desktop Entry]
            \\Type=Application
            \\Name=NiftiView
            \\GenericName=Neuroimage Viewer
            \\Comment=View NIfTI and DICOM images
            \\Exec={s} %F
            \\Icon={s}
            \\Terminal=false
            \\Categories=Graphics;Viewer;Science;MedicalSoftware;
            \\MimeType=application/x-nifti;
            \\StartupWMClass={s}
            \\
        , .{ try execQuote(arena, exe), app_id, app_id });
    }

    // quoted as the Desktop Entry spec wants: double quotes, " ` $ \ escaped by a backslash, %
    // doubled (a field code otherwise). The .desktop format then escapes every backslash once more
    fn execQuote(arena: std.mem.Allocator, s: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.append(arena, '"');
        for (s) |ch| switch (ch) {
            '"', '`', '$' => try out.appendSlice(arena, &.{ '\\', '\\', ch }),
            '\\' => try out.appendSlice(arena, "\\\\\\\\"),
            '%' => try out.appendSlice(arena, "%%"),
            else => try out.append(arena, ch),
        };
        try out.append(arena, '"');
        return out.items;
    }

    pub fn install(io: Io, arena: std.mem.Allocator, self_exe: []const u8, p: Paths) !void {
        const cwd = Io.Dir.cwd();
        const exe = try p.exe(arena);
        // the installed copy itself (`~/.local/bin/niftiview-gui --install`) only refreshes the
        // other files
        if (!std.mem.eql(u8, self_exe, exe)) {
            // atomic (temporary file + rename): replacing a running older version is fine
            try cwd.copyFile(
                self_exe,
                cwd,
                exe,
                io,
                .{ .make_path = true, .permissions = .executable_file },
            );
        }
        // relative, so the link survives moving the directory; replaces the static CLI binary of
        // older install.sh versions
        try cwd.symLinkAtomic(io, exe_name, try p.cli(arena), .{});
        try writeCreatingDirs(io, try p.iconFile(arena), icon.png);
        try writeCreatingDirs(io, try p.mime(arena), mime_xml);
        try writeCreatingDirs(io, try p.desktop(arena), try desktopEntry(arena, exe));
        refreshCaches(io, arena, p);
    }

    pub fn uninstall(io: Io, arena: std.mem.Allocator, p: Paths) !void {
        // `niftiview` only if it is our link: a CLI the user put there by hand stays
        var buf: [64]u8 = undefined;
        const cli = try p.cli(arena);
        if (Io.Dir.cwd().readLink(io, cli, &buf)) |n| {
            if (std.mem.eql(u8, buf[0..n], exe_name)) try Io.Dir.cwd().deleteFile(io, cli);
        } else |_| {}
        for ([_][]const u8{ try p.desktop(arena), try p.iconFile(arena), try p.mime(arena), try p.exe(arena) }) |f| {
            Io.Dir.cwd().deleteFile(io, f) catch |e| switch (e) {
                error.FileNotFound => {},
                else => return e,
            };
        }
        refreshCaches(io, arena, p);
    }

    fn writeCreatingDirs(io: Io, path: []const u8, data: []const u8) !void {
        const cwd = Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |d| try cwd.createDirPath(io, d);
        try cwd.writeFile(io, .{ .sub_path = path, .data = data });
    }

    // best effort: desktops without these tools rescan the directories themselves
    fn refreshCaches(io: Io, arena: std.mem.Allocator, p: Paths) void {
        const mime_dir = std.fs.path.join(arena, &.{ p.data_dir, "mime" }) catch return;
        const apps_dir = std.fs.path.join(arena, &.{ p.data_dir, "applications" }) catch return;
        const cmds = [_][]const []const u8{
            &.{ "update-mime-database", mime_dir },
            &.{ "update-desktop-database", apps_dir },
        };
        for (cmds) |argv| {
            // not installed
            const res = std.process.run(arena, io, .{ .argv = argv }) catch continue;
            _ = res;
        }
    }

    pub fn onPath(env: *const std.process.Environ.Map, dir: []const u8) bool {
        var it = std.mem.tokenizeScalar(u8, env.get("PATH") orelse return false, ':');
        while (it.next()) |e| if (std.mem.eql(u8, std.mem.trimEnd(u8, e, "/"), dir)) return true;
        return false;
    }

    test "install and uninstall into a temporary home" {
        const io = std.testing.io;
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
        try tmp.dir.writeFile(io, .{ .sub_path = "fake-exe", .data = "binary" });
        const self_exe = try std.fs.path.join(arena, &.{ root, "fake-exe" });

        var env: std.process.Environ.Map = .init(arena);
        // a space: the Exec line must quote it
        try env.put("HOME", try std.fs.path.join(arena, &.{ root, "home dir" }));
        const p = try Paths.fromEnv(arena, &env);
        try tmp.dir.createDirPath(io, "home dir/.local/bin");
        try tmp.dir.writeFile( // what older install.sh left
            io,
            .{ .sub_path = "home dir/.local/bin/niftiview", .data = "old static cli" },
        );
        try install(io, arena, self_exe, p);
        try install(io, arena, self_exe, p); // again: overwrites

        const exe = try p.exe(arena);
        try std.testing.expectEqualStrings(
            "binary",
            try Io.Dir.cwd().readFileAlloc(io, exe, arena, .limited(64)),
        );
        const cli = try p.cli(arena);
        var link: [64]u8 = undefined;
        try std.testing.expectEqualStrings(
            exe_name,
            link[0..try Io.Dir.cwd().readLink(io, cli, &link)],
        );
        try std.testing.expectEqualStrings(
            "binary",
            try Io.Dir.cwd().readFileAlloc(io, cli, arena, .limited(64)),
        );
        const st = try Io.Dir.cwd().statFile(io, exe, .{});
        if (Io.File.Permissions.has_executable_bit) try std.testing.expect(
            st.permissions.toMode() & 0o111 != 0,
        );
        const entry = try Io.Dir.cwd().readFileAlloc(
            io,
            try p.desktop(arena),
            arena,
            .limited(4096),
        );
        const exec_line = try std.fmt.allocPrint(arena, "Exec=\"{s}\" %F\n", .{exe});
        try std.testing.expect(std.mem.indexOf(u8, entry, exec_line) != null);
        try std.testing.expectEqual(
            icon.png.len,
            (try Io.Dir.cwd().statFile(io, try p.iconFile(arena), .{})).size,
        );
        _ = try Io.Dir.cwd().statFile(io, try p.mime(arena), .{});

        try uninstall(io, arena, p);
        try uninstall(io, arena, p); // nothing left: no error
        for ([_][]const u8{ exe, cli, try p.desktop(arena), try p.iconFile(arena), try p.mime(arena) }) |f|
            try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, f, .{}));
    }

    test "XDG_DATA_HOME, Exec quoting, PATH" {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var env: std.process.Environ.Map = .init(arena);
        try std.testing.expectError(error.NoHome, Paths.fromEnv(arena, &env));
        try env.put("HOME", "/home/u");
        try env.put("XDG_DATA_HOME", "relative/ignored");
        try std.testing.expectEqualStrings(
            "/home/u/.local/share",
            (try Paths.fromEnv(arena, &env)).data_dir,
        );
        try env.put("XDG_DATA_HOME", "/data");
        const p = try Paths.fromEnv(arena, &env);
        try std.testing.expectEqualStrings("/data", p.data_dir);
        try std.testing.expectEqualStrings("/home/u/.local/bin", p.bin_dir);

        try std.testing.expectEqualStrings(
            "\"/a b/100%%/\\\\$x\\\\\\\\y\"",
            try execQuote(arena, "/a b/100%/$x\\y"),
        );

        try env.put("PATH", "/usr/bin:/home/u/.local/bin/");
        try std.testing.expect(onPath(&env, "/home/u/.local/bin"));
        try std.testing.expect(!onPath(&env, "/home/u/bin"));
    }
};

// Windows, per user and without admin rights, what an installer would do (untested on real
// Windows):
//   %LOCALAPPDATA%\Programs\NiftiView\niftiview-gui.exe, and niftiview.exe as a copy
//     (`calledAsCli`)
//   HKCU\Environment\Path: + that folder, so terminals find both
//   %APPDATA%\Microsoft\Windows\Start Menu\Programs\NiftiView.lnk (COM IShellLink)
//   HKCU\Software\Classes\NiftiView.nifti, .nii: a double click opens .nii, with its icon
//   HKCU\Software\Classes\.gz|.zst|.hdr|.img\OpenWithProgids: "Open with" (Windows only knows the
//     last extension, so .gz stays with its owner)
//   HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\NiftiView: Settings > Apps runs
//     `--uninstall`
pub const windows = struct {
    pub const exe_name = "niftiview-gui.exe";
    const progid = "NiftiView.nifti";
    const classes = "Software\\Classes\\";
    const uninstall_key = "Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\NiftiView";

    const HKEY = *opaque {};
    // HKEY_CURRENT_USER: (HKEY)(LONG)0x80000001, sign-extended on 64-bit
    const HKCU: HKEY = @ptrFromInt(
        @as(usize, @bitCast(@as(isize, @as(i32, @bitCast(@as(u32, 0x80000001)))))),
    );
    const REG_NONE = 0;
    const REG_SZ = 1;
    const REG_DWORD = 4;
    const REG_EXPAND_SZ = 2;
    const RRF_RT_REG_SZ = 0x2;
    const RRF_RT_REG_EXPAND_SZ = 0x4;
    const RRF_NOEXPAND = 0x10000000;

    extern "advapi32" fn RegSetKeyValueW(
        HKEY,
        [*:0]const u16,
        ?[*:0]const u16,
        u32,
        ?*const anyopaque,
        u32,
    ) callconv(.winapi) i32;
    extern "advapi32" fn RegGetValueW(
        HKEY,
        [*:0]const u16,
        ?[*:0]const u16,
        u32,
        ?*u32,
        ?*anyopaque,
        ?*u32,
    ) callconv(.winapi) i32;
    extern "advapi32" fn RegDeleteTreeW(HKEY, [*:0]const u16) callconv(.winapi) i32;
    extern "advapi32" fn RegDeleteKeyValueW(
        HKEY,
        [*:0]const u16,
        [*:0]const u16,
    ) callconv(.winapi) i32;
    extern "user32" fn SendMessageTimeoutW(
        ?*anyopaque,
        u32,
        usize,
        isize,
        u32,
        u32,
        ?*usize,
    ) callconv(.winapi) isize;
    extern "shell32" fn SHChangeNotify(
        i32,
        u32,
        ?*const anyopaque,
        ?*const anyopaque,
    ) callconv(.winapi) void;
    extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
    extern "ole32" fn CoCreateInstance(
        *const GUID,
        ?*anyopaque,
        u32,
        *const GUID,
        *?*anyopaque,
    ) callconv(.winapi) i32;

    const GUID = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
    const CLSID_ShellLink: GUID = .{
        .a = 0x00021401,
        .b = 0,
        .c = 0,
        .d = .{ 0xC0, 0, 0, 0, 0, 0, 0, 0x46 },
    };
    const IID_IShellLinkW: GUID = .{
        .a = 0x000214F9,
        .b = 0,
        .c = 0,
        .d = .{ 0xC0, 0, 0, 0, 0, 0, 0, 0x46 },
    };
    const IID_IPersistFile: GUID = .{
        .a = 0x0000010B,
        .b = 0,
        .c = 0,
        .d = .{ 0xC0, 0, 0, 0, 0, 0, 0, 0x46 },
    };

    const Unused = *const anyopaque;
    // IShellLinkW: IUnknown, then the methods in the order of ShObjIdl_core.h
    const ShellLink = extern struct {
        vtbl: *const extern struct {
            QueryInterface: *const fn (*ShellLink, *const GUID, *?*anyopaque) callconv(.winapi) i32,
            AddRef: Unused,
            Release: *const fn (*ShellLink) callconv(.winapi) u32,
            GetPath: Unused,
            GetIDList: Unused,
            SetIDList: Unused,
            GetDescription: Unused,
            SetDescription: *const fn (*ShellLink, [*:0]const u16) callconv(.winapi) i32,
            GetWorkingDirectory: Unused,
            SetWorkingDirectory: *const fn (*ShellLink, [*:0]const u16) callconv(.winapi) i32,
            GetArguments: Unused,
            SetArguments: Unused,
            GetHotkey: Unused,
            SetHotkey: Unused,
            GetShowCmd: Unused,
            SetShowCmd: Unused,
            GetIconLocation: Unused,
            SetIconLocation: *const fn (*ShellLink, [*:0]const u16, i32) callconv(.winapi) i32,
            SetRelativePath: Unused,
            Resolve: Unused,
            SetPath: *const fn (*ShellLink, [*:0]const u16) callconv(.winapi) i32,
        },
    };
    // IPersistFile: IUnknown, IPersist (GetClassID), then IsDirty, Load, Save, ...
    const PersistFile = extern struct {
        vtbl: *const extern struct {
            QueryInterface: Unused,
            AddRef: Unused,
            Release: *const fn (*PersistFile) callconv(.winapi) u32,
            GetClassID: Unused,
            IsDirty: Unused,
            Load: Unused,
            Save: *const fn (*PersistFile, ?[*:0]const u16, i32) callconv(.winapi) i32,
        },
    };

    const Paths = struct {
        dir: []const u8,
        exe: []const u8,
        cli: []const u8,
        lnk: []const u8,
        // where a running `exe` / `cli` is moved to be out of the way (Windows cannot delete or
        // overwrite a running .exe, but can rename it)
        old: []const u8,
        old_cli: []const u8,

        fn fromEnv(arena: std.mem.Allocator, env: *const std.process.Environ.Map) !Paths {
            const local = env.get("LOCALAPPDATA") orelse return error.NoAppData;
            const roaming = env.get("APPDATA") orelse return error.NoAppData;
            const temp = env.get("TEMP") orelse local;
            const dir = try std.fs.path.join(arena, &.{ local, "Programs", "NiftiView" });
            return .{
                .dir = dir,
                .exe = try std.fs.path.join(arena, &.{ dir, exe_name }),
                .cli = try std.fs.path.join(arena, &.{ dir, cli_name ++ ".exe" }),
                .lnk = try std.fs.path.join(
                    arena,
                    &.{
                        roaming,
                        "Microsoft",
                        "Windows",
                        "Start Menu",
                        "Programs",
                        "NiftiView.lnk",
                    },
                ),
                .old = try std.fs.path.join(arena, &.{ temp, "niftiview-gui-old.exe" }),
                .old_cli = try std.fs.path.join(arena, &.{ temp, "niftiview-old.exe" }),
            };
        }
    };

    fn utf16z(arena: std.mem.Allocator, s: []const u8) ![:0]u16 {
        return std.unicode.wtf8ToWtf16LeAllocZ(arena, s);
    }

    fn setString(
        arena: std.mem.Allocator,
        key: []const u8,
        name: ?[]const u8,
        value: []const u8,
    ) !void {
        const v = try utf16z(arena, value);
        const rc = RegSetKeyValueW(
            HKCU,
            try utf16z(arena, key),
            if (name) |n| try utf16z(arena, n) else null,
            REG_SZ,
            v.ptr,
            @intCast((v.len + 1) * 2),
        );
        if (rc != 0) return error.Registry;
    }

    fn setDword(arena: std.mem.Allocator, key: []const u8, name: []const u8, value: u32) !void {
        if (RegSetKeyValueW(HKCU, try utf16z(arena, key), try utf16z(arena, name), REG_DWORD, &value, 4) != 0)
            return error.Registry;
    }

    // then it can be replaced or deleted even while it runs
    fn moveAside(io: Io, path: []const u8, old: []const u8) void {
        const cwd = Io.Dir.cwd();
        cwd.deleteFile(io, old) catch {};
        cwd.rename(path, cwd, old, io) catch {};
    }

    // null when the user has none; unexpanded (%USERPROFILE% stays)
    const UserPath = struct { value: []const u8, kind: u32 };
    fn userPath(arena: std.mem.Allocator) !?UserPath {
        const key = std.unicode.utf8ToUtf16LeStringLiteral("Environment");
        const name = std.unicode.utf8ToUtf16LeStringLiteral("Path");
        const flags = RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ | RRF_NOEXPAND;
        var kind: u32 = 0;
        var len: u32 = 0;
        if (RegGetValueW(HKCU, key, name, flags, &kind, null, &len) != 0) return null;
        const buf = try arena.alloc(u16, len / 2 + 1);
        len = @intCast(buf.len * 2);
        if (RegGetValueW(HKCU, key, name, flags, &kind, buf.ptr, &len) != 0) return null;
        return .{
            .value = try std.unicode.wtf16LeToWtf8Alloc(arena, buf[0..len / 2 -| 1]),
            .kind = kind,
        };
    }

    // when that changes it, and tells running programs (Explorer: new terminals)
    fn editUserPath(arena: std.mem.Allocator, dir: []const u8, add: bool) !void {
        const old = try userPath(arena);
        const value: UserPath = old orelse .{ .value = "", .kind = REG_EXPAND_SZ };
        const new = (if (add) try path_list.added(
            arena,
            value.value,
            dir,
        ) else try path_list.removed(
            arena,
            value.value,
            dir,
        )) orelse return;
        const v = try utf16z(arena, new);
        const rc = RegSetKeyValueW(
            HKCU,
            std.unicode.utf8ToUtf16LeStringLiteral("Environment"),
            std.unicode.utf8ToUtf16LeStringLiteral("Path"),
            value.kind,
            v.ptr,
            @intCast((v.len + 1) * 2),
        );
        if (rc != 0) return error.Registry;
        // WM_SETTINGCHANGE "Environment" to HWND_BROADCAST, SMTO_ABORTIFHUNG: a hung window does
        // not block the install
        const env_name = std.unicode.utf8ToUtf16LeStringLiteral("Environment");
        _ = SendMessageTimeoutW(
            @ptrFromInt(0xffff),
            0x001A,
            0,
            @intCast(@intFromPtr(env_name)),
            0x2,
            1000,
            null,
        );
    }

    pub fn install(
        io: Io,
        arena: std.mem.Allocator,
        self_exe: []const u8,
        env: *const std.process.Environ.Map,
    ) ![]const u8 {
        const p = try Paths.fromEnv(arena, env);
        const cwd = Io.Dir.cwd();
        if (!std.ascii.eqlIgnoreCase(self_exe, p.exe)) {
            moveAside(io, p.exe, p.old); // an older NiftiView may be running from there
            try cwd.copyFile(self_exe, cwd, p.exe, io, .{ .make_path = true });
        }
        // a copy, not a link: symlinks need developer mode or admin rights, and hard links break
        // when the exe is moved aside
        moveAside(io, p.cli, p.old_cli);
        try cwd.copyFile(p.exe, cwd, p.cli, io, .{});
        try editUserPath(arena, p.dir, true);
        try shortcut(arena, p);

        const open_cmd = try std.fmt.allocPrint(arena, "\"{s}\" \"%1\"", .{p.exe});
        try setString(arena, classes ++ progid, null, "NIfTI neuroimage");
        try setString(
            arena,
            classes ++ progid ++ "\\DefaultIcon",
            null,
            try std.fmt.allocPrint(arena, "\"{s}\",0", .{p.exe}),
        );
        try setString(arena, classes ++ progid ++ "\\shell\\open\\command", null, open_cmd);
        try setString(arena, classes ++ ".nii", null, progid);
        for ([_][]const u8{ ".nii", ".gz", ".zst", ".hdr", ".img" }) |ext| {
            const key = try std.mem.concat(arena, u8, &.{ classes, ext, "\\OpenWithProgids" });
            if (RegSetKeyValueW(HKCU, try utf16z(arena, key), try utf16z(arena, progid), REG_NONE, null, 0) != 0)
                return error.Registry;
        }

        try setString(arena, uninstall_key, "DisplayName", "NiftiView");
        try setString(arena, uninstall_key, "DisplayIcon", p.exe);
        try setString(arena, uninstall_key, "InstallLocation", p.dir);
        try setString(
            arena,
            uninstall_key,
            "UninstallString",
            try std.fmt.allocPrint(arena, "\"{s}\" --uninstall", .{p.exe}),
        );
        try setDword(arena, uninstall_key, "NoModify", 1);
        try setDword(arena, uninstall_key, "NoRepair", 1);

        // SHCNE_ASSOCCHANGED: Explorer picks up the new icon and "Open with" entries
        SHChangeNotify(0x08000000, 0, null, null);
        return p.exe;
    }

    // its icon is the exe's
    fn shortcut(arena: std.mem.Allocator, p: Paths) !void {
        // COINIT_APARTMENTTHREADED; S_FALSE (already initialized) is fine
        _ = CoInitializeEx(null, 0x2);
        var obj: ?*anyopaque = null;
        // CLSCTX_INPROC_SERVER
        if (CoCreateInstance(&CLSID_ShellLink, null, 0x1, &IID_IShellLinkW, &obj) < 0) return error.Shortcut;
        const link: *ShellLink = @ptrCast(@alignCast(obj.?));
        defer _ = link.vtbl.Release(link);
        const exe = try utf16z(arena, p.exe);
        if (link.vtbl.SetPath(link, exe) < 0) return error.Shortcut;
        _ = link.vtbl.SetWorkingDirectory(link, try utf16z(arena, p.dir));
        _ = link.vtbl.SetIconLocation(link, exe, 0);
        _ = link.vtbl.SetDescription(link, try utf16z(arena, "View NIfTI and DICOM images"));
        var pf_obj: ?*anyopaque = null;
        if (link.vtbl.QueryInterface(link, &IID_IPersistFile, &pf_obj) < 0) return error.Shortcut;
        const pf: *PersistFile = @ptrCast(@alignCast(pf_obj.?));
        defer _ = pf.vtbl.Release(pf);
        if (pf.vtbl.Save(pf, try utf16z(arena, p.lnk), 1) < 0) return error.Shortcut;
    }

    pub fn uninstall(io: Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map) !void {
        const p = try Paths.fromEnv(arena, env);
        const cwd = Io.Dir.cwd();
        // .nii is ours only if it still points at our ProgID (the user may have given it to another
        // program since)
        var buf: [64]u16 = undefined;
        var len: u32 = @sizeOf(@TypeOf(buf));
        if (RegGetValueW(HKCU, try utf16z(arena, classes ++ ".nii"), null, RRF_RT_REG_SZ, null, &buf, &len) == 0 and
            std.mem.eql(u16, buf[0..len / 2 -| 1], std.unicode.utf8ToUtf16LeStringLiteral(progid)))
        {
            _ = RegDeleteKeyValueW(
                HKCU,
                try utf16z(arena, classes ++ ".nii"),
                std.unicode.utf8ToUtf16LeStringLiteral(""),
            );
        }
        for ([_][]const u8{ ".nii", ".gz", ".zst", ".hdr", ".img" }) |ext| {
            const key = try std.mem.concat(arena, u8, &.{ classes, ext, "\\OpenWithProgids" });
            _ = RegDeleteKeyValueW(
                HKCU,
                try utf16z(arena, key),
                std.unicode.utf8ToUtf16LeStringLiteral(progid),
            );
        }
        _ = RegDeleteTreeW(HKCU, std.unicode.utf8ToUtf16LeStringLiteral(classes ++ progid));
        _ = RegDeleteTreeW(HKCU, std.unicode.utf8ToUtf16LeStringLiteral(uninstall_key));
        SHChangeNotify(0x08000000, 0, null, null);
        try editUserPath(arena, p.dir, false);

        cwd.deleteFile(io, p.lnk) catch |e| switch (e) {
            error.FileNotFound => {},
            else => return e,
        };
        // Settings > Apps runs the installed exe itself: a running exe cannot be deleted, so it is
        // moved to %TEMP% (cleaned by Windows' storage cleanup)
        cwd.deleteFile(io, p.exe) catch moveAside(io, p.exe, p.old);
        cwd.deleteFile(io, p.cli) catch moveAside(io, p.cli, p.old_cli);
        cwd.deleteDir(io, p.dir) catch {};
    }
};

// entries separated by ';', compared as Windows does (case-insensitive, a trailing '\' ignored);
// null when nothing changes. Plain strings, so tested on every host
const path_list = struct {
    fn same(a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, a, "\\"), std.mem.trimEnd(u8, b, "\\"));
    }

    fn added(arena: std.mem.Allocator, list: []const u8, dir: []const u8) !?[]const u8 {
        var it = std.mem.tokenizeScalar(u8, list, ';');
        while (it.next()) |e| if (same(e, dir)) return null;
        const head = std.mem.trimEnd(u8, list, ";");
        if (head.len == 0) return try arena.dupe(u8, dir);
        return try std.mem.concat(arena, u8, &.{ head, ";", dir });
    }

    fn removed(arena: std.mem.Allocator, list: []const u8, dir: []const u8) !?[]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var found = false;
        var it = std.mem.tokenizeScalar(u8, list, ';');
        while (it.next()) |e| {
            if (same(e, dir)) {
                found = true;
                continue;
            }
            if (out.items.len > 0) try out.append(arena, ';');
            try out.appendSlice(arena, e);
        }
        return if (found) out.items else null;
    }

    test path_list {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const d = "C:\\Users\\u\\AppData\\Local\\Programs\\NiftiView";
        try std.testing.expectEqualStrings(d, (try added(a, "", d)).?);
        try std.testing.expectEqualStrings(
            "%USERPROFILE%\\bin;" ++ d,
            (try added(a, "%USERPROFILE%\\bin;", d)).?,
        );
        try std.testing.expectEqual(
            null,
            try added(a, "x;c:\\users\\u\\appdata\\local\\programs\\niftiview\\;y", d),
        );
        try std.testing.expectEqualStrings("x;y", (try removed(a, "x;" ++ d ++ "\\;y", d)).?);
        try std.testing.expectEqualStrings("", (try removed(a, d, d)).?);
        try std.testing.expectEqual(null, try removed(a, "x;y", d));
    }
};

test {
    _ = linux;
    _ = path_list;
    _ = datadir;
    // the windows themselves are tested by tests/viewer_test.py
    _ = @import("platform.zig").decodeUriList;
}
