const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const File = std.Io.File;
const Io = std.Io;
const Index = std.zig.Ast.Node.Index;
const StringHashMap = std.StringHashMap;
const mem = std.mem;
const fs = std.fs;
const string_literal = std.zig.string_literal;
const testing = std.testing;

const Dependency = @import("Dependency.zig");

pub fn parse(alloc: Allocator, io: Io, deps: *StringHashMap(Dependency), file: File, base_dir_path: ?[]const u8, visited: *StringHashMap(void), new_hashes: *std.ArrayListUnmanaged([]const u8)) !void {
    const content = try readFileContent(alloc, io, file);
    defer alloc.free(content);

    var ast = try Ast.parse(alloc, content, .zon);
    defer ast.deinit(alloc);

    const deps_fields = try findDependenciesFields(alloc, ast) orelse return;
    defer alloc.free(deps_fields);

    var path_deps = std.array_list.Managed([]const u8).init(alloc);
    defer {
        for (path_deps.items) |p| alloc.free(p);
        path_deps.deinit();
    }

    for (deps_fields) |dep_idx| {
        processDependencyEntry(alloc, io, deps, ast, dep_idx, &path_deps, new_hashes) catch |err| switch (err) {
            error.ParseError => continue,
            else => return err,
        };
    }

    // Follow path dependencies recursively
    const base = base_dir_path orelse {
        for (path_deps.items) |pv|
            std.log.warn("path dependency \"{s}\" has no base directory, skipping", .{pv});
        return;
    };

    for (path_deps.items) |path_value| {
        const resolved = try fs.path.resolve(alloc, &.{ base, path_value });
        defer alloc.free(resolved);

        if (visited.contains(resolved)) continue;

        const visited_key = try alloc.dupe(u8, resolved);
        visited.put(visited_key, {}) catch |err| {
            alloc.free(visited_key);
            return err;
        };

        const zon_path = try fs.path.join(alloc, &.{ resolved, "build.zig.zon" });
        defer alloc.free(zon_path);

        const child_file = Io.Dir.cwd().openFile(io, zon_path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer child_file.close(io);

        try parse(alloc, io, deps, child_file, resolved, visited, new_hashes);
    }
}

fn readFileContent(alloc: Allocator, io: Io, file: File) ![:0]u8 {
    const content = try alloc.allocSentinel(u8, try file.length(io), 0);
    errdefer alloc.free(content);

    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    try reader.interface.readSliceAll(content);

    return content;
}

/// Locates the `dependencies` struct field in the root of a build.zig.zon AST.
/// Returns the field indices of the dependencies struct, or null if none exists.
fn findDependenciesFields(alloc: Allocator, ast: Ast) !?[]const Index {
    var root_buf: [2]Index = undefined;
    const root_init = ast.fullStructInit(&root_buf, ast.nodes.items(.data)[0].node) orelse {
        return error.ParseError;
    };

    // root_init.ast.fields may reference root_buf, so iterate while root_buf is alive.
    for (root_init.ast.fields) |field_idx| {
        const name_token = ast.firstToken(field_idx) - 2;
        const raw_name = ast.tokenSlice(name_token);
        const is_deps = if (raw_name[0] == '@') blk: {
            const parsed = string_literal.parseAlloc(alloc, raw_name[1..]) catch break :blk false;
            defer alloc.free(parsed);
            break :blk mem.eql(u8, parsed, "dependencies");
        } else mem.eql(u8, raw_name, "dependencies");

        if (is_deps) {
            var deps_buf: [2]Index = undefined;
            const deps_init = ast.fullStructInit(&deps_buf, field_idx) orelse {
                return error.ParseError;
            };
            // deps_init.ast.fields may point into deps_buf (for struct_init_dot_two variants),
            // so we must copy to heap before deps_buf goes out of scope.
            return try alloc.dupe(Index, deps_init.ast.fields);
        }
    }

    return null;
}

fn processDependencyEntry(
    alloc: Allocator,
    io: Io,
    deps: *StringHashMap(Dependency),
    ast: Ast,
    dep_idx: Index,
    path_deps: *std.array_list.Managed([]const u8),
    new_hashes: *std.ArrayListUnmanaged([]const u8),
) !void {
    const content = try readFileContent(alloc, io, file);
    var dep_buf: [2]Index = undefined;
    const dep_init = ast.fullStructInit(&dep_buf, dep_idx) orelse return error.ParseError;

    var hash: ?[]const u8 = null;
    var url: ?[]const u8 = null;
    var path_value: ?[]const u8 = null;
    defer {
        if (hash) |h| alloc.free(h);
        if (url) |u| alloc.free(u);
        if (path_value) |p| alloc.free(p);
    }

    for (dep_init.ast.fields) |field_idx| {
        const name = try parseFieldName(alloc, ast, field_idx);
        defer alloc.free(name);

        if (mem.eql(u8, name, "url")) {
            url = try parseString(alloc, ast, field_idx);
        } else if (mem.eql(u8, name, "hash")) {
            hash = try parseString(alloc, ast, field_idx);
        } else if (mem.eql(u8, name, "path")) {
            path_value = try parseString(alloc, ast, field_idx);
        }
    }

    if (url != null and hash != null) {
        try addUrlDep(alloc, io, deps, &hash, url.?, new_hashes);
    } else if (path_value != null) {
        try path_deps.append(path_value.?);
        path_value = null; // ownership transferred to path_deps
    } else {
        return error.ParseError;
    }
}

fn addUrlDep(
    alloc: Allocator,
    io: Io,
    deps: *StringHashMap(Dependency),
    hash: *?[]const u8,
    url: []const u8,
    new_hashes: *std.ArrayListUnmanaged([]const u8),
) !void {
    if (deps.get(hash.*.?)) |existing| {
        try assertUrlConsistent(alloc, io, url, existing, hash.*.?);
        return;
    }

    const dep = try Dependency.fromUrl(alloc, io, url);
    const hash_key = hash.*.?;
    deps.put(hash_key, dep) catch |err| {
        dep.deinit(alloc);
        return err;
    };
    hash.* = null; // ownership transferred to map
    // Borrow the key slice from the map — valid for the map's lifetime.
    try new_hashes.append(alloc, deps.getKeyPtr(hash_key).?.*);
}

/// In debug builds, verify that a duplicate hash maps to the same URL.
fn assertUrlConsistent(alloc: Allocator, io: Io, url: []const u8, existing: Dependency, hash: []const u8) !void {
    if (comptime @import("builtin").mode != .Debug) return;

    const resolved = try Dependency.fromUrl(alloc, io, url);
    defer resolved.deinit(alloc);

    if (!mem.eql(u8, resolved.url, existing.url)) {
        std.log.err("url mismatch for hash {s}: new '{s}', existing '{s}'", .{ hash, resolved.url, existing.url });
        return error.ParseError;
    }
}

fn parseFieldName(alloc: Allocator, ast: Ast, idx: Index) ![]const u8 {
    const name = ast.tokenSlice(ast.firstToken(idx) - 2);
    return if (name[0] == '@') string_literal.parseAlloc(alloc, name[1..]) else alloc.dupe(u8, name);
}

fn parseString(alloc: Allocator, ast: Ast, idx: Index) ![]const u8 {
    const token = ast.tokenSlice(ast.nodes.items(.main_token)[@intFromEnum(idx)]);
    return string_literal.parseAlloc(alloc, token);
}

test parse {
    const heap = std.heap;
    const io = testing.io;

    var arena = heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var deps = StringHashMap(Dependency).init(alloc);
    var visited = StringHashMap(void).init(alloc);
    defer visited.deinit();
    var new_hashes: std.ArrayListUnmanaged([]const u8) = .empty;
    defer new_hashes.deinit(alloc);
    const basic = try Io.Dir.cwd().openFile(io, "fixtures/unittest/basic.zon", .{});
    defer basic.close(io);
    try parse(alloc, io, &deps, basic, "fixtures/unittest", &visited, &new_hashes);

    try testing.expectEqual(6, deps.count());
    try testing.expectEqualStrings(deps.get("122048992ca58a78318b6eba4f65c692564be5af3b30fbef50cd4abeda981b2e7fa5").?.url, "https://codeload.github.com/ziglibs/known-folders/tar.gz/fa75e1bc672952efa0cf06160bbd942b47f6d59b");
    try testing.expectEqualStrings(deps.get("122089a8247a693cad53beb161bde6c30f71376cd4298798d45b32740c3581405864").?.url, "https://codeload.github.com/ziglibs/diffz/tar.gz/90353d401c59e2ca5ed0abe5444c29ad3d7489aa");
    try testing.expectEqualStrings(deps.get("1220363c7e27b2d3f39de6ff6e90f9537a0634199860fea237a55ddb1e1717f5d6a5").?.url, "https://codeload.github.com/gist/8372900fcc09e38d7b0b6bbaddad3904/tar.gz/6c3321e0969ff2463f8335da5601986cf2108690");
    const ziggy = deps.get("1220115ff095a3c970cc90fce115294ba67d6fbc4927472dc856abc51e2a1a9364d7").?;
    try testing.expectEqualStrings(ziggy.url, "https://github.com/kristoff-it/ziggy");
    try testing.expectEqualStrings(ziggy.parameters.?.rev, "c66f47bc632c66668d61fa06eda112b41d6e5130");
    const vaxis = deps.get("1220feaa655e14cbb4baf59fe746f09a17fc6949be46ad64dd5044982f4fc1bb57c7").?;
    try testing.expectEqualStrings(vaxis.url, "https://github.com/rockorager/libvaxis");
    try testing.expectEqualStrings(vaxis.parameters.?.rev, "1fd920a7aea1bb040c7c028f4bbf0af2ea58e1d1");
    const zig_tracy = deps.get("122094fc39764bd527269d3721f52fc3b8cbb72bc4cdbd3345cbc2cd941936f3d185").?;
    try testing.expectEqualStrings(zig_tracy.url, "https://github.com/vancluever/zig-tracy?ref=fix-callstack");
    try testing.expectEqualStrings(zig_tracy.parameters.?.rev, "6e123ee26032e49a1a0039524ddf7970692931d9");
}

test "parse path dependencies" {
    const heap = std.heap;
    const io = testing.io;

    var arena = heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var deps = StringHashMap(Dependency).init(alloc);
    var visited = StringHashMap(void).init(alloc);
    defer visited.deinit();
    var new_hashes: std.ArrayListUnmanaged([]const u8) = .empty;
    defer new_hashes.deinit(alloc);
    const path_zon = try Io.Dir.cwd().openFile(io, "fixtures/unittest/path.zon", .{});
    defer path_zon.close(io);
    try parse(alloc, io, &deps, path_zon, "fixtures/unittest", &visited, &new_hashes);

    // Should have 2 URL deps: known_folders (from path.zon) and diffz (from path_child and leaf, deduplicated)
    try testing.expectEqual(2, deps.count());
    try testing.expectEqualStrings(deps.get("122048992ca58a78318b6eba4f65c692564be5af3b30fbef50cd4abeda981b2e7fa5").?.url, "https://codeload.github.com/ziglibs/known-folders/tar.gz/fa75e1bc672952efa0cf06160bbd942b47f6d59b");
    try testing.expectEqualStrings(deps.get("122089a8247a693cad53beb161bde6c30f71376cd4298798d45b32740c3581405864").?.url, "https://codeload.github.com/ziglibs/diffz/tar.gz/90353d401c59e2ca5ed0abe5444c29ad3d7489aa");
}
