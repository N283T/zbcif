//! Standalone, explicitly lossy ZAF-Q wrapper.
//!
//! ZAQ v1 embeds a ZAF-framed AF2 core whose coordinate coefficients are grid
//! indices. The outer decoder applies the mandatory decimal-grid numerator
//! before returning a model. The exact standalone ZAF wire is not modified,
//! and the embedded carrier is never exposed as an exact ZAF file. All
//! rounding and validation is integer-only.

const std = @import("std");
const zbiokit_bcif = @import("zbiokit_bcif");
const document = zbiokit_bcif.document;
const bcif_reader = zbiokit_bcif.decode_mod;
const mmcif = @import("mmcif.zig");
const profile = @import("zaf_profile.zig");
const coordinates = @import("zaf_coordinates.zig");
const grid = @import("zaf_q.zig");
const zaf = @import("zaf.zig");

pub const magic = [_]u8{ 'Z', 'A', 'Q', 1 };
pub const schema_v1: u8 = 1;
pub const codec_cartesian_grid_v1: u8 = 1;
pub const semantic_loss_coordinates: u16 = 1;
pub const rounding_nearest_ties_away: u8 = 1;
pub const max_embedded_bytes: usize = 1 << 30;

pub const DecimalStep = struct {
    numerator: u64,
    decimal_places: u8,

    /// Parse the canonical spelling of n/10^g.  Trailing fractional zeroes,
    /// signs, exponent notation, zero, and steps greater than one Angstrom are
    /// rejected so one grid has exactly one wire representation.
    pub fn parse(text: []const u8) !DecimalStep {
        if (text.len == 0 or text[0] == '+' or text[0] == '-') return error.InvalidDecimalStep;
        const parsed = profile.parsePlainDecimal(text) orelse return error.InvalidDecimalStep;
        if (parsed.coefficient <= 0) return error.InvalidDecimalStep;
        const numerator: u64 = @intCast(parsed.coefficient);
        const denominator = profile.pow10(parsed.places) orelse return error.InvalidDecimalStep;
        if (numerator > denominator) return error.GridStepTooLarge;
        if (parsed.places != 0 and numerator % 10 == 0) return error.NonCanonicalDecimalStep;
        // Reject leading zeroes except for the conventional zero before '.'.
        const dot = std.mem.indexOfScalar(u8, text, '.');
        const integer_len = dot orelse text.len;
        if (integer_len == 0 or (integer_len > 1 and text[0] == '0')) return error.NonCanonicalDecimalStep;
        if (dot) |index| if (index + 1 == text.len) return error.NonCanonicalDecimalStep;
        return .{ .numerator = numerator, .decimal_places = parsed.places };
    }

    fn validate(self: DecimalStep) !void {
        const denominator = profile.pow10(self.decimal_places) orelse return error.InvalidDecimalStep;
        if (self.numerator == 0 or self.numerator > denominator) return error.InvalidDecimalStep;
        if (self.decimal_places != 0 and self.numerator % 10 == 0)
            return error.NonCanonicalDecimalStep;
    }

    pub fn formatAlloc(self: DecimalStep, allocator: std.mem.Allocator) ![]u8 {
        try self.validate();
        return formatScaled(allocator, @intCast(self.numerator), self.decimal_places);
    }
};

pub const LossManifest = struct {
    semantic_loss_flags: u16 = semantic_loss_coordinates,
    rounding: u8 = rounding_nearest_ties_away,
    step: DecimalStep,
    source_decimal_places: u8,
    component_count: usize,
    changed_component_count: usize,
    changed_atom_count: usize,
    max_axis_error_coefficient: u128,
    max_atom_distance_squared_coefficient: u128,
    sum_squared_error_coefficient: u128,
    source_coordinate_sha256: [32]u8,
    history_record_count: usize = 0,

    pub fn atomCount(self: LossManifest) usize {
        std.debug.assert(self.component_count % 3 == 0);
        return self.component_count / 3;
    }

    pub fn maxAxisErrorAngstrom(self: LossManifest) f64 {
        return @as(f64, @floatFromInt(self.max_axis_error_coefficient)) /
            @as(f64, @floatFromInt(profile.pow10(self.source_decimal_places).?));
    }

    pub fn maxAtomDisplacementAngstrom(self: LossManifest) f64 {
        return @sqrt(@as(f64, @floatFromInt(self.max_atom_distance_squared_coefficient))) /
            @as(f64, @floatFromInt(profile.pow10(self.source_decimal_places).?));
    }

    pub fn rmsdAngstrom(self: LossManifest) f64 {
        return @sqrt(@as(f64, @floatFromInt(self.sum_squared_error_coefficient)) /
            @as(f64, @floatFromInt(self.atomCount()))) /
            @as(f64, @floatFromInt(profile.pow10(self.source_decimal_places).?));
    }

    pub fn theoreticalMaxAxisErrorAngstrom(self: LossManifest) f64 {
        const denominator = profile.pow10(self.step.decimal_places).?;
        return @as(f64, @floatFromInt(self.step.numerator)) /
            @as(f64, @floatFromInt(denominator)) / 2.0;
    }

    pub fn theoreticalMaxAtomDisplacementAngstrom(self: LossManifest) f64 {
        return self.theoreticalMaxAxisErrorAngstrom() * @sqrt(3.0);
    }
};

