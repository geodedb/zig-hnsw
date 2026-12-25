// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! HNSW (Hierarchical Navigable Small World) approximate nearest-neighbor index.
//!
//! Implements the algorithm described in "Efficient and robust approximate nearest
//! neighbor search using Hierarchical Navigable Small World graphs" (Malkov & Yashunin, 2018).
//!
//! The index builds a multi-layer graph where each layer is a navigable small world.
//! Higher layers contain fewer nodes and enable fast coarse-grained search, while
//! layer 0 contains all nodes for precise nearest-neighbor retrieval.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dist = @import("distance.zig");
const links = @import("links.zig");
const tp = @import("thread_pool");
const observability = @import("observability");

pub const DistanceMetric = dist.DistanceMetric;

/// Result of a nearest-neighbor search, sorted by ascending distance.
pub const SearchResult = struct {
    id: u64,
    distance: f32,
};

pub const HnswError = error{
    /// Dimension must be > 0 and <= 65536.
    InvalidDimension,
    /// Vector length does not match the index dimension.
    DimensionMismatch,
    /// Config parameter out of valid range (m must be 2..32767,
    /// max_layers >= 1, ef_construction >= 1, ef_search >= 1).
    InvalidConfig,
    /// A vector contains NaN or an infinite value.
    InvalidVector,
    /// No node has the ID.
    IdNotFound,
    /// Several nodes have the ID.
    DuplicateId,
};

/// Configuration for the HNSW index.
pub const Config = struct {
    /// Maximum bi-directional connections per node per layer (default: 16).
    /// Valid range: 2..32767.
    m: u16 = 16,
    /// Construction beam width (default: 200).
    ef_construction: u16 = 200,
    /// Search beam width (default: 50).
    ef_search: u16 = 50,
    /// Maximum number of layers (default: 16).
    max_layers: u8 = 16,
    /// Random seed for reproducible level assignment (default: 42).
    seed: u64 = 42,

    /// Maximum connections at layer 0 (2 * m by convention).
    pub fn m0(self: Config) u32 {
        return @as(u32, self.m) * 2;
    }

    /// Validate that all config parameters are in valid ranges.
    pub fn validate(self: Config) HnswError!void {
        if (self.m < 2) return HnswError.InvalidConfig;
        if (self.max_layers == 0) return HnswError.InvalidConfig;
        if (self.ef_construction == 0) return HnswError.InvalidConfig;
        if (self.ef_search == 0) return HnswError.InvalidConfig;
    }
};

// ============================================================================
// Internal types
// ============================================================================

/// Internal.
pub const Candidate = struct {
    index: u32,
    dist: f32,
};

fn candidateMinOrder(_: void, a: Candidate, b: Candidate) std.math.Order {
    return std.math.order(a.dist, b.dist);
}

fn candidateMaxOrder(_: void, a: Candidate, b: Candidate) std.math.Order {
    return std.math.order(b.dist, a.dist);
}

const MinHeap = std.PriorityQueue(Candidate, void, candidateMinOrder);
const MaxHeap = std.PriorityQueue(Candidate, void, candidateMaxOrder);

fn checkVector(vector: []const f32) HnswError!void {
    for (vector) |v| if (!std.math.isFinite(v)) return HnswError.InvalidVector;
}

/// A node in the HNSW graph. Internal representation.
pub const Node = struct {
    id: u64,
    vector: []f32,
    level: u8,
    /// connections[layer] holds neighbor indices at that layer.
    /// Length is level + 1.
    connections: []std.ArrayListUnmanaged(u32),
    /// Node that keeps a connection to this one on layer 0, see `links.zig`.
    parent: u32 = links.NONE,

    /// Free all memory owned by this node.
    pub fn deinit(self: *Node, allocator: Allocator) void {
        allocator.free(self.vector);
        for (self.connections) |*conn| {
            conn.deinit(allocator);
        }
        allocator.free(self.connections);
    }
};

// ============================================================================
// HNSW Index
// ============================================================================

