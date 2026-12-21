//! Provenance: ported from zbcif/src/bcif_reader.zig @ e9ef60f.
//!
//! Full BinaryCIF 0.3.x (and python-ihm) decoder into an owned schema-free Document.

const std = @import("std");
const model = @import("document.zig");
const msgpack = @import("msgpack.zig");

pub const ParseError = error{
    InvalidMessagePack,
    UnexpectedEndOfInput,
    UnsupportedMessagePackType,
    TrailingData,
    InvalidBinaryCif,
    UnsupportedVersion,
    UnsupportedEncoding,
    InvalidEncoding,
    InvalidColumnData,
    ColumnLengthMismatch,
    ResourceLimitExceeded,
};

pub const Limits = struct {
    max_messagepack_items: usize = 1_000_000,
    max_messagepack_depth: usize = 64,
    max_blocks: usize = 1024,
    max_categories_per_block: usize = 100_000,
    max_columns_per_category: usize = 100_000,
    max_rows_per_category: usize = 100_000_000,
    max_total_values: usize = 100_000_000,
    max_transform_values: usize = 100_000_000,
    max_encodings: usize = 64,
};

const Context = struct {
    limits: Limits,
    total_values: usize = 0,

    fn addValues(self: *Context, count: usize) !void {
        self.total_values = std.math.add(usize, self.total_values, count) catch
            return error.ResourceLimitExceeded;
        if (self.total_values > self.limits.max_total_values)
            return error.ResourceLimitExceeded;
    }

    fn checkTransform(self: *const Context, count: usize) !void {
        if (count > self.limits.max_transform_values) return error.ResourceLimitExceeded;
    }
};

const Scalar = union(enum) {
    integer: i64,
    float: f64,
    string: []const u8,
};

const Encoding = union(enum) {
    byte_array: u8,
    fixed_point: f64,
    interval_quantization: struct { minimum: f64, maximum: f64, steps: i64 },
    delta: i64,
    run_length: usize,
    integer_packing: struct { byte_count: u8, source_size: usize, unsigned: bool },
    string_array: struct {
        string_data: []const u8,
        offset_data: []const u8,
        offset_encodings: []const Encoding,
        data_encodings: []const Encoding,
    },
};

const Decoded = struct {
    allocator: std.mem.Allocator,
    values: []Scalar,

    fn deinit(self: *Decoded) void {
        self.allocator.free(self.values);
        self.* = undefined;
    }
};

/// Decode a BinaryCIF 0.3.x MessagePack container into an owned, schema-free
/// CIF document. Numeric BCIF columns are rendered to their semantic decimal
/// representation; BinaryCIF does not retain the original CIF token spelling.
pub fn parse(child_allocator: std.mem.Allocator, input: []const u8) (ParseError || std.mem.Allocator.Error)!model.Document {
    return parseWithLimits(child_allocator, input, .{});
}

pub fn parseWithLimits(
    child_allocator: std.mem.Allocator,
    input: []const u8,
    limits: Limits,
) (ParseError || std.mem.Allocator.Error)!model.Document {
    var scratch = std.heap.ArenaAllocator.init(child_allocator);
    defer scratch.deinit();
    var reader = msgpack.Reader.initWithLimits(
        scratch.allocator(),
        input,
        limits.max_messagepack_items,
        limits.max_messagepack_depth,
    );
    const root = reader.read() catch |err| return mapMessagePackError(err);

    const version = try requiredString(root, "version");
    const encoder = optionalString(root.field("encoder")) orelse "";
    // python-ihm historically writes its package version (for example 0.19)
    // instead of the BinaryCIF format version, while using the standard
    // BinaryCIF data model. Recognize that producer and validate its actual
    // encoding chain below rather than rejecting the mislabeled container.
    if (!std.mem.startsWith(u8, version, "0.3.") and !std.mem.eql(u8, encoder, "python-ihm library"))
        return error.UnsupportedVersion;
    const raw_blocks = try requiredArray(root, "dataBlocks");
    if (raw_blocks.len > limits.max_blocks) return error.ResourceLimitExceeded;

    var arena = std.heap.ArenaAllocator.init(child_allocator);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    var context = Context{ .limits = limits };
    const blocks = try allocator.alloc(model.DataBlock, raw_blocks.len);
    for (raw_blocks, blocks) |raw_block, *block|
        block.* = try decodeBlock(&context, child_allocator, scratch.allocator(), allocator, raw_block);
    return .{ .arena = arena, .blocks = blocks };
}

