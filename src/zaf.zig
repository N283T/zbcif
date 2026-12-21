const std = @import("std");
const Io = std.Io;
const zbiokit_bcif = @import("zbiokit_bcif");
const model = zbiokit_bcif.document;
const coordinates = @import("zaf_coordinates.zig");
const profile = @import("zaf_profile.zig");
const bcif = zbiokit_bcif.encode_mod;
const bcif_reader = zbiokit_bcif.decode_mod;
const mmcif = @import("mmcif.zig");
const mmcif_writer = @import("mmcif_writer.zig");

pub const magic = [_]u8{ 'Z', 'A', 'F', 1 };
pub const profile_af2_standard_aa: u8 = 1;
pub const predictor_axis_delta: u8 = 1;
pub const predictor_paired_rigid_delta: u8 = 2;
pub const max_chain_count: usize = 4096;
pub const max_residue_count: usize = 1_000_000;
pub const max_atom_count: usize = 20_000_000;
pub const metadata_limits = bcif_reader.Limits{
    .max_messagepack_items = 100_000,
    .max_messagepack_depth = 32,
    .max_blocks = 1,
    .max_categories_per_block = 4096,
    .max_columns_per_category = 4096,
    .max_rows_per_category = max_residue_count,
    .max_total_values = 20_000_000,
    .max_transform_values = 20_000_000,
    .max_encodings = 32,
};

pub const Preset = enum(u8) {
    archive = 0,
    arena = 1,
    minimal = 2,
    custom = 3,
};

pub const Shape = profile.ChainShape;

pub const ShapeMode = enum {
    auto,
    general,
    monomer,
    homodimer,
    heterodimer,
};

pub const CoordinatePredictor = enum(u8) {
    axis_delta = predictor_axis_delta,
    paired_rigid_delta = predictor_paired_rigid_delta,
};

pub const Omission = enum(u4) {
    identifier_metadata = 0,
    cross_references = 1,
    optional_confidence = 2,
    provenance = 3,
    citations = 4,
    software_protocol = 5,
    secondary_structure = 6,
    unknown_metadata = 7,
    auxiliary_structure = 8,
};

pub const omission_unknown_metadata: u16 = 1 << 7;
pub const omission_auxiliary_structure: u16 = 1 << 8;
pub const known_omissions: u16 = 0x1ff;
pub const archive_omissions: u16 = 0;
pub const arena_omissions: u16 = 0xf8;
pub const minimal_omissions_legacy: u16 = 0x7f;
pub const minimal_omissions: u16 = 0x1ff;

pub const EncodeOptions = struct {
    base_preset: Preset,
    omissions: u16,
    shape_mode: ShapeMode = .auto,

    pub fn defaults(preset: Preset) EncodeOptions {
        return .{ .base_preset = preset, .omissions = defaultOmissions(preset) };
    }
};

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
    wire_preset: Preset,
    base_preset: Preset,
    block_name: []const u8,
    coordinate_places: u8,
    plddt_places: u8,
    omissions: u16,
    shape: Shape,
    coordinate_predictor: CoordinatePredictor,
    chains: []const Chain,
    coordinates: []const [3]i64,
    atom_site_index: usize = 0,
    metadata_bcif: []const u8 = &.{},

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

/// Allocation-free section map for one complete standalone ZAF file.
///
/// `core_prefix` begins at the magic and ends immediately after the coordinate
/// section.  The returned slices borrow from the caller's input.
pub const StandaloneLayout = struct {
    wire_preset: Preset,
    base_preset: Preset,
    wire_omissions: u16,
    omissions: u16,
    shape: Shape,
    coordinate_predictor: CoordinatePredictor,
    block_name: []const u8,
    core_prefix: []const u8,
    atom_site_index: usize,
    metadata_bcif: []const u8,
    checksum_offset: usize,
};

/// Metadata tail used to turn a validated core prefix back into a standalone
/// archive, arena, or custom ZAF file.
pub const MetadataAttachment = struct {
    base_preset: Preset,
    atom_site_index: usize,
    bcif: []const u8,
};

const RawResidue = struct { comp: []const u8, plddt: []const u8 };
const ChainBuilder = struct {
    id: []const u8,
    entity_id: []const u8,
    residues: std.ArrayList(RawResidue) = .empty,
};

const EncodedMetadata = struct { atom_site_index: usize, bytes: []u8 };

pub fn defaultOmissions(preset: Preset) u16 {
    return switch (preset) {
        .archive => archive_omissions,
        .arena => arena_omissions,
        .minimal => minimal_omissions,
        .custom => known_omissions,
    };
}

pub fn profileByte(shape: Shape) u8 {
    return profile_af2_standard_aa | (@as(u8, @backingInt(shape)) << 6);
}

pub fn shapeFromProfileByte(value: u8) !Shape {
    if (value & 0x3f != profile_af2_standard_aa) return error.UnsupportedZafProfile;
    return @fromBackingInt(@intCast(value >> 6));
}

fn selectShape(
    document: model.Document,
    report: profile.Report,
    chains: []const ChainBuilder,
    mode: ShapeMode,
) !Shape {
    const body_shape: Shape = blk: {
        if (chains.len == 1 and std.mem.eql(u8, chains[0].id, "A") and
            std.mem.eql(u8, chains[0].entity_id, "1")) break :blk .monomer;
        if (chains.len == 2 and std.mem.eql(u8, chains[0].id, "A") and
            std.mem.eql(u8, chains[1].id, "B"))
        {
            if (std.mem.eql(u8, chains[0].entity_id, "1") and
                std.mem.eql(u8, chains[1].entity_id, "1") and
                sameResidueSequence(chains[0], chains[1])) break :blk .homodimer;
            if ((std.mem.eql(u8, chains[0].entity_id, "1") and
                std.mem.eql(u8, chains[1].entity_id, "2")) or
                (std.mem.eql(u8, chains[0].entity_id, "2") and
                    std.mem.eql(u8, chains[1].entity_id, "1"))) break :blk .heterodimer;
        }
        break :blk .general;
    };
    const analyzed_shape: Shape = @fromBackingInt(@intCast(@backingInt(profile.preferredChainShape(document, report))));
    const inferred: Shape = if (body_shape == analyzed_shape) body_shape else .general;
    return switch (mode) {
        .auto => inferred,
        .general => .general,
        .monomer => if (inferred == .monomer) .monomer else error.ShapePredicateMismatch,
        .homodimer => if (inferred == .homodimer) .homodimer else error.ShapePredicateMismatch,
        .heterodimer => if (inferred == .heterodimer) .heterodimer else error.ShapePredicateMismatch,
    };
}

fn sameResidueSequence(a: ChainBuilder, b: ChainBuilder) bool {
    if (a.residues.items.len != b.residues.items.len) return false;
    for (a.residues.items, b.residues.items) |left, right| {
        if (!std.mem.eql(u8, left.comp, right.comp)) return false;
    }
    return true;
}

fn encodeMetadata(
    allocator: std.mem.Allocator,
    document: model.Document,
    omissions: u16,
) !EncodedMetadata {
    const source = document.blocks[0];
    var retained_count: usize = 0;
    var atom_site_index: usize = 0;
    var saw_atom_site = false;
    for (source.categories) |category| {
        if (std.mem.eql(u8, category.name, "atom_site")) {
            atom_site_index = retained_count;
            saw_atom_site = true;
            continue;
        }
        if (retainCategory(category.name, omissions)) retained_count += 1;
    }
    if (!saw_atom_site) return error.MissingAtomSite;

    var arena = std.heap.ArenaAllocator.init(allocator);
    const temporary_allocator = arena.allocator();
    const categories = try temporary_allocator.alloc(model.Category, retained_count);
    var index: usize = 0;
    for (source.categories) |category| {
        if (std.mem.eql(u8, category.name, "atom_site")) continue;
        if (!retainCategory(category.name, omissions)) continue;
        categories[index] = category;
        index += 1;
    }
    const blocks = try temporary_allocator.alloc(model.DataBlock, 1);
    blocks[0] = .{ .name = source.name, .categories = categories };
    var temporary = model.Document{ .arena = arena, .blocks = blocks };
    defer temporary.deinit();
    return .{ .atom_site_index = atom_site_index, .bytes = try bcif.encodeAllStrings(allocator, temporary) };
}

fn retainCategory(name: []const u8, omissions: u16) bool {
    const group = profile.classifyCategory(name) orelse
        return omissions & omission_unknown_metadata == 0;
    if (group == .structural_recipe)
        return omissions & omission_auxiliary_structure == 0;
    const bit: u4 = switch (group) {
        .structural_recipe => unreachable,
        .identifiers => 0,
        .cross_references => 1,
        .confidence => 2,
        .provenance => 3,
        .citations => 4,
        .software_protocol => 5,
        .secondary_structure => 6,
    };
    return omissions & (@as(u16, 1) << bit) == 0;
}

