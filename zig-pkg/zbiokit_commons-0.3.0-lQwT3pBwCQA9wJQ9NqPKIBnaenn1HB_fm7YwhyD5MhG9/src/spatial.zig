//! Provenance: ported from zpocket/src/spatial.zig @ 05e269b (Lean 4 proven cell rule).
//!
//! Uniform grid (cell list) over points for fixed-radius neighbour queries.
//!
//! A grid is only a filter in front of a brute-force scan: a query returns
//! the points of the 27 cells around the query point, and the caller applies
//! exactly the float test of its brute-force scan to them. The cell rule is
//! the one proven in the `ZpocketProofs` Lean project (FloatConcrete.lean,
//! `Rounding.accept_adjacent_concrete_plain` / `_fma`): for
//!
//!   inv_cell = (1 - 2^-16) / reach,   cell = floor((x - origin) * inv_cell)
//!
//! computed in f64, every pair accepted by a float test with threshold
//! `fl(rho * rho)`, `|rho| <= reach` (distances in f32 or f64), lies in
//! adjacent cells, provided `2^-50 <= reach <= 2^50` and all points, query
//! points included, are within `2^20 * reach` of the origin on each axis.
//!
//! `Grid.init` returns null when these conditions cannot be met and
//! `Grid.neighbors` returns null for a query point outside the proven box; the
//! caller then runs its brute-force scan. Points inside a cell are stored in
//! ascending index order.

const std = @import("std");

pub const min_reach: f64 = 0x1p-50;
pub const max_reach: f64 = 0x1p50;

/// Points must be within `2^20 * reach` of the origin. The checks use half
/// of that, so that a rounded `|x - origin| <= limit` implies the exact bound.
const box_cells: f64 = 0x1p19;

/// Grids with more cells than this per point get a larger `reach` (a sparse
/// structure with a few far outliers would otherwise allocate huge arrays).
/// A larger reach is still covered by the theorems: the threshold bound and
/// the box bound only get weaker.
const max_cells_per_point = 8;

/// Inverse cell edge for queries with accept distance up to `reach`. The
/// cell edge is `reach / (1 - 2^-16)`; `1 - 2^-16` is exact in f64.
pub fn invCell(reach: f64) f64 {
    return (1.0 - 0x1p-16) / reach;
}

/// Cell coordinate of `x`. The one function used both to build a grid and
/// to query it. The caller guarantees `|x - origin| <= 2^19 * reach`.
pub fn cellIndex(x: f64, origin: f64, inv_cell: f64) i64 {
    return @intFromFloat(@floor((x - origin) * inv_cell));
}

