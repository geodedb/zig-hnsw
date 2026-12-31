// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 CodePros

//! Reproduce the 1,024-dimensional cosine build used by Geode. Compare
//! persisted graph and ordered result digests as well as elapsed time.
const std = @import("std");
const hnsw = @import("hnsw");
const Sha256 = std.crypto.hash.sha2.Sha256;

const dim = 1024;
const rows = 1024;
const queries = 64;

fn fill(buf: []f32, seed: u64) void {
    var rng = std.Random.DefaultPrng.init(seed);
    for (buf) |*value| value.* = rng.random().float(f32) * 2.0 - 1.0;
}

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    var index = try hnsw.Hnsw.init(allocator, dim, .cosine, .{ .m = 16, .ef_construction = 200, .ef_search = 200, .seed = 42 });
    defer index.deinit();
    const values = try allocator.alloc([dim]f32, rows);
    defer allocator.free(values);
    var ids: [rows]u64 = undefined;
    var vectors: [rows][]const f32 = undefined;
    for (values, 0..) |*vec, id| {
        fill(vec, id);
        ids[id] = id;
        vectors[id] = vec;
    }
    const io = std.Io.Threaded.global_single_threaded.io();
    const start = std.Io.Timestamp.now(io, .awake);
    try index.batchInsert(&ids, &vectors);
    const ns = start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();
    const buf = try allocator.alloc(u8, rows * dim * @sizeOf(f32) * 2);
    defer allocator.free(buf);
    var writer = std.Io.Writer.fixed(buf);
    try hnsw.persist.save(&index, &writer);
    var graph: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(buf[0..writer.end], &graph, .{});
    var results = Sha256.init(.{});
    for (0..queries) |i| {
        var query: [dim]f32 = undefined;
        fill(&query, rows + i);
        const nearest = try index.knnSearch(&query, 10);
        defer index.allocator.free(nearest);
        if (nearest.len != 10) return error.MissingNeighbor;
        for (nearest) |hit| {
            results.update(std.mem.asBytes(&hit.id));
            results.update(std.mem.asBytes(&hit.distance));
        }
    }
    std.debug.print("rows={d} dim={d} queries={d} build_ms={d} graph={x} results={x}\n", .{ rows, dim, queries, @divTrunc(ns, std.time.ns_per_ms), &graph, &results.finalResult() });
}
