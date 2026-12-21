//! Provenance: ported from zbcif/src/int_encoding.zig @ e9ef60f.
//!
//! Adaptive reversible BinaryCIF integer transform selection (Delta, RunLength, IntegerPacking).

const std = @import("std");

pub const Step = union(enum) {
    delta: struct { origin: i32 },
    run_length: struct { src_size: usize },
    integer_packing: struct { byte_count: u8, src_size: usize },
};

pub const Result = struct {
    data: []u8,
    steps: [3]Step = undefined,
    step_count: usize = 0,
    byte_array_type: u8 = 3,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
        self.* = undefined;
    }
};

const Transform = enum { identity, delta, run_length, delta_run_length };
const Packing = enum(u8) { int8 = 1, int16 = 2, int32 = 4 };

/// Select a compact reversible BinaryCIF encoding for an Int32 array.
pub fn encode(allocator: std.mem.Allocator, source: []const i32) !Result {
    var delta = try makeDelta(allocator, source);
    defer delta.values.deinit(allocator);
    var rle = try makeRunLength(allocator, source);
    defer rle.deinit(allocator);
    var delta_rle = try makeRunLength(allocator, delta.values.items);
    defer delta_rle.deinit(allocator);

    var best_transform: Transform = .identity;
    var best_packing = choosePacking(source);
    var best_score = score(source, best_packing, 0);
    const variants = [_]struct { kind: Transform, values: []const i32, steps: usize, valid: bool }{
        .{ .kind = .delta, .values = delta.values.items, .steps = 1, .valid = delta.valid },
        .{ .kind = .run_length, .values = rle.items, .steps = 1, .valid = true },
        .{ .kind = .delta_run_length, .values = delta_rle.items, .steps = 2, .valid = delta.valid },
    };
    for (variants) |variant| {
        if (!variant.valid) continue;
        const packing = choosePacking(variant.values);
        const candidate_score = score(variant.values, packing, variant.steps);
        if (candidate_score < best_score) {
            best_score = candidate_score;
            best_transform = variant.kind;
            best_packing = packing;
        }
    }

    const transformed = switch (best_transform) {
        .identity => source,
        .delta => delta.values.items,
        .run_length => rle.items,
        .delta_run_length => delta_rle.items,
    };
    var result = Result{ .data = try pack(allocator, transformed, best_packing) };
    switch (best_transform) {
        .identity => {},
        .delta => add(&result, .{ .delta = .{ .origin = delta.origin } }),
        .run_length => add(&result, .{ .run_length = .{ .src_size = source.len } }),
        .delta_run_length => {
            add(&result, .{ .delta = .{ .origin = delta.origin } });
            add(&result, .{ .run_length = .{ .src_size = source.len } });
        },
    }
    if (best_packing != .int32) {
        add(&result, .{ .integer_packing = .{
            .byte_count = @backingInt(best_packing),
            .src_size = transformed.len,
        } });
        result.byte_array_type = if (best_packing == .int8) 1 else 2;
    }
    return result;
}

const DeltaValues = struct { origin: i32, values: std.ArrayList(i32), valid: bool = true };

fn makeDelta(allocator: std.mem.Allocator, source: []const i32) !DeltaValues {
    var values = try std.ArrayList(i32).initCapacity(allocator, source.len);
    const origin = if (source.len == 0) 0 else source[0];
    var previous = origin;
    var valid = true;
    for (source) |value| {
        const difference = @as(i64, value) - previous;
        if (std.math.cast(i32, difference)) |delta_value| {
            try values.append(allocator, delta_value);
        } else {
            valid = false;
            try values.append(allocator, value);
        }
        previous = value;
    }
    return .{ .origin = origin, .values = values, .valid = valid };
}

fn makeRunLength(allocator: std.mem.Allocator, source: []const i32) !std.ArrayList(i32) {
    var result: std.ArrayList(i32) = .empty;
    var index: usize = 0;
    while (index < source.len) {
        const value = source[index];
        var count: usize = 1;
        while (index + count < source.len and source[index + count] == value and count < std.math.maxInt(i32)) count += 1;
        try result.append(allocator, value);
        try result.append(allocator, @intCast(count));
        index += count;
    }
    return result;
}

fn choosePacking(values: []const i32) Packing {
    const size8 = packedCount(values, .int8);
    const size16 = packedCount(values, .int16) * 2;
    const size32 = values.len * 4;
    if (size8 < size16 and size8 < size32) return .int8;
    if (size16 < size32) return .int16;
    return .int32;
}

fn score(values: []const i32, packing: Packing, transform_steps: usize) usize {
    const bytes = switch (packing) {
        .int8 => packedCount(values, packing),
        .int16 => packedCount(values, packing) * 2,
        .int32 => values.len * 4,
    };
    return bytes + transform_steps * 40 + @as(usize, if (packing == .int32) 0 else 55);
}

fn packedCount(values: []const i32, packing: Packing) usize {
    const positive: i64 = if (packing == .int8) 127 else 32767;
    const negative: i64 = if (packing == .int8) -128 else -32768;
    var count: usize = values.len;
    for (values) |raw| {
        const value: i64 = raw;
        if (value >= 0) count += @intCast(@divTrunc(value, positive));
        if (value < 0) count += @intCast(@divTrunc(value, negative));
    }
    return count;
}

fn pack(allocator: std.mem.Allocator, values: []const i32, packing: Packing) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    switch (packing) {
        .int32 => for (values) |value| try appendLittle(i32, allocator, &bytes, value),
        .int8, .int16 => {
            const positive: i64 = if (packing == .int8) 127 else 32767;
            const negative: i64 = if (packing == .int8) -128 else -32768;
            for (values) |raw| {
                var value: i64 = raw;
                while (value >= positive) {
                    if (packing == .int8) try appendLittle(i8, allocator, &bytes, @intCast(positive)) else try appendLittle(i16, allocator, &bytes, @intCast(positive));
                    value -= positive;
                }
                while (value <= negative) {
                    if (packing == .int8) try appendLittle(i8, allocator, &bytes, @intCast(negative)) else try appendLittle(i16, allocator, &bytes, @intCast(negative));
                    value -= negative;
                }
                if (packing == .int8) try appendLittle(i8, allocator, &bytes, @intCast(value)) else try appendLittle(i16, allocator, &bytes, @intCast(value));
            }
        },
    }
    return bytes.toOwnedSlice(allocator);
}

fn appendLittle(comptime T: type, allocator: std.mem.Allocator, bytes: *std.ArrayList(u8), value: T) !void {
    var buffer: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buffer, value, .little);
    try bytes.appendSlice(allocator, &buffer);
}

fn add(self: *Result, step: Step) void {
    self.steps[self.step_count] = step;
    self.step_count += 1;
}

test "selects delta and packing for a sequence" {
    const values = [_]i32{ 1000, 1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014, 1015 };
    var result = try encode(std.testing.allocator, &values);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.data.len < values.len * 4);
    try std.testing.expect(result.step_count > 0);
}