pub const EncodeOptions = struct {
    step: DecimalStep,
    exact: zaf.EncodeOptions,
};

pub const Model = struct {
    inner: zaf.Model,
    manifest: LossManifest,

    pub fn deinit(self: *Model) void {
        self.inner.deinit();
        self.* = undefined;
    }
};

const Quantized = struct {
    doc: document.Document,
    manifest: LossManifest,
};

pub fn encodeBounded(
    allocator: std.mem.Allocator,
    source: document.Document,
    options: EncodeOptions,
) ![]u8 {
    try options.step.validate();
    if (options.exact.shape_mode == .general) return error.UnsupportedZafQShape;
    try rejectAuditDocument(source);

    var quantized = try quantizeDocument(allocator, source, options.step);
    defer quantized.doc.deinit();
    const embedded = try zaf.encodeWithOptions(allocator, quantized.doc, options.exact);
    defer allocator.free(embedded);
    if (embedded.len > max_embedded_bytes) return error.ZafQSizeLimit;

    var check = try zaf.decode(allocator, embedded);
    defer check.deinit();
    if (check.shape == .general) return error.UnsupportedZafQShape;
    if (check.coordinate_places != quantized.manifest.step.decimal_places or
        check.coordinates.len * 3 != quantized.manifest.component_count)
        return error.EmbeddedZafMismatch;

    return wrap(allocator, quantized.manifest, embedded);
}

pub fn decode(allocator: std.mem.Allocator, input: []const u8) !Model {
    if (input.len < magic.len + 4) return error.TruncatedZafQ;
    if (!std.mem.eql(u8, input[0..magic.len], &magic)) return error.BadZafQMagic;
    const payload_end = input.len - 4;
    if (readU32Le(input[payload_end..]) != std.hash.Crc32.hash(input[0..payload_end]))
        return error.ZafQChecksumMismatch;

    var cursor = Cursor{ .bytes = input[magic.len..payload_end] };
    if (try cursor.byte() != schema_v1) return error.UnsupportedZafQSchema;
    if (try cursor.byte() != codec_cartesian_grid_v1) return error.UnsupportedZafQCodec;
    const flags = try cursor.u16Le();
    if (flags != semantic_loss_coordinates) return error.InvalidSemanticLossFlags;
    const rounding = try cursor.byte();
    if (rounding != rounding_nearest_ties_away) return error.UnsupportedRoundingMode;
    const step = DecimalStep{
        .numerator = try cursor.varuint(),
        .decimal_places = try cursor.byte(),
    };
    try step.validate();
    const source_places = try cursor.byte();
    _ = profile.pow10(source_places) orelse return error.InvalidCoordinateScale;
    if (source_places < step.decimal_places) return error.GridFinerThanSource;
    const component_count = try cursor.count();
    const changed_components = try cursor.count();
    const changed_atoms = try cursor.count();
    const max_axis = try cursor.u128Le();
    const max_atom_sq = try cursor.u128Le();
    const sum_sq = try cursor.u128Le();
    var digest: [32]u8 = undefined;
    @memcpy(&digest, try cursor.slice(32));
    const history = try cursor.count();
    if (history != 0) return error.UnsupportedLossHistory;
    const embedded_len = try cursor.count();
    if (embedded_len == 0 or embedded_len > max_embedded_bytes) return error.ZafQSizeLimit;
    const embedded = try cursor.slice(embedded_len);
    if (cursor.offset != cursor.bytes.len) return error.TrailingZafQData;

    var inner = try zaf.decode(allocator, embedded);
    errdefer inner.deinit();
    if (inner.shape == .general) return error.UnsupportedZafQShape;
    if (inner.coordinate_places != step.decimal_places) return error.EmbeddedZafMismatch;
    const expected_components = std.math.mul(usize, inner.coordinates.len, 3) catch
        return error.ZafQSizeOverflow;
    if (component_count != expected_components or component_count == 0 or
        changed_components > component_count or changed_atoms > inner.coordinates.len)
        return error.InvalidLossStatistics;
    try validateChangedCounts(changed_components, changed_atoms);

    const step_scaled = try scaledStep(step, source_places);
    try validateStatistics(inner.coordinates.len, step_scaled, max_axis, max_atom_sq, sum_sq);

    // The embedded core stores q, the actual grid index. Materialize q*n at
    // the declared decimal scale before any public model or writer sees it.
    const materialized = @constCast(inner.coordinates);
    for (materialized) |*actual| for (0..3) |axis| {
        actual[axis] = try materializeGridIndex(
            actual[axis],
            step,
            source_places,
        );
    };
    try rejectAuditModel(allocator, inner);

    return .{
        .inner = inner,
        .manifest = .{
            .semantic_loss_flags = flags,
            .rounding = rounding,
            .step = step,
            .source_decimal_places = source_places,
            .component_count = component_count,
            .changed_component_count = changed_components,
            .changed_atom_count = changed_atoms,
            .max_axis_error_coefficient = max_axis,
            .max_atom_distance_squared_coefficient = max_atom_sq,
            .sum_squared_error_coefficient = sum_sq,
            .source_coordinate_sha256 = digest,
            .history_record_count = history,
        },
    };
}

