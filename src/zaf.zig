const std = @import("std");
const Io = std.Io;
const model = @import("document.zig");
const coordinates = @import("zaf_coordinates.zig");
const profile = @import("zaf_profile.zig");

pub const magic = [_]u8{ 'Z', 'A', 'F', 1 };
pub const profile_af2_standard_aa: u8 = 1;
pub const preset_minimal: u8 = 2;
pub const predictor_axis_delta: u8 = 1;

pub const Omission = enum(u4) {
    identifier_metadata = 0,
    cross_references = 1,
    global_confidence = 2,
    provenance = 3,
    citations = 4,
    software_protocol = 5,
    secondary_structure = 6,
};

pub const minimal_omissions: u16 = 0x7f;

pub const Residue = struct {
    code: u8,
    plddt: u64,
};

pub const Chain = struct {
    id: []const u8,
    entity_id: []const u8,
    residues: []const Residue,
};

pub const Model = struct {
    arena: std.heap.ArenaAllocator,
    block_name: []const u8,
    coordinate_places: u8,
    plddt_places: u8,
    omissions: u16,
    chains: []const Chain,
    coordinates: []const [3]i64,

    pub fn deinit(self: *Model) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn atomCount(self: Model) usize {
        return self.coordinates.len;
    }

    pub fn residueCount(self: Model) usize {
        var count: usize = 0;
        for (self.chains) |chain| count += chain.residues.len;
        return count;
    }
};

const RawResidue = struct { comp: []const u8, plddt: []const u8 };
const ChainBuilder = struct {
    id: []const u8,
    entity_id: []const u8,
    residues: std.ArrayList(RawResidue) = .empty,
};

/// Encode the explicitly lossy `minimal` preset.  Callers must opt into this
/// API by name; there is no default preset that can silently discard metadata.
pub fn encodeMinimal(allocator: std.mem.Allocator, document: model.Document) ![]u8 {
    const eligibility = try profile.analyze(allocator, document);
    if (!eligibility.eligible()) return error.IneligibleAf2Profile;

    const block = document.blocks[0];
    const atom_site = block.category("atom_site").?;
    const chain_column = atom_site.column("label_asym_id").?;
    const entity_column = atom_site.column("label_entity_id").?;
    const seq_column = atom_site.column("label_seq_id").?;
    const comp_column = atom_site.column("label_comp_id").?;
    const b_column = atom_site.column("B_iso_or_equiv").?;

    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();
    var chains: std.ArrayList(ChainBuilder) = .empty;
    var last_chain: ?[]const u8 = null;
    var last_seq: ?[]const u8 = null;
    var plddt_places: u8 = 0;
    for (0..atom_site.rowCount()) |row| {
        const chain_id = chain_column.values[row].text;
        const seq_id = seq_column.values[row].text;
        const new_residue = last_chain == null or
            !std.mem.eql(u8, last_chain.?, chain_id) or
            !std.mem.eql(u8, last_seq.?, seq_id);
        if (!new_residue) continue;
        if (last_chain == null or !std.mem.eql(u8, last_chain.?, chain_id)) {
            try chains.append(scratch, .{
                .id = chain_id,
                .entity_id = entity_column.values[row].text,
            });
        }
        const b = b_column.values[row].text;
        const parsed_b = profile.parsePlainDecimal(b) orelse return error.InvalidConfidence;
        plddt_places = @max(plddt_places, parsed_b.places);
        try chains.items[chains.items.len - 1].residues.append(scratch, .{
            .comp = comp_column.values[row].text,
            .plddt = b,
        });
        last_chain = chain_id;
        last_seq = seq_id;
    }

    var coordinate_stream = try coordinates.encode(allocator, document, .axis_delta);
    defer coordinate_stream.deinit();

    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.appendSlice(allocator, &magic);
    try output.append(allocator, profile_af2_standard_aa);
    try output.append(allocator, preset_minimal);
    try output.append(allocator, predictor_axis_delta);
    try output.append(allocator, eligibility.coordinate_decimal_places);
    try output.append(allocator, plddt_places);
    try appendU16Le(allocator, &output, minimal_omissions);
    try appendString(allocator, &output, block.name);
    try appendVaruint(allocator, &output, chains.items.len);
    for (chains.items) |chain| {
        try appendString(allocator, &output, chain.id);
        try appendString(allocator, &output, chain.entity_id);
        try appendVaruint(allocator, &output, chain.residues.items.len);
        for (chain.residues.items) |residue| {
            try output.append(allocator, profile.residueCode(residue.comp) orelse return error.InvalidResidue);
        }
        for (chain.residues.items) |residue| {
            const parsed = profile.parsePlainDecimal(residue.plddt).?;
            const multiplier = profile.pow10(plddt_places - parsed.places) orelse return error.InvalidConfidence;
            const scaled = std.math.mul(i64, parsed.coefficient, @intCast(multiplier)) catch
                return error.InvalidConfidence;
            if (scaled < 0) return error.InvalidConfidence;
            try appendVaruint(allocator, &output, @as(u64, @intCast(scaled)));
        }
    }
    try appendVaruint(allocator, &output, coordinate_stream.bytes.len);
    try output.appendSlice(allocator, coordinate_stream.bytes);
    const checksum = std.hash.crc.Crc32.hash(output.items);
    try appendU32Le(allocator, &output, checksum);
    return output.toOwnedSlice(allocator);
}

