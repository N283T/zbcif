//! Cross-architecture SIMD utilities (WASM-safe).
//!
//! Provenance:
//! - Base: `zsasa/src/simd.zig @ 5802283`.
//! - Keeps domain-neutral primitives (`cpu_features`, `optimal_vector_width`,
//!   `boolMaskToInt`, `DistanceSquaredBatch`, `WithinDistanceMask`, `IsPointBuriedBatch`,
//!   `fastAcos`, `fastAtan2`, and their `Gen` variants). Tool-specific kernels
//!   (Lee-Richards slice math, DSSP H-bond reciprocals) belong in their tools.

const std = @import("std");
const builtin = @import("builtin");

pub fn Vec3Gen(comptime T: type) type {
    return struct { x: T, y: T, z: T };
}
pub const Vec3 = Vec3Gen(f64);
pub const Vec3f32 = Vec3Gen(f32);

pub fn Epsilon(comptime T: type) type {
    return struct {
        pub const default: T = if (T == f32) 1e-6 else 1e-10;
        pub const trig: T = if (T == f32) 1e-7 else 1e-10;
    };
}

/// Compile-time CPU feature detection honoring `-Dcpu=...` target overrides.
pub const cpu_features = struct {
    pub const has_avx512f = if (builtin.target.cpu.arch == .x86_64)
        std.Target.x86.featureSetHas(builtin.target.cpu.features, .avx512f)
    else
        false;

    pub const has_avx2 = if (builtin.target.cpu.arch == .x86_64)
        std.Target.x86.featureSetHas(builtin.target.cpu.features, .avx2)
    else
        false;

    pub const has_neon = builtin.target.cpu.arch == .aarch64;

    pub const has_wasm_simd = if (builtin.target.cpu.arch == .wasm32 or builtin.target.cpu.arch == .wasm64)
        std.Target.wasm.featureSetHas(builtin.target.cpu.features, .simd128)
    else
        false;
};

pub const optimal_vector_width = struct {
    pub const f32_width: comptime_int = if (cpu_features.has_avx512f) 16 else if (cpu_features.has_avx2 or cpu_features.has_neon) 8 else 4;
    pub const f64_width: comptime_int = if (cpu_features.has_avx512f) 8 else if (cpu_features.has_avx2) 4 else 2;
};

/// Cross-backend safe conversion of `@Vector(N, bool)` to a packed `uN` bitmask.
///
/// Works around Zig 0.16+/0.17 `@Vector(N, bool)` target-defined bit layout and
/// self-hosted x86_64 backend padding-bit bugs caught in `zsasa` CI.
pub inline fn boolMaskToInt(comptime N: comptime_int, v: @Vector(N, bool)) @Int(.unsigned, N) {
    if (builtin.zig_backend == .stage2_llvm) {
        return @bitCast(@as(@Vector(N, u1), @intFromBool(v)));
    }
    const Mask = @Int(.unsigned, N);
    var mask: Mask = 0;
    inline for (0..N) |i| {
        if (v[i]) mask |= @as(Mask, 1) << i;
    }
    return mask;
}

/// SIMD batch squared-distance calculation: `dx² + dy² + dz²` from `point` to `N` positions.
pub fn DistanceSquaredBatch(comptime T: type, comptime N: usize) type {
    const Vec = Vec3Gen(T);
    return struct {
        pub fn compute(point: Vec, positions: [N]Vec) [N]T {
            const px: @Vector(N, T) = @splat(point.x);
            const py: @Vector(N, T) = @splat(point.y);
            const pz: @Vector(N, T) = @splat(point.z);

            var ox: @Vector(N, T) = undefined;
            var oy: @Vector(N, T) = undefined;
            var oz: @Vector(N, T) = undefined;
            inline for (0..N) |i| {
                ox[i] = positions[i].x;
                oy[i] = positions[i].y;
                oz[i] = positions[i].z;
            }

            const dx = px - ox;
            const dy = py - oy;
            const dz = pz - oz;
            return dx * dx + dy * dy + dz * dz;
        }
    };
}

/// Bitmask where bit `i` is set iff `dist_sq(point, positions[i]) <= threshold_sq`.
pub fn WithinDistanceMask(comptime T: type, comptime N: usize) type {
    const Vec = Vec3Gen(T);
    return struct {
        pub fn compute(point: Vec, positions: [N]Vec, threshold_sq: T) @Int(.unsigned, N) {
            const dist_v: @Vector(N, T) = DistanceSquaredBatch(T, N).compute(point, positions);
            const thresh_v: @Vector(N, T) = @splat(threshold_sq);
            return boolMaskToInt(N, dist_v <= thresh_v);
        }
    };
}

/// Returns true iff `dist_sq(point, positions[i]) < radii_sq[i]` for any `i`.
pub fn IsPointBuriedBatch(comptime T: type, comptime N: usize) type {
    const Vec = Vec3Gen(T);
    return struct {
        pub fn compute(point: Vec, positions: [N]Vec, radii_sq: [N]T) bool {
            const dist_v: @Vector(N, T) = DistanceSquaredBatch(T, N).compute(point, positions);
            const radii_v: @Vector(N, T) = radii_sq;
            return @reduce(.Or, dist_v < radii_v);
        }
    };
}

