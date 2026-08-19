const std = @import("std");
const model = @import("document.zig");
const profile = @import("zaf_profile.zig");

pub const Predictor = enum { raw, axis_delta, axis_delta2 };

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