fn decodeBlock(context: *Context, temp: std.mem.Allocator, metadata: std.mem.Allocator, allocator: std.mem.Allocator, raw: msgpack.Value) !model.DataBlock {
    const header = try requiredString(raw, "header");
    const raw_categories = try requiredArray(raw, "categories");
    if (raw_categories.len > context.limits.max_categories_per_block)
        return error.ResourceLimitExceeded;
    const categories = try allocator.alloc(model.Category, raw_categories.len);
    for (raw_categories, categories) |raw_category, *category|
        category.* = try decodeCategory(context, temp, metadata, allocator, raw_category);
    return .{ .name = try allocator.dupe(u8, header), .categories = categories };
}

fn decodeCategory(context: *Context, temp: std.mem.Allocator, metadata: std.mem.Allocator, allocator: std.mem.Allocator, raw: msgpack.Value) !model.Category {
    const raw_name = try requiredString(raw, "name");
    const name = if (std.mem.startsWith(u8, raw_name, "_")) raw_name[1..] else raw_name;
    if (name.len == 0) return error.InvalidBinaryCif;
    const row_count = try requiredUsize(raw, "rowCount");
    if (row_count > context.limits.max_rows_per_category) return error.ResourceLimitExceeded;
    const raw_columns = try requiredArray(raw, "columns");
    if (raw_columns.len > context.limits.max_columns_per_category)
        return error.ResourceLimitExceeded;
    if (raw_columns.len == 0 and row_count != 0) return error.InvalidBinaryCif;
    const columns = try allocator.alloc(model.Column, raw_columns.len);
    for (raw_columns, columns) |raw_column, *column|
        column.* = try decodeColumn(context, temp, metadata, allocator, raw_column, row_count);
    return .{ .name = try allocator.dupe(u8, name), .columns = columns };
}

fn decodeColumn(context: *Context, temp: std.mem.Allocator, metadata: std.mem.Allocator, allocator: std.mem.Allocator, raw: msgpack.Value, row_count: usize) !model.Column {
    const name = try requiredString(raw, "name");
    if (name.len == 0) return error.InvalidBinaryCif;

    var mask: ?Decoded = null;
    defer if (mask) |*decoded| decoded.deinit();
    if (raw.field("mask")) |raw_mask| {
        switch (raw_mask) {
            .nil => {},
            else => {
                mask = try decodeData(context, temp, metadata, raw_mask, null);
                if (mask.?.values.len != row_count) return error.ColumnLengthMismatch;
            },
        }
    }

    var data = try decodeData(context, temp, metadata, raw.field("data") orelse return error.InvalidBinaryCif, if (mask) |decoded| decoded.values else null);
    defer data.deinit();
    if (data.values.len != row_count) return error.ColumnLengthMismatch;

    try context.addValues(row_count);
    const values = try allocator.alloc(model.Value, row_count);
    for (data.values, values, 0..) |scalar, *value, index| {
        const kind: model.ValueKind = if (mask) |decoded| try maskKind(decoded.values[index]) else .present;
        value.* = .{
            .kind = kind,
            .text = if (kind == .present) try scalarText(allocator, scalar) else "",
        };
    }
    return .{ .name = try allocator.dupe(u8, name), .values = values };
}

