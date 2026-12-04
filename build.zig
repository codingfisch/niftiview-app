const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // the library (codingfisch/niftiview): the core, file loading and the CLI, which the viewer runs when called
    // `niftiview` (install.zig); niio comes with it
    const nv_dep = b.dependency("niftiview", .{ .target = target, .optimize = optimize });
    const niio = nv_dep.module("niio");
    const core = nv_dep.module("niftiview");
    const cli = nv_dep.module("niftiview_cli");
    // shown in the sidebar (`app.version`)
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    const build_options = options.createModule();

    const app = appModule(b, target, optimize, niio, core, build_options);
    const lib_imports = [_]std.Build.Module.Import{
        .{ .name = "niio", .module = niio },
        .{ .name = "niftiview", .module = core },
        .{ .name = "niftiview_files", .module = nv_dep.module("niftiview_files") },
    };
    const app_imports = lib_imports ++ [_]std.Build.Module.Import{.{ .name = "niftiview_app", .module = app }};

    b.installArtifact(nv_dep.artifact("niftiview")); // released next to the viewer

    // niftiview-probe (the CLI plus --rgba) and its fixtures (zig-out/testdata) for the viewer tests
    const probe = b.addExecutable(.{ .name = "niftiview-probe", .root_module = b.createModule(.{
        .root_source_file = nv_dep.path("test/probe.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &lib_imports,
    }) });
    probe.root_module.addImport("niftiview_cli", cli);
    const probe_step = b.step("probe", "Build zig-out/bin/niftiview-probe and zig-out/testdata (for the tests)");
    probe_step.dependOn(&b.addInstallArtifact(probe, .{}).step);
    probe_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = nv_dep.path("test/golden/data"),
        .install_dir = .prefix,
        .install_subdir = "testdata",
    }).step);

    const tools = b.addExecutable(.{ .name = "tools", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/tools.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &app_imports,
    }) });
    const bench = b.addRunArtifact(tools);
    bench.addArg("bench");
    b.step("bench", "Time app.draw at 4K (use -Doptimize=ReleaseFast)").dependOn(&bench.step);
    b.step("tools", "Build zig-out/bin/tools: tools bench, tools shot out.png [--size WxH] [--scale s] " ++
        "[--tab name] [--config f.json] [--overlay] [--grid n] [--solo] [--export] [--pointer XxY]")
        .dependOn(&b.addInstallArtifact(tools, .{}).step);

    // the README gif (gif-todo.md): needs ffmpeg and curl; `zig build gif -- --out x.mp4 --width 960` passes options
    const gif = b.addExecutable(.{ .name = "gif", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/gif.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &(app_imports ++ [_]std.Build.Module.Import{.{
            .name = "datadir",
            .module = b.createModule(.{ .root_source_file = b.path("src/native/datadir.zig"), .target = target }),
        }}),
    }) });
    const gif_run = b.addRunArtifact(gif);
    gif_run.setCwd(b.path("."));
    gif_run.addPassthruArgs();
    b.step("gif", "Render the README animation to tests/niftiview.avif (use -Doptimize=ReleaseFast)")
        .dependOn(&gif_run.step);

    // the LLVM backend: the self-hosted one took several GB per compile and stalled an 8 GB Mac
    const test_step = b.step("test", "Run unit tests");
    const install_tests = b.createModule(.{
        .root_source_file = b.path("src/native/install.zig"),
        .target = target,
        .optimize = optimize,
    });
    for ([_]*std.Build.Module{ app, install_tests }) |m|
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m })).step);

    // another platform: a file next to src/native/x11.zig of the same shape
    const os = target.result.os.tag;
    if (os == .linux or os == .windows or os == .macos) {
        const gui = b.addExecutable(.{ .name = "niftiview-gui", .root_module = b.createModule(.{
            .root_source_file = b.path("src/gui.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .debug,
            .link_libc = os != .windows,
            .imports = &app_imports,
        }) });
        gui.root_module.addImport("niftiview_cli", cli);
        switch (os) {
            .linux => {
                const x11_h = b.addWriteFiles().add(
                    "x11.h",
                    "#include <X11/Xlib.h>\n#include <X11/Xutil.h>\n#include <X11/keysym.h>\n#include <X11/Xatom.h>\n",
                );
                const x11_c = b.addTranslateC(.{ .root_source_file = x11_h, .target = target, .optimize = optimize });
                gui.root_module.addImport("x11_c", x11_c.createModule());
                gui.root_module.linkSystemLibrary("X11", .{});
                const icon = b.addWriteFiles();
                _ = icon.add("icon64.rgba", icon64(b.allocator, @embedFile("src/native/icon.png")));
                const icon_zig = icon.add("icon64.zig", "pub const rgba = @embedFile(\"icon64.rgba\");\n");
                gui.root_module.addImport("icon64", b.createModule(.{ .root_source_file = icon_zig }));
            },
            // no libc; console subsystem on purpose: error messages stay visible
            .windows => {
                // the exe icon in Explorer: icon.png wrapped as a one-image .ico
                const res = b.addWriteFiles();
                _ = res.add("icon.ico", comptime ico(@embedFile("src/native/icon.png")));
                gui.root_module.addWin32ResourceFile(.{ .file = res.add("icon.rc", "1 ICON \"icon.ico\"\n") });
                for ([_][]const u8{ "user32", "gdi32", "shell32", "comdlg32", "ole32", "advapi32" }) |l|
                    gui.root_module.linkSystemLibrary(l, .{});
            },
            else => {}, // macOS: all libraries dlopen'ed, no SDK needed
        }
        b.step("gui", "Build the native viewer, X11, Win32 or Cocoa (zig-out/bin/niftiview-gui)")
            .dependOn(&b.addInstallArtifact(gui, .{}).step);
    }

    // usize is 32 bit on wasm32: catches index arithmetic that only overflows there. simd128: `@Vector` is
    // scalarised without it
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .cpu_features_add = std.Target.wasm.featureSet(&.{.simd128}),
    });
    const wasm_dep = b.dependency("niftiview", .{ .target = wasm_target, .optimize = .small });
    const wasm_niio = wasm_dep.module("niio");
    const wasm_core = wasm_dep.module("niftiview");
    const wasm_app = appModule(b, wasm_target, .small, wasm_niio, wasm_core, build_options);
    const wasm_obj = b.addObject(.{ .name = "niftiview", .root_module = wasm_app });
    b.step("wasm-check", "Check that the core and the viewer compile for wasm32-freestanding").dependOn(&wasm_obj.step);

    const wasm_root = b.createModule(.{
        .root_source_file = b.path("src/wasm.zig"),
        .target = wasm_target,
        .optimize = .small,
        .strip = true,
        .imports = &.{
            .{ .name = "niio", .module = wasm_niio },
            .{ .name = "niftiview", .module = wasm_core },
            .{ .name = "niftiview_app", .module = wasm_app },
        },
    });
    wasm_root.export_symbol_names = exportedFns(@embedFile("src/wasm.zig"));
    const wasm = b.addExecutable(.{ .name = "niftiview", .root_module = wasm_root });
    wasm.entry = .disabled;
    wasm.stack_size = 8 << 20;
    b.step("wasm", "Build niftiview.wasm (wasm32-freestanding)").dependOn(&b.addInstallArtifact(wasm, .{}).step);
}