pub fn writeMmcif(allocator: std.mem.Allocator, source: Model) ![]u8 {
    const base = try zaf.writeMmcif(allocator, source.inner);
    defer allocator.free(base);
    var digest_hex: [64]u8 = undefined;
    const alphabet = "0123456789abcdef";
    for (source.manifest.source_coordinate_sha256, 0..) |byte, index| {
        digest_hex[index * 2] = alphabet[byte >> 4];
        digest_hex[index * 2 + 1] = alphabet[byte & 15];
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll(base);
    try out.writer.writeAll(
        "loop_\n_zaf_coordinate_loss.schema\n_zaf_coordinate_loss.semantic_loss_flags\n" ++
            "_zaf_coordinate_loss.coordinate_codec\n_zaf_coordinate_loss.rounding\n" ++
            "_zaf_coordinate_loss.grid_numerator\n_zaf_coordinate_loss.grid_decimal_places\n" ++
            "_zaf_coordinate_loss.source_decimal_places\n_zaf_coordinate_loss.component_count\n" ++
            "_zaf_coordinate_loss.changed_component_count\n_zaf_coordinate_loss.changed_atom_count\n" ++
            "_zaf_coordinate_loss.max_axis_error_coefficient\n" ++
            "_zaf_coordinate_loss.max_atom_distance_squared_coefficient\n" ++
            "_zaf_coordinate_loss.sum_squared_error_coefficient\n" ++
            "_zaf_coordinate_loss.source_coordinate_sha256\n_zaf_coordinate_loss.history_record_count\n",
    );
    const m = source.manifest;
    try out.writer.print("1 {d} cartesian_grid_v1 nearest_ties_away {d} {d} {d} {d} {d} {d} {d} {d} {d} {s} 0\n#\n", .{
        m.semantic_loss_flags,           m.step.numerator,             m.step.decimal_places,
        m.source_decimal_places,         m.component_count,            m.changed_component_count,
        m.changed_atom_count,            m.max_axis_error_coefficient, m.max_atom_distance_squared_coefficient,
        m.sum_squared_error_coefficient, digest_hex,
    });
    return out.toOwnedSlice();
}

fn quantizeDocument(allocator: std.mem.Allocator, source: document.Document, step: DecimalStep) !Quantized {
    const report = try profile.analyze(allocator, source);
    if (!report.eligibleForArchive()) return error.IneligibleZafQProfile;
    if (report.atoms == 0 or report.atoms > zaf.max_atom_count) return error.ZafQSizeLimit;
    if (profile.preferredChainShape(source, report) == .general) return error.UnsupportedZafQShape;
    if (report.coordinate_decimal_places < step.decimal_places) return error.GridFinerThanSource;

    var stream = try coordinates.encode(allocator, source, .axis_delta);
    defer stream.deinit();
    const exact = try coordinates.decode(allocator, stream.bytes, stream.atom_count, .axis_delta);
    defer allocator.free(exact);
    if (exact.len != report.atoms or stream.scale != report.coordinate_scale)
        return error.CoordinateCountMismatch;
    const step_scaled = try scaledStep(step, report.coordinate_decimal_places);
    const output_divisor = profile.pow10(
        report.coordinate_decimal_places - step.decimal_places,
    ) orelse return error.GridStepOverflow;
    const rational = try grid.RationalStep.init(step.numerator, profile.pow10(step.decimal_places).?);
    const quantized = try allocator.alloc([3]i64, exact.len);
    defer allocator.free(quantized);

    var changed_components: usize = 0;
    var changed_atoms: usize = 0;
    var max_axis: u128 = 0;
    var max_atom_sq: u128 = 0;
    var sum_sq: u128 = 0;
    for (exact, quantized) |atom, *quant_atom| {
        var atom_changed = false;
        var atom_sq: u128 = 0;
        for (atom, 0..) |value, axis| {
            const index = try grid.quantizeScaled(value, stream.scale, rational);
            const rounded = std.math.mul(i64, index, @intCast(step_scaled)) catch
                return error.QuantizedCoordinateOverflow;
            quant_atom[axis] = rounded;
            const delta: i128 = @as(i128, value) - @as(i128, rounded);
            const magnitude: u128 = @intCast(if (delta < 0) -delta else delta);
            if (magnitude != 0) {
                changed_components += 1;
                atom_changed = true;
            }
            max_axis = @max(max_axis, magnitude);
            const squared = std.math.mul(u128, magnitude, magnitude) catch return error.LossStatisticsOverflow;
            atom_sq = std.math.add(u128, atom_sq, squared) catch return error.LossStatisticsOverflow;
            sum_sq = std.math.add(u128, sum_sq, squared) catch return error.LossStatisticsOverflow;
        }
        if (atom_changed) changed_atoms += 1;
        max_atom_sq = @max(max_atom_sq, atom_sq);
    }
    if (changed_components == 0) return error.NoCoordinateLoss;
    try validateStatistics(exact.len, step_scaled, max_axis, max_atom_sq, sum_sq);

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const blocks = try a.alloc(document.DataBlock, source.blocks.len);
    for (source.blocks, blocks) |old_block, *new_block| {
        const categories = try a.alloc(document.Category, old_block.categories.len);
        new_block.* = .{ .name = old_block.name, .categories = categories };
        for (old_block.categories, categories) |old_category, *new_category| {
            const columns = try a.alloc(document.Column, old_category.columns.len);
            new_category.* = .{ .name = old_category.name, .columns = columns };
            for (old_category.columns, columns) |old_column, *new_column| {
                const values = try a.alloc(document.Value, old_column.values.len);
                @memcpy(values, old_column.values);
                new_column.* = .{ .name = old_column.name, .values = values };
                if (!std.mem.eql(u8, old_category.name, "atom_site")) continue;
                const axis: ?usize = if (std.mem.eql(u8, old_column.name, "Cartn_x")) 0 else if (std.mem.eql(u8, old_column.name, "Cartn_y")) 1 else if (std.mem.eql(u8, old_column.name, "Cartn_z")) 2 else null;
                if (axis) |which| for (values, 0..) |*value, row| {
                    const reduced = @divExact(
                        quantized[row][which],
                        @as(i64, @intCast(output_divisor)),
                    );
                    const grid_index = @divExact(
                        reduced,
                        @as(i64, @intCast(step.numerator)),
                    );
                    value.text = try formatScaled(a, grid_index, step.decimal_places);
                    value.kind = .present;
                };
            }
        }
    }
    return .{
        .doc = .{ .arena = arena, .blocks = blocks },
        .manifest = .{
            .step = step,
            .source_decimal_places = report.coordinate_decimal_places,
            .component_count = exact.len * 3,
            .changed_component_count = changed_components,
            .changed_atom_count = changed_atoms,
            .max_axis_error_coefficient = max_axis,
            .max_atom_distance_squared_coefficient = max_atom_sq,
            .sum_squared_error_coefficient = sum_sq,
            .source_coordinate_sha256 = sourceDigest(report.coordinate_decimal_places, exact),
        },
    };
}

fn wrap(allocator: std.mem.Allocator, manifest: LossManifest, embedded: []const u8) ![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.appendSlice(allocator, &magic);
    try output.append(allocator, schema_v1);
    try output.append(allocator, codec_cartesian_grid_v1);
    try appendU16Le(allocator, &output, manifest.semantic_loss_flags);
    try output.append(allocator, manifest.rounding);
    try appendVaruint(allocator, &output, manifest.step.numerator);
    try output.append(allocator, manifest.step.decimal_places);
    try output.append(allocator, manifest.source_decimal_places);
    try appendVaruint(allocator, &output, manifest.component_count);
    try appendVaruint(allocator, &output, manifest.changed_component_count);
    try appendVaruint(allocator, &output, manifest.changed_atom_count);
    try appendU128Le(allocator, &output, manifest.max_axis_error_coefficient);
    try appendU128Le(allocator, &output, manifest.max_atom_distance_squared_coefficient);
    try appendU128Le(allocator, &output, manifest.sum_squared_error_coefficient);
    try output.appendSlice(allocator, &manifest.source_coordinate_sha256);
    try appendVaruint(allocator, &output, manifest.history_record_count);
    try appendVaruint(allocator, &output, embedded.len);
    try output.appendSlice(allocator, embedded);
    try appendU32Le(allocator, &output, std.hash.Crc32.hash(output.items));
    return output.toOwnedSlice(allocator);
}

fn scaledStep(step: DecimalStep, places: u8) !u64 {
    if (places < step.decimal_places) return error.GridFinerThanSource;
    const multiplier = profile.pow10(places - step.decimal_places) orelse return error.GridStepOverflow;
    return std.math.mul(u64, step.numerator, multiplier) catch error.GridStepOverflow;
}

fn validateStatistics(atoms: usize, step_scaled: u64, max_axis: u128, max_atom_sq: u128, sum_sq: u128) !void {
    if (max_axis == 0 or max_atom_sq == 0 or sum_sq == 0) return error.InvalidLossStatistics;
    const step256: u256 = step_scaled;
    if (@as(u256, max_axis) * 2 > step256)
        return error.LossBoundExceeded;
    const step_sq = step256 * step256;
    const max4 = @as(u256, max_atom_sq) * 4;
    const bound3 = step_sq * 3;
    const axis_sq = @as(u256, max_axis) * max_axis;
    if (max4 > bound3 or axis_sq > max_atom_sq or max_atom_sq > sum_sq)
        return error.LossBoundExceeded;
    const total4 = @as(u256, sum_sq) * 4;
    const atom_bound = bound3 * @as(u256, atoms);
    if (total4 > atom_bound) return error.LossBoundExceeded;
}

fn validateChangedCounts(changed_components: usize, changed_atoms: usize) !void {
    if (changed_components == 0 or changed_atoms == 0 or changed_atoms > changed_components)
        return error.InvalidLossStatistics;
    const maximum = std.math.mul(usize, changed_atoms, 3) catch
        return error.ZafQSizeOverflow;
    if (changed_components > maximum) return error.InvalidLossStatistics;
}

fn materializeGridIndex(index: i64, step: DecimalStep, source_places: u8) !i64 {
    if (source_places < step.decimal_places) return error.GridFinerThanSource;
    const actual = std.math.mul(i64, index, @intCast(step.numerator)) catch
        return error.QuantizedCoordinateOverflow;
    const source_multiplier = profile.pow10(source_places - step.decimal_places) orelse
        return error.InvalidCoordinateScale;
    const source_coefficient = std.math.mul(i128, actual, source_multiplier) catch
        return error.QuantizedCoordinateOverflow;
    if (std.math.cast(i64, source_coefficient) == null)
        return error.QuantizedCoordinateOverflow;
    return actual;
}

fn sourceDigest(places: u8, exact: []const [3]i64) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("ZAF-Q-source-coordinates-v1\x00");
    hash.update(&.{places});
    var bytes: [8]u8 = undefined;
    writeU64Le(&bytes, exact.len);
    hash.update(&bytes);
    for (exact) |atom| for (atom) |value| {
        writeU64Le(&bytes, @as(u64, @bitCast(value)));
        hash.update(&bytes);
    };
    var result: [32]u8 = undefined;
    hash.final(&result);
    return result;
}

