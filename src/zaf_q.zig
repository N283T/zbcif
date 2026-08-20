//! Experimental, explicitly lossy ZAF-Q Cartesian grid codec.
//!
//! This module is intentionally independent from the exact ZAF v1 wire. It
//! consumes the same exact decimal-to-scaled-integer coordinates, rounds them
//! onto a rational Angstrom grid with integer arithmetic, and stores the grid
//! indices losslessly. Nothing here changes `zaf.zig` or its coordinate bytes.

const std = @import("std");
const model = @import("document.zig");
const profile = @import("zaf_profile.zig");
const coordinates = @import("zaf_coordinates.zig");

pub const magic = [_]u8{ 'Z', 'Q', 'G', 1 };
pub const max_atom_count: usize = 20_000_000;

pub const ModelShape = enum(u8) {
    monomer = 1,
    homodimer = 2,
    heterodimer = 3,
};

/// Positive rational grid step in Angstroms. Canonical wire values are
/// reduced to lowest terms.
pub const RationalStep = struct {
    numerator: u64,
    denominator: u64,

    pub fn init(numerator: u64, denominator: u64) !RationalStep {
        if (numerator == 0 or denominator == 0) return error.InvalidGridStep;
        const divisor = std.math.gcd(numerator, denominator);
        return .{ .numerator = numerator / divisor, .denominator = denominator / divisor };
    }

    pub fn isCanonical(self: RationalStep) bool {
        return self.numerator != 0 and self.denominator != 0 and
            std.math.gcd(self.numerator, self.denominator) == 1;
    }
};

/// Exact rational error statistics. Every observed error is expressed over
/// `error_denominator = input_scale * step.denominator`. The squared sum uses
/// that denominator squared. Floating-point conversion is only a reporting
/// convenience and never participates in encoding or decoding.
pub const ErrorStats = struct {
    component_count: usize,
    changed_component_count: usize,
    changed_atom_count: usize,
    error_denominator: u256,
    max_abs_error_numerator: u256,
    max_squared_atom_error_numerator: u256,
    sum_abs_error_numerator: u256,
    sum_squared_error_numerator: u256,

    pub fn maxAbsAngstrom(self: ErrorStats) f64 {
        return ratioF64(self.max_abs_error_numerator, self.error_denominator);
    }

    pub fn meanAbsAngstrom(self: ErrorStats) f64 {
        if (self.component_count == 0) return 0;
        return ratioF64(self.sum_abs_error_numerator, self.error_denominator) /
            @as(f64, @floatFromInt(self.component_count));
    }

    pub fn componentRmseAngstrom(self: ErrorStats) f64 {
        if (self.component_count == 0) return 0;
        const squared_denominator = self.error_denominator * self.error_denominator;
        const mean_squared = ratioF64(self.sum_squared_error_numerator, squared_denominator) /
            @as(f64, @floatFromInt(self.component_count));
        return @sqrt(mean_squared);
    }

    /// Conventional coordinate RMSD: square root of the sum of squared XYZ
    /// errors divided by the number of atoms.
    pub fn rmsdAngstrom(self: ErrorStats) f64 {
        if (self.component_count == 0) return 0;
        std.debug.assert(self.component_count % 3 == 0);
        const squared_denominator = self.error_denominator * self.error_denominator;
        const mean_squared = ratioF64(self.sum_squared_error_numerator, squared_denominator) /
            @as(f64, @floatFromInt(self.component_count / 3));
        return @sqrt(mean_squared);
    }

    pub fn maxAtomDisplacementAngstrom(self: ErrorStats) f64 {
        const squared_denominator = self.error_denominator * self.error_denominator;
        return @sqrt(ratioF64(
            self.max_squared_atom_error_numerator,
            squared_denominator,
        ));
    }
};

/// The component-wise theoretical bound is `step / 2`. The Euclidean bound
/// for a 3D atom is `sqrt(3) * step / 2`; its exact square is exposed here.
pub const ErrorBounds = struct {
    component_numerator: u128,
    component_denominator: u128,
    euclidean_squared_numerator: u256,
    euclidean_squared_denominator: u256,

    pub fn componentAngstrom(self: ErrorBounds) f64 {
        return @as(f64, @floatFromInt(self.component_numerator)) /
            @as(f64, @floatFromInt(self.component_denominator));
    }

    pub fn euclideanAngstrom(self: ErrorBounds) f64 {
        return @sqrt(ratioF64(
            self.euclidean_squared_numerator,
            self.euclidean_squared_denominator,
        ));
    }
};