/// Encode the explicitly lossy `minimal` preset.  Callers must opt into this
/// API by name; there is no default preset that can silently discard metadata.
pub fn encodeMinimal(allocator: std.mem.Allocator, document: model.Document) ![]u8 {
    return encodeWithOptions(allocator, document, .defaults(.minimal));
}

pub fn encodeWithOptions(
    allocator: std.mem.Allocator,
    document: model.Document,
    options: EncodeOptions,
) ![]u8 {
    if (options.base_preset == .custom or options.omissions & ~known_omissions != 0)
        return error.InvalidEncodeOptions;
    if (containsCoordinateLossAudit(document) and
        options.omissions & omission_unknown_metadata != 0)
        return error.LossHistoryWouldBeDropped;
    try mmcif_writer.validate(document);
    const eligibility = try profile.analyze(allocator, document);
    if (!eligibility.eligibleForArchive()) return error.IneligibleAf2Profile;
    if (!fitsStandaloneLimits(eligibility)) return error.ZafProfileTooLarge;

    const wire_preset: Preset = if (options.omissions == defaultOmissions(options.base_preset))
        options.base_preset
    else
        .custom;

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

    const shape = try selectShape(document, eligibility, chains.items, options.shape_mode);

    var coordinate_stream = try coordinates.encode(allocator, document, .axis_delta);
    defer coordinate_stream.deinit();
    var coordinate_predictor: CoordinatePredictor = .axis_delta;
    var rigid_stream: ?coordinates.RigidEncoded = null;
    defer if (rigid_stream) |*stream| stream.deinit();
    if (shape == .homodimer) {
        const pair_count = coordinate_stream.atom_count / 2;
        if (pair_count != 0 and pair_count * 2 == coordinate_stream.atom_count) {
            const scaled = try coordinates.decode(
                allocator,
                coordinate_stream.bytes,
                coordinate_stream.atom_count,
                .axis_delta,
            );
            defer allocator.free(scaled);
            rigid_stream = coordinates.encodeRigidPairs(
                allocator,
                scaled[0..pair_count],
                scaled[pair_count..],
            ) catch null;
            if (rigid_stream) |stream| {
                if (stream.bytes.len < coordinate_stream.bytes.len)
                    coordinate_predictor = .paired_rigid_delta;
            }
        }
    }
    const coordinate_bytes = if (coordinate_predictor == .paired_rigid_delta)
        rigid_stream.?.bytes
    else
        coordinate_stream.bytes;

    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.appendSlice(allocator, &magic);
    try output.append(allocator, profileByte(shape));
    try output.append(allocator, @backingInt(wire_preset));
    try output.append(allocator, @backingInt(coordinate_predictor));
    try output.append(allocator, eligibility.coordinate_decimal_places);
    try output.append(allocator, plddt_places);
    try appendU16Le(allocator, &output, options.omissions);
    try appendString(allocator, &output, block.name);
    switch (shape) {
        .general => {
            try appendVaruint(allocator, &output, chains.items.len);
            for (chains.items) |chain| {
                try appendString(allocator, &output, chain.id);
                try appendString(allocator, &output, chain.entity_id);
                try appendResidueCodes(allocator, &output, chain);
                try appendConfidence(allocator, &output, chain, plddt_places);
            }
        },
        .monomer => {
            try appendResidueCodes(allocator, &output, chains.items[0]);
            try appendConfidence(allocator, &output, chains.items[0], plddt_places);
        },
        .homodimer => {
            try appendResidueCodes(allocator, &output, chains.items[0]);
            try appendConfidence(allocator, &output, chains.items[0], plddt_places);
            try appendConfidence(allocator, &output, chains.items[1], plddt_places);
        },
        .heterodimer => {
            const reversed = std.mem.eql(u8, chains.items[0].entity_id, "2");
            try output.append(allocator, @intFromBool(reversed));
            for (chains.items) |chain| {
                try appendResidueCodes(allocator, &output, chain);
                try appendConfidence(allocator, &output, chain, plddt_places);
            }
        },
    }
    try appendVaruint(allocator, &output, coordinate_bytes.len);
    try output.appendSlice(allocator, coordinate_bytes);
    if (wire_preset != .minimal) {
        if (wire_preset == .custom) try output.append(allocator, @backingInt(options.base_preset));
        const metadata = try encodeMetadata(allocator, document, options.omissions);
        defer allocator.free(metadata.bytes);
        try appendVaruint(allocator, &output, metadata.atom_site_index);
        try appendVaruint(allocator, &output, metadata.bytes.len);
        try output.appendSlice(allocator, metadata.bytes);
    }
    const checksum = std.hash.Crc32.hash(output.items);
    try appendU32Le(allocator, &output, checksum);
    return output.toOwnedSlice(allocator);
}

fn containsCoordinateLossAudit(document: model.Document) bool {
    for (document.blocks) |block| for (block.categories) |category| {
        if (std.ascii.eqlIgnoreCase(category.name, "zaf_coordinate_loss")) return true;
    };
    return false;
}

fn appendResidueCodes(
    allocator: std.mem.Allocator,
    output: *std.ArrayList(u8),
    chain: ChainBuilder,
) !void {
    try appendVaruint(allocator, output, chain.residues.items.len);
    for (chain.residues.items) |residue| {
        try output.append(allocator, profile.residueCode(residue.comp) orelse return error.InvalidResidue);
    }
}

fn appendConfidence(
    allocator: std.mem.Allocator,
    output: *std.ArrayList(u8),
    chain: ChainBuilder,
    places: u8,
) !void {
    for (chain.residues.items) |residue| {
        const parsed = profile.parsePlainDecimal(residue.plddt).?;
        const multiplier = profile.pow10(places - parsed.places) orelse return error.InvalidConfidence;
        const scaled = std.math.mul(i64, parsed.coefficient, @intCast(multiplier)) catch
            return error.InvalidConfidence;
        if (scaled < 0) return error.InvalidConfidence;
        try appendVaruint(allocator, output, @as(u64, @intCast(scaled)));
    }
}

pub fn fitsStandaloneLimits(report: profile.Report) bool {
    return report.chains <= max_chain_count and
        report.residues <= max_residue_count and
        report.atoms <= max_atom_count;
}

pub const CorePrefixLayout = struct {
    wire_preset: Preset,
    wire_omissions: u16,
    omissions: u16,
    shape: Shape,
    coordinate_predictor: CoordinatePredictor,
    block_name: []const u8,
    end: usize,
};

/// Scan and validate the framing and core payload of a complete standalone
/// ZAF without allocating or decoding its metadata BinaryCIF document.
pub fn scanLayout(input: []const u8) !StandaloneLayout {
    if (input.len < magic.len + 7 + 4) return error.TruncatedZaf;
    if (!std.mem.eql(u8, input[0..magic.len], &magic)) return error.BadZafMagic;
    const checksum_offset = input.len - 4;
    const stored_checksum = readU32Le(input[checksum_offset..]);
    if (std.hash.Crc32.hash(input[0..checksum_offset]) != stored_checksum)
        return error.ZafChecksumMismatch;

    const core = try scanCorePrefixForCollection(input[0..checksum_offset]);
    var cursor = Cursor{ .bytes = input[core.end..checksum_offset] };
    var base_preset = core.wire_preset;
    var atom_site_index: usize = 0;
    var metadata_bcif: []const u8 = &.{};
    if (core.wire_preset != .minimal) {
        if (core.wire_preset == .custom) {
            base_preset = std.enums.fromInt(Preset, try cursor.byte()) orelse
                return error.UnsupportedZafPreset;
            if (base_preset == .custom) return error.UnsupportedZafPreset;
            if (core.omissions == defaultOmissions(base_preset))
                return error.NonCanonicalCustomPreset;
        }
        atom_site_index = try cursor.count();
        metadata_bcif = try cursor.slice(try cursor.count());
    }
    if (cursor.offset != cursor.bytes.len) return error.TrailingZafData;
    return .{
        .wire_preset = core.wire_preset,
        .base_preset = base_preset,
        .wire_omissions = core.wire_omissions,
        .omissions = core.omissions,
        .shape = core.shape,
        .coordinate_predictor = core.coordinate_predictor,
        .block_name = core.block_name,
        .core_prefix = input[0..core.end],
        .atom_site_index = atom_site_index,
        .metadata_bcif = metadata_bcif,
        .checksum_offset = checksum_offset,
    };
}