fn decodeData(context: *Context, temp: std.mem.Allocator, metadata: std.mem.Allocator, raw: msgpack.Value, null_hints: ?[]const Scalar) !Decoded {
    const bytes = try requiredBinary(raw, "data");
    const raw_encodings = try requiredArray(raw, "encoding");
    const encodings = try parseEncodings(context, metadata, raw_encodings, 0);
    if (encodings.len == 0) return error.InvalidEncoding;

    var current: ?Decoded = null;
    errdefer if (current) |*decoded| decoded.deinit();
    var index = encodings.len;
    while (index > 0) {
        index -= 1;
        const encoding = encodings[index];
        if (current == null) {
            current = switch (encoding) {
                .byte_array => |type_code| try decodeByteArray(context, temp, bytes, type_code),
                .string_array => |parameters| try decodeStringArray(context, temp, bytes, parameters, null_hints),
                else => return error.InvalidEncoding,
            };
        } else {
            const previous = current.?;
            current = null;
            current = try applyEncoding(context, temp, previous, encoding);
        }
    }
    return current.?;
}

fn parseEncodings(context: *Context, allocator: std.mem.Allocator, raw: []const msgpack.Value, depth: usize) ![]const Encoding {
    if (raw.len > context.limits.max_encodings or depth > context.limits.max_encodings)
        return error.ResourceLimitExceeded;
    const encodings = try allocator.alloc(Encoding, raw.len);
    for (raw, encodings) |item, *encoding| {
        const kind = try requiredString(item, "kind");
        if (std.mem.eql(u8, kind, "ByteArray")) {
            encoding.* = .{ .byte_array = try requiredU8(item, "type") };
        } else if (std.mem.eql(u8, kind, "FixedPoint")) {
            encoding.* = .{ .fixed_point = try requiredNumber(item, "factor") };
        } else if (std.mem.eql(u8, kind, "IntervalQuantization")) {
            encoding.* = .{ .interval_quantization = .{
                .minimum = try requiredNumber(item, "min"),
                .maximum = try requiredNumber(item, "max"),
                .steps = try requiredI64(item, "numSteps"),
            } };
        } else if (std.mem.eql(u8, kind, "Delta")) {
            encoding.* = .{ .delta = try requiredI64(item, "origin") };
        } else if (std.mem.eql(u8, kind, "RunLength")) {
            encoding.* = .{ .run_length = try requiredUsize(item, "srcSize") };
        } else if (std.mem.eql(u8, kind, "IntegerPacking")) {
            encoding.* = .{ .integer_packing = .{
                .byte_count = try requiredU8(item, "byteCount"),
                .source_size = try requiredUsize(item, "srcSize"),
                .unsigned = try requiredBool(item, "isUnsigned"),
            } };
        } else if (std.mem.eql(u8, kind, "StringArray")) {
            const raw_offset_encoding = try requiredArray(item, "offsetEncoding");
            const raw_data_encoding = try requiredArray(item, "dataEncoding");
            encoding.* = .{ .string_array = .{
                .string_data = try requiredString(item, "stringData"),
                .offset_data = try requiredBinary(item, "offsets"),
                .offset_encodings = try parseEncodings(context, allocator, raw_offset_encoding, depth + 1),
                .data_encodings = try parseEncodings(context, allocator, raw_data_encoding, depth + 1),
            } };
        } else return error.UnsupportedEncoding;
    }
    return encodings;
}

fn decodeByteArray(context: *Context, allocator: std.mem.Allocator, bytes: []const u8, type_code: u8) !Decoded {
    const width: usize = switch (type_code) {
        1, 4 => 1,
        2, 5 => 2,
        3, 6, 32 => 4,
        33 => 8,
        else => return error.UnsupportedEncoding,
    };
    if (bytes.len % width != 0) return error.InvalidColumnData;
    try context.checkTransform(bytes.len / width);
    const values = try allocator.alloc(Scalar, bytes.len / width);
    for (values, 0..) |*value, index| {
        const item = bytes[index * width ..][0..width];
        value.* = switch (type_code) {
            1 => .{ .integer = std.mem.readInt(i8, item[0..1], .little) },
            2 => .{ .integer = std.mem.readInt(i16, item[0..2], .little) },
            3 => .{ .integer = std.mem.readInt(i32, item[0..4], .little) },
            4 => .{ .integer = std.mem.readInt(u8, item[0..1], .little) },
            5 => .{ .integer = std.mem.readInt(u16, item[0..2], .little) },
            6 => .{ .integer = std.mem.readInt(u32, item[0..4], .little) },
            32 => .{ .float = @as(f64, @floatCast(@as(f32, @bitCast(std.mem.readInt(u32, item[0..4], .little))))) },
            33 => .{ .float = @bitCast(std.mem.readInt(u64, item[0..8], .little)) },
            else => unreachable,
        };
    }
    return .{ .allocator = allocator, .values = values };
}