/// HNSW approximate nearest-neighbor index.
///
/// Supports insertion of vectors and k-nearest-neighbor search with
/// configurable distance metrics. All memory is managed through the
/// provided allocator, which must outlive the index. Results from
/// `knnSearch` must be freed with the same allocator.
///
/// Thread safety: concurrent `knnSearch` calls on a frozen index are safe.
/// Concurrent `insert` and `knnSearch` are protected by an internal `RwLock`.
/// The index uses `thread_pool` for parallel distance computations.
pub const Hnsw = struct {
    /// The allocator used for all owned memory. Results from `knnSearch`
    /// must be freed with this same allocator.
    allocator: Allocator,
    dim: u32,
    metric: DistanceMetric,
    config: Config,
    nodes: std.ArrayListUnmanaged(Node),
    entry_point: ?u32,
    max_level: u8,
    /// Mutex-protected PRNG for thread-safe level generation.
    /// Level generation is always done on the caller's thread before
    /// any forked work, but the mutex ensures safety for concurrent
    /// insert calls.
    prng_mutex: std.Io.Mutex,
    // fips-exempt: non-security — HNSW layer assignment coin-flips (Malkov &
    // Yashunin 2018 §4); index-structure randomness seeded for reproducibility,
    // not a secret.
    prng: std.Random.DefaultPrng,
    /// Level multiplier: 1/ln(M), per Malkov & Yashunin (2018) Section 4.
    level_mult: f64,
    /// Read-write lock: knnSearch acquires shared, insert acquires exclusive.
    rw_lock: std.Io.RwLock,
    /// Thread pool for parallel distance computations (heap-allocated
    /// because ThreadPool must not move after init — background threads
    /// hold pointers into it).
    pool: *tp.ThreadPool,

    /// Create a new empty HNSW index.
    ///
    /// Returns `InvalidDimension` if dim is 0 or > 65536.
    /// Returns `InvalidConfig` if any config parameter is out of range.
    pub fn init(allocator: Allocator, dim: u32, metric: DistanceMetric, config: Config) !Hnsw {
        if (dim == 0 or dim > 65536) return HnswError.InvalidDimension;
        try config.validate();
        const m: f64 = @floatFromInt(config.m);
        const pool = try allocator.create(tp.ThreadPool);
        errdefer allocator.destroy(pool);
        // Pin the scheduler variant explicitly. Distance-computation
        // fan-out benefits from work-stealing because chunk workloads can
        // diverge when vectors land in different cache lines; relying on
        // the library's build-time default would mask that intent and
        // silently change semantics across thread-pool releases.
        pool.* = try tp.ThreadPool.init(allocator, .{
            .scheduler_variant = .work_stealing,
            // Enable 16 submitter slots so query workers can each opt into the
            // per-submitter fast path via Hnsw.registerQueryThread. 16 is enough
            // for typical query-worker pools; the library caps at 64. Without
            // this, registerSubmitter returns error.NoSubmitterSlots.
            .max_submitter_queues = 16,
        });
        return .{
            .allocator = allocator,
            .dim = dim,
            .metric = metric,
            .config = config,
            .nodes = .empty,
            .entry_point = null,
            .max_level = 0,
            .prng_mutex = std.Io.Mutex.init,
            // fips-exempt: non-security — HNSW layer-assignment PRNG (see field above).
            .prng = std.Random.DefaultPrng.init(config.seed),
            .level_mult = 1.0 / @log(m),
            .rw_lock = std.Io.RwLock.init,
            .pool = pool,
        };
    }

    /// Free all memory owned by the index.
    pub fn deinit(self: *Hnsw) void {
        // Drain in-flight distance tasks before tearing down the pool so
        // workers don't observe freed `Node` storage (PAR-0003).
        self.pool.shutdown(.drain, 5 * std.time.ns_per_s) catch {};
        self.pool.deinit();
        self.allocator.destroy(self.pool);
        for (self.nodes.items) |*node| {
            node.deinit(self.allocator);
        }
        self.nodes.deinit(self.allocator);
    }

    /// Number of vectors currently in the index.
    pub fn count(self: *const Hnsw) u32 {
        const lock = &@constCast(self).rw_lock;
        lock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer lock.unlockShared(std.Io.Threaded.global_single_threaded.io());
        return @intCast(self.nodes.items.len);
    }

    /// Opt the calling thread into the thread-pool's per-submitter fast
    /// path for distance-computation fan-out. Hnsw's internal pool is
    /// typically shared across many concurrent `knnSearch` callers;
    /// registering each query-worker thread amortizes descriptor
    /// allocation across all searches that worker runs.
    ///
    /// Call ONCE on each query-worker thread before it enters its query
    /// loop; pair with exactly one `releaseQueryThread` on the same
    /// thread before the worker exits.
    ///
    /// The pool has 16 submitter slots by default (see `Hnsw.init`).
    /// Callers with more than 16 query workers should fall back to the
    /// default path for the overflow (`error.NoSubmitterSlots` can be
    /// ignored — default submit still works, just slower under
    /// contention).
    pub fn registerQueryThread(self: *Hnsw) !usize {
        return self.pool.registerSubmitter();
    }

    /// Release a slot previously acquired via `registerQueryThread`.
    /// Must be called on the same thread that registered the slot.
    /// Out-of-range `idx` is silently ignored (F-005 guarantee).
    pub fn releaseQueryThread(self: *Hnsw, idx: usize) void {
        self.pool.releaseSubmitter(idx);
    }

    /// Insert a vector into the index with the given user-defined id.
    ///
    /// The vector is copied; the caller retains ownership of the input.
    /// Returns `DimensionMismatch` if `vector.len != self.dim` and
    /// `InvalidVector` if a value is not finite.
    ///
    /// If it fails (OOM), the index is unchanged.
    ///
    /// IDs are not checked: a search returns each vector that was inserted with
    /// the same ID. Use `replace` to change the vector of an ID.
    ///
    /// Thread safety: acquires an exclusive write lock. Concurrent
    /// `knnSearch` calls will block until insertion completes.
    pub fn insert(self: *Hnsw, id: u64, vector: []const f32) !void {
        // Span the OUTER call only — graph-traversal inner loops are
        // too noisy for tracing. Vector contents are intentionally
        // never published as span attributes (potentially large /
        // sensitive); vector *dimension* is safe.
        var __obs_span = observability.startVectorOpSpan("insert");
        defer __obs_span.end(null);
        errdefer observability.endVectorOpSpan(__obs_span, false, 0);
        if (observability.enabled) {
            __obs_span.setIntAttribute("vector.dim", @intCast(self.dim)) catch {};
        }

        if (vector.len != self.dim) return HnswError.DimensionMismatch;
        try checkVector(vector);
        self.rw_lock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rw_lock.unlock(std.Io.Threaded.global_single_threaded.io());
        try self.insertUnlocked(id, vector);

        observability.endVectorOpSpan(__obs_span, true, 0);
    }

    /// Insert multiple vectors in a single batch.
    ///
    /// Takes the write lock once for the entire batch and pre-generates
    /// all random levels on the caller's thread. Each individual insertion
    /// benefits from parallelized distance computations in `searchLayer`.
    ///
    /// `ids` and `vectors` must have the same length. Each element of
    /// `vectors` must have length `self.dim`. All vectors are checked
    /// before the first is inserted. If memory runs out, the vectors before
    /// the failing one stay in the index; `count` tells how many there are.
    pub fn batchInsert(self: *Hnsw, ids: []const u64, vectors: []const []const f32) !void {
        // The bulk-build entry point — emit a single `hnsw.build` span
        // for the whole batch rather than one per inner insert. Inner
        // `insertUnlocked` calls run under this span without their own
        // emission, matching the recipe's "span the OUTER public call"
        // rule. Vector contents are not attached; only dimension and
        // batch size are.
        var __obs_span = observability.startVectorOpSpan("build");
        defer __obs_span.end(null);
        errdefer observability.endVectorOpSpan(__obs_span, false, 0);
        if (observability.enabled) {
            __obs_span.setIntAttribute("vector.dim", @intCast(self.dim)) catch {};
            __obs_span.setIntAttribute("hnsw.batch_size", @intCast(ids.len)) catch {};
        }

        if (ids.len != vectors.len) return HnswError.DimensionMismatch;
        for (vectors) |vec| {
            if (vec.len != self.dim) return HnswError.DimensionMismatch;
            try checkVector(vec);
        }
        self.rw_lock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rw_lock.unlock(std.Io.Threaded.global_single_threaded.io());
        for (ids, vectors) |id, vec| {
            try self.insertUnlocked(id, vec);
        }

        observability.endVectorOpSpan(__obs_span, true, 0);
    }

    /// Core insertion logic without locking. Caller must hold the write lock.
    fn insertUnlocked(self: *Hnsw, id: u64, vector: []const f32) !void {
        if (vector.len != self.dim) return HnswError.DimensionMismatch;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const new_level = self.randomLevel();
        const plan = try links.plan(self, arena.allocator(), vector, new_level, links.NONE);

        // Everything that can fail comes before the first change.
        var node = try self.createNode(id, vector, new_level);
        errdefer node.deinit(self.allocator);
        try links.reserve(self, &node, plan);
        try self.nodes.ensureUnusedCapacity(self.allocator, 1);

        const new_idx: u32 = @intCast(self.nodes.items.len);
        self.nodes.appendAssumeCapacity(node);
        links.connect(self, new_idx, plan);

        // The first node and one that reaches a higher level become the entry point.
        if (self.entry_point == null or new_level > self.max_level) {
            self.entry_point = new_idx;
            self.max_level = new_level;
        }
    }

    fn createNode(self: *Hnsw, id: u64, vector: []const f32, level: u8) !Node {
        const copy = try self.allocator.dupe(f32, vector);
        errdefer self.allocator.free(copy);
        const connections = try self.allocator.alloc(std.ArrayListUnmanaged(u32), @as(usize, level) + 1);
        for (connections) |*c| c.* = .empty;
        return .{ .id = id, .vector = copy, .level = level, .connections = connections };
    }

    /// Give the node with this ID a new vector. The index does not grow, and
    /// searches no longer find the old vector.
    ///
    /// Returns `IdNotFound` if no node has the ID, and `DuplicateId` if several
    /// have it. The ID is looked up in a walk over all nodes. If it fails, the
    /// node keeps its old vector. Takes the write lock.
    pub fn replace(self: *Hnsw, id: u64, vector: []const f32) !void {
        if (vector.len != self.dim) return HnswError.DimensionMismatch;
        try checkVector(vector);
        self.rw_lock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rw_lock.unlock(std.Io.Threaded.global_single_threaded.io());

        var found: ?u32 = null;
        for (self.nodes.items, 0..) |node, i| {
            if (node.id != id) continue;
            if (found != null) return HnswError.DuplicateId;
            found = @intCast(i);
        }
        const index = found orelse return HnswError.IdNotFound;
        const node = &self.nodes.items[index];
        if (self.nodes.items.len == 1) return @memcpy(node.vector, vector);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        try links.releaseChildren(self, arena.allocator(), index);
        const plan = try links.plan(self, arena.allocator(), vector, node.level, index);
        try links.reserve(self, node, plan);
        links.disconnect(self, index);
        @memcpy(node.vector, vector);
        links.connect(self, index, plan);
    }

    /// Connect all nodes that a search cannot reach, and return how many there
    /// were. An index that was built by this version has none; one that was
    /// loaded from a snapshot of version 0.1.20 or older can have some, and
    /// takes part in the guarantee only after this call.
    ///
    /// Takes the write lock. The time is that of a walk over all nodes, plus
    /// that of an insert for each node that cannot be reached. If it fails
    /// (OOM), some nodes stay unconnected, and it can be called again.
    pub fn reconnect(self: *Hnsw) !u32 {
        self.rw_lock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rw_lock.unlock(std.Io.Threaded.global_single_threaded.io());
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const unreachable_nodes = try links.countUnreachable(self, arena.allocator());
        try links.rebuild(self, arena.allocator());
        return unreachable_nodes;
    }

    /// Find the k nearest neighbors to the query vector.
    ///
    /// Returns a caller-owned slice of `SearchResult` sorted by ascending distance.
    /// Free the returned slice with `self.allocator.free(results)`.
    /// Returns `DimensionMismatch` if `query.len != self.dim` and
    /// `InvalidVector` if a value is not finite.
    ///
    /// Thread safety: acquires a shared read lock. Multiple concurrent
    /// `knnSearch` calls may proceed in parallel; they will block only
    /// while an `insert` is in progress.
    ///
    /// # Concurrency
    ///
    /// Safe to call from multiple threads concurrently — internal state
    /// is protected by a shared lock, and the per-query `searchLayer`
    /// fan-out uses the instance-owned thread pool.
    ///
    /// **For high-QPS workloads with a fixed set of query-worker
    /// threads**, each worker should call `registerQueryThread()` once
    /// on entry and `releaseQueryThread()` once on exit. This opts each
    /// worker thread into the pool's per-submitter fast path, which
    /// amortizes descriptor-allocation CAS traffic across repeated
    /// searches on that thread. See `Hnsw.registerQueryThread`.
    pub fn knnSearch(self: *const Hnsw, query: []const f32, k: u32) ![]SearchResult {
        // OUTER-call span only — `searchLayer` and `descend` are
        // inner traversal hot loops and must NOT be spanned (would be
        // far too noisy). Vector contents are intentionally never
        // published; query dimension and `k` are emitted as span
        // attributes, and the returned slice length is reported via
        // `endVectorOpSpan(_, true, n)` so the recorder receives
        // `hnsw.results = n`.
        var __obs_span = observability.startVectorOpSpan("search");
        defer __obs_span.end(null);
        errdefer observability.endVectorOpSpan(__obs_span, false, 0);
        if (observability.enabled) {
            __obs_span.setIntAttribute("vector.dim", @intCast(self.dim)) catch {};
            __obs_span.setIntAttribute("hnsw.k", @intCast(k)) catch {};
        }

        if (query.len != self.dim) return HnswError.DimensionMismatch;
        try checkVector(query);
        // Cast away const for RwLock (the lock protects structural mutation,
        // knnSearch only reads).
        const mutable_self: *Hnsw = @constCast(self);
        mutable_self.rw_lock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer mutable_self.rw_lock.unlockShared(std.Io.Threaded.global_single_threaded.io());

        if (self.entry_point == null or k == 0) {
            observability.endVectorOpSpan(__obs_span, true, 0);
            return &[_]SearchResult{};
        }

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const temp = arena.allocator();

        const eps = try self.descend(temp, query, 0);

        // Beam search at layer 0
        const ef: usize = @min(@max(self.config.ef_search, k), self.nodes.items.len);
        const candidates = try self.searchLayer(temp, query, eps, ef, 0);

        const n = @min(candidates.len, k);
        const results = try self.allocator.alloc(SearchResult, n);
        for (candidates[0..n], 0..) |c, i| {
            results[i] = .{
                .id = self.nodes.items[c.index].id,
                .distance = c.dist,
            };
        }
        observability.endVectorOpSpan(__obs_span, true, n);
        return results;
    }

    // ========================================================================
    // Private helpers
    // ========================================================================

    fn randomLevel(self: *Hnsw) u8 {
        self.prng_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.prng_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
        const random = self.prng.random();
        const r = random.float(f64);
        const clamped = @max(r, std.math.floatEps(f64));
        const raw: f64 = -@log(clamped) * self.level_mult;
        const max_val: f64 = @floatFromInt(@as(u16, self.config.max_layers) - 1);
        return @intFromFloat(@min(@floor(raw), max_val));
    }

    /// Beam width on the layers above the one that is searched. A walk that
    /// follows only the closest node ends in the wrong one of several clusters.
    const DESCENT_EF = 32;

    /// Search the layers above `layer`, and return where to start on it. Internal.
    pub fn descend(self: *const Hnsw, temp: Allocator, query: []const f32, layer: u8) ![]const u32 {
        var entries: []const u32 = try temp.dupe(u32, &.{self.entry_point.?});
        var above = self.max_level;
        while (above > layer) : (above -= 1) {
            const found = try self.searchLayer(temp, query, entries, DESCENT_EF, above);
            const next = try temp.alloc(u32, found.len);
            for (next, found) |*n, c| n.* = c.index;
            entries = next;
        }
        return entries;
    }

    /// Minimum batch size before parallel dispatch kicks in. Below this
    /// threshold the overhead of scheduling outweighs the parallelism gain.
    const parallel_distance_threshold: usize = 32;

    /// Maximum number of chunks to split a distance batch into.
    const MAX_CHUNKS: usize = 64;

    /// Arguments for a single chunk of parallel distance computation.
    ///
    /// WaitGroup bookkeeping is driven by `SubmitOptions.wait_group`, not by
    /// the task itself — the pool performs `wg.add(1)` at enqueue and
    /// `wg.done()` after the task runs.  Keeping a `wg` field here (and
    /// calling `done()` inside the task) would double-count.
    const DistChunkCtx = struct {
        indices: []const u32,
        distances: []f32,
        vectors: []const Node,
        query: []const f32,
        metric: DistanceMetric,
    };

    /// Task function for a single distance-computation chunk.
    fn distChunkTask(raw_ctx: *anyopaque, _: *tp.TaskContext) void {
        const ctx: *DistChunkCtx = @ptrCast(@alignCast(raw_ctx));
        for (ctx.indices, ctx.distances) |idx, *d| {
            d.* = dist.compute(ctx.metric, ctx.query, ctx.vectors[idx].vector);
        }
    }

    /// Beam search at a given layer. Returns candidates sorted by distance ascending.
    ///
    /// Distance computations for neighbor candidates are parallelized via
    /// thread_pool fork/join when the batch exceeds `parallel_distance_threshold`.
    /// Internal.
    pub fn searchLayer(
        self: *const Hnsw,
        temp: Allocator,
        query: []const f32,
        entry_points: []const u32,
        ef: usize,
        layer: u8,
    ) ![]Candidate {
        var visited = std.AutoHashMap(u32, void).init(temp);
        var candidates = MinHeap.initContext({});
        var results = MaxHeap.initContext({});

        // Pre-allocate heaps with known ef capacity
        try candidates.ensureTotalCapacity(temp, ef);
        try results.ensureTotalCapacity(temp, ef);

        for (entry_points) |ep| {
            if (visited.contains(ep)) continue;
            try visited.put(ep, {});
            const d = dist.compute(self.metric, query, self.nodes.items[ep].vector);
            const c = Candidate{ .index = ep, .dist = d };
            try candidates.push(temp, c);
            try results.push(temp, c);
            if (results.count() > ef) _ = results.pop();
        }

        // Temporary buffers for batch distance computation.
        // Sized to the maximum possible neighbors per iteration (m0).
        const max_neighbors: usize = self.config.m0();
        var unvisited_buf = try temp.alloc(u32, max_neighbors);
        var dist_buf = try temp.alloc(f32, max_neighbors);

        // Cast away const for pool access (pool is structurally immutable
        // during search — only internal thread-pool state changes).
        const mutable_self: *Hnsw = @constCast(self);

        while (candidates.count() > 0) {
            const nearest = candidates.pop().?;
            const farthest = results.peek() orelse break;

            if (nearest.dist > farthest.dist) break;

            // Phase 1: Collect unvisited neighbors.
            const connections = self.getConnections(nearest.index, layer);
            var unvisited_count: usize = 0;
            for (connections) |neighbor| {
                if (!visited.contains(neighbor)) {
                    try visited.put(neighbor, {});
                    if (unvisited_count < unvisited_buf.len) {
                        unvisited_buf[unvisited_count] = neighbor;
                        unvisited_count += 1;
                    }
                }
            }

            if (unvisited_count == 0) continue;

            const unvisited = unvisited_buf[0..unvisited_count];
            const distances = dist_buf[0..unvisited_count];

            // Phase 2: Compute distances — parallel via thread_pool for large batches.
            if (unvisited_count > parallel_distance_threshold) {
                // Chunk the work into at most MAX_CHUNKS slices and submit as a batch.
                // Rounding the size up can need fewer chunks than MAX_CHUNKS.
                const chunk_size = std.math.divCeil(usize, unvisited_count, MAX_CHUNKS) catch unreachable;
                const n_chunks = std.math.divCeil(usize, unvisited_count, chunk_size) catch unreachable;

                var chunk_ctxs: [MAX_CHUNKS]DistChunkCtx = undefined;
                var batch_tasks: [MAX_CHUNKS]tp.BatchTask = undefined;
                var wg = mutable_self.pool.waitGroup();

                for (0..n_chunks) |i| {
                    const start = i * chunk_size;
                    const end = @min(start + chunk_size, unvisited_count);
                    chunk_ctxs[i] = .{
                        .indices = unvisited[start..end],
                        .distances = distances[start..end],
                        .vectors = self.nodes.items,
                        .query = query,
                        .metric = self.metric,
                    };
                    batch_tasks[i] = .{
                        .task_fn = distChunkTask,
                        .ctx = @ptrCast(&chunk_ctxs[i]),
                    };
                }

                // `submitBatch` drives `wg.add(1)` per enqueued task; workers
                // call `wg.done()` after the task runs.  The task body does
                // NOT touch `wg` — see DistChunkCtx comment.
                const submitted: usize = if (mutable_self.pool.submitBatch(
                    batch_tasks[0..n_chunks],
                    .{ .wait_group = &wg },
                )) |r| r.submitted else |_| 0;
                // Run any chunks that did not get enqueued (partial submit or
                // full error) on the caller's thread.  `wg` has no accounting
                // for these because they never entered the pool.
                if (submitted < n_chunks) {
                    for (submitted..n_chunks) |i| {
                        for (chunk_ctxs[i].indices, chunk_ctxs[i].distances) |idx, *d| {
                            d.* = dist.compute(self.metric, query, self.nodes.items[idx].vector);
                        }
                    }
                }
                wg.wait();
            } else {
                for (unvisited, distances) |idx, *d| {
                    d.* = dist.compute(self.metric, query, self.nodes.items[idx].vector);
                }
            }

            // Phase 3: Update heaps sequentially.
            for (unvisited, distances) |neighbor, d| {
                const far = results.peek() orelse continue;

                if (d < far.dist or results.count() < ef) {
                    const c = Candidate{ .index = neighbor, .dist = d };
                    try candidates.push(temp, c);
                    try results.push(temp, c);

                    if (results.count() > ef) {
                        _ = results.pop();
                    }
                }
            }
        }

        // Drain max-heap in reverse to get ascending distance order
        const len = results.count();
        const sorted = try temp.alloc(Candidate, len);
        var i: usize = len;
        while (i > 0) {
            i -= 1;
            sorted[i] = results.pop().?;
        }
        return sorted;
    }

    /// Return the neighbor list for a node at a given layer.
    fn getConnections(self: *const Hnsw, index: u32, layer: u8) []const u32 {
        const node = &self.nodes.items[index];
        if (layer >= node.connections.len) return &[_]u32{};
        return node.connections[layer].items;
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

test "Hnsw init and deinit" {
    var index = try Hnsw.init(std.testing.allocator, 3, .euclidean, .{});
    defer index.deinit();
    try std.testing.expectEqual(@as(u32, 0), index.count());
    try std.testing.expect(index.entry_point == null);
}

test "Hnsw init rejects dim=0" {
    const result = Hnsw.init(std.testing.allocator, 0, .euclidean, .{});
    try std.testing.expectError(HnswError.InvalidDimension, result);
}

test "Hnsw init rejects m=0" {
    const result = Hnsw.init(std.testing.allocator, 3, .euclidean, .{ .m = 0 });
    try std.testing.expectError(HnswError.InvalidConfig, result);
}

test "Hnsw init rejects m=1" {
    const result = Hnsw.init(std.testing.allocator, 3, .euclidean, .{ .m = 1 });
    try std.testing.expectError(HnswError.InvalidConfig, result);
}

test "Hnsw init rejects max_layers=0" {
    const result = Hnsw.init(std.testing.allocator, 3, .euclidean, .{ .max_layers = 0 });
    try std.testing.expectError(HnswError.InvalidConfig, result);
}

test "Hnsw insert rejects wrong dimension" {
    var index = try Hnsw.init(std.testing.allocator, 3, .euclidean, .{});
    defer index.deinit();
    const result = index.insert(1, &[_]f32{ 1.0, 2.0 });
    try std.testing.expectError(HnswError.DimensionMismatch, result);
}

test "Hnsw knnSearch rejects wrong dimension" {
    var index = try Hnsw.init(std.testing.allocator, 3, .euclidean, .{});
    defer index.deinit();
    const result = index.knnSearch(&[_]f32{ 1.0, 2.0 }, 5);
    try std.testing.expectError(HnswError.DimensionMismatch, result);
}

test "Hnsw insert single vector" {
    var index = try Hnsw.init(std.testing.allocator, 3, .euclidean, .{});
    defer index.deinit();

    try index.insert(1, &[_]f32{ 1.0, 2.0, 3.0 });
    try std.testing.expectEqual(@as(u32, 1), index.count());
    try std.testing.expect(index.entry_point != null);
}

test "Hnsw insert multiple vectors" {
    var index = try Hnsw.init(std.testing.allocator, 2, .euclidean, .{ .m = 4 });
    defer index.deinit();

    const vectors = [_][2]f32{
        .{ 0.0, 0.0 },
        .{ 1.0, 0.0 },
        .{ 0.0, 1.0 },
        .{ 1.0, 1.0 },
        .{ 0.5, 0.5 },
    };
    for (vectors, 0..) |v, i| {
        try index.insert(@intCast(i), &v);
    }
    try std.testing.expectEqual(@as(u32, 5), index.count());
}

test "Hnsw knnSearch empty index" {
    var index = try Hnsw.init(std.testing.allocator, 2, .euclidean, .{});
    defer index.deinit();

    const results = try index.knnSearch(&[_]f32{ 0.0, 0.0 }, 5);
    try std.testing.expectEqual(@as(usize, 0), results.len);
}

test "Hnsw knnSearch finds exact match" {
    var index = try Hnsw.init(std.testing.allocator, 2, .euclidean, .{ .m = 4 });
    defer index.deinit();

    try index.insert(42, &[_]f32{ 1.0, 0.0 });
    try index.insert(43, &[_]f32{ 0.0, 1.0 });
    try index.insert(44, &[_]f32{ 1.0, 1.0 });

    const results = try index.knnSearch(&[_]f32{ 1.0, 0.0 }, 1);
    defer index.allocator.free(results);

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(@as(u64, 42), results[0].id);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), results[0].distance, 1e-6);
}

