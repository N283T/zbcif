const std = @import("std");
const model = @import("zbiokit_bcif").document;
const profile = @import("zaf_profile.zig");

pub const Predictor = enum { raw, axis_delta, axis_delta2 };

/// Denominator used by the fixed-point paired-chain rigid predictor. Rotation
/// matrix entries are signed integers representing `entry / rigid_q`.
pub const rigid_q: i64 = 1000;

pub const RigidTransform = struct {
    rotation: [3][3]i16,
    translation: [3]i64,
};

/// Complete predictor payload for two atom-corresponding chains. `bytes`
/// contains the fixed-point transform followed by interleaved A/B residuals;
/// `axis_delta_bytes` is the exact byte count of the current flat axis-delta
/// stream for the same A-then-B coordinates and can be used for codec choice.
pub const RigidEncoded = struct {
    transform: RigidTransform,
    pair_count: usize,
    axis_delta_bytes: usize,
    bytes: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *RigidEncoded) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

pub const Encoded = struct {
    scale: u64,
    atom_count: usize,
    bytes: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Encoded) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// Encode only the exact scaled coordinate integers for predictor benchmarks.
/// This is not the ZAF container or a stable wire format.
pub fn encode(allocator: std.mem.Allocator, document: model.Document, predictor: Predictor) !Encoded {
    if (document.blocks.len != 1) return error.InvalidProfile;
    const atom_site = document.blocks[0].category("atom_site") orelse return error.InvalidProfile;
    const x = atom_site.column("Cartn_x") orelse return error.InvalidProfile;
    const y = atom_site.column("Cartn_y") orelse return error.InvalidProfile;
    const z = atom_site.column("Cartn_z") orelse return error.InvalidProfile;
    const columns = [_]model.Column{ x, y, z };

    var places: u8 = 0;
    for (0..atom_site.rowCount()) |row| {
        for (columns) |column| {
            const parsed = profile.parsePlainDecimal(column.values[row].text) orelse return error.InvalidCoordinate;
            places = @max(places, parsed.places);
        }
    }
    const scale = profile.pow10(places) orelse return error.CoordinateOverflow;

    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var previous: [3]i64 = @splat(0);
    var previous_delta: [3]i64 = @splat(0);
    var initialized: [3]bool = @splat(false);
    for (0..atom_site.rowCount()) |row| {
        for (columns, 0..) |column, axis| {
            const parsed = profile.parsePlainDecimal(column.values[row].text).?;
            const multiplier = profile.pow10(places - parsed.places) orelse return error.CoordinateOverflow;
            const scaled = std.math.mul(i64, parsed.coefficient, @intCast(multiplier)) catch
                return error.CoordinateOverflow;
            var residual = scaled;
            if (initialized[axis]) {
                const delta = std.math.sub(i64, scaled, previous[axis]) catch return error.CoordinateOverflow;
                residual = switch (predictor) {
                    .raw => scaled,
                    .axis_delta => delta,
                    .axis_delta2 => std.math.sub(i64, delta, previous_delta[axis]) catch
                        return error.CoordinateOverflow,
                };
                previous_delta[axis] = delta;
            } else {
                initialized[axis] = true;
            }
            try appendSignedVarint(allocator, &output, residual);
            previous[axis] = scaled;
        }
    }
    return .{
        .scale = scale,
        .atom_count = atom_site.rowCount(),
        .bytes = try output.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

pub fn decode(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    atom_count: usize,
    predictor: Predictor,
) ![][3]i64 {
    const coordinates = try allocator.alloc([3]i64, atom_count);
    errdefer allocator.free(coordinates);
    var offset: usize = 0;
    var previous: [3]i64 = @splat(0);
    var previous_delta: [3]i64 = @splat(0);
    var initialized: [3]bool = @splat(false);
    for (coordinates) |*coordinate| {
        for (0..3) |axis| {
            const residual = try readSignedVarint(bytes, &offset);
            var scaled = residual;
            if (initialized[axis]) {
                scaled = switch (predictor) {
                    .raw => residual,
                    .axis_delta => std.math.add(i64, previous[axis], residual) catch
                        return error.CoordinateOverflow,
                    .axis_delta2 => blk: {
                        const delta = std.math.add(i64, previous_delta[axis], residual) catch
                            return error.CoordinateOverflow;
                        previous_delta[axis] = delta;
                        break :blk std.math.add(i64, previous[axis], delta) catch
                            return error.CoordinateOverflow;
                    },
                };
                if (predictor == .axis_delta)
                    previous_delta[axis] = residual;
            } else {
                initialized[axis] = true;
            }
            coordinate[axis] = scaled;
            previous[axis] = scaled;
        }
    }
    if (offset != bytes.len) return error.TrailingCoordinateData;
    return coordinates;
}

/// Encode two chains with identical atom topology using a deterministic
/// fixed-point rigid predictor.
///
/// The fitting procedure is deliberately fully specified and affects only
/// compression, never reconstructed values:
///
/// 1. Centroids and the 3x3 A-to-B cross-covariance are accumulated in atom
///    order using IEEE-754 f64 operations.
/// 2. Horn's symmetric 4x4 quaternion matrix is diagonalized by 64 fixed
///    cyclic Jacobi sweeps, with a fixed pair order and tie rules.
/// 3. The largest eigenvector gives the right-handed Kabsch rotation; its
///    entries are rounded to the nearest 1/1000, with halves away from zero.
/// 4. Translation is the rounded integer mean of `B - round(R*A)`.
///
/// A degenerate fit selects the identity rotation. The decoder performs no
/// floating-point operations. A is axis-delta encoded. For each corresponding
/// B atom, the exact prediction error is encoded directly for atom zero and as
/// an error delta thereafter. Values are interleaved by atom so an
/// allocation-free validator can reconstruct and check both chains in one
/// pass. Any intermediate i64 overflow rejects this candidate; callers should
/// then use the ordinary axis-delta codec.
pub fn encodeRigidPairs(
    allocator: std.mem.Allocator,
    reference: []const [3]i64,
    target: []const [3]i64,
) !RigidEncoded {
    if (reference.len == 0 or reference.len != target.len) return error.InvalidCoordinatePairs;
    const transform = try fitRigidTransform(reference, target);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try appendRigidTransform(allocator, &output, transform);

    var previous_a: [3]i64 = @splat(0);
    var previous_error: [3]i64 = @splat(0);
    for (reference, target, 0..) |a, b, atom_index| {
        const prediction = try rigidPrediction(transform, a);
        for (0..3) |axis| {
            const a_residual = if (atom_index == 0)
                a[axis]
            else
                std.math.sub(i64, a[axis], previous_a[axis]) catch
                    return error.CoordinateOverflow;
            try appendSignedVarint(allocator, &output, a_residual);
        }
        for (0..3) |axis| {
            const prediction_error = std.math.sub(i64, b[axis], prediction[axis]) catch
                return error.CoordinateOverflow;
            const error_residual = if (atom_index == 0)
                prediction_error
            else
                std.math.sub(i64, prediction_error, previous_error[axis]) catch
                    return error.CoordinateOverflow;
            try appendSignedVarint(allocator, &output, error_residual);
            previous_error[axis] = prediction_error;
        }
        previous_a = a;
    }

    return .{
        .transform = transform,
        .pair_count = reference.len,
        .axis_delta_bytes = try axisDeltaPairByteLength(reference, target),
        .bytes = try output.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Container-facing name for the paired-chain encoder.
pub fn encodePairedRigid(
    allocator: std.mem.Allocator,
    reference: []const [3]i64,
    target: []const [3]i64,
) !RigidEncoded {
    return encodeRigidPairs(allocator, reference, target);
}

/// Decode a complete fixed-point rigid-pair payload. The returned slice is in
/// ordinary flat atom order: every reference-chain atom followed by every
/// target-chain atom.
pub fn decodeRigidPairs(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    pair_count: usize,
) ![][3]i64 {
    if (pair_count == 0) return error.InvalidCoordinatePairs;
    const total_count = std.math.mul(usize, pair_count, 2) catch
        return error.CoordinateOverflow;
    const coordinates = try allocator.alloc([3]i64, total_count);
    errdefer allocator.free(coordinates);
    _ = try processRigidPairs(bytes, pair_count, coordinates);
    return coordinates;
}

/// Container-facing name for the paired-chain decoder. Kept separate from the
/// descriptive `decodeRigidPairs` name so the ZAF wire predictor terminology
/// remains explicit at its call sites.
pub fn decodePairedRigid(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    pair_count: usize,
) ![][3]i64 {
    return decodeRigidPairs(allocator, bytes, pair_count);
}

/// Allocation-free validation path for standalone/core scanners. It executes
/// exactly the same integer state machine and overflow checks as the allocating
/// decoder.
pub fn validateRigidPairs(bytes: []const u8, pair_count: usize) !RigidTransform {
    if (pair_count == 0) return error.InvalidCoordinatePairs;
    return processRigidPairs(bytes, pair_count, null);
}

/// Allocation-free container scanner entry point. The fitted transform is an
/// encoding detail, so validation deliberately exposes only success/failure.
pub fn validatePairedRigid(bytes: []const u8, pair_count: usize) !void {
    _ = try validateRigidPairs(bytes, pair_count);
}

fn processRigidPairs(
    bytes: []const u8,
    pair_count: usize,
    output: ?[][3]i64,
) !RigidTransform {
    const total_count = std.math.mul(usize, pair_count, 2) catch
        return error.CoordinateOverflow;
    if (output) |coordinates| {
        if (coordinates.len != total_count) return error.InvalidCoordinatePairs;
    }
    var offset: usize = 0;
    const transform = try readRigidTransform(bytes, &offset);
    var previous_a: [3]i64 = @splat(0);
    var previous_error: [3]i64 = @splat(0);
    for (0..pair_count) |atom_index| {
        var a: [3]i64 = undefined;
        for (0..3) |axis| {
            const residual = try readSignedVarint(bytes, &offset);
            a[axis] = if (atom_index == 0)
                residual
            else
                std.math.add(i64, previous_a[axis], residual) catch
                    return error.CoordinateOverflow;
        }
        const prediction = try rigidPrediction(transform, a);
        var b: [3]i64 = undefined;
        for (0..3) |axis| {
            const residual = try readSignedVarint(bytes, &offset);
            const prediction_error = if (atom_index == 0)
                residual
            else
                std.math.add(i64, previous_error[axis], residual) catch
                    return error.CoordinateOverflow;
            b[axis] = std.math.add(i64, prediction[axis], prediction_error) catch
                return error.CoordinateOverflow;
            previous_error[axis] = prediction_error;
        }
        if (output) |coordinates| {
            coordinates[atom_index] = a;
            coordinates[pair_count + atom_index] = b;
        }
        previous_a = a;
    }
    if (offset != bytes.len) return error.TrailingCoordinateData;
    return transform;
}

/// Exact byte count of the current axis-delta stream for flat A-then-B order.
pub fn axisDeltaPairByteLength(reference: []const [3]i64, target: []const [3]i64) !usize {
    if (reference.len == 0 or reference.len != target.len) return error.InvalidCoordinatePairs;
    var result: usize = 0;
    var previous: [3]i64 = @splat(0);
    var first = true;
    for ([_][]const [3]i64{ reference, target }) |chain| {
        for (chain) |coordinate| {
            for (0..3) |axis| {
                const residual = if (first)
                    coordinate[axis]
                else
                    std.math.sub(i64, coordinate[axis], previous[axis]) catch
                        return error.CoordinateOverflow;
                result = std.math.add(usize, result, signedVarintLength(residual)) catch
                    return error.CoordinateOverflow;
            }
            previous = coordinate;
            first = false;
        }
    }
    return result;
}

fn appendRigidTransform(
    allocator: std.mem.Allocator,
    output: *std.ArrayList(u8),
    transform: RigidTransform,
) !void {
    for (transform.rotation) |row| {
        for (row) |entry| {
            const bits: u16 = @bitCast(entry);
            try output.append(allocator, @truncate(bits));
            try output.append(allocator, @truncate(bits >> 8));
        }
    }
    for (transform.translation) |entry| try appendSignedVarint(allocator, output, entry);
}

fn readRigidTransform(bytes: []const u8, offset: *usize) !RigidTransform {
    var transform: RigidTransform = undefined;
    for (&transform.rotation) |*row| {
        for (row) |*entry| {
            if (bytes.len -| offset.* < 2) return error.TruncatedCoordinateData;
            const bits = @as(u16, bytes[offset.*]) | (@as(u16, bytes[offset.* + 1]) << 8);
            offset.* += 2;
            entry.* = @bitCast(bits);
            if (entry.* < -rigid_q or entry.* > rigid_q)
                return error.InvalidRigidTransform;
        }
    }
    for (&transform.translation) |*entry| entry.* = try readSignedVarint(bytes, offset);
    return transform;
}

fn rigidPrediction(transform: RigidTransform, coordinate: [3]i64) ![3]i64 {
    var result: [3]i64 = undefined;
    for (transform.rotation, 0..) |row, output_axis| {
        var numerator: i128 = 0;
        for (row, coordinate) |entry, value| {
            numerator = std.math.add(
                i128,
                numerator,
                @as(i128, entry) * @as(i128, value),
            ) catch return error.CoordinateOverflow;
        }
        const rotated = try castI64(try roundDivWide(numerator, rigid_q));
        result[output_axis] = std.math.add(i64, rotated, transform.translation[output_axis]) catch
            return error.CoordinateOverflow;
    }
    return result;
}

fn fitRigidTransform(reference: []const [3]i64, target: []const [3]i64) !RigidTransform {
    const rotation = kabschRotation(reference, target) orelse identityRotation();

    var transform = RigidTransform{ .rotation = rotation, .translation = @splat(0) };
    var translation_sum: [3]i128 = @splat(0);
    for (reference, target) |a, b| {
        const predicted = try rigidPrediction(transform, a);
        for (0..3) |axis| {
            const difference = @as(i128, b[axis]) - @as(i128, predicted[axis]);
            translation_sum[axis] = std.math.add(i128, translation_sum[axis], difference) catch
                return error.CoordinateOverflow;
        }
    }
    for (0..3) |axis| {
        transform.translation[axis] = try castI64(try roundDivWide(translation_sum[axis], reference.len));
    }
    return transform;
}

fn kabschRotation(reference: []const [3]i64, target: []const [3]i64) ?[3][3]i16 {
    if (reference.len < 3 or reference.len != target.len) return null;
    var center_a: [3]f64 = @splat(0);
    var center_b: [3]f64 = @splat(0);
    for (reference, target) |a, b| {
        for (0..3) |axis| {
            center_a[axis] += @floatFromInt(a[axis]);
            center_b[axis] += @floatFromInt(b[axis]);
        }
    }
    const count: f64 = @floatFromInt(reference.len);
    for (0..3) |axis| {
        center_a[axis] /= count;
        center_b[axis] /= count;
    }

    var covariance: [3][3]f64 = @splat(@splat(0));
    for (reference, target) |a, b| {
        for (0..3) |left| {
            const av = @as(f64, @floatFromInt(a[left])) - center_a[left];
            for (0..3) |right| {
                const bv = @as(f64, @floatFromInt(b[right])) - center_b[right];
                covariance[left][right] += av * bv;
            }
        }
    }
    for (covariance) |row| for (row) |value| {
        if (!std.math.isFinite(value)) return null;
    };

    const xx = covariance[0][0];
    const xy = covariance[0][1];
    const xz = covariance[0][2];
    const yx = covariance[1][0];
    const yy = covariance[1][1];
    const yz = covariance[1][2];
    const zx = covariance[2][0];
    const zy = covariance[2][1];
    const zz = covariance[2][2];
    var horn = [4][4]f64{
        .{ xx + yy + zz, yz - zy, zx - xz, xy - yx },
        .{ yz - zy, xx - yy - zz, xy + yx, zx + xz },
        .{ zx - xz, xy + yx, -xx + yy - zz, yz + zy },
        .{ xy - yx, zx + xz, yz + zy, -xx - yy + zz },
    };
    var eigenvectors = [4][4]f64{
        .{ 1, 0, 0, 0 },
        .{ 0, 1, 0, 0 },
        .{ 0, 0, 1, 0 },
        .{ 0, 0, 0, 1 },
    };
    jacobiEigen4(&horn, &eigenvectors);
    var largest: usize = 0;
    for (1..4) |index| if (horn[index][index] > horn[largest][largest]) {
        largest = index;
    };
    var quaternion: [4]f64 = undefined;
    var norm_squared: f64 = 0;
    for (0..4) |row| {
        quaternion[row] = eigenvectors[row][largest];
        norm_squared += quaternion[row] * quaternion[row];
    }
    if (!(norm_squared > 0) or !std.math.isFinite(norm_squared)) return null;
    const inverse_norm = 1.0 / @sqrt(norm_squared);
    for (&quaternion) |*value| value.* *= inverse_norm;
    for (quaternion) |value| {
        if (value == 0) continue;
        if (value < 0) {
            for (&quaternion) |*entry| entry.* = -entry.*;
        }
        break;
    }
    const w = quaternion[0];
    const x = quaternion[1];
    const y = quaternion[2];
    const z = quaternion[3];
    const rotation = [3][3]f64{
        .{ 1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w) },
        .{ 2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w) },
        .{ 2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y) },
    };
    var quantized: [3][3]i16 = undefined;
    for (rotation, 0..) |row, row_index| for (row, 0..) |value, column| {
        quantized[row_index][column] = quantizeRotation(value);
    };
    return quantized;
}

fn jacobiEigen4(matrix: *[4][4]f64, vectors: *[4][4]f64) void {
    const pairs = [_][2]usize{ .{ 0, 1 }, .{ 0, 2 }, .{ 0, 3 }, .{ 1, 2 }, .{ 1, 3 }, .{ 2, 3 } };
    for (0..64) |_| {
        for (pairs) |pair| {
            const p = pair[0];
            const q = pair[1];
            const off = matrix[p][q];
            if (off == 0) continue;
            const tau = (matrix[q][q] - matrix[p][p]) / (2 * off);
            const tangent = if (tau >= 0)
                1.0 / (tau + @sqrt(1 + tau * tau))
            else
                -1.0 / (-tau + @sqrt(1 + tau * tau));
            const cosine = 1.0 / @sqrt(1 + tangent * tangent);
            const sine = tangent * cosine;
            const app = matrix[p][p];
            const aqq = matrix[q][q];
            matrix[p][p] = app - tangent * off;
            matrix[q][q] = aqq + tangent * off;
            matrix[p][q] = 0;
            matrix[q][p] = 0;
            for (0..4) |index| {
                if (index == p or index == q) continue;
                const aip = matrix[index][p];
                const aiq = matrix[index][q];
                matrix[index][p] = cosine * aip - sine * aiq;
                matrix[p][index] = matrix[index][p];
                matrix[index][q] = sine * aip + cosine * aiq;
                matrix[q][index] = matrix[index][q];
            }
            for (0..4) |row| {
                const vip = vectors[row][p];
                const viq = vectors[row][q];
                vectors[row][p] = cosine * vip - sine * viq;
                vectors[row][q] = sine * vip + cosine * viq;
            }
        }
    }
}

fn identityRotation() [3][3]i16 {
    return .{
        .{ rigid_q, 0, 0 },
        .{ 0, rigid_q, 0 },
        .{ 0, 0, rigid_q },
    };
}

fn quantizeRotation(value: f64) i16 {
    const scaled = value * @as(f64, @floatFromInt(rigid_q));
    const rounded = if (scaled >= 0) @floor(scaled + 0.5) else @ceil(scaled - 0.5);
    const clamped = @max(-@as(f64, @floatFromInt(rigid_q)), @min(@as(f64, @floatFromInt(rigid_q)), rounded));
    return @intFromFloat(clamped);
}

fn roundDivWide(numerator: i128, denominator_input: anytype) !i128 {
    const denominator: i128 = @intCast(denominator_input);
    std.debug.assert(denominator > 0);
    const half = @divTrunc(denominator, 2);
    const adjusted = if (numerator >= 0)
        std.math.add(i128, numerator, half) catch return error.CoordinateOverflow
    else
        std.math.sub(i128, numerator, half) catch return error.CoordinateOverflow;
    return @divTrunc(adjusted, denominator);
}

fn castI64(value: i128) !i64 {
    return std.math.cast(i64, value) orelse error.CoordinateOverflow;
}

fn signedVarintLength(value: i64) usize {
    var encoded: u64 = if (value >= 0)
        @as(u64, @intCast(value)) * 2
    else
        @as(u64, @intCast(-(value + 1))) * 2 + 1;
    var length: usize = 1;
    while (encoded >= 128) : (encoded >>= 7) length += 1;
    return length;
}

fn appendSignedVarint(allocator: std.mem.Allocator, output: *std.ArrayList(u8), value: i64) !void {
    var encoded: u64 = if (value >= 0)
        @as(u64, @intCast(value)) * 2
    else
        @as(u64, @intCast(-(value + 1))) * 2 + 1;
    while (encoded >= 128) {
        try output.append(allocator, @as(u8, @truncate(encoded)) | 0x80);
        encoded >>= 7;
    }
    try output.append(allocator, @intCast(encoded));
}

fn readSignedVarint(bytes: []const u8, offset: *usize) !i64 {
    var encoded: u64 = 0;
    var shift: u6 = 0;
    var byte_count: usize = 0;
    while (true) {
        if (offset.* >= bytes.len) return error.TruncatedCoordinateData;
        const byte = bytes[offset.*];
        offset.* += 1;
        byte_count += 1;
        if (shift == 63 and byte > 1) return error.CoordinateOverflow;
        encoded |= @as(u64, byte & 0x7f) << shift;
        if (byte & 0x80 == 0) {
            if (byte_count > 1 and byte == 0) return error.NonCanonicalCoordinateVarint;
            break;
        }
        if (shift >= 63) return error.CoordinateOverflow;
        shift += 7;
    }
    if (encoded & 1 == 0) return @intCast(encoded >> 1);
    const magnitude = encoded >> 1;
    return -@as(i64, @intCast(magnitude)) - 1;
}

test "all coordinate predictors round trip exact scaled integers" {
    const mmcif = @import("mmcif.zig");
    var document = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer document.deinit();
    for (std.enums.values(Predictor)) |predictor| {
        var encoded = try encode(std.testing.allocator, document, predictor);
        defer encoded.deinit();
        const decoded = try decode(std.testing.allocator, encoded.bytes, encoded.atom_count, predictor);
        defer std.testing.allocator.free(decoded);
        try std.testing.expectEqual(@as(u64, 1000), encoded.scale);
        try std.testing.expectEqual([3]i64{ -1200, 0, 2345 }, decoded[0]);
        try std.testing.expectEqual([3]i64{ 1500, 300, 4001 }, decoded[3]);
    }
}

test "signed varints cover the full i64 range and reject trailing data" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try appendSignedVarint(std.testing.allocator, &bytes, std.math.minInt(i64));
    try appendSignedVarint(std.testing.allocator, &bytes, std.math.maxInt(i64));
    var offset: usize = 0;
    try std.testing.expectEqual(std.math.minInt(i64), try readSignedVarint(bytes.items, &offset));
    try std.testing.expectEqual(std.math.maxInt(i64), try readSignedVarint(bytes.items, &offset));
    try std.testing.expectEqual(bytes.items.len, offset);

    try std.testing.expectError(
        error.TrailingCoordinateData,
        decode(std.testing.allocator, &.{ 0, 0, 0, 0 }, 1, .raw),
    );
    var overlong_offset: usize = 0;
    try std.testing.expectError(
        error.NonCanonicalCoordinateVarint,
        readSignedVarint(&.{ 0x80, 0x00 }, &overlong_offset),
    );
}

