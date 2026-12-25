// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Connections between the nodes of an HNSW graph (SONNY-8475). Internal.
//!
//! Neighbors are chosen with the diversity heuristic (Malkov & Yashunin 2018,
//! algorithm 4): a candidate is left out if it is not closer to the node than
//! to a neighbor that was already chosen.
//!
//! The heuristic alone can drop the last connection that leads to a node.
//! Therefore every node except the first has a parent on layer 0, and parent
//! and child always keep their connections with each other. These connections
//! form a tree over all nodes, so each node can be reached from each other one.
//! A node has at most m0 of them; a tree always has nodes with room for more.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dist = @import("distance.zig");
const hnsw = @import("hnsw.zig");
const Hnsw = hnsw.Hnsw;
const Candidate = hnsw.Candidate;

/// Value of `Node.parent` without a parent.
pub const NONE = std.math.maxInt(u32);

/// Neighbors for a vector, found before the graph is changed.
pub const Plan = struct {
    /// Per layer from 0; empty if there is no other node.
    layers: [][]Candidate = &.{},
    parent: u32 = NONE,
    /// Room for one full list and one more connection.
    scratch: []Candidate = &.{},
};

fn limit(index: *const Hnsw, layer: usize) u32 {
    return if (layer == 0) index.config.m0() else index.config.m;
}

fn between(index: *const Hnsw, a: u32, b: u32) f32 {
    const nodes = index.nodes.items;
    return dist.compute(index.metric, nodes[a].vector, nodes[b].vector);
}

fn closer(_: void, a: Candidate, b: Candidate) bool {
    return a.dist < b.dist or (a.dist == b.dist and a.index < b.index);
}

/// Number of parent and child connections of a node.
fn treeLinks(index: *const Hnsw, node: u32) u32 {
    const nodes = index.nodes.items;
    var n: u32 = 0;
    for (nodes[node].connections[0].items) |other| {
        if (nodes[node].parent == other or nodes[other].parent == node) n += 1;
    }
    return n;
}

/// Choose at most `max` neighbors from `sorted` (closest first) and move them
/// to its start. On layer 0, `parent` and the children of `node` are kept.
fn choose(index: *const Hnsw, sorted: []Candidate, node: u32, parent: u32, layer: usize, max: u32) usize {
    const nodes = index.nodes.items;
    const Keep = struct {
        fn must(items: []const hnsw.Node, c: Candidate, n: u32, p: u32, lc: usize) bool {
            return lc == 0 and (c.index == p or (n != NONE and items[c.index].parent == n));
        }
    };
    var reserved: usize = 0;
    for (sorted) |c| reserved += @intFromBool(Keep.must(nodes, c, node, parent, layer));

    var kept: usize = 0;
    for (sorted) |c| {
        if (Keep.must(nodes, c, node, parent, layer)) {
            reserved -= 1;
        } else {
            if (kept + reserved >= max) continue;
            const diverse = for (sorted[0..kept]) |k| {
                if (between(index, c.index, k.index) <= c.dist) break false;
            } else true;
            if (!diverse) continue;
        }
        sorted[kept] = c;
        kept += 1;
    }
    return kept;
}

/// Reduce the connections of a node to those that `choose` keeps.
fn shrink(index: *Hnsw, node: u32, layer: usize, scratch: []Candidate) void {
    const nodes = index.nodes.items;
    const list = &nodes[node].connections[layer];
    const found = scratch[0..list.items.len];
    for (found, list.items) |*c, other| c.* = .{ .index = other, .dist = between(index, node, other) };
    std.mem.sortUnstable(Candidate, found, {}, closer);
    const kept = choose(index, found, node, nodes[node].parent, layer, limit(index, layer));
    for (list.items[0..kept], found[0..kept]) |*other, c| other.* = c.index;
    list.shrinkRetainingCapacity(kept);
}

/// A node with room for a child: `from`, or a node below it that is reached
/// through the closest child each time. Not `except`, which has no children
/// itself or is about to lose them.
fn roomBelow(index: *const Hnsw, vector: []const f32, from: u32, except: u32) u32 {
    const nodes = index.nodes.items;
    var node = from;
    while (treeLinks(index, node) >= index.config.m0()) {
        var best: Candidate = .{ .index = NONE, .dist = std.math.inf(f32) };
        for (nodes[node].connections[0].items) |other| {
            if (nodes[other].parent != node or other == except) continue;
            const c: Candidate = .{ .index = other, .dist = dist.compute(index.metric, vector, nodes[other].vector) };
            if (best.index == NONE or closer({}, c, best)) best = c;
        }
        // m0 is at least 4: beside its parent and `except` there is a child.
        node = best.index;
    }
    return node;
}

/// The closest of the found nodes with room for a child.
fn chooseParent(index: *const Hnsw, vector: []const f32, found: []const Candidate, except: u32) u32 {
    for (found) |c| {
        if (treeLinks(index, c.index) < index.config.m0()) return c.index;
    }
    return roomBelow(index, vector, found[0].index, except);
}