test "Hnsw knnSearch returns correct order" {
    var index = try Hnsw.init(std.testing.allocator, 2, .euclidean, .{ .m = 4 });
    defer index.deinit();

    // Insert points at known distances from origin
    try index.insert(1, &[_]f32{ 1.0, 0.0 }); // distance 1.0
    try index.insert(2, &[_]f32{ 3.0, 0.0 }); // distance 3.0
    try index.insert(3, &[_]f32{ 2.0, 0.0 }); // distance 2.0
    try index.insert(4, &[_]f32{ 0.5, 0.0 }); // distance 0.5

    const results = try index.knnSearch(&[_]f32{ 0.0, 0.0 }, 4);
    defer index.allocator.free(results);

    try std.testing.expectEqual(@as(usize, 4), results.len);
    // Should be sorted by distance ascending
    try std.testing.expectEqual(@as(u64, 4), results[0].id); // 0.5
    try std.testing.expectEqual(@as(u64, 1), results[1].id); // 1.0
    try std.testing.expectEqual(@as(u64, 3), results[2].id); // 2.0
    try std.testing.expectEqual(@as(u64, 2), results[3].id); // 3.0
}

test "Hnsw knnSearch k greater than count" {
    var index = try Hnsw.init(std.testing.allocator, 2, .euclidean, .{ .m = 4 });
    defer index.deinit();

    try index.insert(1, &[_]f32{ 1.0, 0.0 });
    try index.insert(2, &[_]f32{ 0.0, 1.0 });

    const results = try index.knnSearch(&[_]f32{ 0.0, 0.0 }, 10);
    defer index.allocator.free(results);

    try std.testing.expectEqual(@as(usize, 2), results.len);
}