fn formatScaled(allocator: std.mem.Allocator, value: i64, places: u8) ![]u8 {
    const scale = profile.pow10(places) orelse return error.InvalidCoordinateScale;
    const negative = value < 0;
    const magnitude: u64 = if (negative) @as(u64, @intCast(-(value + 1))) + 1 else @intCast(value);
    const whole = magnitude / scale;
    const whole_text = try std.fmt.allocPrint(allocator, "{d}", .{whole});
    if (places == 0) {
        if (!negative) return whole_text;
        const result = try allocator.alloc(u8, whole_text.len + 1);
        result[0] = '-';
        @memcpy(result[1..], whole_text);
        return result;
    }
    const result = try allocator.alloc(u8, @intFromBool(negative) + whole_text.len + 1 + places);
    var offset: usize = 0;
    if (negative) {
        result[0] = '-';
        offset = 1;
    }
    @memcpy(result[offset .. offset + whole_text.len], whole_text);
    offset += whole_text.len;
    result[offset] = '.';
    var fraction = magnitude % scale;
    var index = result.len;
    while (index > offset + 1) {
        index -= 1;
        result[index] = @intCast('0' + fraction % 10);
        fraction /= 10;
    }
    return result;
}

fn rejectAuditDocument(source: document.Document) !void {
    for (source.blocks) |block| for (block.categories) |category|
        if (std.ascii.eqlIgnoreCase(category.name, "zaf_coordinate_loss"))
            return error.UnsupportedLossHistory;
}

