const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = std.json;
const log = std.log;

const nix = @import("options").nix;

const Dependency = @import("Dependency.zig");

pub const Prefetch = struct {
    hash: []const u8,
    storePath: []const u8,
};

/// Blocking prefetch: spawns `nix flake prefetch`, reads stdout/stderr,
/// waits for exit, parses JSON result. Safe to call from a thread pool task.
pub fn prefetch(alloc: Allocator, io: Io, dep: Dependency, hash: []const u8) !Prefetch {
    const ref = try dep.flakePrefetchRef(alloc);
    defer alloc.free(ref);

    log.debug("running \"nix flake prefetch --json --extra-experimental-features 'flakes nix-command' {s}\"", .{ref});
    const argv = &[_][]const u8{ nix, "flake", "prefetch", "--json", "--extra-experimental-features", "flakes nix-command", ref };
    var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });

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
                ref,
                code,
                stderr_slice,
            });
            return error.NixError;
        },
        .signal => |signal| {
            const stderr_slice = try multi_reader.toOwnedSlice(1);
            defer alloc.free(stderr_slice);
            log.err("prefetch for {s} terminated with signal {}\nstderr:\n{s}", .{
                ref,
                signal,
                stderr_slice,
            });
            return error.NixError;
        },
        .stopped, .unknown => {
            const stderr_slice = try multi_reader.toOwnedSlice(1);
            defer alloc.free(stderr_slice);
            log.err("prefetch for {s} finished unsucessfully\nstderr:\n{s}", .{
                ref,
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
        log.err("Error in JSON parsing of this payload:\n{s}\nhash: {s}\n", .{ stdout_slice, hash });
        return err;
    };
    defer res.deinit();

    return Prefetch{
        .hash = try alloc.dupe(u8, res.value.hash),
        .storePath = try alloc.dupe(u8, res.value.storePath),
    };
}