pub const Grid = struct {
    origin: [3]f64,
    /// Accept distance the cells are sized for (at least the requested one).
    reach: f64,
    inv_cell: f64,
    /// Largest allowed `|x - origin|` of any point, query points included.
    limit: f64,
    dims: [3]u32,
    /// `start[c]..start[c+1]` indexes `items` for cell `c`.
    start: []u32,
    /// Point indices grouped by cell, ascending within a cell.
    items: []u32,

    /// Grid over `points` for tests whose accept distance is at most
    /// `reach`. The origin is the component-wise minimum of `points`.
    /// Returns null if `reach` or the extent of `points` is outside the
    /// proven range, or a coordinate is not finite.
    pub fn init(allocator: std.mem.Allocator, points: []const [3]f64, reach: f64) !?Grid {
        if (!(reach >= min_reach and reach <= max_reach)) return null;
        const n = points.len;
        if (n > std.math.maxInt(u32)) return null;
        var lo: [3]f64 = @splat(0.0);
        var hi: [3]f64 = @splat(0.0);
        if (n > 0) {
            lo = points[0];
            hi = points[0];
        }
        for (points) |p| for (0..3) |a| {
            if (!std.math.isFinite(p[a])) return null;
            lo[a] = @min(lo[a], p[a]);
            hi[a] = @max(hi[a], p[a]);
        };

        var r = reach;
        var dims: [3]u32 = undefined;
        while (true) : (r *= 2.0) {
            if (r > max_reach) return null;
            const limit = box_cells * r;
            const inv = invCell(r);
            var fits = true;
            for (0..3) |a| {
                if (!(hi[a] - lo[a] <= limit)) fits = false;
            }
            if (!fits) continue;
            var total: f64 = 1.0;
            for (0..3) |a| total *= @floatFromInt(cellIndex(hi[a], lo[a], inv) + 1);
            if (total > @as(f64, @floatFromInt(max_cells_per_point * n + 64))) continue;
            for (0..3) |a| dims[a] = @intCast(cellIndex(hi[a], lo[a], inv) + 1);
            break;
        }

        var self: Grid = .{
            .origin = lo,
            .reach = r,
            .inv_cell = invCell(r),
            .limit = box_cells * r,
            .dims = dims,
            .start = undefined,
            .items = undefined,
        };
        const n_cells = @as(usize, dims[0]) * dims[1] * dims[2];
        self.start = try allocator.alloc(u32, n_cells + 1);
        errdefer allocator.free(self.start);
        self.items = try allocator.alloc(u32, n);
        errdefer allocator.free(self.items);

        const cell_of = try allocator.alloc(u32, n);
        defer allocator.free(cell_of);
        @memset(self.start, 0);
        for (points, cell_of) |p, *c| {
            var ci: [3]u32 = undefined;
            for (0..3) |a| ci[a] = @intCast(cellIndex(p[a], self.origin[a], self.inv_cell));
            c.* = self.flat(ci);
            self.start[c.* + 1] += 1;
        }
        for (1..n_cells + 1) |c| self.start[c] += self.start[c - 1];
        // Counting sort; stable, so indices stay ascending within a cell.
        const fill = try allocator.dupe(u32, self.start[0..n_cells]);
        defer allocator.free(fill);
        for (cell_of, 0..) |c, i| {
            self.items[fill[c]] = @intCast(i);
            fill[c] += 1;
        }
        return self;
    }

    pub fn deinit(self: *Grid, allocator: std.mem.Allocator) void {
        allocator.free(self.start);
        allocator.free(self.items);
        self.* = undefined;
    }

    fn flat(self: *const Grid, c: [3]u32) u32 {
        return (c[0] * self.dims[1] + c[1]) * self.dims[2] + c[2];
    }

    /// Points in cell (x, y, z), ascending.
    pub fn cell(self: *const Grid, x: u32, y: u32, z: u32) []const u32 {
        const c = self.flat(.{ x, y, z });
        return self.items[self.start[c]..self.start[c + 1]];
    }

    /// The points of the 27 cells around the cell of `p`: a superset of the
    /// points any test with accept distance `<= reach` can accept. Each
    /// point appears at most once. Cells outside the grid hold no points
    /// and are skipped; nothing is clamped. Null if `p` is outside the
    /// proven box (or not finite): the caller must scan all points.
    pub fn neighbors(self: *const Grid, p: [3]f64) ?Iterator {
        var it: Iterator = .{ .grid = self, .lo = undefined, .hi = undefined, .x = 0, .y = 0, .z = 0, .cur = &.{} };
        for (0..3) |a| {
            if (!(@abs(p[a] - self.origin[a]) <= self.limit)) return null;
            const c = cellIndex(p[a], self.origin[a], self.inv_cell);
            const lo = @max(c - 1, 0);
            const hi = @min(c + 1, @as(i64, self.dims[a]) - 1);
            if (lo > hi) {
                it.done = true;
                return it;
            }
            it.lo[a] = @intCast(lo);
            it.hi[a] = @intCast(hi);
        }
        it.x = it.lo[0];
        it.y = it.lo[1];
        it.z = it.lo[2];
        return it;
    }

    pub const Iterator = struct {
        grid: *const Grid,
        lo: [3]u32,
        hi: [3]u32,
        x: u32,
        y: u32,
        z: u32,
        cur: []const u32,
        done: bool = false,

        pub fn next(it: *Iterator) ?u32 {
            while (it.cur.len == 0) {
                if (it.done) return null;
                it.cur = it.grid.cell(it.x, it.y, it.z);
                // Advance to the next cell (z fastest).
                if (it.z < it.hi[2]) {
                    it.z += 1;
                } else if (it.y < it.hi[1]) {
                    it.z = it.lo[2];
                    it.y += 1;
                } else if (it.x < it.hi[0]) {
                    it.z = it.lo[2];
                    it.y = it.lo[1];
                    it.x += 1;
                } else {
                    it.done = true;
                }
            }
            const v = it.cur[0];
            it.cur = it.cur[1..];
            return v;
        }
    };
};