test "fixed-point rigid pairs are deterministic smaller and exact" {
    const pair_count = 256;
    const reference = try std.testing.allocator.alloc([3]i64, pair_count);
    defer std.testing.allocator.free(reference);
    const target = try std.testing.allocator.alloc([3]i64, pair_count);
    defer std.testing.allocator.free(target);
    for (reference, target, 0..) |*a, *b, index| {
        const x: i64 = @intCast((index % 16) * 137);
        const y: i64 = @intCast((index / 16) * 191);
        const z: i64 = @intCast((index * 37) % 997);
        a.* = .{ x, y, z };
        b.* = .{ -y + 12_345, x - 23_456, z + 34_567 };
    }
    // A local, exactly retained deviation proves that reconstruction does not
    // assume the fitted transform is exact.
    target[73][1] += 7;

    var first = try encodeRigidPairs(std.testing.allocator, reference, target);
    defer first.deinit();
    var second = try encodeRigidPairs(std.testing.allocator, reference, target);
    defer second.deinit();
    try std.testing.expectEqualSlices(u8, first.bytes, second.bytes);
    try std.testing.expect(first.bytes.len < first.axis_delta_bytes);
    try std.testing.expectEqual(
        [3][3]i16{ .{ 0, -rigid_q, 0 }, .{ rigid_q, 0, 0 }, .{ 0, 0, rigid_q } },
        first.transform.rotation,
    );
    try std.testing.expectEqual(first.transform, try validateRigidPairs(first.bytes, pair_count));

    const decoded = try decodeRigidPairs(std.testing.allocator, first.bytes, pair_count);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualSlices([3]i64, reference, decoded[0..pair_count]);
    try std.testing.expectEqualSlices([3]i64, target, decoded[pair_count..]);
}