fn rejectAuditModel(allocator: std.mem.Allocator, inner: zaf.Model) !void {
    if (inner.metadata_bcif.len == 0) return;
    var parsed = try bcif_reader.parseWithLimits(allocator, inner.metadata_bcif, zaf.metadata_limits);
    defer parsed.deinit();
    try rejectAuditDocument(parsed);
}

const Cursor = struct {
    bytes: []const u8,
    offset: usize = 0,
    fn byte(self: *Cursor) !u8 {
        if (self.offset >= self.bytes.len) return error.TruncatedZafQ;
        defer self.offset += 1;
        return self.bytes[self.offset];
    }
    fn slice(self: *Cursor, length: usize) ![]const u8 {
        const end = std.math.add(usize, self.offset, length) catch return error.TruncatedZafQ;
        if (end > self.bytes.len) return error.TruncatedZafQ;
        defer self.offset = end;
        return self.bytes[self.offset..end];
    }
    fn u16Le(self: *Cursor) !u16 {
        const b = try self.slice(2);
        return @as(u16, b[0]) | (@as(u16, b[1]) << 8);
    }
    fn u128Le(self: *Cursor) !u128 {
        const b = try self.slice(16);
        var v: u128 = 0;
        inline for (0..16) |i| v |= @as(u128, b[i]) << @intCast(i * 8);
        return v;
    }
    fn varuint(self: *Cursor) !u64 {
        var result: u64 = 0;
        var shift: u6 = 0;
        var count_bytes: usize = 0;
        while (true) {
            const b = try self.byte();
            count_bytes += 1;
            if (shift == 63 and b > 1) return error.ZafQIntegerOverflow;
            result |= @as(u64, b & 0x7f) << shift;
            if (b & 0x80 == 0) {
                if (count_bytes > 1 and b == 0) return error.NonCanonicalZafQVarint;
                return result;
            }
            if (shift >= 63) return error.ZafQIntegerOverflow;
            shift += 7;
        }
    }
    fn count(self: *Cursor) !usize {
        return std.math.cast(usize, try self.varuint()) orelse error.ZafQSizeOverflow;
    }
};

