// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Snapshots: damage, limits, readers and older versions (SONNY-8475).

const std = @import("std");
const hnsw = @import("hnsw.zig");
const links = @import("links.zig");
const persist = @import("persist.zig");
const expectConnected = @import("graph_test.zig").expectConnected;

const Hnsw = hnsw.Hnsw;
const Reader = std.Io.Reader;
const testing = std.testing;
const a = testing.allocator;

/// Offsets in the header.
const VERSION = 4;
const NODE_COUNT = 28;
const ENTRY_POINT = 32;
const MAX_LEVEL = 36;
const NODES = 37;

fn build(n: usize, m: u16) !Hnsw {
    var index = try Hnsw.init(a, 2, .euclidean, .{ .m = m });
    errdefer index.deinit();
    var prng = std.Random.DefaultPrng.init(8475);
    for (0..n) |i| try index.insert(i, &.{ prng.random().floatNorm(f32), prng.random().floatNorm(f32) });
    return index;
}

fn snapshot(index: *const Hnsw) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try persist.save(index, &out.writer);
    return out.toOwnedSlice();
}

fn loadBytes(bytes: []const u8) !Hnsw {
    var r = Reader.fixed(bytes);
    return persist.load(a, &r);
}

/// The same snapshot in version 1, which has no checksum.
fn asVersion1(bytes: []u8) []u8 {
    std.mem.writeInt(u32, bytes[VERSION..][0..4], 1, .little);
    return bytes[0 .. bytes.len - 8];
}

test "persist: every changed bit is refused" {
    var index = try build(20, 4);
    defer index.deinit();
    const bytes = try snapshot(&index);
    defer a.free(bytes);
    for (0..bytes.len) |i| {
        const bit = @as(u8, 1) << @intCast(i % 8);
        bytes[i] ^= bit;
        defer bytes[i] ^= bit;
        if (loadBytes(bytes)) |loaded| {
            @constCast(&loaded).deinit();
            std.debug.print("byte {d}\n", .{i});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    var loaded = try loadBytes(bytes);
    loaded.deinit();
}

test "persist: version 1 can be read" {
    var index = try build(100, 4);
    defer index.deinit();
    const bytes = try snapshot(&index);
    defer a.free(bytes);
    var loaded = try loadBytes(asVersion1(bytes));
    defer loaded.deinit();
    try testing.expectEqual(100, loaded.count());
    try testing.expectEqual(0, try loaded.reconnect());
    try expectConnected(&loaded);
}

test "persist: the nodes of a loaded index have parents" {
    var index = try build(200, 2);
    defer index.deinit();
    const bytes = try snapshot(&index);
    defer a.free(bytes);
    var loaded = try loadBytes(bytes);
    defer loaded.deinit();
    var roots: usize = 0;
    for (loaded.nodes.items) |node| roots += @intFromBool(node.parent == links.NONE);
    try testing.expectEqual(1, roots);
    for (0..200) |i| try loaded.insert(1000 + i, &.{ 5, 5 });
    try expectConnected(&loaded);
}

test "persist: load without memory" {
    var index = try build(30, 2);
    defer index.deinit();
    const bytes = try snapshot(&index);
    defer a.free(bytes);
    var failing = testing.FailingAllocator.init(a, .{});
    var step: usize = 0;
    while (true) : (step += 1) {
        failing.fail_index = failing.alloc_index + step;
        var r = Reader.fixed(bytes);
        const result = persist.load(failing.allocator(), &r);
        failing.fail_index = std.math.maxInt(usize);
        var loaded = result catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        loaded.deinit();
        break;
    }
    try testing.expect(step > 90);
}

test "persist: replace a snapshot file as in the README" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    const io = testing.io;
    var index = try build(30, 4);
    defer index.deinit();
    for (0..2) |_| {
        var buf: [8192]u8 = undefined;
        var atomic = try dir.createFileAtomic(io, "index.hnsw", .{ .replace = true });
        defer atomic.deinit(io);
        var writer = atomic.file.writer(io, &buf);
        try persist.save(&index, &writer.interface);
        try atomic.file.sync(io);
        try atomic.replace(io);
        var synced_dir = try dir.openDir(io, ".", .{ .iterate = true });
        defer synced_dir.close(io);
        try (std.Io.File{ .handle = synced_dir.handle, .flags = .{ .nonblocking = false } }).sync(io);
    }
    var buf: [8192]u8 = undefined;
    const file = try dir.openFile(io, "index.hnsw", .{});
    defer file.close(io);
    var reader = file.reader(io, &buf);
    var loaded = try persist.load(a, &reader.interface);
    defer loaded.deinit();
    try testing.expectEqual(30, loaded.count());
}

test "persist: save refuses what load refuses" {
    var index = try build(1, 4);
    defer index.deinit();
    const nodes = index.nodes.items;
    defer index.nodes.items = nodes;
    index.nodes.items.len = 10_000_001;
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try testing.expectError(error.NodeCountTooLarge, persist.save(&index, &w));
    try testing.expectEqual(0, w.end);
}

test "persist: entry point, highest level and lists have to fit" {
    var index = try build(30, 2);
    defer index.deinit();
    const bytes = try snapshot(&index);
    defer a.free(bytes);
    const v1 = asVersion1(bytes);

    const entry = v1[ENTRY_POINT..][0..4];
    const good = entry.*;
    entry.* = @splat(0xff);
    try testing.expectError(error.InvalidEntryPoint, loadBytes(v1));
    entry.* = good;

    v1[MAX_LEVEL] += 1;
    try testing.expectError(error.InvalidMaxLevel, loadBytes(v1));
    v1[MAX_LEVEL] -= 1;

    // One node on layer 0 with five connections; m = 2 allows four.
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try out.writer.writeAll(v1[0..NODES]);
    std.mem.writeInt(u32, out.written()[NODE_COUNT..][0..4], 6, .little);
    std.mem.writeInt(u32, out.written()[ENTRY_POINT..][0..4], 0, .little);
    out.written()[MAX_LEVEL] = 0;
    for (0..6) |i| {
        try out.writer.writeInt(u64, i, .little);
        try out.writer.writeByte(0);
        try out.writer.splatByteAll(0, 8);
        const count: u32 = if (i == 0) 5 else 0;
        try out.writer.writeInt(u32, count, .little);
        for (0..count) |j| try out.writer.writeInt(u32, @intCast(j + 1), .little);
    }
    try testing.expectError(error.TooManyConnections, loadBytes(out.written()));
}

test "persist: readers with every buffer size" {
    var index = try build(30, 4);
    defer index.deinit();
    const bytes = try snapshot(&index);
    defer a.free(bytes);
    for (1..10) |size| {
        var fixed = Reader.fixed(bytes);
        var buffer: [16]u8 = undefined;
        var limited = fixed.limited(.unlimited, buffer[0..size]);
        var loaded = try persist.load(a, &limited.interface);
        defer loaded.deinit();
        try testing.expectEqual(30, loaded.count());
    }
}

test "persist: levels do not repeat after loading" {
    var index = try build(1000, 2);
    defer index.deinit();
    const bytes = try snapshot(&index);
    defer a.free(bytes);
    var loaded = try loadBytes(bytes);
    defer loaded.deinit();
    for (0..100) |i| try loaded.insert(i, &.{ 1, 1 });
    var same: usize = 0;
    for (loaded.nodes.items[0..100], loaded.nodes.items[1000..]) |x, y| same += @intFromBool(x.level == y.level);
    try testing.expect(same < 100);
}