pub fn decode(child_allocator: std.mem.Allocator, input: []const u8) !Model {
    if (input.len < magic.len + 7 + 4) return error.TruncatedZaf;
    if (!std.mem.eql(u8, input[0..magic.len], &magic)) return error.BadZafMagic;
    const payload_end = input.len - 4;
    const stored_checksum = readU32Le(input[payload_end..]);
    if (std.hash.crc.Crc32.hash(input[0..payload_end]) != stored_checksum)
        return error.ZafChecksumMismatch;

    var arena = std.heap.ArenaAllocator.init(child_allocator);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    var cursor = Cursor{ .bytes = input[magic.len..payload_end] };
    if (try cursor.byte() != profile_af2_standard_aa) return error.UnsupportedZafProfile;
    if (try cursor.byte() != preset_minimal) return error.UnsupportedZafPreset;
    if (try cursor.byte() != predictor_axis_delta) return error.UnsupportedCoordinatePredictor;
    const coordinate_places = try cursor.byte();
    const plddt_places = try cursor.byte();
    _ = profile.pow10(coordinate_places) orelse return error.InvalidCoordinateScale;
    _ = profile.pow10(plddt_places) orelse return error.InvalidConfidenceScale;
    const omissions = try cursor.u16Le();
    if (omissions != minimal_omissions) return error.InvalidOmissionManifest;
    const block_name = try cursor.string(allocator);
    const chain_count = try cursor.count();
    if (chain_count == 0 or chain_count > cursor.bytes.len - cursor.offset) return error.InvalidChainCount;
    const chains = try allocator.alloc(Chain, chain_count);
    var atom_count: usize = 0;
    for (chains) |*chain| {
        const id = try cursor.string(allocator);
        const entity_id = try cursor.string(allocator);
        const residue_count = try cursor.count();
        if (residue_count == 0 or residue_count > cursor.bytes.len - cursor.offset)
            return error.InvalidResidueCount;
        const residues = try allocator.alloc(Residue, residue_count);
        for (residues) |*residue| {
            residue.code = try cursor.byte();
            const comp = profile.residueName(residue.code) orelse return error.InvalidResidueCode;
            atom_count = std.math.add(usize, atom_count, profile.atomTopology(comp).?.len) catch
                return error.ZafSizeOverflow;
        }
        const confidence_scale = profile.pow10(plddt_places).?;
        const maximum_confidence = std.math.mul(u64, confidence_scale, 100) catch
            return error.InvalidConfidenceScale;
        for (residues) |*residue| {
            residue.plddt = try cursor.varuint();
            if (residue.plddt > maximum_confidence) return error.InvalidConfidence;
        }
        chain.* = .{ .id = id, .entity_id = entity_id, .residues = residues };
    }
    const coordinate_length = try cursor.count();
    const minimum_coordinate_length = std.math.mul(usize, atom_count, 3) catch
        return error.ZafSizeOverflow;
    if (coordinate_length < minimum_coordinate_length) return error.InvalidCoordinateSectionLength;
    const coordinate_bytes = try cursor.slice(coordinate_length);
    if (cursor.offset != cursor.bytes.len) return error.TrailingZafData;
    const decoded_coordinates = try coordinates.decode(allocator, coordinate_bytes, atom_count, .axis_delta);
    try validateEntitySequences(chains);
    return .{
        .arena = arena,
        .block_name = block_name,
        .coordinate_places = coordinate_places,
        .plddt_places = plddt_places,
        .omissions = omissions,
        .chains = chains,
        .coordinates = decoded_coordinates,
    };
}