fn appendVaruint(a: std.mem.Allocator, o: *std.ArrayList(u8), input: anytype) !void {
    var v: u64 = std.math.cast(u64, input) orelse return error.ZafQSizeOverflow;
    while (v >= 128) {
        try o.append(a, @as(u8, @truncate(v)) | 0x80);
        v >>= 7;
    }
    try o.append(a, @intCast(v));
}
fn appendU16Le(a: std.mem.Allocator, o: *std.ArrayList(u8), v: u16) !void {
    inline for (0..2) |i| try o.append(a, @truncate(v >> @intCast(i * 8)));
}
fn appendU32Le(a: std.mem.Allocator, o: *std.ArrayList(u8), v: u32) !void {
    inline for (0..4) |i| try o.append(a, @truncate(v >> @intCast(i * 8)));
}
fn appendU128Le(a: std.mem.Allocator, o: *std.ArrayList(u8), v: u128) !void {
    inline for (0..16) |i| try o.append(a, @truncate(v >> @intCast(i * 8)));
}
fn readU32Le(b: []const u8) u32 {
    return @as(u32, b[0]) | (@as(u32, b[1]) << 8) | (@as(u32, b[2]) << 16) | (@as(u32, b[3]) << 24);
}
fn writeU64Le(b: *[8]u8, v_input: anytype) void {
    const v: u64 = @intCast(v_input);
    inline for (0..8) |i| b[i] = @truncate(v >> @intCast(i * 8));
}