/// Rebuild a complete standalone ZAF from a core prefix returned by
/// `scanLayout` and either no tail (minimal) or resolved metadata.  The result
/// is passed through the ordinary decoder before it is returned, so collection
/// template resolution cannot bypass metadata/core or resource validation.
pub fn rebuildStandalone(
    allocator: std.mem.Allocator,
    core_prefix: []const u8,
    attachment: ?MetadataAttachment,
) ![]u8 {
    const core = try scanCorePrefixForCollection(core_prefix);
    if (core.end != core_prefix.len) return error.TrailingZafData;

    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.appendSlice(allocator, core_prefix);
    if (core.wire_preset == .minimal) {
        if (attachment != null) return error.MetadataContradictsManifest;
    } else {
        const metadata = attachment orelse return error.IncompleteMetadataSection;
        var base_preset = core.wire_preset;
        if (core.wire_preset == .custom) {
            base_preset = metadata.base_preset;
            if (base_preset == .custom) return error.UnsupportedZafPreset;
            if (core.omissions == defaultOmissions(base_preset))
                return error.NonCanonicalCustomPreset;
            try output.append(allocator, @backingInt(base_preset));
        } else if (metadata.base_preset != core.wire_preset) {
            return error.UnsupportedZafPreset;
        }
        try validateMetadata(
            allocator,
            metadata.bcif,
            core.block_name,
            metadata.atom_site_index,
            core.omissions,
        );
        try appendVaruint(allocator, &output, metadata.atom_site_index);
        try appendVaruint(allocator, &output, metadata.bcif.len);
        try output.appendSlice(allocator, metadata.bcif);
    }
    const checksum = std.hash.Crc32.hash(output.items);
    try appendU32Le(allocator, &output, checksum);

    // This deliberately uses the public path rather than duplicating the
    // expensive semantic validation performed for metadata-bearing files.
    var decoded = try decode(allocator, output.items);
    decoded.deinit();
    return output.toOwnedSlice(allocator);
}

/// Validate a collection-embedded standalone core prefix without requiring a
/// metadata tail or checksum. Collection readers must still resolve metadata
/// through `rebuildStandalone`, which performs the full semantic validation.
pub fn scanCorePrefixForCollection(input: []const u8) !CorePrefixLayout {
    if (input.len < magic.len + 7) return error.TruncatedZaf;
    if (!std.mem.eql(u8, input[0..magic.len], &magic)) return error.BadZafMagic;
    var cursor = Cursor{ .bytes = input[magic.len..] };
    const shape = try shapeFromProfileByte(try cursor.byte());
    const wire_preset = std.enums.fromInt(Preset, try cursor.byte()) orelse
        return error.UnsupportedZafPreset;
    const coordinate_predictor = std.enums.fromInt(CoordinatePredictor, try cursor.byte()) orelse
        return error.UnsupportedCoordinatePredictor;
    const coordinate_places = try cursor.byte();
    const plddt_places = try cursor.byte();
    _ = profile.pow10(coordinate_places) orelse return error.InvalidCoordinateScale;
    const confidence_scale = profile.pow10(plddt_places) orelse
        return error.InvalidConfidenceScale;
    const maximum_confidence = std.math.mul(u64, confidence_scale, 100) catch
        return error.InvalidConfidenceScale;
    const wire_omissions = try cursor.u16Le();
    if (wire_omissions & ~known_omissions != 0) return error.InvalidOmissionManifest;
    switch (wire_preset) {
        .archive => if (wire_omissions != archive_omissions) return error.InvalidOmissionManifest,
        .arena => if (wire_omissions != arena_omissions) return error.InvalidOmissionManifest,
        .minimal => if (wire_omissions != minimal_omissions and
            wire_omissions != minimal_omissions_legacy) return error.InvalidOmissionManifest,
        .custom => {},
    }
    const omissions = if (wire_preset == .minimal and wire_omissions == minimal_omissions_legacy)
        minimal_omissions
    else
        wire_omissions;
    const block_name = try cursor.stringBorrowed();
    if (!std.unicode.utf8ValidateSlice(block_name) or !safeUnquoted(block_name))
        return error.InvalidBlockName;

    var atom_count: usize = 0;
    var residue_total: usize = 0;
    var paired_atom_count: usize = 0;
    switch (shape) {
        .general => {
            const chain_count = try cursor.count();
            if (chain_count == 0 or chain_count > max_chain_count or
                chain_count > cursor.bytes.len - cursor.offset) return error.InvalidChainCount;
            var previous_chain_ids: [max_chain_count][]const u8 = undefined;
            var previous_entity_ids: [max_chain_count][]const u8 = undefined;
            var previous_residue_codes: [max_chain_count][]const u8 = undefined;
            var chain_index: usize = 0;
            while (chain_index < chain_count) : (chain_index += 1) {
                const chain_id = try cursor.stringBorrowed();
                const entity_id = try cursor.stringBorrowed();
                if (!std.unicode.utf8ValidateSlice(chain_id) or !safeUnquoted(chain_id) or
                    !std.unicode.utf8ValidateSlice(entity_id) or !safeUnquoted(entity_id))
                    return error.InvalidChainIdentifier;
                for (previous_chain_ids[0..chain_index]) |previous| {
                    if (std.mem.eql(u8, chain_id, previous)) return error.DuplicateChainIdentifier;
                }
                previous_chain_ids[chain_index] = chain_id;
                previous_entity_ids[chain_index] = entity_id;

                const scanned = try scanResidueCodes(&cursor, &residue_total, &atom_count);
                for (previous_entity_ids[0..chain_index], previous_residue_codes[0..chain_index]) |previous_entity, previous_codes| {
                    if (std.mem.eql(u8, entity_id, previous_entity) and
                        !std.mem.eql(u8, scanned.codes, previous_codes))
                        return error.EntitySequenceMismatch;
                }
                previous_residue_codes[chain_index] = scanned.codes;
                try scanConfidence(&cursor, scanned.codes.len, maximum_confidence);
            }
        },
        .monomer => {
            const scanned = try scanResidueCodes(&cursor, &residue_total, &atom_count);
            try scanConfidence(&cursor, scanned.codes.len, maximum_confidence);
        },
        .homodimer => {
            const scanned = try scanResidueCodes(&cursor, &residue_total, &atom_count);
            paired_atom_count = scanned.atoms;
            residue_total = std.math.add(usize, residue_total, scanned.codes.len) catch
                return error.ZafSizeOverflow;
            atom_count = std.math.add(usize, atom_count, scanned.atoms) catch
                return error.ZafSizeOverflow;
            if (residue_total > max_residue_count or atom_count > max_atom_count)
                return error.InvalidAtomCount;
            try scanConfidence(&cursor, scanned.codes.len, maximum_confidence);
            try scanConfidence(&cursor, scanned.codes.len, maximum_confidence);
        },
        .heterodimer => {
            if (try cursor.byte() > 1) return error.InvalidEntityOrder;
            inline for (0..2) |_| {
                const scanned = try scanResidueCodes(&cursor, &residue_total, &atom_count);
                try scanConfidence(&cursor, scanned.codes.len, maximum_confidence);
            }
        },
    }
    const coordinate_length = try cursor.count();
    const minimum_coordinate_length = std.math.mul(usize, atom_count, 3) catch
        return error.ZafSizeOverflow;
    if (coordinate_length < minimum_coordinate_length)
        return error.InvalidCoordinateSectionLength;
    const coordinate_bytes = try cursor.slice(coordinate_length);
    try validateCoordinateBytes(coordinate_bytes, atom_count, coordinate_predictor, paired_atom_count);
    return .{
        .wire_preset = wire_preset,
        .wire_omissions = wire_omissions,
        .omissions = omissions,
        .shape = shape,
        .coordinate_predictor = coordinate_predictor,
        .block_name = block_name,
        .end = magic.len + cursor.offset,
    };
}

const ScannedResidues = struct { codes: []const u8, atoms: usize };

fn scanResidueCodes(cursor: *Cursor, residue_total: *usize, atom_total: *usize) !ScannedResidues {
    const residue_count = try cursor.count();
    residue_total.* = std.math.add(usize, residue_total.*, residue_count) catch
        return error.ZafSizeOverflow;
    if (residue_count == 0 or residue_total.* > max_residue_count or
        residue_count > cursor.bytes.len - cursor.offset) return error.InvalidResidueCount;
    const residue_codes = try cursor.slice(residue_count);
    const before = atom_total.*;
    for (residue_codes) |code| {
        const comp = profile.residueName(code) orelse return error.InvalidResidueCode;
        atom_total.* = std.math.add(usize, atom_total.*, profile.atomTopology(comp).?.len) catch
            return error.ZafSizeOverflow;
        if (atom_total.* > max_atom_count) return error.InvalidAtomCount;
    }
    return .{ .codes = residue_codes, .atoms = atom_total.* - before };
}

fn scanConfidence(cursor: *Cursor, residue_count: usize, maximum: u64) !void {
    var residue_index: usize = 0;
    while (residue_index < residue_count) : (residue_index += 1) {
        if (try cursor.varuint() > maximum) return error.InvalidConfidence;
    }
}

