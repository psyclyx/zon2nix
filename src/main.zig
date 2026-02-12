const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const StringHashMap = std.StringHashMap;
const fs = std.fs;
const Io = std.Io;
const log = std.log;
const assert = std.debug.assert;

const Dependency = @import("Dependency.zig");
const fetch = @import("fetch.zig");
const parse = @import("parse.zig").parse;
const write = @import("codegen.zig").write;

const DebugAllocator = std.heap.DebugAllocator;
var debug_allocator: DebugAllocator(.{}) = .init;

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

    var new_hashes: std.ArrayListUnmanaged([]const u8) = .empty;
    defer new_hashes.deinit(gpa);

    var workers: std.ArrayListUnmanaged(fetch.Worker) = .empty;
    defer {
        for (workers.items) |worker| worker.deinit(gpa);
        workers.deinit(gpa);
    }

    // Parse root manifest
    try parse(gpa, io, deps, file, base_dir_path, &visited, &new_hashes);

    // Spawn workers for initial deps
    for (new_hashes.items) |hash| {
        const dep = deps.get(hash).?;
        const worker = try fetch.spawnWorker(gpa, io, dep, hash);
        try workers.append(gpa, worker);
    }
    new_hashes.clearRetainingCapacity();

    // Continuous resolve: iterate workers, await each, parse transitive deps, spawn new workers
    var i: usize = 0;
    while (i < workers.items.len) : (i += 1) {
        const worker = workers.items[i];
        const dep = deps.getPtr(worker.hash).?;

        const prefetch = try fetch.awaitWorkerResult(gpa, io, worker);
        defer gpa.free(prefetch.storePath);

        assert(prefetch.hash.len != 0);
        log.debug("hash for \"{s}\" is {s}", .{ dep.url, prefetch.hash });

        dep.nix_hash = prefetch.hash;

        // Parse transitive build.zig.zon if it exists
        const zon_path = try fs.path.join(gpa, &.{ prefetch.storePath, "build.zig.zon" });
        defer gpa.free(zon_path);

        const zon_file = Io.Dir.openFileAbsolute(io, zon_path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer zon_file.close(io);

        try parse(gpa, io, deps, zon_file, prefetch.storePath, &visited, &new_hashes);

        // Spawn workers for newly discovered deps
        for (new_hashes.items) |hash| {
            const new_dep = deps.get(hash).?;
            const new_worker = try fetch.spawnWorker(gpa, io, new_dep, hash);
            try workers.append(gpa, new_worker);
        }
        new_hashes.clearRetainingCapacity();
    }
}

comptime {
    std.testing.refAllDecls(@This());
}
