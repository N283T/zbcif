//! Provenance: ported from zbcif/src/bcif.zig @ e9ef60f.
//!
//! BinaryCIF 0.3.0 encoder with adaptive integer/fixed-point and StringArray compression.

const std = @import("std");
const model = @import("document.zig");
const Msgpack = @import("msgpack.zig").Encoder;
const int_encoding = @import("int_encoding.zig");

pub const EncodeError = error{ ColumnTooLarge, InconsistentRowCount, InvalidUtf8 };

pub const Options = struct {
    all_strings: bool = false,
    encoder: []const u8 = "zbiokit-commons 0.3.0",
};

/// Encode a document as BinaryCIF 0.3.0.
///
/// Integer and exact fixed-point columns use adaptive BinaryCIF integer
/// transforms; other columns use dictionary encoded StringArray values.
pub fn encode(allocator: std.mem.Allocator, document: model.Document) (EncodeError || std.mem.Allocator.Error)![]u8 {
    return encodeWithOptions(allocator, document, .{});
}

/// Encode every present value as a StringArray token. This is useful for an
/// opaque semantic payload whose numeric-looking text must remain byte-exact.
pub fn encodeAllStrings(allocator: std.mem.Allocator, document: model.Document) (EncodeError || std.mem.Allocator.Error)![]u8 {
    return encodeWithOptions(allocator, document, .{ .all_strings = true });
}

pub fn encodeWithOptions(
    allocator: std.mem.Allocator,
    document: model.Document,
    options: Options,
) (EncodeError || std.mem.Allocator.Error)![]u8 {
    var out = Msgpack.init(allocator);
    errdefer out.deinit();

    try out.map(3);
    try keyString(&out, "version", "0.3.0");
    try keyString(&out, "encoder", options.encoder);
    try out.string("dataBlocks");
    try out.array(document.blocks.len);
    for (document.blocks) |block| try encodeBlock(allocator, &out, block, options.all_strings);
    return out.finish();
}

fn encodeBlock(allocator: std.mem.Allocator, out: *Msgpack, block: model.DataBlock, all_strings: bool) !void {
    try out.map(2);
    try keyString(out, "header", block.name);
    try out.string("categories");
    try out.array(block.categories.len);
    for (block.categories) |category| try encodeCategory(allocator, out, category, all_strings);
}

fn encodeCategory(allocator: std.mem.Allocator, out: *Msgpack, category: model.Category, all_strings: bool) !void {
    const row_count = category.rowCount();
    for (category.columns) |column| {
        if (column.values.len != row_count) return error.InconsistentRowCount;
    }

    try out.map(3);
    try out.string("name");
    try out.stringWithPrefix("_", category.name);
    try out.string("rowCount");
    try out.uint(row_count);
    try out.string("columns");
    try out.array(category.columns.len);
    for (category.columns) |column| {
        if (all_strings)
            try encodeStringColumn(allocator, out, column)
        else
            try encodeColumn(allocator, out, column);
    }
}

fn encodeColumn(allocator: std.mem.Allocator, out: *Msgpack, column: model.Column) !void {
    if (isIntegerColumn(column)) return encodeIntegerColumn(allocator, out, column);
    if (decimalPlaces(column)) |places| return encodeDecimalColumn(allocator, out, column, places);
    return encodeStringColumn(allocator, out, column);
}

fn encodeIntegerColumn(allocator: std.mem.Allocator, out: *Msgpack, column: model.Column) !void {
    var values: std.ArrayList(i32) = .empty;
    defer values.deinit(allocator);
    var mask: std.ArrayList(u8) = .empty;
    defer mask.deinit(allocator);
    var has_mask = false;
    for (column.values) |value| {
        const mask_value = valueMask(value);
        try mask.append(allocator, mask_value);
        has_mask = has_mask or mask_value != 0;
        const number = if (value.kind == .present)
            parsePlainInt(value.text) orelse unreachable
        else
            0;
        try values.append(allocator, number);
    }
    try columnHeader(out, column.name, has_mask);
    var encoded = try int_encoding.encode(allocator, values.items);
    defer encoded.deinit(allocator);
    try encodedIntegerData(out, encoded, null);
    if (has_mask) try encodeMask(allocator, out, mask.items);
}