pub fn writeMinimalMmcif(allocator: std.mem.Allocator, source: Model) ![]u8 {
    var output: Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    const writer = &output.writer;
    if (!safeUnquoted(source.block_name)) return error.InvalidBlockName;
    try writer.print("data_{s}\n#\n", .{source.block_name});

    try writer.writeAll("loop_\n_entry.id\n");
    try writeToken(writer, source.block_name);
    try writer.writeAll("\n#\n");

    try writer.writeAll("loop_\n_entity.id\n_entity.type\n");
    for (source.chains, 0..) |chain, index| {
        if (!firstEntity(source.chains, index)) continue;
        try writeToken(writer, chain.entity_id);
        try writer.writeAll(" polymer\n");
    }
    try writer.writeAll("#\nloop_\n_entity_poly.entity_id\n_entity_poly.type\n_entity_poly.pdbx_seq_one_letter_code\n");
    for (source.chains, 0..) |chain, index| {
        if (!firstEntity(source.chains, index)) continue;
        try writeToken(writer, chain.entity_id);
        try writer.writeAll(" 'polypeptide(L)' ");
        for (chain.residues) |residue| try writer.writeByte(profile.residueLetter(residue.code).?);
        try writer.writeByte('\n');
    }

    try writer.writeAll("#\nloop_\n_struct_asym.id\n_struct_asym.entity_id\n");
    for (source.chains) |chain| {
        try writeToken(writer, chain.id);
        try writer.writeByte(' ');
        try writeToken(writer, chain.entity_id);
        try writer.writeByte('\n');
    }

    try writer.writeAll("#\nloop_\n_entity_poly_seq.entity_id\n_entity_poly_seq.num\n_entity_poly_seq.mon_id\n_entity_poly_seq.hetero\n");
    for (source.chains, 0..) |chain, index| {
        if (!firstEntity(source.chains, index)) continue;
        for (chain.residues, 1..) |residue, seq| {
            try writeToken(writer, chain.entity_id);
            try writer.print(" {d} {s} n\n", .{ seq, profile.residueName(residue.code).? });
        }
    }

    try writer.writeAll(
        "#\nloop_\n" ++
            "_atom_site.group_PDB\n_atom_site.id\n_atom_site.type_symbol\n_atom_site.label_atom_id\n" ++
            "_atom_site.label_alt_id\n_atom_site.label_comp_id\n_atom_site.label_asym_id\n" ++
            "_atom_site.label_entity_id\n_atom_site.label_seq_id\n_atom_site.pdbx_PDB_ins_code\n" ++
            "_atom_site.Cartn_x\n_atom_site.Cartn_y\n_atom_site.Cartn_z\n_atom_site.occupancy\n" ++
            "_atom_site.B_iso_or_equiv\n_atom_site.pdbx_formal_charge\n_atom_site.auth_seq_id\n" ++
            "_atom_site.auth_asym_id\n_atom_site.pdbx_PDB_model_num\n_atom_site.auth_comp_id\n",
    );
    var atom_index: usize = 0;
    for (source.chains) |chain| {
        for (chain.residues, 1..) |residue, seq| {
            const comp = profile.residueName(residue.code).?;
            for (profile.atomTopology(comp).?) |atom_name| {
                const coordinate = source.coordinates[atom_index];
                try writer.print("ATOM {d} {s} {s} . {s} ", .{ atom_index + 1, atom_name[0..1], atom_name, comp });
                try writeToken(writer, chain.id);
                try writer.writeByte(' ');
                try writeToken(writer, chain.entity_id);
                try writer.print(" {d} ? ", .{seq});
                try writeScaledSigned(writer, coordinate[0], source.coordinate_places);
                try writer.writeByte(' ');
                try writeScaledSigned(writer, coordinate[1], source.coordinate_places);
                try writer.writeByte(' ');
                try writeScaledSigned(writer, coordinate[2], source.coordinate_places);
                try writer.writeAll(" 1 ");
                try writeScaledUnsigned(writer, residue.plddt, source.plddt_places);
                try writer.print(" ? {d} ", .{seq});
                try writeToken(writer, chain.id);
                try writer.print(" 1 {s}\n", .{comp});
                atom_index += 1;
            }
        }
    }
    if (atom_index != source.coordinates.len) return error.CoordinateCountMismatch;

    try writer.writeAll(
        "#\nloop_\n_ma_qa_metric.id\n_ma_qa_metric.name\n_ma_qa_metric.type\n_ma_qa_metric.mode\n_ma_qa_metric.software_group_id\n" ++
            "1 pLDDT pLDDT local ?\n" ++
            "#\nloop_\n_ma_qa_metric_local.label_asym_id\n_ma_qa_metric_local.label_comp_id\n" ++
            "_ma_qa_metric_local.label_seq_id\n_ma_qa_metric_local.metric_id\n" ++
            "_ma_qa_metric_local.metric_value\n_ma_qa_metric_local.model_id\n" ++
            "_ma_qa_metric_local.ordinal_id\n",
    );
    var ordinal: usize = 1;
    for (source.chains) |chain| {
        for (chain.residues, 1..) |residue, seq| {
            try writeToken(writer, chain.id);
            try writer.print(" {s} {d} 1 ", .{ profile.residueName(residue.code).?, seq });
            try writeScaledUnsigned(writer, residue.plddt, source.plddt_places);
            try writer.print(" 1 {d}\n", .{ordinal});
            ordinal += 1;
        }
    }
    try writer.writeAll("#\n");
    return output.toOwnedSlice();
}