test "Hnsw Config m0 returns u32" {
    const config = Config{ .m = 16 };
    try std.testing.expectEqual(@as(u32, 32), config.m0());
}

test "Hnsw Config m0 no overflow for large m" {
    const config = Config{ .m = 32000 };
    try std.testing.expectEqual(@as(u32, 64000), config.m0());
}

test "Hnsw batchInsert" {
    var index = try Hnsw.init(std.testing.allocator, 2, .euclidean, .{ .m = 4 });
    defer index.deinit();

    const ids = [_]u64{ 10, 20, 30, 40, 50 };
    const v0 = [_]f32{ 0.0, 0.0 };
    const v1 = [_]f32{ 1.0, 0.0 };
    const v2 = [_]f32{ 0.0, 1.0 };
    const v3 = [_]f32{ 1.0, 1.0 };
    const v4 = [_]f32{ 0.5, 0.5 };
    const vectors = [_][]const f32{ &v0, &v1, &v2, &v3, &v4 };

    try index.batchInsert(&ids, &vectors);
    try std.testing.expectEqual(@as(u32, 5), index.count());

    // Search should still work after batch insert
    const results = try index.knnSearch(&[_]f32{ 0.0, 0.0 }, 1);
    defer index.allocator.free(results);
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(@as(u64, 10), results[0].id);
}