fn validateCoordinateBytes(
    bytes: []const u8,
    atom_count: usize,
    coordinate_predictor: CoordinatePredictor,
    paired_atom_count: usize,
) !void {
    if (coordinate_predictor == .paired_rigid_delta) {
        if (paired_atom_count == 0 or atom_count != paired_atom_count * 2)
            return error.InvalidCoordinatePredictor;
        _ = try coordinates.validateRigidPairs(bytes, paired_atom_count);
        return;
    }
    var offset: usize = 0;
    var previous: [3]i64 = @splat(0);
    var initialized: [3]bool = @splat(false);
    var atom: usize = 0;
    while (atom < atom_count) : (atom += 1) {
        for (0..3) |axis| {
            const residual = try readCoordinateVarint(bytes, &offset);
            const scaled = if (initialized[axis])
                std.math.add(i64, previous[axis], residual) catch return error.CoordinateOverflow
            else
                residual;
            initialized[axis] = true;
            previous[axis] = scaled;
        }
    }
    if (offset != bytes.len) return error.TrailingCoordinateData;
}

fn readCoordinateVarint(bytes: []const u8, offset: *usize) !i64 {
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
    return -@as(i64, @intCast(encoded >> 1)) - 1;
}

pub fn decode(child_allocator: std.mem.Allocator, input: []const u8) !Model {
    if (input.len < magic.len + 7 + 4) return error.TruncatedZaf;
    if (!std.mem.eql(u8, input[0..magic.len], &magic)) return error.BadZafMagic;
    const payload_end = input.len - 4;
    const stored_checksum = readU32Le(input[payload_end..]);
    if (std.hash.Crc32.hash(input[0..payload_end]) != stored_checksum)
        return error.ZafChecksumMismatch;

    var arena = std.heap.ArenaAllocator.init(child_allocator);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    var cursor = Cursor{ .bytes = input[magic.len..payload_end] };
    const shape = try shapeFromProfileByte(try cursor.byte());
    const wire_preset = std.enums.fromInt(Preset, try cursor.byte()) orelse return error.UnsupportedZafPreset;
    const coordinate_predictor = std.enums.fromInt(CoordinatePredictor, try cursor.byte()) orelse
        return error.UnsupportedCoordinatePredictor;
    const coordinate_places = try cursor.byte();
    const plddt_places = try cursor.byte();
    _ = profile.pow10(coordinate_places) orelse return error.InvalidCoordinateScale;
    _ = profile.pow10(plddt_places) orelse return error.InvalidConfidenceScale;
    const wire_omissions = try cursor.u16Le();
    if (wire_omissions & ~known_omissions != 0) return error.InvalidOmissionManifest;
    switch (wire_preset) {
        .archive => if (wire_omissions != archive_omissions) return error.InvalidOmissionManifest,
        .arena => if (wire_omissions != arena_omissions) return error.InvalidOmissionManifest,
        .minimal => if (wire_omissions != minimal_omissions and wire_omissions != minimal_omissions_legacy)
            return error.InvalidOmissionManifest,
        .custom => {},
    }
    const omissions = if (wire_preset == .minimal and wire_omissions == minimal_omissions_legacy)
        minimal_omissions
    else
        wire_omissions;
    const block_name = try cursor.string(allocator);
    if (!std.unicode.utf8ValidateSlice(block_name) or !safeUnquoted(block_name))
        return error.InvalidBlockName;
    var atom_count: usize = 0;
    var total_residue_count: usize = 0;
    const confidence_scale = profile.pow10(plddt_places).?;
    const maximum_confidence = std.math.mul(u64, confidence_scale, 100) catch
        return error.InvalidConfidenceScale;
    var paired_atom_count: usize = 0;
    const chains: []Chain = switch (shape) {
        .general => blk: {
            const chain_count = try cursor.count();
            if (chain_count == 0 or chain_count > max_chain_count or
                chain_count > cursor.bytes.len - cursor.offset)
                return error.InvalidChainCount;
            const result = try allocator.alloc(Chain, chain_count);
            for (result) |*chain| {
                const id = try cursor.string(allocator);
                const entity_id = try cursor.string(allocator);
                if (!std.unicode.utf8ValidateSlice(id) or !std.unicode.utf8ValidateSlice(entity_id) or
                    !safeUnquoted(id) or !safeUnquoted(entity_id))
                    return error.InvalidChainIdentifier;
                const residues = try decodeResidueCodes(
                    allocator,
                    &cursor,
                    &total_residue_count,
                    &atom_count,
                );
                try decodeConfidence(&cursor, residues, maximum_confidence);
                chain.* = .{ .id = id, .entity_id = entity_id, .residues = residues };
            }
            break :blk result;
        },
        .monomer => blk: {
            const result = try allocator.alloc(Chain, 1);
            const residues = try decodeResidueCodes(
                allocator,
                &cursor,
                &total_residue_count,
                &atom_count,
            );
            try decodeConfidence(&cursor, residues, maximum_confidence);
            result[0] = .{ .id = "A", .entity_id = "1", .residues = residues };
            break :blk result;
        },
        .homodimer => blk: {
            const result = try allocator.alloc(Chain, 2);
            const first = try decodeResidueCodes(
                allocator,
                &cursor,
                &total_residue_count,
                &atom_count,
            );
            paired_atom_count = atom_count;
            try decodeConfidence(&cursor, first, maximum_confidence);
            total_residue_count = std.math.add(usize, total_residue_count, first.len) catch
                return error.ZafSizeOverflow;
            atom_count = std.math.add(usize, atom_count, paired_atom_count) catch
                return error.ZafSizeOverflow;
            if (total_residue_count > max_residue_count or atom_count > max_atom_count)
                return error.InvalidAtomCount;
            const second = try allocator.alloc(Residue, first.len);
            for (second, first) |*target, source| target.code = source.code;
            try decodeConfidence(&cursor, second, maximum_confidence);
            result[0] = .{ .id = "A", .entity_id = "1", .residues = first };
            result[1] = .{ .id = "B", .entity_id = "1", .residues = second };
            break :blk result;
        },
        .heterodimer => blk: {
            const reversed = switch (try cursor.byte()) {
                0 => false,
                1 => true,
                else => return error.InvalidEntityOrder,
            };
            const result = try allocator.alloc(Chain, 2);
            for (result, 0..) |*chain, index| {
                const residues = try decodeResidueCodes(
                    allocator,
                    &cursor,
                    &total_residue_count,
                    &atom_count,
                );
                try decodeConfidence(&cursor, residues, maximum_confidence);
                chain.* = .{
                    .id = if (index == 0) "A" else "B",
                    .entity_id = if (index == @intFromBool(reversed)) "1" else "2",
                    .residues = residues,
                };
            }
            break :blk result;
        },
    };
    const coordinate_length = try cursor.count();
    const minimum_coordinate_length = std.math.mul(usize, atom_count, 3) catch
        return error.ZafSizeOverflow;
    if (coordinate_length < minimum_coordinate_length) return error.InvalidCoordinateSectionLength;
    const coordinate_bytes = try cursor.slice(coordinate_length);
    var base_preset = wire_preset;
    var atom_site_index: usize = 0;
    var metadata_bcif: []const u8 = &.{};
    if (wire_preset != .minimal) {
        if (wire_preset == .custom) {
            base_preset = std.enums.fromInt(Preset, try cursor.byte()) orelse return error.UnsupportedZafPreset;
            if (base_preset == .custom) return error.UnsupportedZafPreset;
            if (omissions == defaultOmissions(base_preset)) return error.NonCanonicalCustomPreset;
        }
        atom_site_index = try cursor.count();
        metadata_bcif = try allocator.dupe(u8, try cursor.slice(try cursor.count()));
        try validateMetadata(allocator, metadata_bcif, block_name, atom_site_index, omissions);
    }
    if (cursor.offset != cursor.bytes.len) return error.TrailingZafData;
    const decoded_coordinates = switch (coordinate_predictor) {
        .axis_delta => try coordinates.decode(allocator, coordinate_bytes, atom_count, .axis_delta),
        .paired_rigid_delta => blk: {
            if (shape != .homodimer or paired_atom_count == 0)
                return error.InvalidCoordinatePredictor;
            break :blk try coordinates.decodeRigidPairs(allocator, coordinate_bytes, paired_atom_count);
        },
    };
    try validateEntitySequences(chains);
    const result = Model{
        .arena = arena,
        .wire_preset = wire_preset,
        .base_preset = base_preset,
        .block_name = block_name,
        .coordinate_places = coordinate_places,
        .plddt_places = plddt_places,
        .omissions = omissions,
        .shape = shape,
        .coordinate_predictor = coordinate_predictor,
        .chains = chains,
        .coordinates = decoded_coordinates,
        .atom_site_index = atom_site_index,
        .metadata_bcif = metadata_bcif,
    };
    if (metadata_bcif.len != 0) try validateCoreMetadata(child_allocator, result);
    return result;
}

fn decodeResidueCodes(
    allocator: std.mem.Allocator,
    cursor: *Cursor,
    total_residue_count: *usize,
    atom_count: *usize,
) ![]Residue {
    const residue_count = try cursor.count();
    total_residue_count.* = std.math.add(usize, total_residue_count.*, residue_count) catch
        return error.ZafSizeOverflow;
    if (residue_count == 0 or total_residue_count.* > max_residue_count or
        residue_count > cursor.bytes.len - cursor.offset)
        return error.InvalidResidueCount;
    const residues = try allocator.alloc(Residue, residue_count);
    for (residues) |*residue| {
        residue.code = try cursor.byte();
        const comp = profile.residueName(residue.code) orelse return error.InvalidResidueCode;
        atom_count.* = std.math.add(usize, atom_count.*, profile.atomTopology(comp).?.len) catch
            return error.ZafSizeOverflow;
        if (atom_count.* > max_atom_count) return error.InvalidAtomCount;
    }
    return residues;
}