pub fn theoreticalBounds(step: RationalStep) !ErrorBounds {
    if (!step.isCanonical()) return error.NonCanonicalGridStep;
    const component_denominator = std.math.mul(u128, step.denominator, 2) catch
        return error.GridStepOverflow;
    const numerator_squared = std.math.mul(u256, step.numerator, step.numerator) catch
        return error.GridStepOverflow;
    const denominator_squared = std.math.mul(u256, step.denominator, step.denominator) catch
        return error.GridStepOverflow;
    return .{
        .component_numerator = step.numerator,
        .component_denominator = component_denominator,
        .euclidean_squared_numerator = std.math.mul(u256, numerator_squared, 3) catch
            return error.GridStepOverflow,
        .euclidean_squared_denominator = std.math.mul(u256, denominator_squared, 4) catch
            return error.GridStepOverflow,
    };
}

pub const Encoded = struct {
    shape: ModelShape,
    coordinate_places: u8,
    input_scale: u64,
    step: RationalStep,
    atom_count: usize,
    stats: ErrorStats,
    bytes: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Encoded) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

pub const Decoded = struct {
    shape: ModelShape,
    coordinate_places: u8,
    input_scale: u64,
    step: RationalStep,
    grid_coordinates: [][3]i64,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Decoded) void {
        self.allocator.free(self.grid_coordinates);
        self.* = undefined;
    }

    /// Exact rational quantized coordinate in Angstroms.
    pub fn coordinateNumerator(self: Decoded, atom: usize, axis: usize) !i128 {
        if (atom >= self.grid_coordinates.len or axis >= 3) return error.InvalidCoordinateIndex;
        return std.math.mul(
            i128,
            self.grid_coordinates[atom][axis],
            @as(i128, self.step.numerator),
        ) catch error.QuantizedCoordinateOverflow;
    }
};

/// Encode an AF2 standard-amino-acid monomer, homodimer, or heterodimer.
/// Decimal parsing and adaptive input scaling are delegated to the existing
/// exact ZAF coordinate path; the exact ZAF wire itself is not used or changed.
pub fn encodeDocument(
    allocator: std.mem.Allocator,
    document: model.Document,
    step: RationalStep,
) !Encoded {
    if (!step.isCanonical()) return error.NonCanonicalGridStep;
    const report = try profile.analyze(allocator, document);
    if (!report.eligibleForArchive()) return error.IneligibleZafQProfile;
    if (report.atoms == 0 or report.atoms > max_atom_count) return error.ZafQProfileTooLarge;
    const preferred = profile.preferredChainShape(document, report);
    const shape: ModelShape = switch (preferred) {
        .monomer => .monomer,
        .homodimer => .homodimer,
        .heterodimer => .heterodimer,
        .general => return error.UnsupportedZafQShape,
    };

    var exact_stream = try coordinates.encode(allocator, document, .axis_delta);
    defer exact_stream.deinit();
    const exact = try coordinates.decode(
        allocator,
        exact_stream.bytes,
        exact_stream.atom_count,
        .axis_delta,
    );
    defer allocator.free(exact);
    if (exact.len != report.atoms) return error.CoordinateCountMismatch;
    return encodeScaled(
        allocator,
        shape,
        report.coordinate_decimal_places,
        exact_stream.scale,
        exact,
        step,
    );
}