/// Hash-backed uniform grid using the exact same Lean 4 proven cell rule as `Grid`.
///
/// Unlike `Grid`, `SparseGrid` never enlarges `reach` when a few far outliers expand
/// the bounding box: as long as all points lie within the proven box (`2^19 * reach`),
/// memory stays O(N) and queries stay O(1) at the exact requested cell width.
pub const SparseGrid = struct {
    const Span = struct { start: u32, len: u32 };

    origin: [3]f64,
    reach: f64,
    inv_cell: f64,
    limit: f64,
    cells: std.AutoHashMapUnmanaged([3]i64, Span),
    items: []u32,

    pub fn init(allocator: std.mem.Allocator, points: []const [3]f64, reach: f64) !?SparseGrid {
        if (!(reach >= min_reach and reach <= max_reach)) return null;
        const n = points.len;
        if (n > std.math.maxInt(u32)) return null;

        var lo: [3]f64 = @splat(0.0);
        var hi: [3]f64 = @splat(0.0);
        if (n > 0) {
            lo = points[0];
            hi = points[0];
        }
        for (points) |p| for (0..3) |a| {
            if (!std.math.isFinite(p[a])) return null;
            lo[a] = @min(lo[a], p[a]);
            hi[a] = @max(hi[a], p[a]);
        };

        const limit = box_cells * reach;
        for (0..3) |a| {
            if (!(hi[a] - lo[a] <= limit)) return null;
        }
        const inv = invCell(reach);

        var cells: std.AutoHashMapUnmanaged([3]i64, Span) = .empty;
        errdefer cells.deinit(allocator);

        const keys = try allocator.alloc([3]i64, n);
        defer allocator.free(keys);

        for (points, keys) |p, *k| {
            k.* = .{
                cellIndex(p[0], lo[0], inv),
                cellIndex(p[1], lo[1], inv),
                cellIndex(p[2], lo[2], inv),
            };
            const gop = try cells.getOrPut(allocator, k.*);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{ .start = 0, .len = 1 };
            } else {
                gop.value_ptr.len += 1;
            }
        }

        // Prefix sum over occupied cells to assign contiguous slices in `items`.
        var cursor: u32 = 0;
        var map_it = cells.valueIterator();
        while (map_it.next()) |span| {
            span.start = cursor;
            cursor += span.len;
            span.len = 0; // reused as fill counter below
        }

        const items = try allocator.alloc(u32, n);
        errdefer allocator.free(items);
        for (keys, 0..) |k, i| {
            const span = cells.getPtr(k).?;
            items[span.start + span.len] = @intCast(i);
            span.len += 1;
        }

        return .{
            .origin = lo,
            .reach = reach,
            .inv_cell = inv,
            .limit = limit,
            .cells = cells,
            .items = items,
        };
    }

    pub fn deinit(self: *SparseGrid, allocator: std.mem.Allocator) void {
        self.cells.deinit(allocator);
        allocator.free(self.items);
        self.* = undefined;
    }

    pub fn cell(self: *const SparseGrid, key: [3]i64) []const u32 {
        const span = self.cells.get(key) orelse return &.{};
        return self.items[span.start..][0..span.len];
    }

    pub fn neighbors(self: *const SparseGrid, p: [3]f64) ?Iterator {
        var center: [3]i64 = undefined;
        for (0..3) |a| {
            if (!(@abs(p[a] - self.origin[a]) <= self.limit)) return null;
            center[a] = cellIndex(p[a], self.origin[a], self.inv_cell);
        }
        return .{
            .grid = self,
            .center = center,
            .step = 0,
            .cur = &.{},
        };
    }

    pub const Iterator = struct {
        grid: *const SparseGrid,
        center: [3]i64,
        step: u8,
        cur: []const u32,

        pub fn next(it: *Iterator) ?u32 {
            while (it.cur.len == 0) {
                if (it.step >= 27) return null;
                const s = it.step;
                it.step += 1;
                const dx: i64 = @as(i64, s / 9) - 1;
                const dy: i64 = @as(i64, (s % 9) / 3) - 1;
                const dz: i64 = @as(i64, s % 3) - 1;
                it.cur = it.grid.cell(.{ it.center[0] + dx, it.center[1] + dy, it.center[2] + dz });
            }
            const v = it.cur[0];
            it.cur = it.cur[1..];
            return v;
        }
    };
};

