// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Connections of the graph (SONNY-8475): a search can get from every node to
//! every other one on layer 0, whatever was inserted in which order.

const std = @import("std");
const hnsw = @import("hnsw.zig");

const Hnsw = hnsw.Hnsw;
const DistanceMetric = hnsw.DistanceMetric;
const testing = std.testing;
const a = testing.allocator;

/// Number of nodes that a walk over layer 0 meets from the entry point,
/// along the connections or against them.
fn walk(index: *const Hnsw, against: bool) !usize {
    const n = index.nodes.items.len;
    var seen = try std.DynamicBitSet.initEmpty(a, n);
    defer seen.deinit();
    seen.set(index.entry_point.?);
    var changed = true;
    while (changed) {
        changed = false;
        for (index.nodes.items, 0..) |node, i| for (node.connections[0].items) |j| {
            const from = if (against) j else i;
            const to = if (against) i else j;
            if (seen.isSet(from) and !seen.isSet(to)) {
                seen.set(to);
                changed = true;
            }
        };
    }
    return seen.count();
}

pub fn expectConnected(index: *const Hnsw) !void {
    try testing.expectEqual(index.nodes.items.len, try walk(index, false));
    try testing.expectEqual(index.nodes.items.len, try walk(index, true));
    const config = index.config;
    for (index.nodes.items) |node| for (node.connections, 0..) |list, layer| {
        try testing.expect(list.items.len <= if (layer == 0) config.m0() else config.m);
    };
}

const Data = enum { clusters, duplicates, outliers, random };
const DIM = 4;

fn vector(data: Data, random: std.Random, i: usize) [DIM]f32 {
    var v: [DIM]f32 = undefined;
    for (&v) |*x| x.* = random.floatNorm(f32);
    switch (data) {
        .random => {},
        // 60 vectors each, one cluster after the other.
        .clusters => for (&v, 0..) |*x, d| {
            x.* = x.* * 0.01 + 10 * @as(f32, @floatFromInt((i / 60 + d) % 5));
        },
        // Runs of 50 equal vectors.
        .duplicates => v = @splat(1 + @as(f32, @floatFromInt(i / 50))),
        // Every 40th vector is far from everything else.
        .outliers => for (&v) |*x| {
            x.* *= if (i % 40 == 39) 1000 else 0.01;
        },
    }
    return v;
}

fn fill(index: *Hnsw, data: Data, n: usize) !void {
    var prng = std.Random.DefaultPrng.init(8475);
    for (0..n) |i| try index.insert(i, &vector(data, prng.random(), i));
}

test "graph: every node can be reached" {
    for (std.enums.values(Data)) |data| for (std.enums.values(DistanceMetric)) |metric| for ([_]u16{ 2, 5, 16 }) |m| {
        var index = try Hnsw.init(a, DIM, metric, .{ .m = m, .ef_construction = 40 });
        defer index.deinit();
        try fill(&index, data, 300);
        expectConnected(&index) catch |err| {
            std.debug.print("{t} {t} m={d}\n", .{ data, metric, m });
            return err;
        };
    };
}

test "graph: a vector far from all others is found" {
    // With a wide search. A narrow one can end among the others before it gets
    // to the node that the far one is connected with.
    var index = try Hnsw.init(a, DIM, .euclidean, .{ .ef_search = 400 });
    defer index.deinit();
    try fill(&index, .outliers, 400);
    var prng = std.Random.DefaultPrng.init(8475);
    for (0..400) |i| {
        const v = vector(.outliers, prng.random(), i);
        const found = try index.knnSearch(&v, 1);
        defer a.free(found);
        if (i % 40 == 39) try testing.expectEqual(i, found[0].id);
    }
}

test "graph: every copy of a vector is found" {
    var index = try Hnsw.init(a, DIM, .euclidean, .{});
    defer index.deinit();
    try fill(&index, .duplicates, 400);
    for (0..8) |run| {
        const v: [DIM]f32 = @splat(1 + @as(f32, @floatFromInt(run)));
        const found = try index.knnSearch(&v, 50);
        defer a.free(found);
        try testing.expectEqual(50, found.len);
        for (found) |r| try testing.expectEqual(0, r.distance);
    }
}