fn validateEntitySequences(chains: []const Chain) !void {
    for (chains, 0..) |chain, index| {
        if (chain.id.len == 0 or chain.entity_id.len == 0) return error.InvalidChainIdentifier;
        for (chains[0..index]) |previous| {
            if (std.mem.eql(u8, chain.id, previous.id)) return error.DuplicateChainIdentifier;
        }
        for (chains[0..index]) |previous| {
            if (!std.mem.eql(u8, chain.entity_id, previous.entity_id)) continue;
            if (chain.residues.len != previous.residues.len) return error.EntitySequenceMismatch;
            for (chain.residues, previous.residues) |left, right| {
                if (left.code != right.code) return error.EntitySequenceMismatch;
            }
        }
    }
}

fn firstEntity(chains: []const Chain, index: usize) bool {
    for (chains[0..index]) |previous| {
        if (std.mem.eql(u8, chains[index].entity_id, previous.entity_id)) return false;
    }
    return true;
}

const Cursor = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn byte(self: *Cursor) !u8 {
        if (self.offset >= self.bytes.len) return error.TruncatedZaf;
        defer self.offset += 1;
        return self.bytes[self.offset];
    }

    fn slice(self: *Cursor, length: usize) ![]const u8 {
        const end = std.math.add(usize, self.offset, length) catch return error.ZafSizeOverflow;
        if (end > self.bytes.len) return error.TruncatedZaf;
        defer self.offset = end;
        return self.bytes[self.offset..end];
    }

    fn u16Le(self: *Cursor) !u16 {
        const bytes = try self.slice(2);
        return @as(u16, bytes[0]) | (@as(u16, bytes[1]) << 8);
    }

    fn varuint(self: *Cursor) !u64 {
        var value: u64 = 0;
        var shift: u6 = 0;
        while (true) {
            const current = try self.byte();
            if (shift == 63 and current > 1) return error.ZafSizeOverflow;
            value |= @as(u64, current & 0x7f) << shift;
            if (current & 0x80 == 0) return value;
            if (shift >= 63) return error.ZafSizeOverflow;
            shift += 7;
        }
    }

    fn count(self: *Cursor) !usize {
        return std.math.cast(usize, try self.varuint()) orelse error.ZafSizeOverflow;
    }

    fn string(self: *Cursor, allocator: std.mem.Allocator) ![]const u8 {
        return allocator.dupe(u8, try self.slice(try self.count()));
    }
};

fn appendVaruint(allocator: std.mem.Allocator, output: *std.ArrayList(u8), input: anytype) !void {
    var value: u64 = @intCast(input);
    while (value >= 128) {
        try output.append(allocator, @as(u8, @truncate(value)) | 0x80);
        value >>= 7;
    }
    try output.append(allocator, @intCast(value));
}