/// Automatically chooses dense `Grid` when the bounding box is compact at the exact
/// `reach`, or `SparseGrid` when outliers would bloat a dense array (falling back to
/// reach-enlarged `Grid` only if points exceed `2^19 * reach`).
pub const AutoGrid = union(enum) {
    dense: Grid,
    sparse: SparseGrid,

    pub fn init(allocator: std.mem.Allocator, points: []const [3]f64, reach: f64) !?AutoGrid {
        if (!(reach >= min_reach and reach <= max_reach)) return null;
        const n = points.len;
        if (n > std.math.maxInt(u32)) return null;

        var lo: [3]f64 = @splat(0.0);
        var hi: [3]f64 = @splat(0.0);
        if (n > 0) {
            lo = points[0];
            hi = points[0];
        }
        for (points) |p| for (0..3) |a| {
            if (!std.math.isFinite(p[a])) return null;
            lo[a] = @min(lo[a], p[a]);
            hi[a] = @max(hi[a], p[a]);
        };

        const limit = box_cells * reach;
        const inv = invCell(reach);
        var fits_exact = true;
        var total: f64 = 1.0;
        for (0..3) |a| {
            if (!(hi[a] - lo[a] <= limit)) {
                fits_exact = false;
                break;
            }
            total *= @floatFromInt(cellIndex(hi[a], lo[a], inv) + 1);
        }

        if (fits_exact and total <= @as(f64, @floatFromInt(max_cells_per_point * n + 64))) {
            const g = (try Grid.init(allocator, points, reach)) orelse return null;
            return .{ .dense = g };
        }
        if (fits_exact) {
            if (try SparseGrid.init(allocator, points, reach)) |sg| {
                return .{ .sparse = sg };
            }
        }
        const g = (try Grid.init(allocator, points, reach)) orelse return null;
        return .{ .dense = g };
    }

    pub fn deinit(self: *AutoGrid, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .dense => |*g| g.deinit(allocator),
            .sparse => |*sg| sg.deinit(allocator),
        }
        self.* = undefined;
    }

    pub fn neighbors(self: *const AutoGrid, p: [3]f64) ?Iterator {
        return switch (self.*) {
            .dense => |*g| if (g.neighbors(p)) |it| .{ .dense = it } else null,
            .sparse => |*sg| if (sg.neighbors(p)) |it| .{ .sparse = it } else null,
        };
    }

    pub const Iterator = union(enum) {
        dense: Grid.Iterator,
        sparse: SparseGrid.Iterator,

        pub fn next(self: *Iterator) ?u32 {
            return switch (self.*) {
                .dense => |*it| it.next(),
                .sparse => |*it| it.next(),
            };
        }
    };
};

// ===== Tests =====

const testing = std.testing;

/// Points the f64 test `dx*dx + dy*dy + dz*dz <= r*r` accepts, by full scan.
fn bruteForce(allocator: std.mem.Allocator, pts: []const [3]f64, p: [3]f64, r: f64) ![]u32 {
    var out: std.ArrayList(u32) = .empty;
    for (pts, 0..) |q, i| {
        const dx = q[0] - p[0];
        const dy = q[1] - p[1];
        const dz = q[2] - p[2];
        if (dx * dx + dy * dy + dz * dz <= r * r) try out.append(allocator, @intCast(i));
    }
    return out.toOwnedSlice(allocator);
}