fn applyEncoding(context: *Context, allocator: std.mem.Allocator, input: Decoded, encoding: Encoding) !Decoded {
    return switch (encoding) {
        .integer_packing => |parameters| decodeIntegerPacking(context, allocator, input, parameters),
        .run_length => |source_size| decodeRunLength(context, allocator, input, source_size),
        .delta => |origin| decodeDelta(context, allocator, input, origin),
        .fixed_point => |factor| decodeFixedPoint(context, allocator, input, factor),
        .interval_quantization => |parameters| decodeIntervalQuantization(context, allocator, input, parameters),
        .byte_array, .string_array => {
            var owned = input;
            owned.deinit();
            return error.InvalidEncoding;
        },
    };
}

fn decodeIntegerPacking(context: *Context, allocator: std.mem.Allocator, input: Decoded, parameters: @FieldType(Encoding, "integer_packing")) !Decoded {
    defer {
        var owned = input;
        owned.deinit();
    }
    const sentinels: struct { positive: i64, negative: ?i64 } = switch (parameters.byte_count) {
        1 => if (parameters.unsigned) .{ .positive = std.math.maxInt(u8), .negative = null } else .{ .positive = std.math.maxInt(i8), .negative = std.math.minInt(i8) },
        2 => if (parameters.unsigned) .{ .positive = std.math.maxInt(u16), .negative = null } else .{ .positive = std.math.maxInt(i16), .negative = std.math.minInt(i16) },
        4 => if (parameters.unsigned) .{ .positive = std.math.maxInt(u32), .negative = null } else .{ .positive = std.math.maxInt(i32), .negative = std.math.minInt(i32) },
        else => return error.InvalidEncoding,
    };
    try context.checkTransform(parameters.source_size);
    const values = try allocator.alloc(Scalar, parameters.source_size);
    errdefer allocator.free(values);
    var output_index: usize = 0;
    var accumulator: i64 = 0;
    for (input.values) |scalar| {
        const part = try scalarInteger(scalar);
        accumulator = std.math.add(i64, accumulator, part) catch return error.InvalidColumnData;
        if (part != sentinels.positive and (sentinels.negative == null or part != sentinels.negative.?)) {
            if (output_index == values.len) return error.InvalidColumnData;
            values[output_index] = .{ .integer = accumulator };
            output_index += 1;
            accumulator = 0;
        }
    }
    if (output_index != values.len or accumulator != 0) return error.InvalidColumnData;
    return .{ .allocator = allocator, .values = values };
}

fn decodeRunLength(context: *Context, allocator: std.mem.Allocator, input: Decoded, source_size: usize) !Decoded {
    defer {
        var owned = input;
        owned.deinit();
    }
    if (input.values.len % 2 != 0) return error.InvalidColumnData;
    try context.checkTransform(source_size);
    const values = try allocator.alloc(Scalar, source_size);
    errdefer allocator.free(values);
    var output_index: usize = 0;
    var index: usize = 0;
    while (index < input.values.len) : (index += 2) {
        const count = std.math.cast(usize, try scalarInteger(input.values[index + 1])) orelse return error.InvalidColumnData;
        if (count > source_size - output_index) return error.InvalidColumnData;
        for (values[output_index..][0..count]) |*value| value.* = input.values[index];
        output_index += count;
    }
    if (output_index != source_size) return error.InvalidColumnData;
    return .{ .allocator = allocator, .values = values };
}

