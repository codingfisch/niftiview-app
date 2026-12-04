// the templates and atlases are downloaded on demand by `curl` (also on Windows 10+) from the
// public repository codingfisch/niftiview, like the browser viewer does
const std = @import("std");
const builtin = @import("builtin");

pub const default_url = "https://raw.githubusercontent.com/codingfisch/niftiview/v2.0.0/" ++
    "bindings/python/niftiview/data/niftis";

// keep in step with `dataFiles` in web/index.template.html
pub const files = [_][]const u8{
    "templates/ch2.nii.gz",
    "templates/mni152.nii.gz",
    "templates/T1.nii.gz",
    "atlases/aal3.nii.gz",
    "atlases/hammers.nii.gz",
    "atlases/ibsr.nii.gz",
    "atlases/julichbrain.nii.gz",
    "atlases/lpba40.nii.gz",
    "atlases/mori.nii.gz",
    "atlases/neuromorphometrics.nii.gz",
    "atlases/Schaefer2018_100Parcels_17Networks_order.nii.gz",
    "atlases/suit.nii.gz",
};

pub fn dir(arena: std.mem.Allocator, env: *const std.process.Environ.Map) ?[]const u8 {
    if (env.get("NIFTIVIEW_DATA")) |d| if (d.len > 0) return d;
    return userDir(arena, env, .data);
}

pub const Kind = enum { config, data };

pub fn userDir(
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    kind: Kind,
) ?[]const u8 {
    const base = userBase(arena, env, kind, builtin.os.tag) orelse return null;
    return std.fs.path.join(arena, &.{ base, "niftiview" }) catch null;
}

// a relative XDG variable is ignored (the spec). `os` is a parameter so `install.linux` gets the
// Linux folders, and is tested, on any host
pub fn userBase(
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    kind: Kind,
    os: std.Target.Os.Tag,
) ?[]const u8 {
    const home = env.get("HOME");
    return switch (os) {
        .windows => env.get(if (kind == .config) "APPDATA" else "LOCALAPPDATA"),
        .macos => std.fs.path.join(
            arena,
            &.{
                home orelse return null,
                "Library",
                "Application Support",
            },
        ) catch null,
        else => blk: {
            const xdg = env.get(if (kind == .config) "XDG_CONFIG_HOME" else "XDG_DATA_HOME");
            if (xdg) |x| if (x.len > 0 and x[0] == '/') break :blk x;
            const h = home orelse return null;
            break :blk (if (kind == .config) std.fs.path.join(
                arena,
                &.{ h, ".config" },
            ) else std.fs.path.join(
                arena,
                &.{ h, ".local", "share" },
            )) catch null;
        },
    };
}

pub fn exists(io: std.Io, arena: std.mem.Allocator, data_dir: []const u8, rel: []const u8) bool {
    const p = std.fs.path.join(arena, &.{ data_dir, rel }) catch return false;
    std.Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

// through a temporary name, so a broken download leaves nothing behind
pub fn fetchOne(
    io: std.Io,
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    data_dir: []const u8,
    rel: []const u8,
) !void {
    const url = try std.fmt.allocPrint(
        arena,
        "{s}/{s}",
        .{
            env.get("NIFTIVIEW_DATA_URL") orelse default_url,
            rel,
        },
    );
    const out = try std.fs.path.join(arena, &.{ data_dir, rel });
    const tmp = try std.fmt.allocPrint(arena, "{s}.part", .{out});
    const argv = [_][]const u8{ "curl", "-fsSL", "--create-dirs", "-o", tmp, url };
    const res = std.process.run(arena, io, .{ .argv = &argv }) catch return error.CurlMissing;
    if (res.term != .exited or res.term.exited != 0) {
        std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
        return error.DownloadFailed;
    }
    try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), out, io);
}

pub fn fetchAll( // files already there are kept; progress goes to stderr
    io: std.Io,
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    data_dir: []const u8,
) !void {
    for (files) |rel| {
        if (exists(io, arena, data_dir, rel)) continue;
        std.debug.print("downloading {s}\n", .{rel});
        try fetchOne(io, arena, env, data_dir, rel);
    }
}