test "Hnsw randomLevel stays in bounds" {
    var index = try Hnsw.init(std.testing.allocator, 2, .euclidean, .{ .max_layers = 4 });
    defer index.deinit();

    // Generate many levels and verify they're all within bounds
    for (0..1000) |_| {
        const level = index.randomLevel();
        try std.testing.expect(level < 4);
    }
}

test "fips-exempt annotation present on HNSW level PRNG site" {
    const src = @embedFile("hnsw.zig");
    try std.testing.expect(std.mem.indexOf(u8, src, "fips-exempt: non-security — HNSW layer assignment") != null);
}

fn fillRandom(index: *Hnsw, n: usize) !void {
    var prng = std.Random.DefaultPrng.init(7);
    const vec = try std.testing.allocator.alloc(f32, index.dim);
    defer std.testing.allocator.free(vec);
    for (0..n) |id| {
        for (vec) |*v| v.* = prng.random().float(f32);
        try index.insert(id, vec);
    }
}

test "every number of connections can be searched" {
    // The first nodes are all connected with each other, so a search meets
    // every number of neighbors up to 2 * m.
    for ([_]u16{ 33, 64 }) |m| {
        var index = try Hnsw.init(std.testing.allocator, 4, .euclidean, .{ .m = m, .ef_construction = 140 });
        defer index.deinit();
        try fillRandom(&index, 2 * @as(usize, m) + 4);
        const found = try index.knnSearch(&.{ 0.5, 0.5, 0.5, 0.5 }, 10);
        defer std.testing.allocator.free(found);
        try std.testing.expectEqual(10, found.len);
    }
}

