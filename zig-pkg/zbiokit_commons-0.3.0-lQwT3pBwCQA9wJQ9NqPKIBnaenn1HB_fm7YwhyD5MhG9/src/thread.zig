//! Parallel execution primitives for ZBioKit tools.
//!
//! Three complementary designs for distinct workloads:
//! - `batch_pool` (`BatchPool`, `parallelFor`): one-shot chunked work pool with
//!   graceful degradation on spawn failure; requires no `std.Io` (ideal for C FFI).
//! - `arena_pool` (`ArenaPool`, `Worker`, `Result`, `LineChunks`, `streamLines`):
//!   Zig 0.17 `std.Io.Group` pool with per-worker `arena` + `scratch_arena`.
//! - `team` (`Team`): persistent spin+futex worker team for microsecond barriers.

pub const batch_pool = @import("thread/batch_pool.zig");
pub const arena_pool = @import("thread/arena_pool.zig");
pub const team = @import("thread/team.zig");

pub const BatchPool = batch_pool.ThreadPool;
pub const parallelFor = batch_pool.parallelFor;
pub const chunkCount = batch_pool.chunkCount;

pub const ArenaPool = arena_pool.Pool;
pub const Worker = arena_pool.Worker;
pub const Result = arena_pool.Result;
pub const LineChunks = arena_pool.LineChunks;
pub const streamLines = arena_pool.streamLines;

pub const Team = team.Team;

test {
    _ = batch_pool;
    _ = arena_pool;
    _ = team;
}
