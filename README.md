# hnsw

[![License](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/Zig-0.15.1+-orange.svg)](https://ziglang.org/)

A standalone Zig library for HNSW (Hierarchical Navigable Small World) approximate nearest-neighbor search.

## Features

- **Multiple Distance Metrics**: Euclidean, Cosine, Dot Product, Manhattan
- **Zero Dependencies**: Pure Zig standard library only
- **Memory Safe**: Allocator-backed lifecycle with no hidden allocations
- **Optional Persistence**: Binary snapshot save/load
- **Cross-Platform**: Linux, macOS, Windows support

## Installation

### Using Zig Package Manager

Add to your `build.zig.zon`:

```zig
.dependencies = .{
    .hnsw = .{
        .url = "https://gitlab.com/devnw/zig/hnsw/-/archive/v0.1.0/hnsw-v0.1.0.tar.gz",
        .hash = "...",
    },
},
```

Then in your `build.zig`:

```zig
const hnsw = b.dependency("hnsw", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("hnsw", hnsw.module("hnsw"));
```

## Quick Start

```zig
const std = @import("std");
const hnsw = @import("hnsw");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Create a 3-dimensional index with Euclidean distance
    var index = try hnsw.Hnsw.init(allocator, 3, .euclidean, .{});
    defer index.deinit();

    // Insert vectors
    try index.insert(1, &[_]f32{ 1.0, 0.0, 0.0 });
    try index.insert(2, &[_]f32{ 0.0, 1.0, 0.0 });
    try index.insert(3, &[_]f32{ 0.5, 0.5, 0.0 });

    // Find 2 nearest neighbors
    const results = try index.knnSearch(&[_]f32{ 0.6, 0.4, 0.0 }, 2);
    defer allocator.free(results);

    for (results) |r| {
        // r.id, r.distance
    }
```

## Distance Metrics

| Metric | Description | Range |
|--------|-------------|-------|
| `euclidean` | L2 distance | [0, +inf) |
| `cosine` | 1 - cosine similarity | [0, 2] |
| `dot_product` | Negated dot product (higher similarity = lower value) | (-inf, +inf) |
| `manhattan` | L1 distance | [0, +inf) |

All metrics follow the convention: **lower distance = more similar**.

## Configuration

| Parameter | Default | Description |
|-----------|---------|-------------|
| `m` | 16 | Max bi-directional connections per node per layer |
| `ef_construction` | 200 | Beam width during index construction |
| `ef_search` | 50 | Beam width during search |
| `max_layers` | 16 | Maximum graph layers |
| `seed` | 42 | Random seed for reproducible level assignment |

Every node can be reached from the entry point. A search is still approximate: a
vector far from all others can be missed when `ef_search` is small compared with
the number of vectors that are closer to where the search enters.

Higher `m` and `ef_construction` improve recall at the cost of memory and build time. Higher `ef_search` improves recall at the cost of query latency.

## Persistence

Persistence is **optional** and provided through the `persist` sub-module. Snapshots use a compact binary format with little-endian integers and native-endian floats.

`save` writes one snapshot to a writer. To replace a file so that a crash leaves
either the old or the new snapshot, write a temporary file, sync it, rename it,
and sync the directory:

```zig
const hnsw = @import("hnsw");

// Save
var buf: [8192]u8 = undefined;
var atomic = try dir.createFileAtomic(io, "index.hnsw", .{ .replace = true });
defer atomic.deinit(io);
var writer = atomic.file.writer(io, &buf);
try hnsw.persist.save(&index, &writer.interface);
try atomic.file.sync(io);
try atomic.replace(io);
var synced_dir = try dir.openDir(io, ".", .{ .iterate = true });
defer synced_dir.close(io);
try (std.Io.File{ .handle = synced_dir.handle, .flags = .{ .nonblocking = false } }).sync(io);

// Load
const file = try dir.openFile(io, "index.hnsw", .{});
defer file.close(io);
var reader = file.reader(io, &buf);
var loaded = try hnsw.persist.load(allocator, &reader.interface);
defer loaded.deinit();
```

A snapshot (format version 2) ends with a checksum, and `load` returns
`ChecksumMismatch` for a changed one. The checksum finds damage, not
manipulation. Bytes after the snapshot stay in the reader. Releases up to 0.1.20
write version 1 and cannot read version 2.

Snapshots of version 1 can still be read. Their graph can have nodes that a
search does not find. Connect them once after loading, then save again:

```zig
const lost = try loaded.reconnect(); // number of nodes that were not reachable
```

## Requirements

- Zig 0.15.1 or later

## Building

```bash
# Build the library
make build

# Run unit tests
make test-unit

# Run integration tests
make test-integration

# Run all tests
make test

# Build and run the example
zig build example

# Quick development iteration
make dev

# Full CI pipeline
make ci
```

## Documentation

See the [docs](docs/) directory for detailed documentation.

## Observability

hnsw has a seam for OpenTelemetry. It is switched off in this version
(`enabled` in `src/observability.zig` is `false`): every span site is a comptime
no-op, also with `-Dwith_otel=true`. The rest of this section describes what the
seam does when it is switched on.

Each public vector-index operation emits exactly one outer span per
call, named `hnsw.{operation}` with the OpenTelemetry `db.*`
semantic-convention attributes:

- `hnsw.insert` -- attrs `db.system="hnsw"`, `db.operation="insert"`,
  `vector.dim`.
- `hnsw.build` -- attrs `db.system`, `db.operation="build"`,
  `vector.dim`, `hnsw.batch_size` (emitted by `Hnsw.batchInsert`).
- `hnsw.search` -- attrs `db.system`, `db.operation="search"`,
  `vector.dim`, `hnsw.k`, plus `hnsw.results` on success (the
  returned slice length).

Vector contents are NEVER published as span attributes; only
dimensions, `k`, batch size, and result counts are. Inner graph
traversal (`searchLayer`, `descend`) is intentionally
not instrumented -- it would be far too noisy.

```bash
zig build test                   # default: -Dwith_otel=false (no-op)
zig build test -Dwith_otel=true  # otel resolved, still a no-op
```

When enabled, the consumer's process bootstrap calls
`hnsw.observability_init.Otel.init(allocator, "service-name")` and
parks the returned value at a stable address (a `var` in `main` or a
heap allocation), then calls `installGlobals(&that_value)` so the
seam can publish its tracer pointer. Span emission is non-fatal:
every emit is `catch {}`-discarded so a failed exporter cannot
propagate into vector operations.

For the full integration recipe and template files, see
`otel/docs/integration/RECIPE.md` in the otel repo.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines.

## Security

See [SECURITY.md](SECURITY.md) for security policy and vulnerability reporting.

## License

This project is licensed under the Apache License 2.0 - see the [LICENSE](LICENSE) file for details.