test "values that are not finite are refused" {
    var index = try Hnsw.init(std.testing.allocator, 2, .euclidean, .{});
    defer index.deinit();
    try fillRandom(&index, 20);
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |bad| {
        try std.testing.expectError(error.InvalidVector, index.insert(99, &.{ 1.0, bad }));
        try std.testing.expectError(error.InvalidVector, index.knnSearch(&.{ bad, 1.0 }, 3));
        try std.testing.expectError(error.InvalidVector, index.batchInsert(&.{ 98, 99 }, &.{ &.{ 1.0, 1.0 }, &.{ bad, 1.0 } }));
    }
    try std.testing.expectEqual(20, index.count());
}

test "large finite values have an order in every metric" {
    const big = std.math.floatMax(f32);
    for (std.enums.values(DistanceMetric)) |metric| {
        var index = try Hnsw.init(std.testing.allocator, 2, metric, .{});
        defer index.deinit();
        try fillRandom(&index, 20);
        for ([_][2]f32{ .{ big, -big }, .{ -big, big }, .{ big, big }, .{ 0, 0 } }, 100..) |v, id| try index.insert(id, &v);
        const found = try index.knnSearch(&.{ big, big }, 24);
        defer std.testing.allocator.free(found);
        try std.testing.expectEqual(24, found.len);
        for (found[1..], found[0..23]) |r, before| try std.testing.expect(before.distance <= r.distance);
        // The vector itself, or for cosine one with the same direction.
        for (found) |r| {
            if (r.id == 102) try std.testing.expectEqual(found[0].distance, r.distance);
        }
    }
}