/// Lower-level API for benchmarks and callers that already own exact scaled
/// integers. `input_scale` must equal `10^coordinate_places`.
pub fn encodeScaled(
    allocator: std.mem.Allocator,
    shape: ModelShape,
    coordinate_places: u8,
    input_scale: u64,
    exact: []const [3]i64,
    step: RationalStep,
) !Encoded {
    if (!step.isCanonical()) return error.NonCanonicalGridStep;
    if (exact.len == 0 or exact.len > max_atom_count) return error.InvalidAtomCount;
    const expected_scale = profile.pow10(coordinate_places) orelse
        return error.InvalidCoordinateScale;
    if (expected_scale != input_scale) return error.InvalidCoordinateScale;

    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.appendSlice(allocator, &magic);
    try output.append(allocator, @intFromEnum(shape));
    try output.append(allocator, coordinate_places);
    try appendVaruint(allocator, &output, step.numerator);
    try appendVaruint(allocator, &output, step.denominator);
    try appendVaruint(allocator, &output, exact.len);

    const error_denominator = std.math.mul(u256, input_scale, step.denominator) catch
        return error.GridStepOverflow;
    const component_bound_twice = std.math.mul(u256, input_scale, step.numerator) catch
        return error.GridStepOverflow;
    var stats = ErrorStats{
        .component_count = std.math.mul(usize, exact.len, 3) catch return error.ZafQSizeOverflow,
        .changed_component_count = 0,
        .changed_atom_count = 0,
        .error_denominator = error_denominator,
        .max_abs_error_numerator = 0,
        .max_squared_atom_error_numerator = 0,
        .sum_abs_error_numerator = 0,
        .sum_squared_error_numerator = 0,
    };
    var previous: [3]i64 = @splat(0);
    for (exact, 0..) |coordinate, atom_index| {
        var atom_changed = false;
        var atom_squared_error: u256 = 0;
        for (0..3) |axis| {
            const quantized = try quantizeScaled(
                coordinate[axis],
                input_scale,
                step,
            );
            const residual = if (atom_index == 0)
                quantized
            else
                std.math.sub(i64, quantized, previous[axis]) catch
                    return error.GridIndexOverflow;
            try appendSignedVarint(allocator, &output, residual);
            previous[axis] = quantized;

            const difference = exactDifferenceNumerator(
                coordinate[axis],
                input_scale,
                quantized,
                step,
            );
            const doubled_difference = std.math.mul(u256, difference, 2) catch
                return error.ErrorStatisticOverflow;
            if (doubled_difference > component_bound_twice)
                return error.QuantizationBoundViolation;
            if (difference != 0) {
                stats.changed_component_count += 1;
                atom_changed = true;
            }
            stats.max_abs_error_numerator = @max(stats.max_abs_error_numerator, difference);
            stats.sum_abs_error_numerator = std.math.add(
                u256,
                stats.sum_abs_error_numerator,
                difference,
            ) catch return error.ErrorStatisticOverflow;
            const squared = std.math.mul(u256, difference, difference) catch
                return error.ErrorStatisticOverflow;
            atom_squared_error = std.math.add(u256, atom_squared_error, squared) catch
                return error.ErrorStatisticOverflow;
            stats.sum_squared_error_numerator = std.math.add(
                u256,
                stats.sum_squared_error_numerator,
                squared,
            ) catch return error.ErrorStatisticOverflow;
        }
        if (atom_changed) stats.changed_atom_count += 1;
        stats.max_squared_atom_error_numerator = @max(
            stats.max_squared_atom_error_numerator,
            atom_squared_error,
        );
    }
    const checksum = std.hash.crc.Crc32.hash(output.items);
    try appendU32Le(allocator, &output, checksum);
    return .{
        .shape = shape,
        .coordinate_places = coordinate_places,
        .input_scale = input_scale,
        .step = step,
        .atom_count = exact.len,
        .stats = stats,
        .bytes = try output.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

pub fn decode(allocator: std.mem.Allocator, input: []const u8) !Decoded {
    if (input.len < magic.len + 2 + 3 + 4) return error.TruncatedZafQ;
    if (!std.mem.eql(u8, input[0..magic.len], &magic)) return error.BadZafQMagic;
    const checksum_offset = input.len - 4;
    if (std.hash.crc.Crc32.hash(input[0..checksum_offset]) != readU32Le(input[checksum_offset..]))
        return error.ZafQChecksumMismatch;
    var cursor = Cursor{ .bytes = input[magic.len..checksum_offset] };
    const shape = std.enums.fromInt(ModelShape, try cursor.byte()) orelse
        return error.UnsupportedZafQShape;
    const coordinate_places = try cursor.byte();
    const input_scale = profile.pow10(coordinate_places) orelse
        return error.InvalidCoordinateScale;
    const step = RationalStep{
        .numerator = try cursor.varuint(),
        .denominator = try cursor.varuint(),
    };
    if (!step.isCanonical()) return error.NonCanonicalGridStep;
    const atom_count = try cursor.count();
    if (atom_count == 0 or atom_count > max_atom_count) return error.InvalidAtomCount;
    const minimum_coordinate_bytes = std.math.mul(usize, atom_count, 3) catch
        return error.ZafQSizeOverflow;
    if (minimum_coordinate_bytes > cursor.bytes.len - cursor.offset)
        return error.TruncatedZafQ;
    const grid = try allocator.alloc([3]i64, atom_count);
    errdefer allocator.free(grid);
    var previous: [3]i64 = @splat(0);
    for (grid, 0..) |*coordinate, atom_index| {
        for (0..3) |axis| {
            const residual = try cursor.signedVarint();
            coordinate[axis] = if (atom_index == 0)
                residual
            else
                std.math.add(i64, previous[axis], residual) catch
                    return error.GridIndexOverflow;
        }
        previous = coordinate.*;
    }
    if (cursor.offset != cursor.bytes.len) return error.TrailingZafQData;
    return .{
        .shape = shape,
        .coordinate_places = coordinate_places,
        .input_scale = input_scale,
        .step = step,
        .grid_coordinates = grid,
        .allocator = allocator,
    };
}

/// Round `(scaled / input_scale) / step` to the nearest grid index. Exact
/// half-way values are rounded away from zero. This rule is canonical and uses
/// integer arithmetic only.
pub fn quantizeScaled(scaled: i64, input_scale: u64, step: RationalStep) !i64 {
    if (input_scale == 0) return error.InvalidCoordinateScale;
    if (!step.isCanonical()) return error.NonCanonicalGridStep;
    const numerator = std.math.mul(i256, scaled, @as(i256, step.denominator)) catch
        return error.GridIndexOverflow;
    const denominator = std.math.mul(u256, input_scale, step.numerator) catch
        return error.GridStepOverflow;
    const rounded = try roundRatioAway(numerator, denominator);
    return std.math.cast(i64, rounded) orelse error.GridIndexOverflow;
}

fn exactDifferenceNumerator(
    scaled: i64,
    input_scale: u64,
    grid_index: i64,
    step: RationalStep,
) u256 {
    const exact_part = @as(i256, scaled) * @as(i256, step.denominator);
    const grid_part = @as(i256, grid_index) * @as(i256, step.numerator) *
        @as(i256, input_scale);
    const difference = exact_part - grid_part;
    return @intCast(if (difference < 0) -difference else difference);
}

fn roundRatioAway(numerator: i256, denominator: u256) !i256 {
    if (denominator == 0 or denominator > std.math.maxInt(i256))
        return error.GridStepOverflow;
    const signed_denominator: i256 = @intCast(denominator);
    var quotient = @divTrunc(numerator, signed_denominator);
    const remainder = @rem(numerator, signed_denominator);
    const magnitude: u256 = @intCast(if (remainder < 0) -remainder else remainder);
    const doubled = std.math.mul(u256, magnitude, 2) catch return error.GridStepOverflow;
    if (doubled >= denominator and remainder != 0) {
        quotient = std.math.add(i256, quotient, if (numerator < 0) -1 else 1) catch
            return error.GridIndexOverflow;
    }
    return quotient;
}

fn ratioF64(numerator: u256, denominator: u256) f64 {
    return u256ToF64(numerator) / u256ToF64(denominator);
}

fn u256ToF64(value: u256) f64 {
    const radix = 18_446_744_073_709_551_616.0; // 2^64
    var result: f64 = 0;
    inline for (0..4) |reverse_index| {
        const index = 3 - reverse_index;
        const limb: u64 = @truncate(value >> @intCast(index * 64));
        result = result * radix + @as(f64, @floatFromInt(limb));
    }
    return result;
}

fn appendVaruint(allocator: std.mem.Allocator, output: *std.ArrayList(u8), value_input: anytype) !void {
    var value: u64 = std.math.cast(u64, value_input) orelse return error.ZafQSizeOverflow;
    while (value >= 128) {
        try output.append(allocator, @as(u8, @truncate(value)) | 0x80);
        value >>= 7;
    }
    try output.append(allocator, @intCast(value));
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

fn appendU32Le(allocator: std.mem.Allocator, output: *std.ArrayList(u8), value: u32) !void {
    inline for (0..4) |index|
        try output.append(allocator, @truncate(value >> @intCast(index * 8)));
}

fn readU32Le(bytes: []const u8) u32 {
    return @as(u32, bytes[0]) |
        (@as(u32, bytes[1]) << 8) |
        (@as(u32, bytes[2]) << 16) |
        (@as(u32, bytes[3]) << 24);
}

const Cursor = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn byte(self: *Cursor) !u8 {
        if (self.offset >= self.bytes.len) return error.TruncatedZafQ;
        defer self.offset += 1;
        return self.bytes[self.offset];
    }

    fn varuint(self: *Cursor) !u64 {
        var result: u64 = 0;
        var shift: u6 = 0;
        var count_bytes: usize = 0;
        while (true) {
            const current = try self.byte();
            count_bytes += 1;
            if (shift == 63 and current > 1) return error.ZafQIntegerOverflow;
            result |= @as(u64, current & 0x7f) << shift;
            if (current & 0x80 == 0) {
                if (count_bytes > 1 and current == 0) return error.NonCanonicalZafQVarint;
                return result;
            }
            if (shift >= 63) return error.ZafQIntegerOverflow;
            shift += 7;
        }
    }

    fn count(self: *Cursor) !usize {
        return std.math.cast(usize, try self.varuint()) orelse error.ZafQSizeOverflow;
    }

    fn signedVarint(self: *Cursor) !i64 {
        const encoded = try self.varuint();
        if (encoded & 1 == 0) return @intCast(encoded >> 1);
        return -@as(i64, @intCast(encoded >> 1)) - 1;
    }
};

fn rewriteChecksum(bytes: []u8) void {
    const offset = bytes.len - 4;
    const checksum = std.hash.crc.Crc32.hash(bytes[0..offset]);
    bytes[offset] = @truncate(checksum);
    bytes[offset + 1] = @truncate(checksum >> 8);
    bytes[offset + 2] = @truncate(checksum >> 16);
    bytes[offset + 3] = @truncate(checksum >> 24);
}

test "rational grid rounding is canonical integer-only and symmetric" {
    const step = try RationalStep.init(1, 100);
    try std.testing.expectEqual(@as(i64, 234), try quantizeScaled(2344, 1000, step));
    try std.testing.expectEqual(@as(i64, 235), try quantizeScaled(2345, 1000, step));
    try std.testing.expectEqual(@as(i64, -234), try quantizeScaled(-2344, 1000, step));
    try std.testing.expectEqual(@as(i64, -235), try quantizeScaled(-2345, 1000, step));
    try std.testing.expectError(
        error.GridIndexOverflow,
        quantizeScaled(std.math.maxInt(i64), 1, .{ .numerator = 1, .denominator = std.math.maxInt(u64) }),
    );
    try std.testing.expectError(
        error.NonCanonicalGridStep,
        quantizeScaled(1, 1000, .{ .numerator = 2, .denominator = 200 }),
    );
}

test "cartesian grid stream is deterministic and preserves quantized indices" {
    const exact = [_][3]i64{
        .{ -1200, 0, 2345 },
        .{ -1196, 4, 2344 },
        .{ 1500, 300, 4001 },
    };
    const step = try RationalStep.init(1, 100);
    var first = try encodeScaled(std.testing.allocator, .monomer, 3, 1000, &exact, step);
    defer first.deinit();
    var second = try encodeScaled(std.testing.allocator, .monomer, 3, 1000, &exact, step);
    defer second.deinit();
    try std.testing.expectEqualSlices(u8, first.bytes, second.bytes);
    try std.testing.expectEqual(@as(u256, 500), first.stats.max_abs_error_numerator);
    try std.testing.expectEqual(@as(usize, 5), first.stats.changed_component_count);
    try std.testing.expectEqual(@as(usize, 3), first.stats.changed_atom_count);
    try std.testing.expect(first.stats.maxAbsAngstrom() <= 0.0050000001);
    try std.testing.expect(first.stats.rmsdAngstrom() <= (try theoreticalBounds(step)).euclideanAngstrom());
    try std.testing.expect(first.stats.maxAtomDisplacementAngstrom() <= (try theoreticalBounds(step)).euclideanAngstrom());

    var decoded = try decode(std.testing.allocator, first.bytes);
    defer decoded.deinit();
    try std.testing.expectEqual(ModelShape.monomer, decoded.shape);
    try std.testing.expectEqual(step, decoded.step);
    for (exact, decoded.grid_coordinates) |source, actual| {
        for (0..3) |axis|
            try std.testing.expectEqual(try quantizeScaled(source[axis], 1000, step), actual[axis]);
    }
    try std.testing.expectEqual(@as(i128, -120), try decoded.coordinateNumerator(0, 0));
}

test "AF2 standard-AA compact mono and dimers encode through exact decimal path" {
    const mmcif = @import("mmcif.zig");
    const cases = .{
        .{ @embedFile("fixtures/af2-profile.cif"), ModelShape.monomer },
        .{ @embedFile("fixtures/af2-homodimer.cif"), ModelShape.homodimer },
        .{ @embedFile("fixtures/af2-heterodimer.cif"), ModelShape.heterodimer },
    };
    inline for (cases) |case| {
        var document = try mmcif.parse(std.testing.allocator, case[0]);
        defer document.deinit();
        var encoded = try encodeDocument(
            std.testing.allocator,
            document,
            try RationalStep.init(1, 100),
        );
        defer encoded.deinit();
        try std.testing.expectEqual(case[1], encoded.shape);
        var decoded = try decode(std.testing.allocator, encoded.bytes);
        defer decoded.deinit();
        try std.testing.expectEqual(encoded.atom_count, decoded.grid_coordinates.len);
        try std.testing.expectEqual(encoded.shape, decoded.shape);
    }
}

test "decoder rejects checksum malformed canonical and overflowing streams" {
    const exact = [_][3]i64{.{ 0, 0, 0 }};
    var encoded = try encodeScaled(
        std.testing.allocator,
        .monomer,
        3,
        1000,
        &exact,
        try RationalStep.init(1, 100),
    );
    defer encoded.deinit();

    encoded.bytes[6] ^= 1;
    try std.testing.expectError(error.ZafQChecksumMismatch, decode(std.testing.allocator, encoded.bytes));
    encoded.bytes[6] ^= 1;

    var overlong = std.ArrayList(u8).empty;
    defer overlong.deinit(std.testing.allocator);
    try overlong.appendSlice(std.testing.allocator, encoded.bytes[0..6]);
    try overlong.appendSlice(std.testing.allocator, &.{ 0x81, 0x00 });
    try overlong.appendSlice(std.testing.allocator, encoded.bytes[7..]);
    rewriteChecksum(overlong.items);
    try std.testing.expectError(
        error.NonCanonicalZafQVarint,
        decode(std.testing.allocator, overlong.items),
    );

    const truncated = encoded.bytes[0 .. encoded.bytes.len - 1];
    try std.testing.expectError(error.ZafQChecksumMismatch, decode(std.testing.allocator, truncated));

    var trailing = try std.testing.allocator.alloc(u8, encoded.bytes.len + 1);
    defer std.testing.allocator.free(trailing);
    @memcpy(trailing[0 .. encoded.bytes.len - 4], encoded.bytes[0 .. encoded.bytes.len - 4]);
    trailing[encoded.bytes.len - 4] = 0;
    @memcpy(trailing[encoded.bytes.len - 3 ..], encoded.bytes[encoded.bytes.len - 4 ..]);
    rewriteChecksum(trailing);
    try std.testing.expectError(error.TrailingZafQData, decode(std.testing.allocator, trailing));

    try std.testing.expectError(
        error.InvalidCoordinateScale,
        encodeScaled(std.testing.allocator, .monomer, 3, 100, &exact, try RationalStep.init(1, 100)),
    );

    var noncanonical_step: std.ArrayList(u8) = .empty;
    defer noncanonical_step.deinit(std.testing.allocator);
    try noncanonical_step.appendSlice(std.testing.allocator, &magic);
    try noncanonical_step.append(std.testing.allocator, @intFromEnum(ModelShape.monomer));
    try noncanonical_step.append(std.testing.allocator, 0);
    try appendVaruint(std.testing.allocator, &noncanonical_step, 2);
    try appendVaruint(std.testing.allocator, &noncanonical_step, 200);
    try appendVaruint(std.testing.allocator, &noncanonical_step, 1);
    for (0..3) |_| try appendSignedVarint(std.testing.allocator, &noncanonical_step, 0);
    try appendU32Le(
        std.testing.allocator,
        &noncanonical_step,
        std.hash.crc.Crc32.hash(noncanonical_step.items),
    );
    try std.testing.expectError(
        error.NonCanonicalGridStep,
        decode(std.testing.allocator, noncanonical_step.items),
    );

    var accumulation_overflow: std.ArrayList(u8) = .empty;
    defer accumulation_overflow.deinit(std.testing.allocator);
    try accumulation_overflow.appendSlice(std.testing.allocator, &magic);
    try accumulation_overflow.append(std.testing.allocator, @intFromEnum(ModelShape.monomer));
    try accumulation_overflow.append(std.testing.allocator, 0);
    try appendVaruint(std.testing.allocator, &accumulation_overflow, 1);
    try appendVaruint(std.testing.allocator, &accumulation_overflow, 1);
    try appendVaruint(std.testing.allocator, &accumulation_overflow, 2);
    try appendSignedVarint(std.testing.allocator, &accumulation_overflow, std.math.maxInt(i64));
    try appendSignedVarint(std.testing.allocator, &accumulation_overflow, 0);
    try appendSignedVarint(std.testing.allocator, &accumulation_overflow, 0);
    try appendSignedVarint(std.testing.allocator, &accumulation_overflow, 1);
    try appendSignedVarint(std.testing.allocator, &accumulation_overflow, 0);
    try appendSignedVarint(std.testing.allocator, &accumulation_overflow, 0);
    try appendU32Le(
        std.testing.allocator,
        &accumulation_overflow,
        std.hash.crc.Crc32.hash(accumulation_overflow.items),
    );
    try std.testing.expectError(
        error.GridIndexOverflow,
        decode(std.testing.allocator, accumulation_overflow.items),
    );

    var forged_count: std.ArrayList(u8) = .empty;
    defer forged_count.deinit(std.testing.allocator);
    try forged_count.appendSlice(std.testing.allocator, &magic);
    try forged_count.append(std.testing.allocator, @intFromEnum(ModelShape.monomer));
    try forged_count.append(std.testing.allocator, 0);
    try appendVaruint(std.testing.allocator, &forged_count, 1);
    try appendVaruint(std.testing.allocator, &forged_count, 1);
    try appendVaruint(std.testing.allocator, &forged_count, max_atom_count);
    try appendU32Le(
        std.testing.allocator,
        &forged_count,
        std.hash.crc.Crc32.hash(forged_count.items),
    );
    try std.testing.expectError(error.TruncatedZafQ, decode(std.testing.allocator, forged_count.items));
}

test "theoretical rational bounds contain every observed component error" {
    const step = try RationalStep.init(3, 200);
    const bounds = try theoreticalBounds(step);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0075), bounds.componentAngstrom(), 1e-15);
    try std.testing.expectApproxEqAbs(@sqrt(3.0) * 0.0075, bounds.euclideanAngstrom(), 1e-15);
    var scaled: i64 = -10_000;
    while (scaled <= 10_000) : (scaled += 1) {
        const grid = try quantizeScaled(scaled, 1000, step);
        const difference = exactDifferenceNumerator(scaled, 1000, grid, step);
        // 2*error <= step, after putting both over scale*step.denominator.
        try std.testing.expect(difference * 2 <= @as(u256, step.numerator) * 1000);
    }
}