fn encodeDecimalColumn(allocator: std.mem.Allocator, out: *Msgpack, column: model.Column, places: u8) !void {
    var values: std.ArrayList(i32) = .empty;
    defer values.deinit(allocator);
    var mask: std.ArrayList(u8) = .empty;
    defer mask.deinit(allocator);
    var has_mask = false;
    for (column.values) |value| {
        const mask_value = valueMask(value);
        try mask.append(allocator, mask_value);
        has_mask = has_mask or mask_value != 0;
        const number = if (value.kind == .present) parseScaled(value.text, places) orelse unreachable else 0;
        try values.append(allocator, number);
    }
    try columnHeader(out, column.name, has_mask);
    var encoded = try int_encoding.encode(allocator, values.items);
    defer encoded.deinit(allocator);
    try encodedIntegerData(out, encoded, places);
    if (has_mask) try encodeMask(allocator, out, mask.items);
}

fn encodeStringColumn(allocator: std.mem.Allocator, out: *Msgpack, column: model.Column) !void {
    var dictionary: std.ArrayList([]const u8) = .empty;
    defer dictionary.deinit(allocator);
    var dictionary_index = std.StringHashMap(i32).init(allocator);
    defer dictionary_index.deinit();
    // Index zero always exists so all-missing columns have valid placeholder data.
    try dictionary.append(allocator, "");
    try dictionary_index.put("", 0);

    var indices: std.ArrayList(i32) = .empty;
    defer indices.deinit(allocator);
    var mask: std.ArrayList(u8) = .empty;
    defer mask.deinit(allocator);
    var has_mask = false;

    for (column.values) |value| {
        const mask_value = valueMask(value);
        try mask.append(allocator, mask_value);
        has_mask = has_mask or mask_value != 0;

        var index: usize = 0;
        if (value.kind == .present) {
            index = if (dictionary_index.get(value.text)) |existing| @intCast(existing) else blk: {
                if (dictionary.items.len > std.math.maxInt(i32)) return error.ColumnTooLarge;
                try dictionary.append(allocator, value.text);
                const new_index: i32 = @intCast(dictionary.items.len - 1);
                try dictionary_index.put(value.text, new_index);
                break :blk @as(usize, @intCast(new_index));
            };
        }
        try indices.append(allocator, @intCast(index));
    }

    var string_data: std.ArrayList(u8) = .empty;
    defer string_data.deinit(allocator);
    var offsets: std.ArrayList(i32) = .empty;
    defer offsets.deinit(allocator);
    try offsets.append(allocator, 0);
    var string_offset: usize = 0;
    for (dictionary.items) |value| {
        if (string_data.items.len + value.len > std.math.maxInt(i32)) return error.ColumnTooLarge;
        try string_data.appendSlice(allocator, value);
        string_offset += utf16CodeUnits(value) catch return error.InvalidUtf8;
        if (string_offset > std.math.maxInt(i32)) return error.ColumnTooLarge;
        try offsets.append(allocator, @intCast(string_offset));
    }

    try columnHeader(out, column.name, has_mask);
    try encodedStringData(allocator, out, indices.items, string_data.items, offsets.items);
    if (has_mask) try encodeMask(allocator, out, mask.items);
}

fn columnHeader(out: *Msgpack, name: []const u8, has_mask: bool) !void {
    try out.map(if (has_mask) 3 else 2);
    try keyString(out, "name", name);
    try out.string("data");
}

fn encodeMask(allocator: std.mem.Allocator, out: *Msgpack, mask: []const u8) !void {
    var values = try std.ArrayList(i32).initCapacity(allocator, mask.len);
    defer values.deinit(allocator);
    for (mask) |value| try values.append(allocator, value);
    var encoded = try int_encoding.encode(allocator, values.items);
    defer encoded.deinit(allocator);
    try out.string("mask");
    try encodedIntegerData(out, encoded, null);
}

fn encodedStringData(allocator: std.mem.Allocator, out: *Msgpack, indices: []const i32, string_data: []const u8, offsets: []const i32) !void {
    var encoded_indices = try int_encoding.encode(allocator, indices);
    defer encoded_indices.deinit(allocator);
    var encoded_offsets = try int_encoding.encode(allocator, offsets);
    defer encoded_offsets.deinit(allocator);
    try out.map(2);
    try out.string("data");
    try out.binary(encoded_indices.data);
    try out.string("encoding");
    try out.array(1);
    try out.map(5);
    try keyString(out, "kind", "StringArray");
    try keyString(out, "stringData", string_data);
    try out.string("offsets");
    try out.binary(encoded_offsets.data);
    try out.string("offsetEncoding");
    try integerEncodingArray(out, encoded_offsets, null);
    try out.string("dataEncoding");
    try integerEncodingArray(out, encoded_indices, null);
}