fn decodeConfidence(cursor: *Cursor, residues: []Residue, maximum: u64) !void {
    for (residues) |*residue| {
        residue.plddt = try cursor.varuint();
        if (residue.plddt > maximum) return error.InvalidConfidence;
    }
}

fn validateMetadata(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    block_name: []const u8,
    atom_site_index: usize,
    omissions: u16,
) !void {
    var metadata = try bcif_reader.parseWithLimits(allocator, bytes, metadata_limits);
    defer metadata.deinit();
    try mmcif_writer.validate(metadata);
    if (metadata.blocks.len != 1 or !std.mem.eql(u8, metadata.blocks[0].name, block_name))
        return error.InvalidMetadataDocument;
    if (atom_site_index > metadata.blocks[0].categories.len) return error.InvalidAtomSiteIndex;
    const block = metadata.blocks[0];
    for (block.categories, 0..) |category, category_index| {
        for (block.categories[0..category_index]) |previous| {
            if (std.ascii.eqlIgnoreCase(category.name, previous.name))
                return error.DuplicateMetadataName;
        }
        for (category.columns, 0..) |column, column_index| {
            for (category.columns[0..column_index]) |previous| {
                if (std.ascii.eqlIgnoreCase(column.name, previous.name))
                    return error.DuplicateMetadataName;
            }
        }
        if (std.mem.eql(u8, category.name, "atom_site")) return error.DuplicateAtomSite;
        if (!retainCategory(category.name, omissions)) return error.MetadataContradictsManifest;
    }
    if (omissions & omission_auxiliary_structure == 0 and
        (block.category("struct_asym") == null or block.category("entity_poly_seq") == null))
        return error.IncompleteStructuralMetadata;
    const confidence_omitted = omissions & (@as(u16, 1) << 2) != 0;
    if (!confidence_omitted and
        (block.category("ma_qa_metric") == null or block.category("ma_qa_metric_local") == null))
        return error.IncompleteConfidenceMetadata;
}

fn validateCoreMetadata(allocator: std.mem.Allocator, source: Model) !void {
    const reconstructed = try writeProjectedMmcif(allocator, source);
    defer allocator.free(reconstructed);
    var document = try mmcif.parse(allocator, reconstructed);
    defer document.deinit();
    const report = try profile.analyze(allocator, document);
    if (!report.eligibleForArchive()) return error.MetadataCoreMismatch;
}