fn appModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    niio: *std.Build.Module,
    core: *std.Build.Module,
    build_options: *std.Build.Module,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/app.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "niio", .module = niio },
            .{ .name = "niftiview", .module = core },
            .{ .name = "build_options", .module = build_options },
        },
    });
}

// `rdynamic` would also export zstd's C symbols
fn exportedFns(comptime src: []const u8) []const []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        const marker = "\nexport fn ";
        var names: []const []const u8 = &.{};
        var rest = src;
        while (std.mem.indexOf(u8, rest, marker)) |i| {
            rest = rest[i + marker.len ..];
            names = names ++ .{rest[0..std.mem.indexOfScalar(u8, rest, '(').?]};
        }
        break :blk names;
    };
}

// the PNG as it is (Vista+); 256 px is written as 0 in the directory entry
fn ico(comptime png: []const u8) []const u8 {
    comptime {
        const w = std.mem.readInt(u32, png[16..20], .big);
        const h = std.mem.readInt(u32, png[20..24], .big);
        var head: [22]u8 = undefined;
        std.mem.writeInt(u16, head[0..2], 0, .little); // reserved
        std.mem.writeInt(u16, head[2..4], 1, .little); // type: icon
        std.mem.writeInt(u16, head[4..6], 1, .little); // one image
        head[6] = @truncate(w);
        head[7] = @truncate(h);
        head[8] = 0; // no palette
        head[9] = 0;
        std.mem.writeInt(u16, head[10..12], 1, .little); // colour planes
        std.mem.writeInt(u16, head[12..14], 32, .little); // bits per pixel
        std.mem.writeInt(u32, head[14..18], png.len, .little);
        std.mem.writeInt(u32, head[18..22], head.len, .little); // offset of the image data
        const out = head ++ png[0..png.len].*;
        return &out;
    }
}