fn decodeDelta(context: *Context, allocator: std.mem.Allocator, input: Decoded, origin: i64) !Decoded {
    defer {
        var owned = input;
        owned.deinit();
    }
    try context.checkTransform(input.values.len);
    const values = try allocator.alloc(Scalar, input.values.len);
    errdefer allocator.free(values);
    var current = origin;
    for (input.values, values) |scalar, *value| {
        current = std.math.add(i64, current, try scalarInteger(scalar)) catch return error.InvalidColumnData;
        value.* = .{ .integer = current };
    }
    return .{ .allocator = allocator, .values = values };
}

fn decodeFixedPoint(context: *Context, allocator: std.mem.Allocator, input: Decoded, factor: f64) !Decoded {
    defer {
        var owned = input;
        owned.deinit();
    }
    if (factor == 0 or !std.math.isFinite(factor)) return error.InvalidEncoding;
    try context.checkTransform(input.values.len);
    const values = try allocator.alloc(Scalar, input.values.len);
    errdefer allocator.free(values);
    for (input.values, values) |scalar, *value| value.* = .{ .float = @as(f64, @floatFromInt(try scalarInteger(scalar))) / factor };
    return .{ .allocator = allocator, .values = values };
}

fn decodeIntervalQuantization(context: *Context, allocator: std.mem.Allocator, input: Decoded, parameters: @FieldType(Encoding, "interval_quantization")) !Decoded {
    defer {
        var owned = input;
        owned.deinit();
    }
    if (parameters.steps <= 1 or !std.math.isFinite(parameters.minimum) or !std.math.isFinite(parameters.maximum)) return error.InvalidEncoding;
    const step = (parameters.maximum - parameters.minimum) / @as(f64, @floatFromInt(parameters.steps - 1));
    try context.checkTransform(input.values.len);
    const values = try allocator.alloc(Scalar, input.values.len);
    errdefer allocator.free(values);
    for (input.values, values) |scalar, *value| {
        value.* = .{ .float = parameters.minimum + step * @as(f64, @floatFromInt(try scalarInteger(scalar))) };
    }
    return .{ .allocator = allocator, .values = values };
}

fn decodeStringArray(context: *Context, allocator: std.mem.Allocator, bytes: []const u8, parameters: @FieldType(Encoding, "string_array"), null_hints: ?[]const Scalar) !Decoded {
    var indices = try decodeRaw(context, allocator, bytes, parameters.data_encodings);
    defer indices.deinit();
    var offsets = try decodeRaw(context, allocator, parameters.offset_data, parameters.offset_encodings);
    defer offsets.deinit();
    if (offsets.values.len == 0) return error.InvalidColumnData;
    const utf16_offsets = try utf16OffsetMap(context, allocator, parameters.string_data);
    defer allocator.free(utf16_offsets);

    try context.checkTransform(indices.values.len);
    const values = try allocator.alloc(Scalar, indices.values.len);
    errdefer allocator.free(values);
    for (indices.values, values, 0..) |raw_index, *value, row| {
        const signed_index = try scalarInteger(raw_index);
        if (signed_index < 0) {
            if (null_hints == null or row >= null_hints.?.len or try scalarInteger(null_hints.?[row]) == 0) return error.InvalidColumnData;
            value.* = .{ .string = "" };
            continue;
        }
        const index = std.math.cast(usize, signed_index) orelse return error.InvalidColumnData;
        if (index + 1 >= offsets.values.len) return error.InvalidColumnData;
        const start_units = std.math.cast(usize, try scalarInteger(offsets.values[index])) orelse return error.InvalidColumnData;
        const end_units = std.math.cast(usize, try scalarInteger(offsets.values[index + 1])) orelse return error.InvalidColumnData;
        if (end_units < start_units or end_units >= utf16_offsets.len) return error.InvalidColumnData;
        const start = utf16_offsets[start_units] orelse return error.InvalidColumnData;
        const end = utf16_offsets[end_units] orelse return error.InvalidColumnData;
        value.* = .{ .string = parameters.string_data[start..end] };
    }
    return .{ .allocator = allocator, .values = values };
}