/// Find the neighbors for a vector on the layers up to `level`. Allocates in
/// `temp` and does not change the graph. `self` is the node that gets the
/// vector if it is in the graph already, without children, else NONE.
pub fn plan(index: *const Hnsw, temp: Allocator, vector: []const f32, level: u8, self: u32) !Plan {
    if (index.entry_point == null) return .{};
    const top = @min(level, index.max_level);
    var result: Plan = .{
        .layers = try temp.alloc([]Candidate, @as(usize, top) + 1),
        .scratch = try temp.alloc(Candidate, index.config.m0() + 1),
    };
    @memset(result.layers, &.{});
    var entries = try index.descend(temp, vector, top);
    var layer: usize = result.layers.len;
    while (layer > 0) {
        layer -= 1;
        var found = try index.searchLayer(temp, vector, entries, index.config.ef_construction, @intCast(layer));
        for (found, 0..) |c, i| if (c.index == self) {
            std.mem.copyForwards(Candidate, found[i..], found[i + 1 ..]);
            found.len -= 1;
            break;
        };
        // Without another node on this layer, or without another one found.
        if (found.len == 0 and layer != 0) continue;
        if (layer == 0) result.parent = if (found.len == 0) index.nodes.items[self].parent else chooseParent(index, vector, found, self);
        result.layers[layer] = try select(index, temp, vector, found, result.parent, layer);

        const next = try temp.alloc(u32, result.layers[layer].len);
        for (next, result.layers[layer]) |*n, c| n.* = c.index;
        if (next.len > 0) entries = next;
    }
    return result;
}

/// The neighbors of a new node among the found ones, with its parent.
fn select(index: *const Hnsw, temp: Allocator, vector: []const f32, found: []Candidate, parent: u32, layer: usize) ![]Candidate {
    const nodes = index.nodes.items;
    var list: std.ArrayListUnmanaged(Candidate) = .empty;
    try list.ensureTotalCapacity(temp, found.len + 1);
    var has_parent = layer != 0;
    for (found) |c| {
        if (nodes[c.index].connections.len <= layer) continue;
        if (c.index == parent) has_parent = true;
        list.appendAssumeCapacity(c);
    }
    if (!has_parent) list.appendAssumeCapacity(.{
        .index = parent,
        .dist = dist.compute(index.metric, vector, nodes[parent].vector),
    });
    return list.items[0..choose(index, list.items, NONE, parent, layer, limit(index, layer))];
}

/// Reserve the memory that `connect` needs.
pub fn reserve(index: *Hnsw, node: *hnsw.Node, planned: Plan) !void {
    for (planned.layers, node.connections[0..planned.layers.len], 0..) |chosen, *list, layer| {
        try list.ensureUnusedCapacity(index.allocator, chosen.len);
        for (chosen) |c| {
            try index.nodes.items[c.index].connections[layer].ensureUnusedCapacity(index.allocator, 1);
        }
    }
}

/// Connect a new node with its planned neighbors, in both directions.
pub fn connect(index: *Hnsw, node: u32, planned: Plan) void {
    const nodes = index.nodes.items;
    nodes[node].parent = planned.parent;
    for (planned.layers, 0..) |chosen, layer| for (chosen) |c| {
        nodes[node].connections[layer].appendAssumeCapacity(c.index);
        const back = &nodes[c.index].connections[layer];
        // A node that got a new vector can still be in the lists of others.
        if (std.mem.indexOfScalar(u32, back.items, node) != null) continue;
        back.appendAssumeCapacity(node);
        if (back.items.len > limit(index, layer)) shrink(index, c.index, layer, planned.scratch);
    };
}

fn removeLink(index: *Hnsw, node: u32, other: u32) void {
    const list = &index.nodes.items[node].connections[0];
    _ = list.swapRemove(std.mem.indexOfScalar(u32, list.items, other) orelse return);
}

/// Give the children of a node other parents: its own parent, or a sibling
/// that has one already. Each step leaves a complete tree, also if a later one
/// fails.
pub fn releaseChildren(index: *Hnsw, temp: Allocator, node: u32) !void {
    const nodes = index.nodes.items;
    var children: std.ArrayListUnmanaged(Candidate) = .empty;
    for (nodes[node].connections[0].items) |other| {
        if (nodes[other].parent == node) try children.append(temp, .{ .index = other, .dist = 0 });
    }
    if (children.items.len == 0) return;

    var placed: std.ArrayListUnmanaged(Candidate) = .empty;
    try placed.ensureTotalCapacity(temp, children.items.len + 1);
    var waiting = children.items;
    if (nodes[node].parent == NONE) {
        // The first child becomes the root of the tree.
        nodes[waiting[0].index].parent = NONE;
        nodes[node].parent = waiting[0].index;
        placed.appendAssumeCapacity(waiting[0]);
        waiting = waiting[1..];
    } else placed.appendAssumeCapacity(.{ .index = nodes[node].parent, .dist = 0 });

    const scratch = try temp.alloc(Candidate, index.config.m0() + 1);
    for (waiting) |c| {
        const child = c.index;
        for (placed.items) |*other| other.dist = between(index, child, other.index);
        std.mem.sortUnstable(Candidate, placed.items, {}, closer);
        const parent = chooseParent(index, nodes[child].vector, placed.items, node);
        for ([_]u32{ parent, child }) |n| try nodes[n].connections[0].ensureUnusedCapacity(index.allocator, 1);
        removeLink(index, child, node);
        removeLink(index, node, child);
        nodes[child].parent = parent;
        addLink(index, parent, child, scratch);
        addLink(index, child, parent, scratch);
        placed.appendAssumeCapacity(c);
    }
}