test "more results than 65535 can be requested" {
    var index = try Hnsw.init(std.testing.allocator, 1, .euclidean, .{ .m = 2 });
    defer index.deinit();
    // A chain, which is faster to build than with `insert`.
    const n = 66_000;
    for (0..n) |id| {
        const node = try index.nodes.addOne(index.allocator);
        node.* = try index.createNode(id, &.{@floatFromInt(id)}, 0);
        if (id > 0) try node.connections[0].append(index.allocator, @intCast(id - 1));
        if (id + 1 < n) try node.connections[0].append(index.allocator, @intCast(id + 1));
    }
    index.entry_point = 0;
    for ([_]u32{ n, std.math.maxInt(u32) }) |k| {
        const found = try index.knnSearch(&.{0}, k);
        defer std.testing.allocator.free(found);
        try std.testing.expectEqual(n, found.len);
    }
}

test "count waits for a running insert" {
    var index = try Hnsw.init(std.testing.allocator, 1, .euclidean, .{});
    defer index.deinit();
    const io = std.Io.Threaded.global_single_threaded.io();
    index.rw_lock.lockUncancelable(io);
    var counted = std.atomic.Value(u32).init(99);
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(i: *const Hnsw, out: *std.atomic.Value(u32)) void {
            out.store(i.count(), .release);
        }
    }.run, .{ &index, &counted });
    try io.sleep(.fromMilliseconds(100), .awake);
    const early = counted.load(.acquire);
    index.rw_lock.unlock(io);
    thread.join();
    try std.testing.expectEqual(99, early);
    try std.testing.expectEqual(0, counted.load(.acquire));
}