fn utf16OffsetMap(context: *Context, allocator: std.mem.Allocator, text: []const u8) ![]?usize {
    var view = std.unicode.Utf8View.init(text) catch return error.InvalidColumnData;
    var iterator = view.iterator();
    var units: usize = 0;
    while (iterator.nextCodepointSlice()) |codepoint| units += if (codepoint.len == 4) 2 else 1;
    try context.checkTransform(units + 1);
    const result = try allocator.alloc(?usize, units + 1);
    @memset(result, null);
    result[0] = 0;
    iterator = view.iterator();
    units = 0;
    var byte_offset: usize = 0;
    while (iterator.nextCodepointSlice()) |codepoint| {
        units += if (codepoint.len == 4) 2 else 1;
        byte_offset += codepoint.len;
        result[units] = byte_offset;
    }
    return result;
}

fn decodeRaw(context: *Context, allocator: std.mem.Allocator, bytes: []const u8, encodings: []const Encoding) !Decoded {
    if (encodings.len == 0) return error.InvalidEncoding;
    var current: ?Decoded = null;
    errdefer if (current) |*decoded| decoded.deinit();
    var index = encodings.len;
    while (index > 0) {
        index -= 1;
        if (current == null) {
            current = switch (encodings[index]) {
                .byte_array => |type_code| try decodeByteArray(context, allocator, bytes, type_code),
                else => return error.InvalidEncoding,
            };
        } else {
            const previous = current.?;
            current = null;
            current = try applyEncoding(context, allocator, previous, encodings[index]);
        }
    }
    return current.?;
}

fn scalarInteger(value: Scalar) !i64 {
    return switch (value) {
        .integer => |integer| integer,
        else => error.InvalidColumnData,
    };
}

fn scalarText(allocator: std.mem.Allocator, value: Scalar) ![]const u8 {
    return switch (value) {
        .integer => |integer| std.fmt.allocPrint(allocator, "{d}", .{integer}),
        .float => |float| if (std.math.isFinite(float)) std.fmt.allocPrint(allocator, "{d}", .{float}) else error.InvalidColumnData,
        .string => |string| allocator.dupe(u8, string),
    };
}

fn maskKind(value: Scalar) !model.ValueKind {
    return switch (try scalarInteger(value)) {
        0 => .present,
        1 => .not_applicable,
        2 => .unknown,
        else => error.InvalidColumnData,
    };
}

fn requiredValue(value: msgpack.Value, name: []const u8) !msgpack.Value {
    return value.field(name) orelse error.InvalidBinaryCif;
}

fn requiredString(value: msgpack.Value, name: []const u8) ![]const u8 {
    return optionalString(try requiredValue(value, name)) orelse error.InvalidBinaryCif;
}

fn optionalString(value: ?msgpack.Value) ?[]const u8 {
    return switch (value orelse return null) {
        .string => |string| string,
        // MessagePack bin is also accepted for textual schema values for
        // compatibility with python-ihm's storeStringsAsBytes output.
        .binary => |string| string,
        else => null,
    };
}

fn requiredBinary(value: msgpack.Value, name: []const u8) ![]const u8 {
    return switch (try requiredValue(value, name)) {
        .binary => |binary| binary,
        else => error.InvalidBinaryCif,
    };
}

fn requiredArray(value: msgpack.Value, name: []const u8) ![]const msgpack.Value {
    return switch (try requiredValue(value, name)) {
        .array => |array| array,
        else => error.InvalidBinaryCif,
    };
}

fn requiredBool(value: msgpack.Value, name: []const u8) !bool {
    return switch (try requiredValue(value, name)) {
        .boolean => |boolean| boolean,
        else => error.InvalidBinaryCif,
    };
}