/// The same test on the grid's candidates, sorted.
fn viaGrid(allocator: std.mem.Allocator, grid: *const Grid, pts: []const [3]f64, p: [3]f64, r: f64) ![]u32 {
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(allocator);
    var it = grid.neighbors(p) orelse return bruteForce(allocator, pts, p, r);
    var seen: usize = 0;
    while (it.next()) |i| {
        seen += 1;
        const q = pts[i];
        const dx = q[0] - p[0];
        const dy = q[1] - p[1];
        const dz = q[2] - p[2];
        if (dx * dx + dy * dy + dz * dz <= r * r) try out.append(allocator, i);
    }
    try testing.expect(seen <= pts.len);
    std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
    return out.toOwnedSlice(allocator);
}

fn expectSameAsBrute(pts: []const [3]f64, queries: []const [3]f64, reach: f64, radii: []const f64) !void {
    const allocator = testing.allocator;
    var grid = (try Grid.init(allocator, pts, reach)) orelse return error.TestUnexpectedResult;
    defer grid.deinit(allocator);
    for (radii) |r| {
        std.debug.assert(r <= reach);
        for (queries) |p| {
            const expected = try bruteForce(allocator, pts, p, r);
            defer allocator.free(expected);
            const got = try viaGrid(allocator, &grid, pts, p, r);
            defer allocator.free(got);
            try testing.expectEqualSlices(u32, expected, got);
        }
    }
}

test "Grid: random points match a full scan" {
    var prng = std.Random.DefaultPrng.init(7);
    const rng = prng.random();
    var pts: [500][3]f64 = undefined;
    for (&pts) |*p| p.* = .{ rng.float(f64) * 30.0 - 5.0, rng.float(f64) * 20.0, rng.float(f64) * 10.0 + 100.0 };
    // Query from the points and from outside the box.
    var queries: [80][3]f64 = undefined;
    for (queries[0..50], pts[0..50]) |*q, p| q.* = p;
    for (queries[50..]) |*q| q.* = .{ rng.float(f64) * 50.0 - 15.0, rng.float(f64) * 40.0 - 10.0, rng.float(f64) * 30.0 + 90.0 };
    try expectSameAsBrute(&pts, &queries, 2.4, &.{ 0.5, 1.7, 2.4 });
    try expectSameAsBrute(&pts, &queries, 7.3, &.{ 2.4, 7.3 });
}

test "Grid: pairs at exactly the threshold distance and on cell boundaries" {
    // Points on a lattice of spacing `reach`: neighbours are at exactly the
    // threshold, and every coordinate is close to a cell boundary.
    const reach: f64 = 1.5;
    var pts: [6 * 6 * 6][3]f64 = undefined;
    var k: usize = 0;
    for (0..6) |i| for (0..6) |j| for (0..6) |l| {
        pts[k] = .{ @as(f64, @floatFromInt(i)) * reach, @as(f64, @floatFromInt(j)) * reach, @as(f64, @floatFromInt(l)) * reach };
        k += 1;
    };
    try expectSameAsBrute(&pts, &pts, reach, &.{reach});

    // Points placed exactly on cell boundaries of the grid's own cell edge.
    const edge = 1.0 / invCell(reach);
    var bpts: [40][3]f64 = undefined;
    for (&bpts, 0..) |*p, i| {
        const f: f64 = @floatFromInt(i);
        p.* = .{ f * edge, @mod(f, 3.0) * edge, 0.0 };
    }
    try expectSameAsBrute(&bpts, &bpts, reach, &.{ reach, edge * 0.999 });
}