test "graph: an insert without memory changes nothing" {
    var failing = std.testing.FailingAllocator.init(a, .{});
    var index = try Hnsw.init(failing.allocator(), DIM, .euclidean, .{ .m = 4 });
    defer index.deinit();
    try fill(&index, .random, 60);
    var failures: usize = 0;
    var prng = std.Random.DefaultPrng.init(1);
    for (0..50) |i| {
        const v = vector(.random, prng.random(), i);
        var step: usize = 0;
        while (true) : (step += 1) {
            const count = index.count();
            failing.fail_index = failing.alloc_index + step;
            const result = index.insert(1000 + i, &v);
            failing.fail_index = std.math.maxInt(usize);
            if (result) |_| break else |err| {
                failures += 1;
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expectEqual(count, index.count());
                try expectConnected(&index);
            }
        }
    }
    try testing.expect(failures > 40);
}

test "graph: reconnect finds the nodes that cannot be reached" {
    var index = try Hnsw.init(a, DIM, .euclidean, .{ .m = 5 });
    defer index.deinit();
    try fill(&index, .clusters, 300);
    try testing.expectEqual(0, try index.reconnect());
    try expectConnected(&index);

    // Take the last 100 nodes out of all lists of the others.
    for (index.nodes.items[0..200]) |*node| {
        const list = &node.connections[0];
        var n: usize = 0;
        for (list.items) |other| {
            if (other >= 200) continue;
            list.items[n] = other;
            n += 1;
        }
        list.items.len = n;
    }
    index.entry_point = 0;
    index.max_level = index.nodes.items[0].level;
    const lost = try index.reconnect();
    try testing.expect(lost >= 100);
    try expectConnected(&index);
    try testing.expectEqual(0, try index.reconnect());
    for (index.nodes.items) |node| {
        const found = try index.knnSearch(node.vector, 1);
        defer a.free(found);
        try testing.expectEqual(node.id, found[0].id);
    }

    // The next inserts keep all connections.
    var prng = std.Random.DefaultPrng.init(1);
    for (300..400) |i| try index.insert(i, &vector(.duplicates, prng.random(), i));
    try expectConnected(&index);
}

test "graph: replace changes the vector of an ID" {
    for (std.enums.values(Data)) |data| for ([_]u16{ 2, 5, 16 }) |m| {
        var index = try Hnsw.init(a, DIM, .euclidean, .{ .m = m, .ef_construction = 40, .ef_search = 200 });
        defer index.deinit();
        try fill(&index, data, 200);
        var prng = std.Random.DefaultPrng.init(3);
        // Every node once, the entry point and the first node among them.
        for (0..200) |i| {
            var v = vector(data, prng.random(), i);
            v[0] += 100;
            try index.replace(i, &v);
            if (i % 20 == 0) try expectConnected(&index);
            const found = try index.knnSearch(&v, 200);
            defer a.free(found);
            try testing.expectEqual(200, found.len);
            const distance = for (found) |f| {
                if (f.id == i) break f.distance;
            } else return error.TestUnexpectedResult;
            try testing.expectEqual(0, distance);
        }
        try expectConnected(&index);
        try testing.expectEqual(200, index.count());
    };
}

test "graph: replace refuses unknown and repeated IDs" {
    var index = try Hnsw.init(a, DIM, .euclidean, .{});
    defer index.deinit();
    try index.insert(1, &.{ 1, 1, 1, 1 });
    try testing.expectError(error.IdNotFound, index.replace(2, &.{ 2, 2, 2, 2 }));
    try testing.expectError(error.DimensionMismatch, index.replace(1, &.{2}));
    try testing.expectError(error.InvalidVector, index.replace(1, &.{ 2, 2, 2, std.math.nan(f32) }));
    try index.replace(1, &.{ 3, 3, 3, 3 });
    try testing.expectEqual(3, index.nodes.items[0].vector[0]);
    try index.insert(1, &.{ 4, 4, 4, 4 });
    try testing.expectError(error.DuplicateId, index.replace(1, &.{ 2, 2, 2, 2 }));
}

test "graph: a replace without memory keeps the old vector" {
    var failing = std.testing.FailingAllocator.init(a, .{});
    var index = try Hnsw.init(failing.allocator(), DIM, .euclidean, .{ .m = 2 });
    defer index.deinit();
    try fill(&index, .clusters, 100);
    var failures: usize = 0;
    var prng = std.Random.DefaultPrng.init(1);
    for (0..100) |i| {
        const v = vector(.random, prng.random(), i);
        var step: usize = 0;
        while (true) : (step += 1) {
            const old = index.nodes.items[i].vector[0..DIM].*;
            failing.fail_index = failing.alloc_index + step;
            const result = index.replace(i, &v);
            failing.fail_index = std.math.maxInt(usize);
            if (result) |_| break else |err| {
                failures += 1;
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expectEqual(old, index.nodes.items[i].vector[0..DIM].*);
                try expectConnected(&index);
            }
        }
    }
    try testing.expect(failures > 40);
}