// `_NET_WM_ICON`: icon.png (8-bit RGBA, not interlaced) box-filtered to 64x64 straight RGBA
fn icon64(gpa: std.mem.Allocator, png: []const u8) []const u8 {
    const w = std.mem.readInt(u32, png[16..20], .big);
    if (png[24] != 8 or png[25] != 6 or png[28] != 0 or w % 64 != 0 or
        w != std.mem.readInt(u32, png[20..24], .big)) @panic("icon.png: expected square 8-bit RGBA");
    var idat: std.ArrayList(u8) = .empty;
    var pos: usize = 8;
    while (pos < png.len) {
        const n = std.mem.readInt(u32, png[pos..][0..4], .big);
        if (std.mem.eql(u8, png[pos + 4 ..][0..4], "IDAT"))
            idat.appendSlice(gpa, png[pos + 8 ..][0..n]) catch @panic("OOM");
        pos += 12 + n;
    }
    const stride = w * 4 + 1; // a filter byte, then the row
    const raw = gpa.alloc(u8, w * stride) catch @panic("OOM");
    var in: std.Io.Reader = .fixed(idat.items);
    const window = gpa.alloc(u8, std.compress.flate.max_window_len) catch @panic("OOM");
    var z: std.compress.flate.Decompress = .init(&in, .zlib, window);
    z.reader.readSliceAll(raw) catch @panic("icon.png: bad image data");
    const zero = gpa.alloc(u8, stride) catch @panic("OOM");
    @memset(zero, 0);
    for (0..w) |y| {
        const row = raw[y * stride ..][0..stride];
        const up = if (y == 0) zero else raw[(y - 1) * stride ..][0..stride];
        for (1..stride) |i| {
            const a: i16 = if (i > 4) row[i - 4] else 0;
            const b: i16 = up[i];
            const c: i16 = if (i > 4) up[i - 4] else 0;
            const p = a + b - c;
            const pa = @abs(p - a);
            const pb = @abs(p - b);
            const pc = @abs(p - c);
            row[i] +%= @intCast(switch (row[0]) {
                0 => 0,
                1 => a,
                2 => b,
                3 => @divFloor(a + b, 2),
                4 => if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c,
                else => @panic("icon.png: bad filter"),
            });
        }
    }
    const k = w / 64;
    const out = gpa.alloc(u8, 64 * 64 * 4) catch @panic("OOM");
    for (0..64) |y| for (0..64) |x| {
        var acc: [4]u32 = @splat(0);
        for (0..k) |j| for (0..k) |i| {
            const p = raw[(y * k + j) * stride + 1 + (x * k + i) * 4 ..][0..4];
            for (0..3) |ch| acc[ch] += @as(u32, p[ch]) * p[3]; // premultiplied average
            acc[3] += p[3];
        };
        const o = out[(y * 64 + x) * 4 ..][0..4];
        for (0..3) |ch| o[ch] = if (acc[3] == 0) 0 else @intCast(acc[ch] / acc[3]);
        o[3] = @intCast(acc[3] / (k * k));
    };
    return out;
}