fn encodedIntegerData(out: *Msgpack, encoded: int_encoding.Result, fixed_places: ?u8) !void {
    try out.map(2);
    try out.string("data");
    try out.binary(encoded.data);
    try out.string("encoding");
    try integerEncodingArray(out, encoded, fixed_places);
}

fn integerEncodingArray(out: *Msgpack, encoded: int_encoding.Result, fixed_places: ?u8) !void {
    try out.array(encoded.step_count + 1 + @intFromBool(fixed_places != null));
    if (fixed_places) |places| {
        try out.map(3);
        try keyString(out, "kind", "FixedPoint");
        try out.string("factor");
        try out.uint(pow10(places));
        try out.string("srcType");
        try out.uint(33); // Float64
    }
    for (encoded.steps[0..encoded.step_count]) |step| switch (step) {
        .delta => |delta| {
            try out.map(3);
            try keyString(out, "kind", "Delta");
            try out.string("origin");
            try out.sint(delta.origin);
            try out.string("srcType");
            try out.uint(3);
        },
        .run_length => |rle| {
            try out.map(3);
            try keyString(out, "kind", "RunLength");
            try out.string("srcSize");
            try out.uint(rle.src_size);
            try out.string("srcType");
            try out.uint(3);
        },
        .integer_packing => |packing| {
            try out.map(4);
            try keyString(out, "kind", "IntegerPacking");
            try out.string("byteCount");
            try out.uint(packing.byte_count);
            try out.string("srcSize");
            try out.uint(packing.src_size);
            try out.string("isUnsigned");
            try out.boolean(false);
        },
    };
    try byteArrayEncodingItem(out, encoded.byte_array_type);
}

fn byteArrayEncodingItem(out: *Msgpack, type_code: u8) !void {
    try out.map(2);
    try keyString(out, "kind", "ByteArray");
    try out.string("type");
    try out.uint(type_code);
}

fn valueMask(value: model.Value) u8 {
    return switch (value.kind) {
        .present => 0,
        .not_applicable => 1,
        .unknown => 2,
    };
}

fn isIntegerColumn(column: model.Column) bool {
    var present = false;
    for (column.values) |value| {
        if (value.kind != .present) continue;
        present = true;
        _ = parsePlainInt(value.text) orelse return false;
    }
    return present;
}

/// CIF values such as crystallographic symmetry code `1_555` are strings,
/// even though Zig's general integer parser accepts underscores. Only the
/// canonical optional-minus decimal grammar is eligible for numeric encoding.
fn parsePlainInt(text: []const u8) ?i32 {
    if (text.len == 0) return null;
    const start: usize = if (text[0] == '-') 1 else 0;
    if (start == text.len) return null;
    for (text[start..]) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i32, text, 10) catch null;
}

/// Return the common fixed-point precision for plain decimal values.
fn decimalPlaces(column: model.Column) ?u8 {
    var max_places: u8 = 0;
    var present = false;
    var saw_decimal = false;
    for (column.values) |value| {
        if (value.kind != .present) continue;
        present = true;
        const dot = std.mem.indexOfScalar(u8, value.text, '.') orelse {
            _ = parsePlainInt(value.text) orelse return null;
            continue;
        };
        saw_decimal = true;
        const start: usize = if (value.text.len > 0 and (value.text[0] == '-' or value.text[0] == '+')) 1 else 0;
        if (dot == start or dot + 1 == value.text.len) return null;
        for (value.text[start..dot]) |c| if (!std.ascii.isDigit(c)) return null;
        for (value.text[dot + 1 ..]) |c| if (!std.ascii.isDigit(c)) return null;
        const places = value.text.len - dot - 1;
        if (places > 6) return null;
        max_places = @max(max_places, @as(u8, @intCast(places)));
    }
    if (!present or !saw_decimal) return null;
    for (column.values) |value| {
        if (value.kind == .present and parseScaled(value.text, max_places) == null) return null;
    }
    return max_places;
}