pub fn writeMmcif(allocator: std.mem.Allocator, source: Model) ![]u8 {
    if (source.metadata_bcif.len != 0) return writeProjectedMmcif(allocator, source);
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

/// Backward-compatible alpha.1 API name. It now dispatches all presets.
pub fn writeMinimalMmcif(allocator: std.mem.Allocator, source: Model) ![]u8 {
    return writeMmcif(allocator, source);
}

fn writeProjectedMmcif(allocator: std.mem.Allocator, source: Model) ![]u8 {
    var metadata = try bcif_reader.parseWithLimits(allocator, source.metadata_bcif, metadata_limits);
    defer metadata.deinit();
    const source_categories = metadata.blocks[0].categories;
    const has_metric = metadata.blocks[0].category("ma_qa_metric") != null;
    const has_local = metadata.blocks[0].category("ma_qa_metric_local") != null;
    if (has_metric != has_local) return error.IncompleteConfidenceMetadata;
    const confidence_omitted = source.omissions & (@as(u16, 1) << 2) != 0;
    if (!confidence_omitted and !has_metric) return error.IncompleteConfidenceMetadata;
    if (confidence_omitted and has_metric) return error.MetadataContradictsManifest;

    var arena = std.heap.ArenaAllocator.init(allocator);
    const temporary_allocator = arena.allocator();
    const identity_count: usize = if (source.omissions & 1 != 0) 3 else 0;
    const structure_count: usize = if (source.omissions & omission_auxiliary_structure != 0) 2 else 0;
    const confidence_count: usize = if (confidence_omitted) 2 else 0;
    const prefix_count = identity_count + structure_count;
    const categories = try temporary_allocator.alloc(
        model.Category,
        source_categories.len + 1 + prefix_count + confidence_count,
    );
    var generated_index: usize = 0;
    if (identity_count != 0) {
        const identity = try buildCoreIdentityCategories(temporary_allocator, source);
        @memcpy(categories[generated_index .. generated_index + identity.len], &identity);
        generated_index += identity.len;
    }
    if (structure_count != 0) {
        const mapping = try buildCoreMappingCategories(temporary_allocator, source);
        @memcpy(categories[generated_index .. generated_index + mapping.len], &mapping);
        generated_index += mapping.len;
    }
    if (source.atom_site_index > source_categories.len) return error.InvalidAtomSiteIndex;
    @memcpy(
        categories[prefix_count .. prefix_count + source.atom_site_index],
        source_categories[0..source.atom_site_index],
    );
    const atom_site_index = prefix_count + source.atom_site_index;
    categories[atom_site_index] = try buildAtomSiteCategory(temporary_allocator, source);
    @memcpy(
        categories[atom_site_index + 1 .. atom_site_index + 1 + source_categories.len - source.atom_site_index],
        source_categories[source.atom_site_index..],
    );
    if (confidence_omitted) {
        const confidence = try buildLocalConfidenceCategories(temporary_allocator, source);
        categories[categories.len - 2] = confidence[0];
        categories[categories.len - 1] = confidence[1];
    }
    const blocks = try temporary_allocator.alloc(model.DataBlock, 1);
    blocks[0] = .{ .name = source.block_name, .categories = categories };
    var temporary = model.Document{ .arena = arena, .blocks = blocks };
    defer temporary.deinit();
    return mmcif_writer.encode(allocator, temporary);
}

fn buildCoreIdentityCategories(
    allocator: std.mem.Allocator,
    source: Model,
) ![3]model.Category {
    const entity_count = uniqueEntityCount(source.chains);

    const entry_values = try allocator.alloc(model.Value, 1);
    entry_values[0] = present(source.block_name);
    const entry_columns = try allocator.alloc(model.Column, 1);
    entry_columns[0] = .{ .name = "id", .values = entry_values };

    const entity_columns = try allocator.alloc(model.Column, 2);
    const entity_ids = try allocator.alloc(model.Value, entity_count);
    const entity_types = try allocator.alloc(model.Value, entity_count);
    entity_columns[0] = .{ .name = "id", .values = entity_ids };
    entity_columns[1] = .{ .name = "type", .values = entity_types };

    const polymer_columns = try allocator.alloc(model.Column, 3);
    const polymer_ids = try allocator.alloc(model.Value, entity_count);
    const polymer_types = try allocator.alloc(model.Value, entity_count);
    const polymer_sequences = try allocator.alloc(model.Value, entity_count);
    polymer_columns[0] = .{ .name = "entity_id", .values = polymer_ids };
    polymer_columns[1] = .{ .name = "type", .values = polymer_types };
    polymer_columns[2] = .{ .name = "pdbx_seq_one_letter_code", .values = polymer_sequences };

    var entity_index: usize = 0;
    for (source.chains, 0..) |chain, chain_index| {
        if (!firstEntity(source.chains, chain_index)) continue;
        entity_ids[entity_index] = present(chain.entity_id);
        entity_types[entity_index] = present("polymer");
        polymer_ids[entity_index] = present(chain.entity_id);
        polymer_types[entity_index] = present("polypeptide(L)");
        const sequence = try allocator.alloc(u8, chain.residues.len);
        for (chain.residues, 0..) |residue, residue_index|
            sequence[residue_index] = profile.residueLetter(residue.code).?;
        polymer_sequences[entity_index] = present(sequence);
        entity_index += 1;
    }
    return .{
        .{ .name = "entry", .columns = entry_columns },
        .{ .name = "entity", .columns = entity_columns },
        .{ .name = "entity_poly", .columns = polymer_columns },
    };
}

fn buildCoreMappingCategories(
    allocator: std.mem.Allocator,
    source: Model,
) ![2]model.Category {
    const asym_columns = try allocator.alloc(model.Column, 2);
    const asym_ids = try allocator.alloc(model.Value, source.chains.len);
    const asym_entities = try allocator.alloc(model.Value, source.chains.len);
    asym_columns[0] = .{ .name = "id", .values = asym_ids };
    asym_columns[1] = .{ .name = "entity_id", .values = asym_entities };
    for (source.chains, 0..) |chain, index| {
        asym_ids[index] = present(chain.id);
        asym_entities[index] = present(chain.entity_id);
    }

    var sequence_count: usize = 0;
    for (source.chains, 0..) |chain, index| {
        if (firstEntity(source.chains, index)) sequence_count += chain.residues.len;
    }
    const sequence_columns = try allocator.alloc(model.Column, 4);
    var sequence_values: [4][]model.Value = undefined;
    const names = [_][]const u8{ "entity_id", "num", "mon_id", "hetero" };
    for (sequence_columns, names, 0..) |*column, name, index| {
        sequence_values[index] = try allocator.alloc(model.Value, sequence_count);
        column.* = .{ .name = name, .values = sequence_values[index] };
    }
    var row: usize = 0;
    for (source.chains, 0..) |chain, chain_index| {
        if (!firstEntity(source.chains, chain_index)) continue;
        for (chain.residues, 1..) |residue, seq| {
            sequence_values[0][row] = present(chain.entity_id);
            sequence_values[1][row] = present(try std.fmt.allocPrint(allocator, "{d}", .{seq}));
            sequence_values[2][row] = present(profile.residueName(residue.code).?);
            sequence_values[3][row] = present("n");
            row += 1;
        }
    }
    return .{
        .{ .name = "struct_asym", .columns = asym_columns },
        .{ .name = "entity_poly_seq", .columns = sequence_columns },
    };
}

fn uniqueEntityCount(chains: []const Chain) usize {
    var count: usize = 0;
    for (chains, 0..) |_, index| if (firstEntity(chains, index)) {
        count += 1;
    };
    return count;
}

fn buildAtomSiteCategory(allocator: std.mem.Allocator, source: Model) !model.Category {
    const names = [_][]const u8{
        "group_PDB",          "id",              "type_symbol",
        "label_atom_id",      "label_alt_id",    "label_comp_id",
        "label_asym_id",      "label_entity_id", "label_seq_id",
        "pdbx_PDB_ins_code",  "Cartn_x",         "Cartn_y",
        "Cartn_z",            "occupancy",       "B_iso_or_equiv",
        "pdbx_formal_charge", "auth_seq_id",     "auth_asym_id",
        "pdbx_PDB_model_num", "auth_comp_id",
    };
    const columns = try allocator.alloc(model.Column, names.len);
    var values: [names.len][]model.Value = undefined;
    for (columns, names, 0..) |*column, name, index| {
        values[index] = try allocator.alloc(model.Value, source.atomCount());
        column.* = .{ .name = name, .values = values[index] };
    }
    var atom_index: usize = 0;
    for (source.chains) |chain| {
        for (chain.residues, 1..) |residue, seq| {
            const comp = profile.residueName(residue.code).?;
            const seq_text = try std.fmt.allocPrint(allocator, "{d}", .{seq});
            const confidence = try scaledStringUnsigned(allocator, residue.plddt, source.plddt_places);
            for (profile.atomTopology(comp).?) |atom_name| {
                const coordinate = source.coordinates[atom_index];
                values[0][atom_index] = present("ATOM");
                values[1][atom_index] = present(try std.fmt.allocPrint(allocator, "{d}", .{atom_index + 1}));
                values[2][atom_index] = present(atom_name[0..1]);
                values[3][atom_index] = present(atom_name);
                values[4][atom_index] = missing(.not_applicable);
                values[5][atom_index] = present(comp);
                values[6][atom_index] = present(chain.id);
                values[7][atom_index] = present(chain.entity_id);
                values[8][atom_index] = present(seq_text);
                values[9][atom_index] = missing(.unknown);
                values[10][atom_index] = present(try scaledStringSigned(allocator, coordinate[0], source.coordinate_places));
                values[11][atom_index] = present(try scaledStringSigned(allocator, coordinate[1], source.coordinate_places));
                values[12][atom_index] = present(try scaledStringSigned(allocator, coordinate[2], source.coordinate_places));
                values[13][atom_index] = present("1");
                values[14][atom_index] = present(confidence);
                values[15][atom_index] = missing(.unknown);
                values[16][atom_index] = present(seq_text);
                values[17][atom_index] = present(chain.id);
                values[18][atom_index] = present("1");
                values[19][atom_index] = present(comp);
                atom_index += 1;
            }
        }
    }
    if (atom_index != source.atomCount()) return error.CoordinateCountMismatch;
    return .{ .name = "atom_site", .columns = columns };
}

fn buildLocalConfidenceCategories(
    allocator: std.mem.Allocator,
    source: Model,
) ![2]model.Category {
    const metric_names = [_][]const u8{ "id", "name", "type", "mode", "software_group_id" };
    const metric_columns = try allocator.alloc(model.Column, metric_names.len);
    var metric_values: [metric_names.len][]model.Value = undefined;
    for (metric_columns, metric_names, 0..) |*column, name, index| {
        metric_values[index] = try allocator.alloc(model.Value, 1);
        column.* = .{ .name = name, .values = metric_values[index] };
    }
    metric_values[0][0] = present("1");
    metric_values[1][0] = present("pLDDT");
    metric_values[2][0] = present("pLDDT");
    metric_values[3][0] = present("local");
    metric_values[4][0] = missing(.unknown);

    const local_names = [_][]const u8{
        "label_asym_id", "label_comp_id", "label_seq_id", "metric_id",
        "metric_value",  "model_id",      "ordinal_id",
    };
    const local_columns = try allocator.alloc(model.Column, local_names.len);
    const residue_count = source.residueCount();
    var local_values: [local_names.len][]model.Value = undefined;
    for (local_columns, local_names, 0..) |*column, name, index| {
        local_values[index] = try allocator.alloc(model.Value, residue_count);
        column.* = .{ .name = name, .values = local_values[index] };
    }
    var ordinal: usize = 0;
    for (source.chains) |chain| {
        for (chain.residues, 1..) |residue, seq| {
            local_values[0][ordinal] = present(chain.id);
            local_values[1][ordinal] = present(profile.residueName(residue.code).?);
            local_values[2][ordinal] = present(try std.fmt.allocPrint(allocator, "{d}", .{seq}));
            local_values[3][ordinal] = present("1");
            local_values[4][ordinal] = present(try scaledStringUnsigned(allocator, residue.plddt, source.plddt_places));
            local_values[5][ordinal] = present("1");
            local_values[6][ordinal] = present(try std.fmt.allocPrint(allocator, "{d}", .{ordinal + 1}));
            ordinal += 1;
        }
    }
    return .{
        .{ .name = "ma_qa_metric", .columns = metric_columns },
        .{ .name = "ma_qa_metric_local", .columns = local_columns },
    };
}

fn present(text: []const u8) model.Value {
    return .{ .text = text };
}

fn missing(kind: model.ValueKind) model.Value {
    return .{ .text = "", .kind = kind };
}

fn scaledStringSigned(allocator: std.mem.Allocator, value: i64, places: u8) ![]u8 {
    var output: Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try writeScaledSigned(&output.writer, value, places);
    return output.toOwnedSlice();
}

fn scaledStringUnsigned(allocator: std.mem.Allocator, value: u64, places: u8) ![]u8 {
    var output: Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try writeScaledUnsigned(&output.writer, value, places);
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
        var byte_count: usize = 0;
        while (true) {
            const current = try self.byte();
            byte_count += 1;
            if (shift == 63 and current > 1) return error.ZafSizeOverflow;
            value |= @as(u64, current & 0x7f) << shift;
            if (current & 0x80 == 0) {
                if (byte_count > 1 and current == 0) return error.NonCanonicalVaruint;
                return value;
            }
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

    fn stringBorrowed(self: *Cursor) ![]const u8 {
        return self.slice(try self.count());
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

/// Return whether a value is valid for the restricted AF2 profile block,
/// chain, entity, and collection record identifiers.
pub fn validProfileIdentifier(value: []const u8) bool {
    return std.unicode.utf8ValidateSlice(value) and safeUnquoted(value);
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
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    const encoded = try encodeMinimal(std.testing.allocator, source);
    defer std.testing.allocator.free(encoded);
    encoded[encoded.len / 2] ^= 1;
    try std.testing.expectError(error.ZafChecksumMismatch, decode(std.testing.allocator, encoded));
}

test "compact monomer homodimer and reversed heterodimer round trip exact core" {
    const cases = .{
        .{ @embedFile("fixtures/af2-profile.cif"), Shape.monomer, CoordinatePredictor.axis_delta },
        .{ @embedFile("fixtures/af2-homodimer.cif"), Shape.homodimer, CoordinatePredictor.axis_delta },
        .{ @embedFile("fixtures/af2-heterodimer.cif"), Shape.heterodimer, CoordinatePredictor.axis_delta },
    };
    inline for (cases) |case| {
        var source = try mmcif.parse(std.testing.allocator, case[0]);
        defer source.deinit();
        const encoded = try encodeMinimal(std.testing.allocator, source);
        defer std.testing.allocator.free(encoded);
        try std.testing.expectEqual(profileByte(case[1]), encoded[4]);
        var decoded = try decode(std.testing.allocator, encoded);
        defer decoded.deinit();
        try std.testing.expectEqual(case[1], decoded.shape);
        try std.testing.expectEqual(case[2], decoded.coordinate_predictor);
        const reconstructed = try writeMmcif(std.testing.allocator, decoded);
        defer std.testing.allocator.free(reconstructed);
        var document = try mmcif.parse(std.testing.allocator, reconstructed);
        defer document.deinit();
        const report = try profile.analyze(std.testing.allocator, document);
        try std.testing.expect(report.eligible());
        const source_atom_site = source.blocks[0].category("atom_site").?;
        const actual_atom_site = document.blocks[0].category("atom_site").?;
        for ([_][]const u8{ "Cartn_x", "Cartn_y", "Cartn_z", "B_iso_or_equiv" }) |name| {
            const expected = source_atom_site.column(name).?.values;
            const actual = actual_atom_site.column(name).?.values;
            try std.testing.expectEqual(expected.len, actual.len);
            for (expected, actual) |left, right| {
                const left_decimal = profile.parsePlainDecimal(left.text).?;
                const right_decimal = profile.parsePlainDecimal(right.text).?;
                const places = @max(left_decimal.places, right_decimal.places);
                const left_scaled = left_decimal.coefficient * @as(i64, @intCast(profile.pow10(places - left_decimal.places).?));
                const right_scaled = right_decimal.coefficient * @as(i64, @intCast(profile.pow10(places - right_decimal.places).?));
                try std.testing.expectEqual(left_scaled, right_scaled);
            }
        }
    }
}

test "shape forcing is explicit and malformed compact data never falls back" {
    var monomer = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer monomer.deinit();
    var forced = EncodeOptions.defaults(.minimal);
    forced.shape_mode = .homodimer;
    try std.testing.expectError(
        error.ShapePredicateMismatch,
        encodeWithOptions(std.testing.allocator, monomer, forced),
    );

    var heterodimer = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-heterodimer.cif"));
    defer heterodimer.deinit();
    const encoded = try encodeMinimal(std.testing.allocator, heterodimer);
    defer std.testing.allocator.free(encoded);
    var cursor = Cursor{ .bytes = encoded[11 .. encoded.len - 4] };
    _ = try cursor.stringBorrowed();
    encoded[11 + cursor.offset] = 2;
    const checksum = std.hash.Crc32.hash(encoded[0 .. encoded.len - 4]);
    encoded[encoded.len - 4] = @truncate(checksum);
    encoded[encoded.len - 3] = @truncate(checksum >> 8);
    encoded[encoded.len - 2] = @truncate(checksum >> 16);
    encoded[encoded.len - 1] = @truncate(checksum >> 24);
    try std.testing.expectError(error.InvalidEntityOrder, decode(std.testing.allocator, encoded));
    try std.testing.expectError(error.InvalidEntityOrder, scanLayout(encoded));
}

test "compact dimers preserve archive metadata and core semantics" {
    inline for (.{
        @embedFile("fixtures/af2-homodimer.cif"),
        @embedFile("fixtures/af2-heterodimer.cif"),
    }) |fixture| {
        var source = try mmcif.parse(std.testing.allocator, fixture);
        defer source.deinit();
        const encoded = try encodeWithOptions(std.testing.allocator, source, .defaults(.archive));
        defer std.testing.allocator.free(encoded);
        var decoded = try decode(std.testing.allocator, encoded);
        defer decoded.deinit();
        const reconstructed = try writeMmcif(std.testing.allocator, decoded);
        defer std.testing.allocator.free(reconstructed);
        var actual = try mmcif.parse(std.testing.allocator, reconstructed);
        defer actual.deinit();
        try expectArchiveFixtureSemantics(source, actual);
    }
}

test "forced general retains the legacy profile and chain grammar" {
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    var options = EncodeOptions.defaults(.minimal);
    options.shape_mode = .general;
    const encoded = try encodeWithOptions(std.testing.allocator, source, options);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqual(profile_af2_standard_aa, encoded[4]);
    try std.testing.expectEqualSlices(u8, @embedFile("fixtures/zaf-alpha2-general.fixture"), encoded);
    var decoded = try decode(std.testing.allocator, encoded);
    defer decoded.deinit();
    try std.testing.expectEqual(Shape.general, decoded.shape);
}

test "archive and arena metadata presets reconstruct retained categories" {
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    for ([_]Preset{ .archive, .arena }) |preset| {
        const encoded = try encodeWithOptions(std.testing.allocator, source, .defaults(preset));
        defer std.testing.allocator.free(encoded);
        var decoded = try decode(std.testing.allocator, encoded);
        defer decoded.deinit();
        try std.testing.expectEqual(preset, decoded.wire_preset);
        try std.testing.expect(decoded.metadata_bcif.len > 0);
        const reconstructed = try writeMinimalMmcif(std.testing.allocator, decoded);
        defer std.testing.allocator.free(reconstructed);
        var reparsed = try mmcif.parse(std.testing.allocator, reconstructed);
        defer reparsed.deinit();
        try expectArchiveFixtureSemantics(source, reparsed);
    }
}

test "embedded structural metadata must agree with core chains" {
    const input = @embedFile("fixtures/af2-profile.cif");
    var source = try mmcif.parse(std.testing.allocator, input);
    defer source.deinit();
    const encoded = try encodeWithOptions(std.testing.allocator, source, .defaults(.archive));
    defer std.testing.allocator.free(encoded);
    var decoded = try decode(std.testing.allocator, encoded);
    defer decoded.deinit();

    const contradictory_text = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        input,
        "A 1\n\nloop_\n_entity_poly_seq",
        "B 1\n\nloop_\n_entity_poly_seq",
    );
    defer std.testing.allocator.free(contradictory_text);
    var contradictory = try mmcif.parse(std.testing.allocator, contradictory_text);
    defer contradictory.deinit();
    const metadata = try encodeMetadata(std.testing.allocator, contradictory, archive_omissions);
    defer std.testing.allocator.free(metadata.bytes);
    decoded.metadata_bcif = metadata.bytes;
    try std.testing.expectError(
        error.MetadataCoreMismatch,
        validateCoreMetadata(std.testing.allocator, decoded),
    );
}

test "preset overrides use custom wire preset and preserve core confidence" {
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    const options = EncodeOptions{
        .base_preset = .arena,
        .omissions = arena_omissions | (@as(u16, 1) << 2),
    };
    const encoded = try encodeWithOptions(std.testing.allocator, source, options);
    defer std.testing.allocator.free(encoded);
    var decoded = try decode(std.testing.allocator, encoded);
    defer decoded.deinit();
    try std.testing.expectEqual(Preset.custom, decoded.wire_preset);
    try std.testing.expectEqual(Preset.arena, decoded.base_preset);
    const reconstructed = try writeMinimalMmcif(std.testing.allocator, decoded);
    defer std.testing.allocator.free(reconstructed);
    var reparsed = try mmcif.parse(std.testing.allocator, reconstructed);
    defer reparsed.deinit();
    const report = try profile.analyze(std.testing.allocator, reparsed);
    try std.testing.expect(report.eligible());

    encoded[9] = @truncate(arena_omissions);
    encoded[10] = @truncate(arena_omissions >> 8);
    const checksum = std.hash.Crc32.hash(encoded[0 .. encoded.len - 4]);
    encoded[encoded.len - 4] = @truncate(checksum);
    encoded[encoded.len - 3] = @truncate(checksum >> 8);
    encoded[encoded.len - 2] = @truncate(checksum >> 16);
    encoded[encoded.len - 1] = @truncate(checksum >> 24);
    try std.testing.expectError(
        error.NonCanonicalCustomPreset,
        decode(std.testing.allocator, encoded),
    );
}

test "dropping identifier or auxiliary structure metadata regenerates core categories" {
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    const extra_omissions = [_]u16{ 1, 1 | omission_auxiliary_structure };
    for (extra_omissions) |omission| {
        var options = EncodeOptions.defaults(.arena);
        options.omissions |= omission;
        const encoded = try encodeWithOptions(std.testing.allocator, source, options);
        defer std.testing.allocator.free(encoded);
        var decoded = try decode(std.testing.allocator, encoded);
        defer decoded.deinit();
        const reconstructed = try writeMmcif(std.testing.allocator, decoded);
        defer std.testing.allocator.free(reconstructed);
        var document = try mmcif.parse(std.testing.allocator, reconstructed);
        defer document.deinit();
        const block = document.blocks[0];
        try std.testing.expect(block.category("entry") != null);
        try std.testing.expect(block.category("entity") != null);
        try std.testing.expect(block.category("entity_poly") != null);
        try std.testing.expect(block.category("struct_asym") != null);
        try std.testing.expect(block.category("entity_poly_seq") != null);
        const report = try profile.analyze(std.testing.allocator, document);
        try std.testing.expect(report.eligible());
    }
}

test "decoder accepts alpha.1 minimal omission manifest" {
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    var options = EncodeOptions.defaults(.minimal);
    options.shape_mode = .general;
    const encoded = try encodeWithOptions(std.testing.allocator, source, options);
    defer std.testing.allocator.free(encoded);
    encoded[9] = @truncate(minimal_omissions_legacy);
    encoded[10] = @truncate(minimal_omissions_legacy >> 8);
    const checksum = std.hash.Crc32.hash(encoded[0 .. encoded.len - 4]);
    encoded[encoded.len - 4] = @truncate(checksum);
    encoded[encoded.len - 3] = @truncate(checksum >> 8);
    encoded[encoded.len - 2] = @truncate(checksum >> 16);
    encoded[encoded.len - 1] = @truncate(checksum >> 24);
    var decoded = try decode(std.testing.allocator, encoded);
    defer decoded.deinit();
    try std.testing.expectEqual(minimal_omissions, decoded.omissions);
    const layout = try scanLayout(encoded);
    try std.testing.expectEqual(minimal_omissions_legacy, layout.wire_omissions);
    try std.testing.expectEqual(minimal_omissions, layout.omissions);
    const rebuilt = try rebuildStandalone(std.testing.allocator, layout.core_prefix, null);
    defer std.testing.allocator.free(rebuilt);
    try std.testing.expectEqualSlices(u8, encoded, rebuilt);
}

test "unknown metadata is either retained or explicitly omitted" {
    const extended = try std.mem.concat(
        std.testing.allocator,
        u8,
        &.{ @embedFile("fixtures/af2-profile.cif"), "\nloop_\n_future_extension.value\nhello\n" },
    );
    defer std.testing.allocator.free(extended);
    var source = try mmcif.parse(std.testing.allocator, extended);
    defer source.deinit();

    const archive_bytes = try encodeWithOptions(std.testing.allocator, source, .defaults(.archive));
    defer std.testing.allocator.free(archive_bytes);
    var archive = try decode(std.testing.allocator, archive_bytes);
    defer archive.deinit();
    const archive_cif = try writeMmcif(std.testing.allocator, archive);
    defer std.testing.allocator.free(archive_cif);
    var archive_document = try mmcif.parse(std.testing.allocator, archive_cif);
    defer archive_document.deinit();
    try std.testing.expect(archive_document.blocks[0].category("future_extension") != null);

    const minimal_bytes = try encodeMinimal(std.testing.allocator, source);
    defer std.testing.allocator.free(minimal_bytes);
    var minimal = try decode(std.testing.allocator, minimal_bytes);
    defer minimal.deinit();
    try std.testing.expect(minimal.omissions & omission_unknown_metadata != 0);
    const minimal_cif = try writeMmcif(std.testing.allocator, minimal);
    defer std.testing.allocator.free(minimal_cif);
    var minimal_document = try mmcif.parse(std.testing.allocator, minimal_cif);
    defer minimal_document.deinit();
    try std.testing.expect(minimal_document.blocks[0].category("future_extension") == null);

    var keep_unknown = EncodeOptions.defaults(.arena);
    keep_unknown.omissions &= ~omission_unknown_metadata;
    const custom_bytes = try encodeWithOptions(std.testing.allocator, source, keep_unknown);
    defer std.testing.allocator.free(custom_bytes);
    var custom = try decode(std.testing.allocator, custom_bytes);
    defer custom.deinit();
    try std.testing.expectEqual(Preset.custom, custom.wire_preset);
    const custom_cif = try writeMmcif(std.testing.allocator, custom);
    defer std.testing.allocator.free(custom_cif);
    var custom_document = try mmcif.parse(std.testing.allocator, custom_cif);
    defer custom_document.deinit();
    try std.testing.expect(custom_document.blocks[0].category("future_extension") != null);
}

test "container varuint decoder rejects overlong encodings" {
    var canonical = Cursor{ .bytes = &.{ 0x80, 0x01 } };
    try std.testing.expectEqual(@as(u64, 128), try canonical.varuint());

    var overlong_zero = Cursor{ .bytes = &.{ 0x80, 0x00 } };
    try std.testing.expectError(error.NonCanonicalVaruint, overlong_zero.varuint());
    var overlong_one = Cursor{ .bytes = &.{ 0x81, 0x00 } };
    try std.testing.expectError(error.NonCanonicalVaruint, overlong_one.varuint());
}

test "encoder and decoder share standalone profile size limits" {
    var report: profile.Report = .{};
    report.chains = max_chain_count;
    report.residues = max_residue_count;
    report.atoms = max_atom_count;
    try std.testing.expect(fitsStandaloneLimits(report));
    report.chains += 1;
    try std.testing.expect(!fitsStandaloneLimits(report));
    report.chains = max_chain_count;
    report.residues += 1;
    try std.testing.expect(!fitsStandaloneLimits(report));
    report.residues = max_residue_count;
    report.atoms += 1;
    try std.testing.expect(!fitsStandaloneLimits(report));
}

test "standalone layout scan and rebuild preserve archive minimal and custom bytes" {
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();

    const cases = [_]EncodeOptions{
        .defaults(.archive),
        .defaults(.minimal),
        .{
            .base_preset = .arena,
            .omissions = arena_omissions | (@as(u16, 1) << 2),
        },
    };
    for (cases) |options| {
        const encoded = try encodeWithOptions(std.testing.allocator, source, options);
        defer std.testing.allocator.free(encoded);
        const layout = try scanLayout(encoded);
        try std.testing.expectEqualSlices(u8, encoded[0..layout.core_prefix.len], layout.core_prefix);
        try std.testing.expectEqual(encoded.len - 4, layout.checksum_offset);
        const attachment: ?MetadataAttachment = if (layout.wire_preset == .minimal)
            null
        else
            .{
                .base_preset = layout.base_preset,
                .atom_site_index = layout.atom_site_index,
                .bcif = layout.metadata_bcif,
            };
        const rebuilt = try rebuildStandalone(std.testing.allocator, layout.core_prefix, attachment);
        defer std.testing.allocator.free(rebuilt);
        try std.testing.expectEqualSlices(u8, encoded, rebuilt);
    }
}

test "standalone layout rejects truncation tampering and malformed core prefixes" {
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();
    const encoded = try encodeWithOptions(std.testing.allocator, source, .defaults(.archive));
    defer std.testing.allocator.free(encoded);
    const layout = try scanLayout(encoded);

    try std.testing.expectError(error.ZafChecksumMismatch, scanLayout(encoded[0 .. encoded.len - 1]));
    encoded[encoded.len / 2] ^= 1;
    try std.testing.expectError(error.ZafChecksumMismatch, scanLayout(encoded));
    encoded[encoded.len / 2] ^= 1;

    const broken_prefix = try std.testing.allocator.dupe(u8, layout.core_prefix);
    defer std.testing.allocator.free(broken_prefix);
    broken_prefix[broken_prefix.len - 1] |= 0x80;
    try std.testing.expectError(
        error.TruncatedCoordinateData,
        rebuildStandalone(std.testing.allocator, broken_prefix, .{
            .base_preset = layout.base_preset,
            .atom_site_index = layout.atom_site_index,
            .bcif = layout.metadata_bcif,
        }),
    );
    try std.testing.expectError(
        error.IncompleteMetadataSection,
        rebuildStandalone(std.testing.allocator, layout.core_prefix, null),
    );
}

fn expectArchiveFixtureSemantics(expected: model.Document, actual: model.Document) !void {
    try std.testing.expectEqual(expected.blocks.len, actual.blocks.len);
    const expected_block = expected.blocks[0];
    const actual_block = actual.blocks[0];
    try std.testing.expectEqualStrings(expected_block.name, actual_block.name);
    try std.testing.expectEqual(expected_block.categories.len, actual_block.categories.len);
    for (expected_block.categories, actual_block.categories) |expected_category, actual_category| {
        try std.testing.expectEqualStrings(expected_category.name, actual_category.name);
        try std.testing.expectEqual(expected_category.columns.len, actual_category.columns.len);
        for (expected_category.columns, actual_category.columns) |expected_column, actual_column| {
            try std.testing.expectEqualStrings(expected_column.name, actual_column.name);
            try std.testing.expectEqual(expected_column.values.len, actual_column.values.len);
            for (expected_column.values, actual_column.values) |expected_value, actual_value| {
                try std.testing.expectEqual(expected_value.kind, actual_value.kind);
                if (expected_value.kind != .present) continue;
                if (std.mem.eql(u8, expected_category.name, "atom_site")) {
                    if (profile.parsePlainDecimal(expected_value.text)) |left| {
                        if (profile.parsePlainDecimal(actual_value.text)) |right| {
                            const places = @max(left.places, right.places);
                            const left_value = left.coefficient * @as(i64, @intCast(profile.pow10(places - left.places).?));
                            const right_value = right.coefficient * @as(i64, @intCast(profile.pow10(places - right.places).?));
                            try std.testing.expectEqual(left_value, right_value);
                            continue;
                        }
                    }
                }
                try std.testing.expectEqualStrings(expected_value.text, actual_value.text);
            }
        }
    }
}
