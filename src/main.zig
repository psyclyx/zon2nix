const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const StringHashMap = std.StringHashMap;
const fs = std.fs;
const Io = std.Io;
const log = std.log;
const assert = std.debug.assert;
const mem = std.mem;

const Dependency = @import("Dependency.zig");
const fetch = @import("fetch.zig");
const parse = @import("parse.zig").parse;
const write = @import("codegen.zig").write;
const resolveRedirects = @import("http.zig").resolveRedirects;

const DebugAllocator = std.heap.DebugAllocator;
var debug_allocator: DebugAllocator(.{}) = .init;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var args = init.minimal.args.iterate();
    _ = args.skip();
    const dir = std.Io.Dir.cwd();

    var verbose = false;
    var path_arg: ?[]const u8 = null;
    while (args.next()) |arg| {
        if (mem.eql(u8, arg, "-v") or mem.eql(u8, arg, "--verbose")) {
            verbose = true;
        } else {
            path_arg = arg;
        }
    }

    const file, const base_dir_path: []const u8 = if (path_arg) |path| blk: {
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

    try resolveAllDeps(gpa, io, &deps, file, base_dir_path, verbose);

    var buffer: [4096]u8 = undefined;
    var stdoutWriter = Io.File.stdout().writer(io, &buffer);
    const stdout = &stdoutWriter.interface;

    try write(gpa, stdout, deps);
    try stdout.flush();
}

const SharedState = struct {
    deps: *StringHashMap(Dependency),
    visited: *StringHashMap(void),
    mutex: Io.Mutex = .init,
    first_err: ?anyerror = null,
    verbose: bool,
};

fn fetchDep(gpa: Allocator, io: Io, shared: *SharedState, group: *Io.Group, hash: []const u8) void {
    fetchDepImpl(gpa, io, shared, group, hash) catch |err| {
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        if (shared.first_err == null) shared.first_err = err;
    };
}

fn fetchDepImpl(gpa: Allocator, io: Io, shared: *SharedState, group: *Io.Group, hash: []const u8) !void {
    // Cooperative cancellation: bail early if another task already failed
    {
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        if (shared.first_err != null) return;
    }

    // Snapshot dep info under lock (slices point to stable allocated data)
    const dep = blk: {
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        break :blk shared.deps.get(hash).?;
    };

    if (shared.verbose) {
        var stderr_buf: [4096]u8 = undefined;
        var stderr_writer = Io.File.stderr().writer(io, &stderr_buf);
        stderr_writer.interface.print("fetch {s}\n", .{dep.url}) catch {};
        stderr_writer.interface.flush() catch {};
    }

    // Blocking prefetch — runs on thread pool thread
    const prefetch_result = try fetch.prefetch(gpa, io, dep, hash);
    defer gpa.free(prefetch_result.storePath);

    assert(prefetch_result.hash.len != 0);
    log.debug("hash for \"{s}\" is {s}", .{ dep.url, prefetch_result.hash });

    // Resolve URL redirects for tarball deps (no lock needed — independent of shared state)
    const resolved_url: ?[]const u8 = if (dep.parameters == null)
        try resolveRedirects(gpa, io, dep.url)
    else
        null;

    // Store results under lock
    {
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        const dep_ptr = shared.deps.getPtr(hash).?;
        dep_ptr.nix_hash = prefetch_result.hash;
        if (resolved_url) |url| {
            gpa.free(dep_ptr.url);
            dep_ptr.url = url;
        }
    }

    if (shared.verbose) {
        const display_url = resolved_url orelse dep.url;
        var stderr_buf: [4096]u8 = undefined;
        var stderr_writer = Io.File.stderr().writer(io, &stderr_buf);
        stderr_writer.interface.print("fetched {s}\n", .{display_url}) catch {};
        stderr_writer.interface.flush() catch {};
    }

    // Parse transitive build.zig.zon if it exists
    const zon_path = try fs.path.join(gpa, &.{ prefetch_result.storePath, "build.zig.zon" });
    defer gpa.free(zon_path);

    const zon_file = Io.Dir.openFileAbsolute(io, zon_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer zon_file.close(io);

    // Parse and submit new tasks under lock
    var new_hashes: std.ArrayListUnmanaged([]const u8) = .empty;
    defer new_hashes.deinit(gpa);

    {
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        try parse(gpa, io, shared.deps, zon_file, prefetch_result.storePath, shared.visited, &new_hashes);
    }

    for (new_hashes.items) |new_hash| {
        group.async(io, fetchDep, .{ gpa, io, shared, group, new_hash });
    }
}

fn resolveAllDeps(gpa: Allocator, io: Io, deps: *StringHashMap(Dependency), file: Io.File, base_dir_path: []const u8, verbose: bool) !void {
    var visited = StringHashMap(void).init(gpa);
    defer {
        var iter = visited.iterator();
        while (iter.next()) |entry| gpa.free(entry.key_ptr.*);
        visited.deinit();
    }

    var new_hashes: std.ArrayListUnmanaged([]const u8) = .empty;
    defer new_hashes.deinit(gpa);

    // Parse root manifest (follows local path deps recursively, single-threaded)
    try parse(gpa, io, deps, file, base_dir_path, &visited, &new_hashes);

    if (new_hashes.items.len == 0) return;

    var shared = SharedState{
        .deps = deps,
        .visited = &visited,
        .verbose = verbose,
    };

    var group: Io.Group = .init;
    defer group.cancel(io);

    // Submit initial tasks for discovered URL deps
    for (new_hashes.items) |hash| {
        group.async(io, fetchDep, .{ gpa, io, &shared, &group, hash });
    }

    // Block until all tasks (including transitively discovered ones) complete
    group.await(io) catch |err| switch (err) {
        error.Canceled => {
            if (shared.first_err) |e| return e;
            return error.Canceled;
        },
    };

    // Check if any task recorded an error
    if (shared.first_err) |err| return err;
}

comptime {
    std.testing.refAllDecls(@This());
}