test "decimal steps have one canonical spelling" {
    try std.testing.expectEqual(DecimalStep{ .numerator = 1, .decimal_places = 2 }, try DecimalStep.parse("0.01"));
    try std.testing.expectEqual(DecimalStep{ .numerator = 5, .decimal_places = 2 }, try DecimalStep.parse("0.05"));
    try std.testing.expectError(error.NonCanonicalDecimalStep, DecimalStep.parse("0.010"));
    try std.testing.expectError(error.InvalidDecimalStep, DecimalStep.parse("0"));
    try std.testing.expectError(error.GridStepTooLarge, DecimalStep.parse("1.1"));
}

test "materialized grid coordinates remain representable at the source scale" {
    const step = try DecimalStep.parse("0.1");
    try std.testing.expectEqual(@as(i64, 1230), try materializeGridIndex(1230, step, 3));
    try std.testing.expectError(
        error.QuantizedCoordinateOverflow,
        materializeGridIndex(std.math.maxInt(i64), step, 19),
    );
    try validateChangedCounts(3, 1);
    try std.testing.expectError(error.InvalidLossStatistics, validateChangedCounts(4, 1));
    try std.testing.expectError(error.InvalidLossStatistics, validateChangedCounts(1, 2));
}

test "standalone quantized wrapper round trips and emits mandatory audit" {
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    const bytes = try encodeBounded(std.testing.allocator, source, .{
        .step = try DecimalStep.parse("0.01"),
        .exact = .defaults(.minimal),
    });
    defer std.testing.allocator.free(bytes);
    var decoded = try decode(std.testing.allocator, bytes);
    defer decoded.deinit();
    try std.testing.expect(decoded.manifest.changed_component_count > 0);
    const text = try writeMmcif(std.testing.allocator, decoded);
    defer std.testing.allocator.free(text);
    var reparsed = try mmcif.parse(std.testing.allocator, text);
    defer reparsed.deinit();
    try std.testing.expect(reparsed.blocks[0].category("zaf_coordinate_loss") != null);
}

test "standalone wrapper accepts every compact AF2 chain shape" {
    const cases = .{
        .{ @embedFile("fixtures/af2-profile.cif"), zaf.Shape.monomer },
        .{ @embedFile("fixtures/af2-homodimer.cif"), zaf.Shape.homodimer },
        .{ @embedFile("fixtures/af2-heterodimer.cif"), zaf.Shape.heterodimer },
    };
    inline for (cases) |case| {
        var source = try mmcif.parse(std.testing.allocator, case[0]);
        defer source.deinit();
        const bytes = try encodeBounded(std.testing.allocator, source, .{
            .step = try DecimalStep.parse("0.01"),
            .exact = .defaults(.minimal),
        });
        defer std.testing.allocator.free(bytes);
        var decoded = try decode(std.testing.allocator, bytes);
        defer decoded.deinit();
        try std.testing.expectEqual(case[1], decoded.inner.shape);
    }
}

test "coordinate fidelity is orthogonal to every metadata preset" {
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    inline for (.{ zaf.Preset.archive, zaf.Preset.arena, zaf.Preset.minimal }) |preset| {
        const bytes = try encodeBounded(std.testing.allocator, source, .{
            .step = try DecimalStep.parse("0.02"),
            .exact = .defaults(preset),
        });
        defer std.testing.allocator.free(bytes);
        var decoded = try decode(std.testing.allocator, bytes);
        defer decoded.deinit();
        try std.testing.expectEqual(preset, decoded.inner.wire_preset);
        try std.testing.expectEqual(zaf.defaultOmissions(preset), decoded.inner.omissions);
        const text = try writeMmcif(std.testing.allocator, decoded);
        defer std.testing.allocator.free(text);
        var parsed = try mmcif.parse(std.testing.allocator, text);
        defer parsed.deinit();
        try std.testing.expect(parsed.blocks[0].category("zaf_coordinate_loss") != null);
    }
}