test "fixed-point rigid decoder rejects malformed and overflowing streams" {
    const transform = RigidTransform{
        .rotation = identityRotation(),
        .translation = @splat(0),
    };
    var canonical: std.ArrayList(u8) = .empty;
    defer canonical.deinit(std.testing.allocator);
    try appendRigidTransform(std.testing.allocator, &canonical, transform);
    for (0..6) |_| try appendSignedVarint(std.testing.allocator, &canonical, 0);

    try std.testing.expectError(
        error.TruncatedCoordinateData,
        decodeRigidPairs(std.testing.allocator, canonical.items[0 .. canonical.items.len - 1], 1),
    );
    try canonical.append(std.testing.allocator, 0);
    try std.testing.expectError(
        error.TrailingCoordinateData,
        decodeRigidPairs(std.testing.allocator, canonical.items, 1),
    );

    var overlong: std.ArrayList(u8) = .empty;
    defer overlong.deinit(std.testing.allocator);
    try appendRigidTransform(std.testing.allocator, &overlong, transform);
    try overlong.appendSlice(std.testing.allocator, &.{ 0x80, 0x00 });
    for (0..5) |_| try appendSignedVarint(std.testing.allocator, &overlong, 0);
    try std.testing.expectError(
        error.NonCanonicalCoordinateVarint,
        decodeRigidPairs(std.testing.allocator, overlong.items, 1),
    );

    var bad_rotation: std.ArrayList(u8) = .empty;
    defer bad_rotation.deinit(std.testing.allocator);
    try appendRigidTransform(std.testing.allocator, &bad_rotation, transform);
    bad_rotation.items[0] = 0xe9; // little-endian 1001
    bad_rotation.items[1] = 0x03;
    for (0..6) |_| try appendSignedVarint(std.testing.allocator, &bad_rotation, 0);
    try std.testing.expectError(
        error.InvalidRigidTransform,
        decodeRigidPairs(std.testing.allocator, bad_rotation.items, 1),
    );

    var prediction_overflow: std.ArrayList(u8) = .empty;
    defer prediction_overflow.deinit(std.testing.allocator);
    const dense_rotation = RigidTransform{
        .rotation = @splat(@splat(rigid_q)),
        .translation = @splat(0),
    };
    try appendRigidTransform(std.testing.allocator, &prediction_overflow, dense_rotation);
    for (0..3) |_| try appendSignedVarint(std.testing.allocator, &prediction_overflow, std.math.maxInt(i64));
    for (0..3) |_| try appendSignedVarint(std.testing.allocator, &prediction_overflow, 0);
    try std.testing.expectError(
        error.CoordinateOverflow,
        decodeRigidPairs(std.testing.allocator, prediction_overflow.items, 1),
    );

    var accumulation_overflow: std.ArrayList(u8) = .empty;
    defer accumulation_overflow.deinit(std.testing.allocator);
    try appendRigidTransform(std.testing.allocator, &accumulation_overflow, transform);
    for (0..3) |_| try appendSignedVarint(std.testing.allocator, &accumulation_overflow, 0);
    try appendSignedVarint(std.testing.allocator, &accumulation_overflow, std.math.maxInt(i64));
    try appendSignedVarint(std.testing.allocator, &accumulation_overflow, 0);
    try appendSignedVarint(std.testing.allocator, &accumulation_overflow, 0);
    for (0..3) |_| try appendSignedVarint(std.testing.allocator, &accumulation_overflow, 0);
    try appendSignedVarint(std.testing.allocator, &accumulation_overflow, 1);
    try appendSignedVarint(std.testing.allocator, &accumulation_overflow, 0);
    try appendSignedVarint(std.testing.allocator, &accumulation_overflow, 0);
    try std.testing.expectError(
        error.CoordinateOverflow,
        decodeRigidPairs(std.testing.allocator, accumulation_overflow.items, 2),
    );
}

test "fixed-point rigid encoder validates pair shape" {
    const one = [_][3]i64{.{ 0, 0, 0 }};
    try std.testing.expectError(
        error.InvalidCoordinatePairs,
        encodeRigidPairs(std.testing.allocator, &.{}, &.{}),
    );
    try std.testing.expectError(
        error.InvalidCoordinatePairs,
        encodeRigidPairs(std.testing.allocator, &one, &.{}),
    );
    try std.testing.expectError(
        error.InvalidCoordinatePairs,
        axisDeltaPairByteLength(&one, &.{}),
    );
}