/// Take a node without children out of the tree, and drop its connections.
pub fn disconnect(index: *Hnsw, node: u32) void {
    const nodes = index.nodes.items;
    if (nodes[node].parent != NONE) removeLink(index, nodes[node].parent, node);
    nodes[node].parent = NONE;
    for (nodes[node].connections) |*list| list.clearRetainingCapacity();
}

/// Add one connection on layer 0. There has to be room in the list.
fn addLink(index: *Hnsw, node: u32, other: u32, scratch: []Candidate) void {
    const list = &index.nodes.items[node].connections[0];
    if (std.mem.indexOfScalar(u32, list.items, other) != null) return;
    list.appendAssumeCapacity(other);
    if (list.items.len > index.config.m0()) shrink(index, node, 0, scratch);
}

/// Number of nodes that no path on layer 0 leads to from the entry point.
pub fn countUnreachable(index: *const Hnsw, temp: Allocator) !u32 {
    const nodes = index.nodes.items;
    const entry = index.entry_point orelse return @intCast(nodes.len);
    var seen = try std.DynamicBitSetUnmanaged.initEmpty(temp, nodes.len);
    var stack: std.ArrayListUnmanaged(u32) = .empty;
    try stack.append(temp, entry);
    seen.set(entry);
    var n: usize = 1;
    while (stack.pop()) |node| for (nodes[node].connections[0].items) |other| {
        if (seen.isSet(other)) continue;
        seen.set(other);
        n += 1;
        try stack.append(temp, other);
    };
    return @intCast(nodes.len - n);
}

/// Give a node a parent that has a connection to it already.
fn adopt(index: *Hnsw, parent: u32, child: u32, scratch: []Candidate) !void {
    const node = &index.nodes.items[child];
    const list = &node.connections[0];
    const known = std.mem.indexOfScalar(u32, list.items, parent) != null;
    if (!known) try list.ensureUnusedCapacity(index.allocator, 1);
    node.parent = parent;
    if (known) return;
    addLink(index, child, parent, scratch);
}

/// Give a parent to each node that connections lead to from the entry point.
/// Returns these nodes.
fn buildTree(index: *Hnsw, temp: Allocator, entry: u32) !std.DynamicBitSetUnmanaged {
    const nodes = index.nodes.items;
    const scratch = try temp.alloc(Candidate, index.config.m0() + 1);
    var done = try std.DynamicBitSetUnmanaged.initEmpty(temp, nodes.len);
    var stack: std.ArrayListUnmanaged(u32) = .empty;
    for (nodes) |*node| node.parent = NONE;
    done.set(entry);
    try stack.append(temp, entry);
    while (stack.pop()) |node| {
        var tree_links: u32 = @intFromBool(nodes[node].parent != NONE);
        for (nodes[node].connections[0].items) |other| {
            if (tree_links >= index.config.m0()) break;
            if (done.isSet(other)) continue;
            try adopt(index, node, other, scratch);
            done.set(other);
            try stack.append(temp, other);
            tree_links += 1;
        }
    }
    return done;
}

/// Give every node a parent. Nodes that cannot get one through the existing
/// connections are taken out and connected like new ones. After an error the
/// graph is usable, and this can be called again.
pub fn rebuild(index: *Hnsw, temp: Allocator) !void {
    const nodes = index.nodes.items;
    const done = try buildTree(index, temp, index.entry_point orelse return);
    if (done.count() == nodes.len) return;

    for (nodes, 0..) |*node, i| for (node.connections) |*list| {
        var kept: usize = 0;
        if (done.isSet(i)) for (list.items) |other| {
            if (!done.isSet(other)) continue;
            list.items[kept] = other;
            kept += 1;
        };
        list.shrinkRetainingCapacity(kept);
    };
    var arena = std.heap.ArenaAllocator.init(index.allocator);
    defer arena.deinit();
    for (nodes, 0..) |*node, i| {
        if (done.isSet(i)) continue;
        _ = arena.reset(.retain_capacity);
        const planned = try plan(index, arena.allocator(), node.vector, node.level, NONE);
        try reserve(index, node, planned);
        connect(index, @intCast(i), planned);
    }
}