test "Grid: coincident points, a single cell, elongated boxes" {
    const same: [20][3]f64 = @splat(.{ 1.25, -3.5, 7.0 });
    try expectSameAsBrute(&same, &same, 1.0, &.{ 0.0, 1.0 });

    const one = [_][3]f64{ .{ 0, 0, 0 }, .{ 0.1, 0.2, 0.3 }, .{ 0.3, 0.1, 0.0 } };
    try expectSameAsBrute(&one, &one, 10.0, &.{ 0.2, 10.0 });

    var line: [300][3]f64 = undefined;
    for (&line, 0..) |*p, i| p.* = .{ @as(f64, @floatFromInt(i)) * 0.7, 0.01 * @as(f64, @floatFromInt(i % 3)), 0.0 };
    try expectSameAsBrute(&line, &line, 1.4, &.{ 0.7, 1.4 });
}

test "Grid: empty input, far outliers and unsupported ranges" {
    const allocator = testing.allocator;
    var empty = (try Grid.init(allocator, &.{}, 1.0)).?;
    defer empty.deinit(allocator);
    var it = empty.neighbors(.{ 0, 0, 0 }).?;
    try testing.expect(it.next() == null);

    // A far outlier enlarges the cells instead of allocating ~1e18 of them.
    const pts = [_][3]f64{ .{ 0, 0, 0 }, .{ 1e6, 1e6, 1e6 }, .{ 0.5, 0, 0 } };
    var grid = (try Grid.init(allocator, &pts, 1.0)).?;
    defer grid.deinit(allocator);
    try testing.expect(@as(usize, grid.dims[0]) * grid.dims[1] * grid.dims[2] <= max_cells_per_point * 3 + 64);
    try expectSameAsBrute(&pts, &pts, 1.0, &.{1.0});

    // Query far outside the proven box: no iterator, the caller scans.
    try testing.expect(grid.neighbors(.{ 1e30, 0, 0 }) == null);
    try testing.expect(grid.neighbors(.{ std.math.nan(f64), 0, 0 }) == null);

    try testing.expect((try Grid.init(allocator, &pts, 0.0)) == null);
    try testing.expect((try Grid.init(allocator, &pts, 0x1p-60)) == null);
    try testing.expect((try Grid.init(allocator, &pts, std.math.inf(f64))) == null);
    const bad = [_][3]f64{ .{ 0, 0, 0 }, .{ std.math.nan(f64), 0, 0 } };
    try testing.expect((try Grid.init(allocator, &bad, 1.0)) == null);
}

test "AutoGrid chooses sparse mode for far outliers and matches brute force" {
    const allocator = testing.allocator;
    var prng = std.Random.DefaultPrng.init(42);
    const rng = prng.random();
    var pts: [201][3]f64 = undefined;
    for (pts[0..200]) |*p| p.* = .{ rng.float(f64) * 20.0, rng.float(f64) * 20.0, rng.float(f64) * 20.0 };
    // One far outlier still within 2^19 * reach: dense would have >10^12 cells,
    // so AutoGrid must switch to SparseGrid at exact reach = 2.0.
    pts[200] = .{ 1e4, 1e4, 1e4 };

    var grid = (try AutoGrid.init(allocator, &pts, 2.0)).?;
    defer grid.deinit(allocator);
    try testing.expect(grid == .sparse);
    try testing.expectEqual(@as(f64, 2.0), grid.sparse.reach);

    for ([_]usize{ 0, 1, 50, 199, 200 }) |idx| {
        const p = pts[idx];
        const expected = try bruteForce(allocator, &pts, p, 2.0);
        defer allocator.free(expected);
        var out: std.ArrayList(u32) = .empty;
        defer out.deinit(allocator);
        var it = grid.neighbors(p).?;
        while (it.next()) |i| {
            const q = pts[i];
            const dx = q[0] - p[0];
            const dy = q[1] - p[1];
            const dz = q[2] - p[2];
            if (dx * dx + dy * dy + dz * dz <= 4.0) try out.append(allocator, i);
        }
        std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
        try testing.expectEqualSlices(u32, expected, out.items);
    }

    // Compact box chooses dense mode.
    var dense_grid = (try AutoGrid.init(allocator, pts[0..200], 2.0)).?;
    defer dense_grid.deinit(allocator);
    try testing.expect(dense_grid == .dense);
}