fn requiredI64(value: msgpack.Value, name: []const u8) !i64 {
    return switch (try requiredValue(value, name)) {
        .integer => |integer| integer,
        .unsigned => |unsigned| std.math.cast(i64, unsigned) orelse error.InvalidBinaryCif,
        else => error.InvalidBinaryCif,
    };
}

fn requiredUsize(value: msgpack.Value, name: []const u8) !usize {
    return std.math.cast(usize, try requiredI64(value, name)) orelse error.InvalidBinaryCif;
}

fn requiredU8(value: msgpack.Value, name: []const u8) !u8 {
    return std.math.cast(u8, try requiredI64(value, name)) orelse error.InvalidBinaryCif;
}

fn requiredNumber(value: msgpack.Value, name: []const u8) !f64 {
    return switch (try requiredValue(value, name)) {
        .float => |float| float,
        .integer => |integer| @floatFromInt(integer),
        .unsigned => |unsigned| @floatFromInt(unsigned),
        else => error.InvalidBinaryCif,
    };
}

fn mapMessagePackError(err: anyerror) (ParseError || std.mem.Allocator.Error) {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidMessagePack => error.InvalidMessagePack,
        error.UnexpectedEndOfInput => error.UnexpectedEndOfInput,
        error.UnsupportedMessagePackType => error.UnsupportedMessagePackType,
        error.TrailingData => error.TrailingData,
        else => error.InvalidMessagePack,
    };
}

test "round trips writer output into a generic document" {
    const writer = @import("encode.zig");
    const id_vals = [_]model.Value{ .{ .text = "1" }, .{ .text = "2" }, .{ .text = "3" } };
    const x_vals = [_]model.Value{ .{ .text = "1.25" }, .{ .text = "-2.5" }, .{ .text = "", .kind = .not_applicable } };
    const label_vals = [_]model.Value{ .{ .text = "C" }, .{ .text = "", .kind = .unknown }, .{ .text = "long label" } };
    const cols = [_]model.Column{
        .{ .name = "id", .values = &id_vals },
        .{ .name = "x", .values = &x_vals },
        .{ .name = "label", .values = &label_vals },
    };
    const cats = [_]model.Category{.{ .name = "atom", .columns = &cols }};
    const blocks = [_]model.DataBlock{.{ .name = "demo", .categories = &cats }};
    var source = model.Document{
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .blocks = &blocks,
    };
    defer source.deinit();

    const bytes = try writer.encode(std.testing.allocator, source);
    defer std.testing.allocator.free(bytes);

    var decoded = try parse(std.testing.allocator, bytes);
    defer decoded.deinit();
    const atom = decoded.blocks[0].category("atom").?;
    try std.testing.expectEqualStrings("2", atom.column("id").?.values[1].text);
    try std.testing.expectEqualStrings("1.25", atom.column("x").?.values[0].text);
    try std.testing.expectEqual(model.ValueKind.not_applicable, atom.column("x").?.values[2].kind);
    try std.testing.expectEqual(model.ValueKind.unknown, atom.column("label").?.values[1].kind);
    try std.testing.expectEqualStrings("long label", atom.column("label").?.values[2].text);
}

test "all-string mode preserves numeric-looking metadata text" {
    const writer = @import("encode.zig");
    const vals = [_]model.Value{.{ .text = "0006" }};
    const cols = [_]model.Column{.{ .name = "journal_id_csd", .values = &vals }};
    const cats = [_]model.Category{.{ .name = "citation", .columns = &cols }};
    const blocks = [_]model.DataBlock{.{ .name = "demo", .categories = &cats }};
    var source = model.Document{
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .blocks = &blocks,
    };
    defer source.deinit();

    const bytes = try writer.encodeAllStrings(std.testing.allocator, source);
    defer std.testing.allocator.free(bytes);
    var decoded = try parse(std.testing.allocator, bytes);
    defer decoded.deinit();
    const value = decoded.blocks[0].category("citation").?.column("journal_id_csd").?.values[0];
    try std.testing.expectEqualStrings("0006", value.text);
}

