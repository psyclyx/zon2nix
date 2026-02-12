const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const StringHashMap = std.StringHashMap;
const fs = std.fs;
const Io = std.Io;

const Dependency = @import("Dependency.zig");
const fetch = @import("fetch.zig").fetch;
const parse = @import("parse.zig").parse;
const write = @import("codegen.zig").write;

const zig_legacy_version = (std.SemanticVersion{
    .major = builtin.zig_version.major,
    .minor = builtin.zig_version.minor,
    .patch = builtin.zig_version.patch,
}).order(.{
    .major = 0,
    .minor = 14,
    .patch = 0,
}) == .lt;

const DebugAllocator = @field(std.heap, if (zig_legacy_version) "GeneralPurposeAllocator" else "DebugAllocator");

var debug_allocator: DebugAllocator(.{}) = if (zig_legacy_version) .{} else .init;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var args = init.minimal.args.iterate();
    _ = args.skip();
    const dir = std.Io.Dir.cwd();

    const file, const base_dir_path: []const u8 = if (args.next()) |path| blk: {
        if ((try dir.statFile(io, path, .{})).kind == .directory) {
            break :blk .{ try (try dir.openDir(io, path, .{})).openFile(io, "build.zig.zon", .{}), path };
        } else {
            break :blk .{ try dir.openFile(io, path, .{}), fs.path.dirname(path) orelse "." };
        }
    } else .{ try dir.openFile(io, "build.zig.zon", .{}), "." };
    defer file.close(io);

    const gpa, const is_debug = gpa: {
        break :gpa switch (builtin.mode) {
            .Debug, .ReleaseSafe => .{ debug_allocator.allocator(), true },
            .ReleaseFast, .ReleaseSmall => .{ std.heap.smp_allocator, false },
        };
    };
    defer if (is_debug) {
        _ = debug_allocator.deinit();
    };

    var deps = StringHashMap(Dependency).init(gpa);
    defer {
        var iter = deps.iterator();
        while (iter.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            entry.value_ptr.deinit(gpa);
        }
        deps.deinit();
    }

    try resolveAllDeps(gpa, io, &deps, file, base_dir_path);

    var buffer: [4096]u8 = undefined;
    var stdoutWriter = Io.File.stdout().writer(io, &buffer);
    const stdout = &stdoutWriter.interface;

    try write(gpa, stdout, deps);
    try stdout.flush();
}

fn resolveAllDeps(gpa: Allocator, io: Io, deps: *StringHashMap(Dependency), file: Io.File, base_dir_path: []const u8) !void {
    var visited = StringHashMap(void).init(gpa);
    defer {
        var iter = visited.iterator();
        while (iter.next()) |entry| gpa.free(entry.key_ptr.*);
        visited.deinit();
    }

    try parse(gpa, io, deps, file, base_dir_path, &visited);

    var found_new_deps = deps.count() > 0;
    while (found_new_deps) {
        found_new_deps = try fetchAndParseTransitiveDeps(gpa, io, deps, &visited);
    }
}

fn fetchAndParseTransitiveDeps(gpa: Allocator, io: Io, deps: *StringHashMap(Dependency), visited: *StringHashMap(void)) !bool {
    var store_paths = try fetch(gpa, io, deps);
    defer {
        for (store_paths.items) |sp| gpa.free(sp);
        store_paths.deinit();
    }

    if (store_paths.items.len == 0) return false;

    const count_before = deps.count();
    for (store_paths.items) |store_path| {
        const zon_path = try fs.path.join(gpa, &.{ store_path, "build.zig.zon" });
        defer gpa.free(zon_path);

        const zon_file = Io.Dir.openFileAbsolute(io, zon_path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer zon_file.close(io);

        try parse(gpa, io, deps, zon_file, store_path, visited);
    }

    return deps.count() > count_before;
}

comptime {
    std.testing.refAllDecls(@This());
}