pub const distanceSquaredBatch4 = DistanceSquaredBatch(f64, 4).compute;
pub const distanceSquaredBatch8 = DistanceSquaredBatch(f64, 8).compute;
pub const distanceSquaredBatch16 = DistanceSquaredBatch(f64, 16).compute;

pub const withinDistanceMask4 = WithinDistanceMask(f64, 4).compute;
pub const withinDistanceMask8 = WithinDistanceMask(f64, 8).compute;

pub const isPointBuriedBatch4 = IsPointBuriedBatch(f64, 4).compute;
pub const isPointBuriedBatch8 = IsPointBuriedBatch(f64, 8).compute;
pub const isPointBuriedBatch16 = IsPointBuriedBatch(f64, 16).compute;

/// Fast approximate `acos(x)` (Abramowitz & Stegun 4.4.46, 4-term).
/// Max error over `[-1, 1]`: 0.0042 rad (0.24 deg).
pub fn fastAcosGen(comptime T: type) type {
    return struct {
        pub fn compute(x: T) T {
            const clamped = std.math.clamp(x, -1.0, 1.0);
            const abs_x = @abs(clamped);
            const a0: T = 1.5707963267948966;
            const a1: T = -0.2145988016038123;
            const a2: T = 0.0889789874093553;
            const a3: T = -0.0501743046129726;
            const result = @sqrt(1.0 - abs_x) * (a0 + abs_x * (a1 + abs_x * (a2 + abs_x * a3)));
            return if (clamped < 0) std.math.pi - result else result;
        }
    };
}

/// Fast approximate `atan2(y, x)` (Abramowitz & Stegun 4.4.49, 3-term).
/// Max error: 0.064 rad (3.7 deg) on diagonals `|y| = |x|`.
pub fn fastAtan2Gen(comptime T: type) type {
    return struct {
        pub fn compute(y: T, x: T) T {
            const abs_x = @abs(x);
            const abs_y = @abs(y);
            const eps = Epsilon(T).trig;
            if (abs_x < eps and abs_y < eps) return 0.0;

            const swap = abs_y > abs_x;
            const ratio = if (swap) abs_x / abs_y else abs_y / abs_x;
            const c0: T = 0.9998660373;
            const c1: T = -0.3302994844;
            const c2: T = 0.1801410321;
            const r2 = ratio * ratio;
            var atan_r = ratio * (c0 + r2 * (c1 + r2 * c2));

            const half_pi: T = @as(T, std.math.pi) / 2.0;
            const pi: T = std.math.pi;
            if (swap) atan_r = half_pi - atan_r;
            if (x < 0) atan_r = pi - atan_r;
            if (y < 0) atan_r = -atan_r;
            return atan_r;
        }
    };
}

pub const fastAcos = fastAcosGen(f64).compute;
pub const fastAtan2 = fastAtan2Gen(f64).compute;

test "DistanceSquaredBatch, WithinDistanceMask, IsPointBuriedBatch across f32/f64 and widths 4/8/16" {
    inline for (.{ f32, f64 }) |T| {
        inline for (.{ 4, 8, 16 }) |N| {
            const Vec = Vec3Gen(T);
            var pts: [N]Vec = undefined;
            var radii_sq: [N]T = undefined;
            for (0..N) |i| {
                const f: T = @floatFromInt(i);
                pts[i] = .{ .x = f, .y = 0, .z = 0 };
                radii_sq[i] = 0.25;
            }
            const d = DistanceSquaredBatch(T, N).compute(.{ .x = 0, .y = 0, .z = 0 }, pts);
            for (0..N) |i| {
                const f: T = @floatFromInt(i);
                try std.testing.expectApproxEqAbs(f * f, d[i], 1e-5);
            }
            const mask = WithinDistanceMask(T, N).compute(.{ .x = 0, .y = 0, .z = 0 }, pts, 4.0);
            try std.testing.expectEqual(@as(@Int(.unsigned, N), 0b111), mask);
            try std.testing.expect(IsPointBuriedBatch(T, N).compute(.{ .x = 0.1, .y = 0, .z = 0 }, pts, radii_sq));
            try std.testing.expect(!IsPointBuriedBatch(T, N).compute(.{ .x = 100.0, .y = 0, .z = 0 }, pts, radii_sq));
        }
    }
}

test "fastAcos and fastAtan2 stay within documented error bounds" {
    var i: usize = 0;
    while (i <= 200) : (i += 1) {
        const x = -1.0 + 2.0 * @as(f64, @floatFromInt(i)) / 200.0;
        try std.testing.expectApproxEqAbs(std.math.acos(x), fastAcos(x), 0.0045);
    }
    try std.testing.expectApproxEqAbs(std.math.atan2(@as(f64, 1.0), 2.0), fastAtan2(1.0, 2.0), 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), fastAtan2(0.0, 0.0), 1e-12);
}