fn parseScaled(text: []const u8, places: u8) ?i32 {
    const negative = text.len > 0 and text[0] == '-';
    const start: usize = if (text.len > 0 and (text[0] == '-' or text[0] == '+')) 1 else 0;
    const dot = std.mem.indexOfScalar(u8, text, '.') orelse {
        const integer = parsePlainInt(text) orelse return null;
        const scaled = std.math.mul(i64, integer, @intCast(pow10(places))) catch return null;
        return std.math.cast(i32, scaled);
    };
    var magnitude: i64 = 0;
    for (text[start..dot]) |c| {
        magnitude = std.math.mul(i64, magnitude, 10) catch return null;
        magnitude = std.math.add(i64, magnitude, c - '0') catch return null;
    }
    magnitude = std.math.mul(i64, magnitude, @intCast(pow10(places))) catch return null;
    var fraction: i64 = 0;
    for (text[dot + 1 ..]) |c| {
        fraction = std.math.mul(i64, fraction, 10) catch return null;
        fraction = std.math.add(i64, fraction, c - '0') catch return null;
    }
    const padding: u8 = places - @as(u8, @intCast(text.len - dot - 1));
    fraction = std.math.mul(i64, fraction, @intCast(pow10(padding))) catch return null;
    magnitude = std.math.add(i64, magnitude, fraction) catch return null;
    if (negative) magnitude = -magnitude;
    return std.math.cast(i32, magnitude);
}

fn pow10(power: u8) usize {
    var result: usize = 1;
    for (0..power) |_| result *= 10;
    return result;
}

fn utf16CodeUnits(text: []const u8) !usize {
    var iterator = (try std.unicode.Utf8View.init(text)).iterator();
    var units: usize = 0;
    while (iterator.nextCodepointSlice()) |codepoint| units += if (codepoint.len == 4) 2 else 1;
    return units;
}

fn keyString(out: *Msgpack, key: []const u8, value: []const u8) !void {
    try out.string(key);
    try out.string(value);
}

fn makeTestDoc(blocks: []const model.DataBlock) model.Document {
    return .{
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .blocks = blocks,
    };
}

test "encodes a document as a BinaryCIF MessagePack container" {
    const id_vals = [_]model.Value{ .{ .text = "1" }, .{ .text = "2" } };
    const sym_vals = [_]model.Value{ .{ .text = "C" }, .{ .text = "", .kind = .unknown } };
    const cols = [_]model.Column{
        .{ .name = "id", .values = &id_vals },
        .{ .name = "type_symbol", .values = &sym_vals },
    };
    const cats = [_]model.Category{.{ .name = "atom_site", .columns = &cols }};
    const blocks = [_]model.DataBlock{.{ .name = "demo", .categories = &cats }};
    var document = makeTestDoc(&blocks);
    defer document.deinit();

    const bytes = try encode(std.testing.allocator, document);
    defer std.testing.allocator.free(bytes);

    try std.testing.expect(bytes.len > 32);
    try std.testing.expectEqual(@as(u8, 0x83), bytes[0]);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "dataBlocks") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "StringArray") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "FixedPoint") == null);
}

test "uses exact fixed-point encoding for plain decimal and mixed integer/decimal columns" {
    const x_vals = [_]model.Value{
        .{ .text = "1" },
        .{ .text = "1.25" },
        .{ .text = "-2.5" },
        .{ .text = "", .kind = .unknown },
    };
    const cols = [_]model.Column{.{ .name = "Cartn_x", .values = &x_vals }};
    const cats = [_]model.Category{.{ .name = "atom_site", .columns = &cols }};
    const blocks = [_]model.DataBlock{.{ .name = "demo", .categories = &cats }};
    var document = makeTestDoc(&blocks);
    defer document.deinit();

    const bytes = try encode(std.testing.allocator, document);
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "FixedPoint") != null);
}

test "does not classify CIF symmetry codes as integers" {
    const sym_vals = [_]model.Value{ .{ .text = "1_555" }, .{ .text = "2_666" } };
    const cols = [_]model.Column{.{ .name = "ptnr1_symmetry", .values = &sym_vals }};
    const cats = [_]model.Category{.{ .name = "struct_conn", .columns = &cols }};
    const blocks = [_]model.DataBlock{.{ .name = "demo", .categories = &cats }};
    var document = makeTestDoc(&blocks);
    defer document.deinit();

    const bytes = try encode(std.testing.allocator, document);
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "StringArray") != null);
}
