const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ChildProcess = std.process.Child;
const StringHashMap = std.StringHashMap;
const Io = std.Io;
const json = std.json;
const log = std.log;

const nix = @import("options").nix;

const Dependency = @import("Dependency.zig");

pub const Prefetch = struct {
    hash: []const u8,
    storePath: []const u8,
};

pub const Worker = struct {
    child: ChildProcess,
    hash: []const u8,
    flakePrefetchRef: []const u8,

    /// Takes ownership of `child` and duplicates `hash` internally.
    pub fn init(alloc: std.mem.Allocator, child: ChildProcess, hash: []const u8, ref: []const u8) !Worker {
        const zigHash = try alloc.dupe(u8, hash);
        return Worker{ .child = child, .hash = zigHash, .flakePrefetchRef = ref };
    }

    pub fn deinit(self: Worker, alloc: std.mem.Allocator) void {
        alloc.free(self.hash);
        alloc.free(self.flakePrefetchRef);
    }
};

/// Spawns a single `nix flake prefetch` child process for the given dependency
/// and returns a Worker. The caller must eventually call `awaitWorkerResult`
/// and `Worker.deinit`.
pub fn spawnWorker(alloc: Allocator, io: Io, dep: Dependency, hash: []const u8) !Worker {
    const ref = try dep.flakePrefetchRef(alloc);

    log.debug("running \"nix flake prefetch --json --extra-experimental-features 'flakes nix-command' {s}\"", .{ref});
    const argv = &[_][]const u8{ nix, "flake", "prefetch", "--json", "--extra-experimental-features", "flakes nix-command", ref };
    const child = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
    return Worker.init(alloc, child, hash, ref);
}

pub fn awaitWorkerResult(alloc: Allocator, io: Io, worker: Worker) !Prefetch {
    var child = worker.child;

    var multi_reader: Io.File.MultiReader = undefined;
    var multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    multi_reader.init(alloc, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    while (multi_reader.fill(1024, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }

    try multi_reader.checkAnyError();

    switch (try child.wait(io)) {
        .exited => |code| if (code != 0) {
            const stderr_slice = try multi_reader.toOwnedSlice(1);
            defer alloc.free(stderr_slice);
            log.err("prefetch for {s} exited with code {}\nstderr:\n{s}", .{
                worker.flakePrefetchRef,
                code,
                stderr_slice,
            });
            return error.NixError;
        },
        .signal => |signal| {
            const stderr_slice = try multi_reader.toOwnedSlice(1);
            defer alloc.free(stderr_slice);
            log.err("prefetch for {s} terminated with signal {}\nstderr:\n{s}", .{
                worker.flakePrefetchRef,
                signal,
                stderr_slice,
            });
            return error.NixError;
        },
        .stopped, .unknown => {
            const stderr_slice = try multi_reader.toOwnedSlice(1);
            defer alloc.free(stderr_slice);
            log.err("prefetch for {s} finished unsucessfully\nstderr:\n{s}", .{
                worker.flakePrefetchRef,
                stderr_slice,
            });
            return error.NixError;
        },
    }

    const stdout_slice = try multi_reader.toOwnedSlice(0);
    defer alloc.free(stdout_slice);

    const res = json.parseFromSlice(Prefetch, alloc, stdout_slice, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| {
        log.err("Error in JSON parsing of this payload:\n{s}\nhash: {s}\n", .{ stdout_slice, worker.hash });
        return err;
    };
    defer res.deinit();

    return Prefetch{
        .hash = try alloc.dupe(u8, res.value.hash),
        .storePath = try alloc.dupe(u8, res.value.storePath),
    };
}