fn appendString(allocator: std.mem.Allocator, output: *std.ArrayList(u8), value: []const u8) !void {
    try appendVaruint(allocator, output, value.len);
    try output.appendSlice(allocator, value);
}

fn appendU16Le(allocator: std.mem.Allocator, output: *std.ArrayList(u8), value: u16) !void {
    try output.append(allocator, @truncate(value));
    try output.append(allocator, @truncate(value >> 8));
}

fn appendU32Le(allocator: std.mem.Allocator, output: *std.ArrayList(u8), value: u32) !void {
    try output.append(allocator, @truncate(value));
    try output.append(allocator, @truncate(value >> 8));
    try output.append(allocator, @truncate(value >> 16));
    try output.append(allocator, @truncate(value >> 24));
}

fn readU32Le(bytes: []const u8) u32 {
    return @as(u32, bytes[0]) |
        (@as(u32, bytes[1]) << 8) |
        (@as(u32, bytes[2]) << 16) |
        (@as(u32, bytes[3]) << 24);
}

fn safeUnquoted(value: []const u8) bool {
    if (value.len == 0 or std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "?")) return false;
    if (value[0] == '_') return false;
    const reserved = [_][]const u8{ "loop_", "stop_", "global_" };
    for (reserved) |keyword| if (std.ascii.eqlIgnoreCase(value, keyword)) return false;
    if (std.ascii.startsWithIgnoreCase(value, "data_") or std.ascii.startsWithIgnoreCase(value, "save_"))
        return false;
    for (value) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.')) return false;
    }
    return true;
}

fn writeToken(writer: *Io.Writer, value: []const u8) !void {
    if (safeUnquoted(value)) return writer.writeAll(value);
    if (std.mem.indexOfScalar(u8, value, '\'') == null) return writer.print("'{s}'", .{value});
    if (std.mem.indexOfScalar(u8, value, '"') == null) return writer.print("\"{s}\"", .{value});
    return error.UnsupportedCifToken;
}

fn writeScaledSigned(writer: *Io.Writer, value: i64, places: u8) !void {
    if (value < 0) try writer.writeByte('-');
    const magnitude: u64 = if (value < 0)
        @as(u64, @intCast(-(value + 1))) + 1
    else
        @intCast(value);
    return writeScaledUnsigned(writer, magnitude, places);
}

fn writeScaledUnsigned(writer: *Io.Writer, value: u64, places: u8) !void {
    const scale = profile.pow10(places) orelse return error.InvalidScale;
    try writer.print("{d}", .{value / scale});
    if (places == 0) return;
    try writer.writeByte('.');
    var divisor = scale / 10;
    var remainder = value % scale;
    for (0..places) |_| {
        try writer.writeByte(@intCast('0' + remainder / divisor));
        remainder %= divisor;
        if (divisor > 1) divisor /= 10;
    }
}

test "minimal ZAF round trip reconstructs an eligible exact-coordinate CIF" {
    const mmcif = @import("mmcif.zig");
    const source_bytes = @embedFile("fixtures/af2-profile.cif");
    var source = try mmcif.parse(std.testing.allocator, source_bytes);
    defer source.deinit();
    const encoded = try encodeMinimal(std.testing.allocator, source);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualSlices(u8, &magic, encoded[0..magic.len]);

    var decoded = try decode(std.testing.allocator, encoded);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(usize, 1), decoded.residueCount());
    try std.testing.expectEqual(@as(usize, 4), decoded.atomCount());
    try std.testing.expectEqual([3]i64{ -1200, 0, 2345 }, decoded.coordinates[0]);
    const reconstructed = try writeMinimalMmcif(std.testing.allocator, decoded);
    defer std.testing.allocator.free(reconstructed);
    var reparsed = try mmcif.parse(std.testing.allocator, reconstructed);
    defer reparsed.deinit();
    const report = try profile.analyze(std.testing.allocator, reparsed);
    try std.testing.expect(report.eligible());
}

test "minimal ZAF detects corruption" {
    const mmcif = @import("mmcif.zig");
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    const encoded = try encodeMinimal(std.testing.allocator, source);
    defer std.testing.allocator.free(encoded);
    encoded[encoded.len / 2] ^= 1;
    try std.testing.expectError(error.ZafChecksumMismatch, decode(std.testing.allocator, encoded));
}