test "decodes delta run length and integer packing chains" {
    var out = msgpack.Encoder.init(std.testing.allocator);
    defer out.deinit();
    try out.map(3);
    try keyString(&out, "version", "0.3.0");
    try keyString(&out, "encoder", "test");
    try out.string("dataBlocks");
    try out.array(1);
    try out.map(2);
    try keyString(&out, "header", "packed");
    try out.string("categories");
    try out.array(1);
    try out.map(3);
    try keyString(&out, "name", "_numbers");
    try out.string("rowCount");
    try out.uint(4);
    try out.string("columns");
    try out.array(1);
    try out.map(2);
    try keyString(&out, "name", "value");
    try out.string("data");
    try out.map(2);
    try out.string("data");
    try out.binary(&.{ 0, 1, 3, 3 });
    try out.string("encoding");
    try out.array(4);
    try encodingInt(&out, "Delta", "origin", 1000);
    try encodingInt(&out, "RunLength", "srcSize", 4);
    try out.map(4);
    try keyString(&out, "kind", "IntegerPacking");
    try out.string("byteCount");
    try out.uint(1);
    try out.string("srcSize");
    try out.uint(4);
    try out.string("isUnsigned");
    try out.boolean(false);
    try encodingInt(&out, "ByteArray", "type", 1);
    const bytes = try out.finish();
    defer std.testing.allocator.free(bytes);

    var document = try parse(std.testing.allocator, bytes);
    defer document.deinit();
    const values = document.blocks[0].categories[0].columns[0].values;
    try std.testing.expectEqualStrings("1000", values[0].text);
    try std.testing.expectEqualStrings("1003", values[1].text);
    try std.testing.expectEqualStrings("1006", values[2].text);
    try std.testing.expectEqualStrings("1009", values[3].text);
}

test "integer packing joins signed sentinel chunks" {
    var context = Context{ .limits = .{} };
    var encoded = try decodeByteArray(&context, std.testing.allocator, &.{ 127, 73, 0x80, 0xb8 }, 1);
    const unpacked = try decodeIntegerPacking(&context, std.testing.allocator, encoded, .{
        .byte_count = 1,
        .source_size = 2,
        .unsigned = false,
    });
    encoded = undefined;
    var owned = unpacked;
    defer owned.deinit();
    try std.testing.expectEqual(@as(i64, 200), try scalarInteger(unpacked.values[0]));
    try std.testing.expectEqual(@as(i64, -200), try scalarInteger(unpacked.values[1]));
}

test "transform source sizes are bounded before allocation" {
    var context = Context{ .limits = .{ .max_transform_values = 1 } };
    var encoded = try decodeByteArray(&context, std.testing.allocator, &.{0}, 1);
    try std.testing.expectError(
        error.ResourceLimitExceeded,
        decodeIntegerPacking(&context, std.testing.allocator, encoded, .{
            .byte_count = 1,
            .source_size = 2,
            .unsigned = false,
        }),
    );
    encoded = undefined;
}

test "parseWithLimits rejects encoded expansion before document allocation" {
    const writer = @import("encode.zig");
    const vals = [_]model.Value{ .{ .text = "1" }, .{ .text = "2" }, .{ .text = "3" } };
    const cols = [_]model.Column{.{ .name = "id", .values = &vals }};
    const cats = [_]model.Category{.{ .name = "value", .columns = &cols }};
    const blocks = [_]model.DataBlock{.{ .name = "x", .categories = &cats }};
    var source = model.Document{
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .blocks = &blocks,
    };
    defer source.deinit();
    const bytes = try writer.encode(std.testing.allocator, source);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectError(
        error.ResourceLimitExceeded,
        parseWithLimits(std.testing.allocator, bytes, .{ .max_transform_values = 1 }),
    );
}

fn keyString(out: anytype, key: []const u8, value: []const u8) !void {
    try out.string(key);
    try out.string(value);
}

fn encodingInt(out: anytype, kind: []const u8, parameter: []const u8, value: usize) !void {
    try out.map(2);
    try keyString(out, "kind", kind);
    try out.string(parameter);
    try out.uint(value);
}
