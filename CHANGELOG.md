# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `Hnsw.reconnect` connects the nodes of a loaded index that a search cannot reach, and
  returns how many there were (SONNY-8475).
- `Hnsw.replace` gives the node with an ID a new vector. `insert` still accepts an ID that is
  in the index and keeps both vectors (SONNY-8475).

### Changed

- `persist.save` writes format version 2, which ends with a checksum. Version 1 can still be
  read; earlier releases cannot read version 2 (SONNY-8475).
- `persist.load` refuses a missing entry point, a highest level that is not the one of the entry
  point, and more connections than `m` allows (SONNY-8475).
- Neighbors are chosen for diversity instead of distance alone, and every node keeps a
  connection that leads to it on layer 0. The layers above are searched with a beam. Results
  can differ from those of earlier versions; nodes have fewer connections (SONNY-8475).

### Fixed

- `persist.save` returns `NodeCountTooLarge` for an index that `load` would refuse
  (SONNY-8475).
- Inserts after `persist.load` no longer repeat the levels of the first nodes (SONNY-8475).
- `knnSearch` returns more than 65,535 results if they are requested (SONNY-8475).
- Cosine distance of vectors with very small or very large values (SONNY-8475).
- `count` takes the shared lock, so it waits for a running insert (SONNY-8475).
- An insert that fails leaves the index unchanged (SONNY-8475).

- `m` above 32: distances of 65 to 125 neighbors are split correctly (SONNY-8475).
- `insert`, `batchInsert` and `knnSearch` refuse NaN and infinite values with
  `error.InvalidVector`; distances of finite vectors are never NaN (SONNY-8475).
- `persist.load` works with every buffer size of the reader and does not reserve memory for
  declared numbers; `persist.save` takes the shared lock (SONNY-8475).
## [0.1.21] - 2026-12-31

### Changed

- Reuse scores while trimming neighbor lists during index construction.
  Keep the original neighbor order for ties and the same persistence format.
  Run `zig build bench-prune -Doptimize=ReleaseFast` to compare 1,024 cosine
  vectors at 1,024 dimensions, the persisted graph and 64 searches (SONNY-668).
  [Review the release changes](https://gitlab.devnw.com/zig/hnsw/-/merge_requests/5).
- Make the library version match the package manifest.

## [0.1.20] - 2026-12-21

### Changed

- Align thread-pool v0.2.12, otel v0.1.32 for Geode (SONNY-6477).

### Added

- Initial project structure
- Core library implementation
- Unit and integration tests
- CI/CD pipeline
- Documentation

## [0.1.19] - 2026-12-14

### Changed

- Converge the OTel dependency on v0.1.31 for SONNY-6477.

## [0.1.18] - 2026-11-17

### Changed

- thread-pool v0.2.9 -> v0.2.11 and otel v0.1.28 -> v0.1.30, whose tree (slog, json, config, yaml, metrics, tls, grpc-zig v0.1.16) is on thread-pool v0.2.11, so this library and its consumers resolve a single otel and thread-pool (SONNY-6630).

## [0.1.12] - 2026-09-15

### Changed

- Converge grpc_zig v0.1.10 (GAP-0838 diamond sync).

## [0.1.11] - 2026-09-12

### Changed

- Converge thread_pool v0.2.7, fips v0.1.1, protobuf v0.1.5, config v0.1.13 (GAP-0838 diamond sync).

## [0.1.10] - 2026-09-12

### Changed

- Converge thread_pool v0.2.7, fips v0.1.1, protobuf v0.1.5 (GAP-0838 diamond sync).

## [0.1.0] - YYYY-MM-DD

### Added

- Initial release
- Basic functionality
- Documentation and examples

[Unreleased]: https://gitlab.devnw.com/zig/hnsw/-/compare/v0.1.21...HEAD
[0.1.21]: https://gitlab.devnw.com/zig/hnsw/-/compare/v0.1.20...v0.1.21
[0.1.0]: https://gitlab.com/devnw/zig/hnsw/-/releases/v0.1.0