test "exact grid and forced general do not silently claim loss" {
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    try std.testing.expectError(error.NoCoordinateLoss, encodeBounded(std.testing.allocator, source, .{
        .step = try DecimalStep.parse("0.001"),
        .exact = .defaults(.minimal),
    }));
    var exact = zaf.EncodeOptions.defaults(.minimal);
    exact.shape_mode = .general;
    try std.testing.expectError(error.UnsupportedZafQShape, encodeBounded(std.testing.allocator, source, .{
        .step = try DecimalStep.parse("0.01"),
        .exact = exact,
    }));
}

test "outer checksum and canonical manifest are strict" {
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    const bytes = try encodeBounded(std.testing.allocator, source, .{ .step = try DecimalStep.parse("0.01"), .exact = .defaults(.minimal) });
    defer std.testing.allocator.free(bytes);
    bytes[bytes.len / 2] ^= 1;
    try std.testing.expectError(error.ZafQChecksumMismatch, decode(std.testing.allocator, bytes));
}

test "outer decoder rejects an unknown coordinate codec" {
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    const encoded = try encodeBounded(std.testing.allocator, source, .{
        .step = try DecimalStep.parse("0.01"),
        .exact = .defaults(.minimal),
    });
    defer std.testing.allocator.free(encoded);
    encoded[5] = 2;
    const checksum = std.hash.Crc32.hash(encoded[0 .. encoded.len - 4]);
    inline for (0..4) |index|
        encoded[encoded.len - 4 + index] = @truncate(checksum >> @intCast(index * 8));
    try std.testing.expectError(error.UnsupportedZafQCodec, decode(std.testing.allocator, encoded));
}

test "existing loss audit is rejected until history chaining is implemented" {
    const extended = try std.mem.concat(std.testing.allocator, u8, &.{
        @embedFile("fixtures/af2-profile.cif"),
        "\n_zaf_coordinate_loss.schema 1\n#\n",
    });
    defer std.testing.allocator.free(extended);
    var source = try mmcif.parse(std.testing.allocator, extended);
    defer source.deinit();
    try std.testing.expectError(error.UnsupportedLossHistory, encodeBounded(std.testing.allocator, source, .{
        .step = try DecimalStep.parse("0.01"),
        .exact = .defaults(.archive),
    }));
    try std.testing.expectError(
        error.LossHistoryWouldBeDropped,
        zaf.encodeWithOptions(std.testing.allocator, source, .defaults(.minimal)),
    );
    const archived = try zaf.encodeWithOptions(std.testing.allocator, source, .defaults(.archive));
    defer std.testing.allocator.free(archived);
    var restored = try zaf.decode(std.testing.allocator, archived);
    defer restored.deinit();
    const archive_text = try zaf.writeMmcif(std.testing.allocator, restored);
    defer std.testing.allocator.free(archive_text);
    var archive_doc = try @import("mmcif.zig").parse(std.testing.allocator, archive_text);
    defer archive_doc.deinit();
    try std.testing.expect(archive_doc.blocks[0].category("zaf_coordinate_loss") != null);
}

test "outer decoder rejects noncanonical varuint" {
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    const encoded = try encodeBounded(std.testing.allocator, source, .{
        .step = try DecimalStep.parse("0.01"),
        .exact = .defaults(.minimal),
    });
    defer std.testing.allocator.free(encoded);
    // Grid numerator starts after magic, schema, codec, flags, and rounding. Replace
    // canonical 0x01 with its overlong 0x81 0x00 spelling.
    const forged = try std.testing.allocator.alloc(u8, encoded.len + 1);
    defer std.testing.allocator.free(forged);
    @memcpy(forged[0..9], encoded[0..9]);
    forged[9] = 0x81;
    forged[10] = 0;
    @memcpy(forged[11 .. forged.len - 4], encoded[10 .. encoded.len - 4]);
    const checksum = std.hash.Crc32.hash(forged[0 .. forged.len - 4]);
    forged[forged.len - 4] = @truncate(checksum);
    forged[forged.len - 3] = @truncate(checksum >> 8);
    forged[forged.len - 2] = @truncate(checksum >> 16);
    forged[forged.len - 1] = @truncate(checksum >> 24);
    try std.testing.expectError(error.NonCanonicalZafQVarint, decode(std.testing.allocator, forged));
}
