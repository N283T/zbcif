const std = @import("std");
const model = @import("document.zig");
const bcif = @import("bcif.zig");
const bcif_reader = @import("bcif_reader.zig");
const compression = @import("compression.zig");
const zaf = @import("zaf.zig");

pub const magic = [_]u8{ 'Z', 'A', 'F', '-', 'C', 'O', 'L', 0 };
pub const footer_magic = [_]u8{ 'Z', 'A', 'F', '-', 'E', 'N', 'D', 0 };
pub const major_version: u16 = 1;
pub const minor_version: u16 = 0;
pub const prologue_size: usize = 24;
pub const frame_header_size: usize = 32;
pub const footer_size: usize = 48;

pub const Limits = struct {
    max_templates: usize = 65_535,
    max_template_candidates: usize = 4096,
    max_template_candidate_bytes: usize = 256 * 1024 * 1024,
    max_records: usize = 1_000_000,
    max_categories_per_record: usize = 65_535,
    max_record_id_bytes: usize = 4096,
    max_template_bytes: usize = 64 * 1024 * 1024,
    max_total_template_bytes: usize = 1024 * 1024 * 1024,
    max_inline_bytes: usize = 512 * 1024 * 1024,
    max_index_bytes: usize = 512 * 1024 * 1024,
    max_core_prefix_bytes: usize = 1024 * 1024 * 1024,
    max_record_frame_bytes: usize = 2 * 1024 * 1024 * 1024,
    max_total_record_id_bytes: usize = 256 * 1024 * 1024,
};

pub const default_limits: Limits = .{};

pub const PackOptions = struct {
    templates: bool = true,
    min_template_uses: usize = 2,
    compare_no_template_baseline: bool = true,
};

pub const Input = struct {
    bytes: []const u8,
};

pub const RecordInfo = struct {
    id: []const u8,
    frame_offset: u64,
    frame_size: u64,
    payload_crc: u32,
    profile: u8,
    wire_preset: zaf.Preset,
    effective_omissions: u16,
    chains: u32,
    residues: u64,
    atoms: u64,
};

pub const TemplateInfo = struct {
    id: u32,
    frame_offset: u64,
    frame_size: u64,
    payload_crc: u32,
    sha256: [32]u8,
};

pub const Statistics = struct {
    template_references: usize = 0,
    inline_categories: usize = 0,
};

pub const View = struct {
    arena: std.heap.ArenaAllocator,
    bytes: []const u8,
    templates: []const TemplateInfo,
    records: []const RecordInfo,

    pub fn deinit(self: *View) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn find(self: View, id: []const u8) ?usize {
        var low: usize = 0;
        var high = self.records.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            switch (std.mem.order(u8, self.records[middle].id, id)) {
                .lt => low = middle + 1,
                .gt => high = middle,
                .eq => return middle,
            }
        }
        return null;
    }
};

const FrameType = enum(u8) { template = 1, record = 2, index = 3 };

const Frame = struct {
    frame_offset: usize,
    frame_size: usize,
    payload: []const u8,
    payload_crc: u32,
};

const TemplateStat = struct {
    bytes: []const u8,
    count: usize,
    id: u32 = 0,
};

const SourceRecord = struct {
    id: []const u8,
    input_index: usize,
};

const PlanItem = struct {
    source: enum(u8) { template = 0, local = 1 },
    reference: usize,
};

const BuiltFrame = struct {
    offset: u64,
    size: u64,
    payload_crc: u32,
};

pub fn pack(
    allocator: std.mem.Allocator,
    inputs: []const Input,
    options: PackOptions,
) ![]u8 {
    if (inputs.len == 0 or inputs.len > default_limits.max_records)
        return error.InvalidCollectionRecordCount;
    if (options.min_template_uses < 2) return error.InvalidPackOptions;

    var template_stats = std.StringHashMap(TemplateStat).init(allocator);
    defer {
        var iterator = template_stats.iterator();
        while (iterator.next()) |entry| allocator.free(entry.value_ptr.bytes);
        template_stats.deinit();
    }
    var seen_ids = std.StringHashMap(void).init(allocator);
    defer seen_ids.deinit();
    var sources: std.ArrayList(SourceRecord) = .empty;
    defer {
        for (sources.items) |source| allocator.free(source.id);
        sources.deinit(allocator);
    }

    var total_record_id_bytes: usize = 0;
    for (inputs, 0..) |input, input_index| {
        var decoded = try zaf.decode(allocator, input.bytes);
        defer decoded.deinit();
        if (decoded.block_name.len > default_limits.max_record_id_bytes)
            return error.CollectionRecordIdTooLong;
        total_record_id_bytes = std.math.add(usize, total_record_id_bytes, decoded.block_name.len) catch
            return error.CollectionRecordIdsTooLarge;
        if (total_record_id_bytes > default_limits.max_total_record_id_bytes)
            return error.CollectionRecordIdsTooLarge;
        const owned_id = try allocator.dupe(u8, decoded.block_name);
        errdefer allocator.free(owned_id);
        const id_entry = try seen_ids.getOrPut(owned_id);
        if (id_entry.found_existing) return error.DuplicateCollectionRecordId;
        id_entry.key_ptr.* = owned_id;
        try sources.append(allocator, .{ .id = owned_id, .input_index = input_index });
    }

    std.mem.sort(SourceRecord, sources.items, {}, sourceLessThan);
    var candidate_bytes: usize = 0;
    if (options.templates) {
        // Discovery is intentionally performed in canonical record-ID order so
        // the bounded candidate set and final collection never depend on CLI
        // argument order. New variants after the cap remain exact inline data.
        for (sources.items) |source| {
            var decoded = try zaf.decode(allocator, inputs[source.input_index].bytes);
            defer decoded.deinit();
            if (decoded.metadata_bcif.len == 0) continue;
            var metadata = try bcif_reader.parseWithLimits(allocator, decoded.metadata_bcif, zaf.metadata_limits);
            defer metadata.deinit();
            for (metadata.blocks[0].categories) |category| {
                const encoded = try encodeCategory(allocator, category);
                if (template_stats.getPtr(encoded)) |stat| {
                    stat.count += 1;
                    allocator.free(encoded);
                } else if (encoded.len > default_limits.max_template_bytes or
                    template_stats.count() >= default_limits.max_template_candidates or
                    encoded.len > default_limits.max_template_candidate_bytes -| candidate_bytes)
                {
                    allocator.free(encoded);
                } else {
                    candidate_bytes += encoded.len;
                    try template_stats.put(encoded, .{ .bytes = encoded, .count = 1 });
                }
            }
        }
    }
    var promoted: std.ArrayList(*TemplateStat) = .empty;
    defer promoted.deinit(allocator);
    if (options.templates) {
        var iterator = template_stats.iterator();
        while (iterator.next()) |entry| {
            const stat = entry.value_ptr;
            if (stat.count < options.min_template_uses) continue;
            const repeated_cost = std.math.mul(usize, stat.bytes.len, stat.count) catch continue;
            const ref_cost = std.math.add(usize, stat.bytes.len, stat.count * 2) catch continue;
            if (repeated_cost <= ref_cost) continue;
            try promoted.append(allocator, stat);
        }
        std.mem.sort(*TemplateStat, promoted.items, {}, templateLessThan);
        if (promoted.items.len > default_limits.max_templates) return error.TooManyCollectionTemplates;
        for (promoted.items, 1..) |stat, id| stat.id = @intCast(id);
    }

    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try appendPrologue(allocator, &output);

    const template_index = try allocator.alloc(TemplateInfo, promoted.items.len);
    defer allocator.free(template_index);
    var emitted_template_bytes: usize = 0;
    for (promoted.items, 0..) |stat, index| {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(allocator);
        try appendU16(allocator, &payload, 1);
        try appendU16(allocator, &payload, 0);
        try appendU32(allocator, &payload, stat.id);
        try appendVaruint(allocator, &payload, stat.bytes.len);
        try payload.appendSlice(allocator, stat.bytes);
        const frame = try appendFrame(allocator, &output, .template, payload.items);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(stat.bytes, &digest, .{});
        template_index[index] = .{
            .id = stat.id,
            .frame_offset = frame.offset,
            .frame_size = frame.size,
            .payload_crc = frame.payload_crc,
            .sha256 = digest,
        };
        emitted_template_bytes = std.math.add(usize, emitted_template_bytes, try castCount(frame.size)) catch
            return error.CollectionTemplatesTooLarge;
        if (emitted_template_bytes > default_limits.max_total_template_bytes)
            return error.CollectionTemplatesTooLarge;
    }

    const record_index = try allocator.alloc(RecordInfo, sources.items.len);
    defer allocator.free(record_index);
    var baseline_record_frame_bytes: usize = 0;
    for (sources.items, 0..) |source, record_number| {
        const input = inputs[source.input_index].bytes;
        var decoded = try zaf.decode(allocator, input);
        defer decoded.deinit();
        const layout = try zaf.scanLayout(input);
        if (layout.core_prefix.len > default_limits.max_core_prefix_bytes)
            return error.CollectionCoreTooLarge;

        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(allocator);
        try appendU16(allocator, &payload, 1);
        try appendU16(allocator, &payload, 0);
        try appendString(allocator, &payload, source.id);
        try appendVaruint(allocator, &payload, layout.core_prefix.len);
        try payload.appendSlice(allocator, layout.core_prefix);
        try payload.append(allocator, @intFromEnum(decoded.base_preset));
        try appendVaruint(allocator, &payload, decoded.atom_site_index);
        var baseline_frame_size: usize = 0;

        if (decoded.metadata_bcif.len == 0) {
            try appendVaruint(allocator, &payload, 0);
            try appendVaruint(allocator, &payload, 0);
            try appendVaruint(allocator, &payload, 0);
        } else {
            var metadata = try bcif_reader.parseWithLimits(allocator, decoded.metadata_bcif, zaf.metadata_limits);
            defer metadata.deinit();
            const categories = metadata.blocks[0].categories;
            if (categories.len > default_limits.max_categories_per_record)
                return error.TooManyCollectionCategories;
            const plan = try allocator.alloc(PlanItem, categories.len);
            defer allocator.free(plan);
            const inline_categories = try allocator.alloc(model.Category, categories.len);
            defer allocator.free(inline_categories);
            var inline_count: usize = 0;
            for (categories, 0..) |category, category_index| {
                const encoded = try encodeCategory(allocator, category);
                defer allocator.free(encoded);
                if (template_stats.get(encoded)) |stat| {
                    if (stat.id != 0) {
                        plan[category_index] = .{ .source = .template, .reference = stat.id };
                        continue;
                    }
                }
                plan[category_index] = .{ .source = .local, .reference = inline_count };
                inline_categories[inline_count] = category;
                inline_count += 1;
            }
            try appendVaruint(allocator, &payload, categories.len);
            for (plan) |item| {
                try payload.append(allocator, @intFromEnum(item.source));
                try appendVaruint(allocator, &payload, item.reference);
            }
            const inline_bcif = try encodeCategories(allocator, "inline", inline_categories[0..inline_count]);
            defer allocator.free(inline_bcif);
            if (inline_bcif.len > default_limits.max_inline_bytes) return error.CollectionInlineTooLarge;
            const compressed_inline = try compression.gzipAlloc(allocator, inline_bcif);
            defer allocator.free(compressed_inline);
            const stored_inline = if (compressed_inline.len < inline_bcif.len) compressed_inline else inline_bcif;
            if (stored_inline.ptr == compressed_inline.ptr) payload.items[2] = 1;
            try appendVaruint(allocator, &payload, inline_bcif.len);
            try appendVaruint(allocator, &payload, stored_inline.len);
            try payload.appendSlice(allocator, stored_inline);
            if (options.templates and options.compare_no_template_baseline) {
                baseline_frame_size = try baselineRecordFrameSize(
                    allocator,
                    source.id,
                    layout.core_prefix,
                    decoded.base_preset,
                    decoded.atom_site_index,
                    categories,
                );
            }
        }
        const frame = try appendFrame(allocator, &output, .record, payload.items);
        if (frame.size > default_limits.max_record_frame_bytes) return error.CollectionRecordTooLarge;
        if (baseline_frame_size == 0) baseline_frame_size = try castCount(frame.size);
        baseline_record_frame_bytes = std.math.add(
            usize,
            baseline_record_frame_bytes,
            baseline_frame_size,
        ) catch return error.ZafCollectionSizeOverflow;
        record_index[record_number] = .{
            .id = source.id,
            .frame_offset = frame.offset,
            .frame_size = frame.size,
            .payload_crc = frame.payload_crc,
            .profile = zaf.profileByte(decoded.shape),
            .wire_preset = decoded.wire_preset,
            .effective_omissions = decoded.omissions,
            .chains = @intCast(decoded.chains.len),
            .residues = decoded.residueCount(),
            .atoms = decoded.atomCount(),
        };
    }

    var index_payload: std.ArrayList(u8) = .empty;
    defer index_payload.deinit(allocator);
    try appendIndexPayload(allocator, &index_payload, template_index, record_index);
    if (index_payload.items.len > default_limits.max_index_bytes) return error.CollectionIndexTooLarge;
    const index_frame = try appendFrame(allocator, &output, .index, index_payload.items);
    try appendFooter(allocator, &output, index_frame);
    if (options.templates and options.compare_no_template_baseline) {
        const baseline_size = try noTemplateCollectionSize(record_index, baseline_record_frame_bytes);
        if (baseline_size < output.items.len) {
            var discarded = output;
            output = .empty;
            discarded.deinit(allocator);
            return pack(allocator, inputs, .{
                .templates = false,
                .min_template_uses = options.min_template_uses,
                .compare_no_template_baseline = false,
            });
        }
    }
    return output.toOwnedSlice(allocator);
}

fn baselineRecordFrameSize(
    allocator: std.mem.Allocator,
    id: []const u8,
    core_prefix: []const u8,
    base_preset: zaf.Preset,
    atom_site_index: usize,
    categories: []const model.Category,
) !usize {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    try appendU16(allocator, &payload, 1);
    try appendU16(allocator, &payload, 0);
    try appendString(allocator, &payload, id);
    try appendVaruint(allocator, &payload, core_prefix.len);
    try payload.appendSlice(allocator, core_prefix);
    try payload.append(allocator, @intFromEnum(base_preset));
    try appendVaruint(allocator, &payload, atom_site_index);
    try appendVaruint(allocator, &payload, categories.len);
    for (categories, 0..) |_, index| {
        try payload.append(allocator, 1);
        try appendVaruint(allocator, &payload, index);
    }
    const inline_bcif = try encodeCategories(allocator, "inline", categories);
    defer allocator.free(inline_bcif);
    if (inline_bcif.len > default_limits.max_inline_bytes) return error.CollectionInlineTooLarge;
    const compressed = try compression.gzipAlloc(allocator, inline_bcif);
    defer allocator.free(compressed);
    const stored = if (compressed.len < inline_bcif.len) compressed else inline_bcif;
    if (stored.ptr == compressed.ptr) payload.items[2] = 1;
    try appendVaruint(allocator, &payload, inline_bcif.len);
    try appendVaruint(allocator, &payload, stored.len);
    try payload.appendSlice(allocator, stored);
    return std.math.add(usize, frame_header_size + 4, payload.items.len) catch
        return error.ZafCollectionSizeOverflow;
}

fn noTemplateCollectionSize(records: []const RecordInfo, record_frames: usize) !usize {
    var record_blob_bytes: usize = 0;
    for (records) |record| {
        record_blob_bytes = std.math.add(
            usize,
            record_blob_bytes,
            varuintLength(record.id.len) + record.id.len + 44,
        ) catch return error.ZafCollectionSizeOverflow;
    }
    const offsets_bytes = std.math.mul(usize, records.len + 1, 8) catch
        return error.ZafCollectionSizeOverflow;
    const index_payload = std.math.add(usize, 16 + offsets_bytes, record_blob_bytes) catch
        return error.ZafCollectionSizeOverflow;
    return std.math.add(
        usize,
        prologue_size + frame_header_size + 4 + footer_size,
        try std.math.add(usize, record_frames, index_payload),
    ) catch return error.ZafCollectionSizeOverflow;
}

fn varuintLength(input: anytype) usize {
    var value: u64 = @intCast(input);
    var length: usize = 1;
    while (value >= 128) : (value >>= 7) length += 1;
    return length;
}

fn sourceLessThan(_: void, left: SourceRecord, right: SourceRecord) bool {
    return std.mem.order(u8, left.id, right.id) == .lt;
}

fn templateLessThan(_: void, left: *TemplateStat, right: *TemplateStat) bool {
    return std.mem.order(u8, left.bytes, right.bytes) == .lt;
}

fn encodeCategory(allocator: std.mem.Allocator, category: model.Category) ![]u8 {
    return encodeCategories(allocator, "template", @as(*const [1]model.Category, &category));
}

pub fn encodeCategories(
    allocator: std.mem.Allocator,
    block_name: []const u8,
    categories: []const model.Category,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    const temporary_allocator = arena.allocator();
    const blocks = try temporary_allocator.alloc(model.DataBlock, 1);
    blocks[0] = .{ .name = block_name, .categories = categories };
    var document = model.Document{ .arena = arena, .blocks = blocks };
    defer document.deinit();
    return bcif.encodeAllStrings(allocator, document);
}

pub fn open(allocator: std.mem.Allocator, bytes: []const u8) !View {
    if (bytes.len < prologue_size + frame_header_size + 4 + footer_size)
        return error.TruncatedZafCollection;
    try validatePrologue(bytes[0..prologue_size]);
    const footer_offset = bytes.len - footer_size;
    const footer = bytes[footer_offset..];
    if (!std.mem.eql(u8, footer[0..8], &footer_magic)) return error.BadZafCollectionFooter;
    if (readU16(footer[8..]) != major_version) return error.UnsupportedZafCollectionMajor;
    if (readU16(footer[10..]) > minor_version) return error.UnsupportedZafCollectionMinor;
    if (readU32(footer[12..]) != 0) return error.UnsupportedZafCollectionFlags;
    if (readU64(footer[16..]) != bytes.len) return error.ZafCollectionSizeMismatch;
    if (std.hash.crc.Crc32.hash(footer[0..44]) != readU32(footer[44..]))
        return error.ZafCollectionFooterChecksumMismatch;
    const index_offset = castCount(readU64(footer[24..])) catch return error.ZafCollectionSizeOverflow;
    const index_size = castCount(readU64(footer[32..])) catch return error.ZafCollectionSizeOverflow;
    if (index_offset < prologue_size or index_offset > footer_offset or
        index_size > footer_offset - index_offset or index_offset + index_size != footer_offset)
        return error.InvalidZafCollectionIndexBounds;
    const index_frame = try parseFrame(bytes, index_offset, .index, footer_offset);
    if (index_frame.frame_size != index_size) return error.InvalidZafCollectionIndexBounds;
    if (index_frame.payload.len > default_limits.max_index_bytes) return error.CollectionIndexTooLarge;
    if (index_frame.payload_crc != readU32(footer[40..]))
        return error.ZafCollectionIndexChecksumMismatch;

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const owned = arena.allocator();
    var cursor = Cursor{ .bytes = index_frame.payload };
    if (try cursor.fixed16() != 1 or try cursor.fixed16() != 0) return error.UnsupportedCollectionIndexSchema;
    const template_count: usize = try castCount(try cursor.fixed32());
    const record_count: usize = try castCount(try cursor.fixed64());
    if (record_count == 0 or template_count > default_limits.max_templates or
        record_count > default_limits.max_records)
        return error.CollectionIndexCountLimit;
    const template_bytes = std.math.mul(usize, template_count, 56) catch
        return error.ZafCollectionSizeOverflow;
    const template_directory = try cursor.slice(template_bytes);
    const offsets_bytes = std.math.mul(usize, record_count + 1, 8) catch
        return error.ZafCollectionSizeOverflow;
    const record_offsets = try cursor.slice(offsets_bytes);
    const record_blob = cursor.remaining();

    const templates = try owned.alloc(TemplateInfo, template_count);
    var template_cursor = Cursor{ .bytes = template_directory };
    var total_template_frame_bytes: usize = 0;
    for (templates, 1..) |*template, expected_id| {
        const id = try template_cursor.fixed32();
        if (id != expected_id) return error.InvalidCollectionTemplateId;
        template.* = .{
            .id = id,
            .frame_offset = try template_cursor.fixed64(),
            .frame_size = try template_cursor.fixed64(),
            .payload_crc = try template_cursor.fixed32(),
            .sha256 = (try template_cursor.array(32)).*,
        };
        try validateDirectoryFrameBounds(template.frame_offset, template.frame_size, index_offset);
        total_template_frame_bytes = std.math.add(
            usize,
            total_template_frame_bytes,
            try castCount(template.frame_size),
        ) catch return error.CollectionTemplatesTooLarge;
        if (total_template_frame_bytes > default_limits.max_total_template_bytes)
            return error.CollectionTemplatesTooLarge;
    }

    const records = try owned.alloc(RecordInfo, record_count);
    var previous_offset: usize = 0;
    var total_index_record_id_bytes: usize = 0;
    for (0..record_count + 1) |index| {
        const offset_start = index * 8;
        const relative = try castCount(readU64(record_offsets[offset_start..]));
        if (relative < previous_offset or relative > record_blob.len)
            return error.InvalidCollectionRecordOffsets;
        if (index == record_count and relative != record_blob.len)
            return error.InvalidCollectionRecordOffsets;
        if (index < record_count) {
            const next = try castCount(readU64(record_offsets[offset_start + 8 ..]));
            if (next < relative or next > record_blob.len) return error.InvalidCollectionRecordOffsets;
            var entry_cursor = Cursor{ .bytes = record_blob[relative..next] };
            const id = try entry_cursor.string(owned, default_limits.max_record_id_bytes);
            if (!zaf.validProfileIdentifier(id)) return error.InvalidCollectionRecordId;
            total_index_record_id_bytes = std.math.add(usize, total_index_record_id_bytes, id.len) catch
                return error.CollectionRecordIdsTooLarge;
            if (total_index_record_id_bytes > default_limits.max_total_record_id_bytes)
                return error.CollectionRecordIdsTooLarge;
            records[index] = .{
                .id = id,
                .frame_offset = try entry_cursor.fixed64(),
                .frame_size = try entry_cursor.fixed64(),
                .payload_crc = try entry_cursor.fixed32(),
                .profile = try entry_cursor.byte(),
                .wire_preset = std.enums.fromInt(zaf.Preset, try entry_cursor.byte()) orelse
                    return error.UnsupportedZafPreset,
                .effective_omissions = try entry_cursor.fixed16(),
                .chains = try entry_cursor.fixed32(),
                .residues = try entry_cursor.fixed64(),
                .atoms = try entry_cursor.fixed64(),
            };
            _ = zaf.shapeFromProfileByte(records[index].profile) catch
                return error.UnsupportedZafProfile;
            if (records[index].effective_omissions & ~zaf.known_omissions != 0)
                return error.InvalidOmissionManifest;
            switch (records[index].wire_preset) {
                .archive => if (records[index].effective_omissions != zaf.archive_omissions)
                    return error.InvalidOmissionManifest,
                .arena => if (records[index].effective_omissions != zaf.arena_omissions)
                    return error.InvalidOmissionManifest,
                .minimal => if (records[index].effective_omissions != zaf.minimal_omissions)
                    return error.InvalidOmissionManifest,
                .custom => {},
            }
            if (records[index].chains == 0 or records[index].chains > zaf.max_chain_count or
                records[index].residues == 0 or records[index].residues > zaf.max_residue_count or
                records[index].atoms == 0 or records[index].atoms > zaf.max_atom_count)
                return error.InvalidCollectionRecordCounts;
            if (entry_cursor.offset != entry_cursor.bytes.len) return error.TrailingCollectionIndexEntry;
            if (index != 0 and std.mem.order(u8, records[index - 1].id, id) != .lt)
                return error.UnsortedCollectionRecordIndex;
            try validateDirectoryFrameBounds(records[index].frame_offset, records[index].frame_size, index_offset);
            if (records[index].frame_size > default_limits.max_record_frame_bytes)
                return error.CollectionRecordTooLarge;
        }
        if (index == 0 and relative != 0) return error.InvalidCollectionRecordOffsets;
        previous_offset = relative;
    }
    try validateNonOverlappingFrames(allocator, templates, records, index_offset);
    return .{ .arena = arena, .bytes = bytes, .templates = templates, .records = records };
}

pub fn extract(allocator: std.mem.Allocator, view: View, id: []const u8) ![]u8 {
    const record_index = view.find(id) orelse return error.CollectionRecordNotFound;
    return extractIndex(allocator, view, record_index);
}

pub fn extractIndex(allocator: std.mem.Allocator, view: View, record_index: usize) ![]u8 {
    if (record_index >= view.records.len) return error.CollectionRecordNotFound;
    const info = view.records[record_index];
    const frame = try parseFrame(view.bytes, try castCount(info.frame_offset), .record, view.bytes.len - footer_size);
    if (frame.frame_size != info.frame_size or frame.payload_crc != info.payload_crc)
        return error.CollectionDirectoryFrameMismatch;
    var cursor = Cursor{ .bytes = frame.payload };
    if (try cursor.fixed16() != 1) return error.UnsupportedCollectionRecordSchema;
    const record_flags = try cursor.fixed16();
    if (record_flags & ~@as(u16, 1) != 0) return error.UnsupportedCollectionRecordFlags;
    const payload_id = try cursor.stringBorrowed(default_limits.max_record_id_bytes);
    if (!std.mem.eql(u8, payload_id, info.id)) return error.CollectionRecordIdMismatch;
    const core_prefix_size = try cursor.count();
    if (core_prefix_size > default_limits.max_core_prefix_bytes) return error.CollectionCoreTooLarge;
    const core_prefix = try cursor.slice(core_prefix_size);
    const core = try zaf.scanCorePrefixForCollection(core_prefix);
    if (!std.mem.eql(u8, core.block_name, info.id) or core.wire_preset != info.wire_preset or
        core.omissions != info.effective_omissions)
        return error.CollectionRecordCoreMismatch;
    const base_preset = std.enums.fromInt(zaf.Preset, try cursor.byte()) orelse return error.UnsupportedZafPreset;
    if (base_preset == .custom) return error.UnsupportedZafPreset;
    const atom_site_index = try cursor.count();
    const category_count = try cursor.count();
    if (category_count > default_limits.max_categories_per_record)
        return error.TooManyCollectionCategories;
    const plan = try allocator.alloc(PlanItem, category_count);
    defer allocator.free(plan);
    const template_used = try allocator.alloc(bool, view.templates.len);
    defer allocator.free(template_used);
    @memset(template_used, false);
    var inline_max: usize = 0;
    for (plan) |*item| {
        item.source = std.enums.fromInt(@TypeOf(item.source), try cursor.byte()) orelse
            return error.InvalidCollectionMetadataPlan;
        item.reference = try cursor.count();
        if (item.source == .template) {
            if (item.reference == 0 or item.reference > view.templates.len)
                return error.InvalidCollectionTemplateReference;
            if (template_used[item.reference - 1]) return error.DuplicateCollectionTemplateReference;
            template_used[item.reference - 1] = true;
        } else {
            if (item.reference >= category_count) return error.InvalidCollectionInlineReference;
            const after_reference = std.math.add(usize, item.reference, 1) catch
                return error.InvalidCollectionInlineReference;
            inline_max = @max(inline_max, after_reference);
        }
    }
    const inline_logical_size = try cursor.count();
    if (inline_logical_size > default_limits.max_inline_bytes) return error.CollectionInlineTooLarge;
    const inline_stored = try cursor.slice(try cursor.count());
    if (cursor.offset != cursor.bytes.len) return error.TrailingCollectionRecordData;

    if (core.wire_preset == .minimal) {
        if (record_flags != 0 or base_preset != .minimal or atom_site_index != 0 or category_count != 0 or
            inline_logical_size != 0 or inline_stored.len != 0)
            return error.MetadataContradictsManifest;
        const rebuilt = try zaf.rebuildStandalone(allocator, core_prefix, null);
        errdefer allocator.free(rebuilt);
        try validateExtractedInfo(allocator, rebuilt, info);
        return rebuilt;
    }

    const inline_bytes = if (record_flags & 1 != 0)
        try compression.gunzipAllocLimit(allocator, inline_stored, inline_logical_size)
    else blk: {
        if (inline_stored.len != inline_logical_size) return error.InvalidCollectionInlineSize;
        break :blk try allocator.dupe(u8, inline_stored);
    };
    defer allocator.free(inline_bytes);
    if (inline_bytes.len != inline_logical_size) return error.InvalidCollectionInlineSize;

    if (inline_bytes.len == 0) return error.InvalidCollectionInlineMetadata;
    var inline_document = try bcif_reader.parseWithLimits(allocator, inline_bytes, zaf.metadata_limits);
    defer inline_document.deinit();
    if (inline_document.blocks.len != 1 or
        !std.mem.eql(u8, inline_document.blocks[0].name, "inline") or
        inline_document.blocks[0].categories.len != inline_max)
        return error.InvalidCollectionInlineMetadata;
    const inline_used = try allocator.alloc(bool, inline_max);
    defer allocator.free(inline_used);
    @memset(inline_used, false);

    var template_documents = std.ArrayList(model.Document).empty;
    defer {
        for (template_documents.items) |*document| document.deinit();
        template_documents.deinit(allocator);
    }
    const categories = try allocator.alloc(model.Category, category_count);
    defer allocator.free(categories);
    var cumulative_values: usize = 0;
    for (plan, 0..) |item, category_index| {
        switch (item.source) {
            .local => {
                if (item.reference >= inline_max or inline_used[item.reference])
                    return error.InvalidCollectionInlineReference;
                inline_used[item.reference] = true;
                categories[category_index] = inline_document.blocks[0].categories[item.reference];
            },
            .template => {
                const template_info = view.templates[item.reference - 1];
                const template_frame = try parseFrame(
                    view.bytes,
                    try castCount(template_info.frame_offset),
                    .template,
                    view.bytes.len - footer_size,
                );
                if (template_frame.frame_size != template_info.frame_size or
                    template_frame.payload_crc != template_info.payload_crc)
                    return error.CollectionDirectoryFrameMismatch;
                var template_cursor = Cursor{ .bytes = template_frame.payload };
                if (try template_cursor.fixed16() != 1 or try template_cursor.fixed16() != 0)
                    return error.UnsupportedCollectionTemplateSchema;
                if (try template_cursor.fixed32() != template_info.id)
                    return error.InvalidCollectionTemplateId;
                const category_bcif = try template_cursor.slice(try template_cursor.count());
                if (category_bcif.len > default_limits.max_template_bytes)
                    return error.CollectionTemplateTooLarge;
                if (template_cursor.offset != template_cursor.bytes.len)
                    return error.TrailingCollectionTemplateData;
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(category_bcif, &digest, .{});
                if (!std.mem.eql(u8, &digest, &template_info.sha256))
                    return error.ZafCollectionTemplateHashMismatch;
                var document = try bcif_reader.parseWithLimits(allocator, category_bcif, zaf.metadata_limits);
                errdefer document.deinit();
                if (document.blocks.len != 1 or !std.mem.eql(u8, document.blocks[0].name, "template") or
                    document.blocks[0].categories.len != 1)
                    return error.InvalidCollectionTemplateDocument;
                try template_documents.append(allocator, document);
                categories[category_index] = template_documents.items[template_documents.items.len - 1]
                    .blocks[0].categories[0];
            },
        }
        const category_values = std.math.mul(
            usize,
            categories[category_index].rowCount(),
            categories[category_index].columns.len,
        ) catch return error.CollectionMetadataTooLarge;
        cumulative_values = std.math.add(usize, cumulative_values, category_values) catch
            return error.CollectionMetadataTooLarge;
        if (cumulative_values > zaf.metadata_limits.max_total_values)
            return error.CollectionMetadataTooLarge;
    }
    for (inline_used) |used| if (!used) return error.UnusedCollectionInlineCategory;
    for (categories, 0..) |category, category_index| {
        if (std.mem.eql(u8, category.name, "atom_site")) return error.DuplicateAtomSite;
        for (categories[0..category_index]) |previous| {
            if (std.ascii.eqlIgnoreCase(previous.name, category.name))
                return error.DuplicateMetadataName;
        }
    }
    const resolved = try encodeCategories(allocator, core.block_name, categories);
    defer allocator.free(resolved);
    const rebuilt = try zaf.rebuildStandalone(allocator, core_prefix, .{
        .base_preset = base_preset,
        .atom_site_index = atom_site_index,
        .bcif = resolved,
    });
    errdefer allocator.free(rebuilt);
    try validateExtractedInfo(allocator, rebuilt, info);
    return rebuilt;
}

pub fn verifyFull(allocator: std.mem.Allocator, view: View) !void {
    for (view.templates) |template| try validateTemplateFrame(allocator, view, template);
    for (view.records, 0..) |_, index| {
        const standalone = try extractIndex(allocator, view, index);
        allocator.free(standalone);
    }
}

pub fn statistics(view: View) !Statistics {
    var result: Statistics = .{};
    for (view.records) |info| {
        const frame = try parseFrame(view.bytes, try castCount(info.frame_offset), .record, view.bytes.len - footer_size);
        if (frame.frame_size != info.frame_size or frame.payload_crc != info.payload_crc)
            return error.CollectionDirectoryFrameMismatch;
        var cursor = Cursor{ .bytes = frame.payload };
        if (try cursor.fixed16() != 1) return error.UnsupportedCollectionRecordSchema;
        const record_flags = try cursor.fixed16();
        if (record_flags & ~@as(u16, 1) != 0) return error.UnsupportedCollectionRecordFlags;
        _ = try cursor.stringBorrowed(default_limits.max_record_id_bytes);
        _ = try cursor.slice(try cursor.count());
        _ = try cursor.byte();
        _ = try cursor.count();
        const category_count = try cursor.count();
        if (category_count > default_limits.max_categories_per_record)
            return error.TooManyCollectionCategories;
        for (0..category_count) |_| {
            const source = try cursor.byte();
            _ = try cursor.varuint();
            switch (source) {
                0 => result.template_references += 1,
                1 => result.inline_categories += 1,
                else => return error.InvalidCollectionMetadataPlan,
            }
        }
        _ = try cursor.varuint();
        _ = try cursor.slice(try cursor.count());
        if (cursor.offset != cursor.bytes.len) return error.TrailingCollectionRecordData;
    }
    return result;
}

fn validateTemplateFrame(allocator: std.mem.Allocator, view: View, info: TemplateInfo) !void {
    const frame = try parseFrame(
        view.bytes,
        try castCount(info.frame_offset),
        .template,
        view.bytes.len - footer_size,
    );
    if (frame.frame_size != info.frame_size or frame.payload_crc != info.payload_crc)
        return error.CollectionDirectoryFrameMismatch;
    var cursor = Cursor{ .bytes = frame.payload };
    if (try cursor.fixed16() != 1 or try cursor.fixed16() != 0)
        return error.UnsupportedCollectionTemplateSchema;
    if (try cursor.fixed32() != info.id) return error.InvalidCollectionTemplateId;
    const category_bcif = try cursor.slice(try cursor.count());
    if (category_bcif.len > default_limits.max_template_bytes) return error.CollectionTemplateTooLarge;
    if (cursor.offset != cursor.bytes.len) return error.TrailingCollectionTemplateData;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(category_bcif, &digest, .{});
    if (!std.mem.eql(u8, &digest, &info.sha256)) return error.ZafCollectionTemplateHashMismatch;
    var document = try bcif_reader.parseWithLimits(allocator, category_bcif, zaf.metadata_limits);
    defer document.deinit();
    if (document.blocks.len != 1 or !std.mem.eql(u8, document.blocks[0].name, "template") or
        document.blocks[0].categories.len != 1 or
        std.mem.eql(u8, document.blocks[0].categories[0].name, "atom_site"))
        return error.InvalidCollectionTemplateDocument;
}

fn validateExtractedInfo(
    allocator: std.mem.Allocator,
    standalone: []const u8,
    expected: RecordInfo,
) !void {
    var decoded = try zaf.decode(allocator, standalone);
    defer decoded.deinit();
    if (expected.profile != zaf.profileByte(decoded.shape) or
        !std.mem.eql(u8, decoded.block_name, expected.id) or
        decoded.wire_preset != expected.wire_preset or decoded.omissions != expected.effective_omissions or
        decoded.chains.len != expected.chains or decoded.residueCount() != expected.residues or
        decoded.atomCount() != expected.atoms)
        return error.CollectionRecordIndexMismatch;
}

fn appendIndexPayload(
    allocator: std.mem.Allocator,
    output: *std.ArrayList(u8),
    templates: []const TemplateInfo,
    records: []const RecordInfo,
) !void {
    try appendU16(allocator, output, 1);
    try appendU16(allocator, output, 0);
    try appendU32(allocator, output, @intCast(templates.len));
    try appendU64(allocator, output, records.len);
    for (templates) |template| {
        try appendU32(allocator, output, template.id);
        try appendU64(allocator, output, template.frame_offset);
        try appendU64(allocator, output, template.frame_size);
        try appendU32(allocator, output, template.payload_crc);
        try output.appendSlice(allocator, &template.sha256);
    }
    var record_blob: std.ArrayList(u8) = .empty;
    defer record_blob.deinit(allocator);
    for (records) |record| {
        try appendU64(allocator, output, record_blob.items.len);
        try appendString(allocator, &record_blob, record.id);
        try appendU64(allocator, &record_blob, record.frame_offset);
        try appendU64(allocator, &record_blob, record.frame_size);
        try appendU32(allocator, &record_blob, record.payload_crc);
        try record_blob.append(allocator, record.profile);
        try record_blob.append(allocator, @intFromEnum(record.wire_preset));
        try appendU16(allocator, &record_blob, record.effective_omissions);
        try appendU32(allocator, &record_blob, record.chains);
        try appendU64(allocator, &record_blob, record.residues);
        try appendU64(allocator, &record_blob, record.atoms);
    }
    try appendU64(allocator, output, record_blob.items.len);
    try output.appendSlice(allocator, record_blob.items);
}

fn appendPrologue(allocator: std.mem.Allocator, output: *std.ArrayList(u8)) !void {
    try output.appendSlice(allocator, &magic);
    try appendU16(allocator, output, major_version);
    try appendU16(allocator, output, minor_version);
    try appendU32(allocator, output, 0);
    try appendU32(allocator, output, prologue_size);
    try appendU32(allocator, output, std.hash.crc.Crc32.hash(output.items));
}

fn validatePrologue(bytes: []const u8) !void {
    if (!std.mem.eql(u8, bytes[0..8], &magic)) return error.BadZafCollectionMagic;
    if (readU16(bytes[8..]) != major_version) return error.UnsupportedZafCollectionMajor;
    if (readU16(bytes[10..]) > minor_version) return error.UnsupportedZafCollectionMinor;
    if (readU32(bytes[12..]) != 0 or readU32(bytes[16..]) != prologue_size)
        return error.UnsupportedZafCollectionHeader;
    if (std.hash.crc.Crc32.hash(bytes[0..20]) != readU32(bytes[20..]))
        return error.ZafCollectionHeaderChecksumMismatch;
}

fn appendFrame(
    allocator: std.mem.Allocator,
    output: *std.ArrayList(u8),
    frame_type: FrameType,
    payload: []const u8,
) !BuiltFrame {
    const offset = output.items.len;
    try output.append(allocator, @intFromEnum(frame_type));
    try output.append(allocator, 0);
    try appendU16(allocator, output, 0);
    try appendU32(allocator, output, frame_header_size);
    try appendU64(allocator, output, payload.len);
    try appendU64(allocator, output, payload.len);
    try appendU32(allocator, output, 0);
    try appendU32(allocator, output, std.hash.crc.Crc32.hash(output.items[offset..]));
    try output.appendSlice(allocator, payload);
    const payload_crc = std.hash.crc.Crc32.hash(payload);
    try appendU32(allocator, output, payload_crc);
    return .{ .offset = offset, .size = output.items.len - offset, .payload_crc = payload_crc };
}

fn parseFrame(bytes: []const u8, offset: usize, expected: FrameType, upper_bound: usize) !Frame {
    if (offset > upper_bound or frame_header_size > upper_bound - offset)
        return error.TruncatedZafCollectionFrame;
    const header = bytes[offset .. offset + frame_header_size];
    if (header[0] != @intFromEnum(expected)) return error.UnexpectedZafCollectionFrame;
    if (header[1] != 0 or readU16(header[2..]) != 0 or readU32(header[4..]) != frame_header_size or
        readU32(header[24..]) != 0)
        return error.UnsupportedZafCollectionFrame;
    if (std.hash.crc.Crc32.hash(header[0..28]) != readU32(header[28..]))
        return error.ZafCollectionFrameHeaderChecksumMismatch;
    const stored_size = try castCount(readU64(header[8..]));
    const logical_size = try castCount(readU64(header[16..]));
    if (stored_size != logical_size) return error.UnsupportedZafCollectionCodec;
    const frame_size = std.math.add(usize, frame_header_size + 4, stored_size) catch
        return error.ZafCollectionSizeOverflow;
    if (frame_size > upper_bound - offset) return error.TruncatedZafCollectionFrame;
    const payload = bytes[offset + frame_header_size .. offset + frame_header_size + stored_size];
    const payload_crc = readU32(bytes[offset + frame_header_size + stored_size ..]);
    if (std.hash.crc.Crc32.hash(payload) != payload_crc)
        return error.ZafCollectionFramePayloadChecksumMismatch;
    return .{ .frame_offset = offset, .frame_size = frame_size, .payload = payload, .payload_crc = payload_crc };
}

fn appendFooter(allocator: std.mem.Allocator, output: *std.ArrayList(u8), index: BuiltFrame) !void {
    const final_size = output.items.len + footer_size;
    const start = output.items.len;
    try output.appendSlice(allocator, &footer_magic);
    try appendU16(allocator, output, major_version);
    try appendU16(allocator, output, minor_version);
    try appendU32(allocator, output, 0);
    try appendU64(allocator, output, final_size);
    try appendU64(allocator, output, index.offset);
    try appendU64(allocator, output, index.size);
    try appendU32(allocator, output, index.payload_crc);
    try appendU32(allocator, output, std.hash.crc.Crc32.hash(output.items[start..]));
}

fn validateDirectoryFrameBounds(offset: u64, size: u64, index_offset: usize) !void {
    const start = try castCount(offset);
    const length = try castCount(size);
    if (length < frame_header_size + 4 or start < prologue_size or start > index_offset or
        length > index_offset - start)
        return error.InvalidCollectionDirectoryFrameBounds;
}

const FrameRange = struct { start: usize, end: usize };

fn validateNonOverlappingFrames(
    allocator: std.mem.Allocator,
    templates: []const TemplateInfo,
    records: []const RecordInfo,
    index_offset: usize,
) !void {
    const ranges = try allocator.alloc(FrameRange, templates.len + records.len);
    defer allocator.free(ranges);
    var range_index: usize = 0;
    for (templates) |item| {
        const start = try castCount(item.frame_offset);
        ranges[range_index] = .{ .start = start, .end = start + try castCount(item.frame_size) };
        range_index += 1;
    }
    for (records) |item| {
        const start = try castCount(item.frame_offset);
        ranges[range_index] = .{ .start = start, .end = start + try castCount(item.frame_size) };
        range_index += 1;
    }
    std.mem.sort(FrameRange, ranges, {}, struct {
        fn lessThan(_: void, left: FrameRange, right: FrameRange) bool {
            return left.start < right.start;
        }
    }.lessThan);
    var previous_end = prologue_size;
    for (ranges) |range| {
        if (range.start != previous_end or range.end > index_offset)
            return error.OverlappingCollectionFrames;
        previous_end = range.end;
    }
    if (previous_end != index_offset) return error.UnindexedCollectionFrameData;
}

const Cursor = struct {
    bytes: []const u8,
    offset: usize = 0,

    fn remaining(self: *Cursor) []const u8 {
        defer self.offset = self.bytes.len;
        return self.bytes[self.offset..];
    }

    fn byte(self: *Cursor) !u8 {
        if (self.offset >= self.bytes.len) return error.TruncatedZafCollection;
        defer self.offset += 1;
        return self.bytes[self.offset];
    }

    fn slice(self: *Cursor, length: usize) ![]const u8 {
        const end = std.math.add(usize, self.offset, length) catch return error.ZafCollectionSizeOverflow;
        if (end > self.bytes.len) return error.TruncatedZafCollection;
        defer self.offset = end;
        return self.bytes[self.offset..end];
    }

    fn array(self: *Cursor, comptime length: usize) !*const [length]u8 {
        return (try self.slice(length))[0..length];
    }

    fn fixed16(self: *Cursor) !u16 {
        return readU16(try self.slice(2));
    }
    fn fixed32(self: *Cursor) !u32 {
        return readU32(try self.slice(4));
    }
    fn fixed64(self: *Cursor) !u64 {
        return readU64(try self.slice(8));
    }

    fn varuint(self: *Cursor) !u64 {
        var value: u64 = 0;
        var shift: u6 = 0;
        var byte_count: usize = 0;
        while (true) {
            const current = try self.byte();
            byte_count += 1;
            if (shift == 63 and current > 1) return error.ZafCollectionSizeOverflow;
            value |= @as(u64, current & 0x7f) << shift;
            if (current & 0x80 == 0) {
                if (byte_count > 1 and current == 0) return error.NonCanonicalVaruint;
                return value;
            }
            if (shift >= 63) return error.ZafCollectionSizeOverflow;
            shift += 7;
        }
    }

    fn count(self: *Cursor) !usize {
        return castCount(try self.varuint());
    }
    fn stringBorrowed(self: *Cursor, limit: usize) ![]const u8 {
        const length = try self.count();
        if (length == 0 or length > limit) return error.InvalidCollectionRecordId;
        const result = try self.slice(length);
        if (!std.unicode.utf8ValidateSlice(result)) return error.InvalidCollectionRecordId;
        return result;
    }

    fn string(self: *Cursor, allocator: std.mem.Allocator, limit: usize) ![]const u8 {
        return allocator.dupe(u8, try self.stringBorrowed(limit));
    }
};

fn castCount(value: u64) !usize {
    return std.math.cast(usize, value) orelse error.ZafCollectionSizeOverflow;
}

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

fn appendU16(allocator: std.mem.Allocator, output: *std.ArrayList(u8), value: u16) !void {
    try output.append(allocator, @truncate(value));
    try output.append(allocator, @truncate(value >> 8));
}

fn appendU32(allocator: std.mem.Allocator, output: *std.ArrayList(u8), value: u32) !void {
    inline for (0..4) |index| try output.append(allocator, @truncate(value >> @intCast(index * 8)));
}

fn appendU64(allocator: std.mem.Allocator, output: *std.ArrayList(u8), value: anytype) !void {
    const cast: u64 = @intCast(value);
    inline for (0..8) |index| try output.append(allocator, @truncate(cast >> @intCast(index * 8)));
}

fn readU16(bytes: []const u8) u16 {
    return @as(u16, bytes[0]) | (@as(u16, bytes[1]) << 8);
}

fn readU32(bytes: []const u8) u32 {
    var result: u32 = 0;
    inline for (0..4) |index| result |= @as(u32, bytes[index]) << @intCast(index * 8);
    return result;
}

fn readU64(bytes: []const u8) u64 {
    var result: u64 = 0;
    inline for (0..8) |index| result |= @as(u64, bytes[index]) << @intCast(index * 8);
    return result;
}

test "collection pack is deterministic and extracts standalone files exactly" {
    const mmcif = @import("mmcif.zig");
    const first_text = try fixtureWithBlock(std.testing.allocator, "collection-a");
    defer std.testing.allocator.free(first_text);
    const second_text = try fixtureWithBlock(std.testing.allocator, "collection-b");
    defer std.testing.allocator.free(second_text);
    var first_document = try mmcif.parse(std.testing.allocator, first_text);
    defer first_document.deinit();
    var second_document = try mmcif.parse(std.testing.allocator, second_text);
    defer second_document.deinit();

    const first = try zaf.encodeWithOptions(std.testing.allocator, first_document, .defaults(.archive));
    defer std.testing.allocator.free(first);
    const second = try zaf.encodeWithOptions(std.testing.allocator, second_document, .defaults(.archive));
    defer std.testing.allocator.free(second);
    const minimal = try zaf.encodeMinimal(std.testing.allocator, second_document);
    defer std.testing.allocator.free(minimal);

    const forward_inputs = [_]Input{ .{ .bytes = first }, .{ .bytes = second }, .{ .bytes = minimal } };
    // The minimal and archive encodings of the same block deliberately prove
    // that duplicate logical record IDs are rejected before writing anything.
    try std.testing.expectError(
        error.DuplicateCollectionRecordId,
        pack(std.testing.allocator, &forward_inputs, .{}),
    );

    const inputs = [_]Input{ .{ .bytes = first }, .{ .bytes = second } };
    const reversed = [_]Input{ .{ .bytes = second }, .{ .bytes = first } };
    const forced_options = PackOptions{ .compare_no_template_baseline = false };
    const encoded = try pack(std.testing.allocator, &inputs, forced_options);
    defer std.testing.allocator.free(encoded);
    const encoded_reversed = try pack(std.testing.allocator, &reversed, forced_options);
    defer std.testing.allocator.free(encoded_reversed);
    try std.testing.expectEqualSlices(u8, encoded, encoded_reversed);

    var view = try open(std.testing.allocator, encoded);
    defer view.deinit();
    try std.testing.expectEqual(@as(usize, 2), view.records.len);
    try std.testing.expect(view.templates.len > 0);
    try std.testing.expectEqualStrings("collection-a", view.records[0].id);
    const restored_first = try extract(std.testing.allocator, view, "collection-a");
    defer std.testing.allocator.free(restored_first);
    const restored_second = try extract(std.testing.allocator, view, "collection-b");
    defer std.testing.allocator.free(restored_second);
    try std.testing.expectEqualSlices(u8, first, restored_first);
    try std.testing.expectEqualSlices(u8, second, restored_second);
    try verifyFull(std.testing.allocator, view);
}

test "minimal collection records have no metadata plan" {
    const mmcif = @import("mmcif.zig");
    const text = try fixtureWithBlock(std.testing.allocator, "minimal-member");
    defer std.testing.allocator.free(text);
    var document = try mmcif.parse(std.testing.allocator, text);
    defer document.deinit();
    const standalone = try zaf.encodeMinimal(std.testing.allocator, document);
    defer std.testing.allocator.free(standalone);
    const inputs = [_]Input{.{ .bytes = standalone }};
    const encoded = try pack(std.testing.allocator, &inputs, .{});
    defer std.testing.allocator.free(encoded);
    var view = try open(std.testing.allocator, encoded);
    defer view.deinit();
    try std.testing.expectEqual(@as(usize, 0), view.templates.len);
    const restored = try extractIndex(std.testing.allocator, view, 0);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualSlices(u8, standalone, restored);
}

test "collection preserves compact dimer core profiles" {
    const mmcif = @import("mmcif.zig");
    const homo_text = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        @embedFile("fixtures/af2-homodimer.cif"),
        "data_af2_profile",
        "data_compact_homo",
    );
    defer std.testing.allocator.free(homo_text);
    const hetero_text = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        @embedFile("fixtures/af2-heterodimer.cif"),
        "data_af2_profile",
        "data_compact_hetero",
    );
    defer std.testing.allocator.free(hetero_text);
    var homo = try mmcif.parse(std.testing.allocator, homo_text);
    defer homo.deinit();
    var hetero = try mmcif.parse(std.testing.allocator, hetero_text);
    defer hetero.deinit();
    const homo_zaf = try zaf.encodeWithOptions(std.testing.allocator, homo, .defaults(.archive));
    defer std.testing.allocator.free(homo_zaf);
    const hetero_zaf = try zaf.encodeWithOptions(std.testing.allocator, hetero, .defaults(.archive));
    defer std.testing.allocator.free(hetero_zaf);
    const inputs = [_]Input{ .{ .bytes = homo_zaf }, .{ .bytes = hetero_zaf } };
    const encoded = try pack(std.testing.allocator, &inputs, .{});
    defer std.testing.allocator.free(encoded);
    var view = try open(std.testing.allocator, encoded);
    defer view.deinit();
    try std.testing.expectEqual(zaf.profileByte(.heterodimer), view.records[0].profile);
    try std.testing.expectEqual(zaf.profileByte(.homodimer), view.records[1].profile);
    const restored_homo = try extract(std.testing.allocator, view, "compact_homo");
    defer std.testing.allocator.free(restored_homo);
    const restored_hetero = try extract(std.testing.allocator, view, "compact_hetero");
    defer std.testing.allocator.free(restored_hetero);
    try std.testing.expectEqualSlices(u8, homo_zaf, restored_homo);
    try std.testing.expectEqualSlices(u8, hetero_zaf, restored_hetero);
}

test "collection footer corruption is rejected" {
    const mmcif = @import("mmcif.zig");
    const text = try fixtureWithBlock(std.testing.allocator, "corrupt-member");
    defer std.testing.allocator.free(text);
    var document = try mmcif.parse(std.testing.allocator, text);
    defer document.deinit();
    const standalone = try zaf.encodeMinimal(std.testing.allocator, document);
    defer std.testing.allocator.free(standalone);
    const inputs = [_]Input{.{ .bytes = standalone }};
    const encoded = try pack(std.testing.allocator, &inputs, .{});
    defer std.testing.allocator.free(encoded);
    encoded[encoded.len - 1] ^= 1;
    try std.testing.expectError(
        error.ZafCollectionFooterChecksumMismatch,
        open(std.testing.allocator, encoded),
    );
}

test "random extraction ignores an unrelated corrupt record but full verification finds it" {
    const mmcif = @import("mmcif.zig");
    const first_text = try fixtureWithBlock(std.testing.allocator, "damage-a");
    defer std.testing.allocator.free(first_text);
    const second_text = try fixtureWithBlock(std.testing.allocator, "damage-b");
    defer std.testing.allocator.free(second_text);
    var first_document = try mmcif.parse(std.testing.allocator, first_text);
    defer first_document.deinit();
    var second_document = try mmcif.parse(std.testing.allocator, second_text);
    defer second_document.deinit();
    const first = try zaf.encodeWithOptions(std.testing.allocator, first_document, .defaults(.archive));
    defer std.testing.allocator.free(first);
    const second = try zaf.encodeWithOptions(std.testing.allocator, second_document, .defaults(.archive));
    defer std.testing.allocator.free(second);
    const inputs = [_]Input{ .{ .bytes = first }, .{ .bytes = second } };
    const encoded = try pack(std.testing.allocator, &inputs, .{});
    defer std.testing.allocator.free(encoded);

    var original_view = try open(std.testing.allocator, encoded);
    const damaged_offset = try castCount(original_view.records[0].frame_offset) + frame_header_size;
    original_view.deinit();
    encoded[damaged_offset] ^= 1;

    var damaged_view = try open(std.testing.allocator, encoded);
    defer damaged_view.deinit();
    const unaffected = try extract(std.testing.allocator, damaged_view, "damage-b");
    defer std.testing.allocator.free(unaffected);
    try std.testing.expectEqualSlices(u8, second, unaffected);
    try std.testing.expectError(
        error.ZafCollectionFramePayloadChecksumMismatch,
        verifyFull(std.testing.allocator, damaged_view),
    );
}

test "collection without templates remains exact" {
    const mmcif = @import("mmcif.zig");
    const first_text = try fixtureWithBlock(std.testing.allocator, "inline-a");
    defer std.testing.allocator.free(first_text);
    const second_text = try fixtureWithBlock(std.testing.allocator, "inline-b");
    defer std.testing.allocator.free(second_text);
    var first_document = try mmcif.parse(std.testing.allocator, first_text);
    defer first_document.deinit();
    var second_document = try mmcif.parse(std.testing.allocator, second_text);
    defer second_document.deinit();
    const first = try zaf.encodeWithOptions(std.testing.allocator, first_document, .defaults(.arena));
    defer std.testing.allocator.free(first);
    const second = try zaf.encodeWithOptions(std.testing.allocator, second_document, .defaults(.archive));
    defer std.testing.allocator.free(second);
    const inputs = [_]Input{ .{ .bytes = first }, .{ .bytes = second } };
    const encoded = try pack(std.testing.allocator, &inputs, .{ .templates = false });
    defer std.testing.allocator.free(encoded);
    var view = try open(std.testing.allocator, encoded);
    defer view.deinit();
    try std.testing.expectEqual(@as(usize, 0), view.templates.len);
    const restored_first = try extract(std.testing.allocator, view, "inline-a");
    defer std.testing.allocator.free(restored_first);
    const restored_second = try extract(std.testing.allocator, view, "inline-b");
    defer std.testing.allocator.free(restored_second);
    try std.testing.expectEqualSlices(u8, first, restored_first);
    try std.testing.expectEqualSlices(u8, second, restored_second);
}

test "collection preserves custom and legacy minimal wire policy" {
    const mmcif = @import("mmcif.zig");
    const custom_text = try fixtureWithBlock(std.testing.allocator, "policy-custom");
    defer std.testing.allocator.free(custom_text);
    const legacy_text = try fixtureWithBlock(std.testing.allocator, "policy-legacy");
    defer std.testing.allocator.free(legacy_text);
    var custom_document = try mmcif.parse(std.testing.allocator, custom_text);
    defer custom_document.deinit();
    var legacy_document = try mmcif.parse(std.testing.allocator, legacy_text);
    defer legacy_document.deinit();

    var custom_options = zaf.EncodeOptions.defaults(.arena);
    custom_options.omissions &= ~(@as(u16, 1) << 6);
    const custom = try zaf.encodeWithOptions(std.testing.allocator, custom_document, custom_options);
    defer std.testing.allocator.free(custom);
    const legacy = try zaf.encodeMinimal(std.testing.allocator, legacy_document);
    defer std.testing.allocator.free(legacy);
    legacy[9] = @truncate(zaf.minimal_omissions_legacy);
    legacy[10] = @truncate(zaf.minimal_omissions_legacy >> 8);
    const checksum_offset = legacy.len - 4;
    const checksum = std.hash.crc.Crc32.hash(legacy[0..checksum_offset]);
    inline for (0..4) |index| legacy[checksum_offset + index] = @truncate(checksum >> @intCast(index * 8));

    const inputs = [_]Input{ .{ .bytes = custom }, .{ .bytes = legacy } };
    const encoded = try pack(std.testing.allocator, &inputs, .{});
    defer std.testing.allocator.free(encoded);
    var view = try open(std.testing.allocator, encoded);
    defer view.deinit();
    try std.testing.expectEqual(zaf.Preset.custom, view.records[0].wire_preset);
    try std.testing.expectEqual(zaf.Preset.minimal, view.records[1].wire_preset);
    try std.testing.expectEqual(zaf.minimal_omissions, view.records[1].effective_omissions);
    const restored_custom = try extract(std.testing.allocator, view, "policy-custom");
    defer std.testing.allocator.free(restored_custom);
    const restored_legacy = try extract(std.testing.allocator, view, "policy-legacy");
    defer std.testing.allocator.free(restored_legacy);
    try std.testing.expectEqualSlices(u8, custom, restored_custom);
    try std.testing.expectEqualSlices(u8, legacy, restored_legacy);
}

test "collection directory frame bounds reject zero and undersized entries" {
    try std.testing.expectError(
        error.InvalidCollectionDirectoryFrameBounds,
        validateDirectoryFrameBounds(prologue_size, 0, prologue_size + 100),
    );
    try std.testing.expectError(
        error.InvalidCollectionDirectoryFrameBounds,
        validateDirectoryFrameBounds(prologue_size, frame_header_size + 3, prologue_size + 100),
    );
}

test "index-only open rejects forged omission and count metadata" {
    const mmcif = @import("mmcif.zig");
    const text = try fixtureWithBlock(std.testing.allocator, "forged-index");
    defer std.testing.allocator.free(text);
    var document = try mmcif.parse(std.testing.allocator, text);
    defer document.deinit();
    const standalone = try zaf.encodeMinimal(std.testing.allocator, document);
    defer std.testing.allocator.free(standalone);
    const inputs = [_]Input{.{ .bytes = standalone }};
    const original = try pack(std.testing.allocator, &inputs, .{});
    defer std.testing.allocator.free(original);

    const footer_offset = original.len - footer_size;
    const index_offset = try castCount(readU64(original[footer_offset + 24 ..]));
    const index_payload = index_offset + frame_header_size;
    const record_blob = index_payload + 16 + 16; // no templates, two record offsets
    const id_length = original[record_blob];
    try std.testing.expect(id_length < 128);
    const fixed_entry = record_blob + 1 + id_length;
    const omissions_offset = fixed_entry + 8 + 8 + 4 + 1 + 1;
    const chains_offset = omissions_offset + 2;

    const bad_omissions = try std.testing.allocator.dupe(u8, original);
    defer std.testing.allocator.free(bad_omissions);
    bad_omissions[omissions_offset] = 0;
    bad_omissions[omissions_offset + 1] = 0x80;
    rewriteIndexChecksums(bad_omissions);
    try std.testing.expectError(
        error.InvalidOmissionManifest,
        open(std.testing.allocator, bad_omissions),
    );

    const bad_counts = try std.testing.allocator.dupe(u8, original);
    defer std.testing.allocator.free(bad_counts);
    @memset(bad_counts[chains_offset .. chains_offset + 4], 0);
    rewriteIndexChecksums(bad_counts);
    try std.testing.expectError(
        error.InvalidCollectionRecordCounts,
        open(std.testing.allocator, bad_counts),
    );
}

test "full verification checks unused template payloads" {
    const mmcif = @import("mmcif.zig");
    const first_text = try fixtureWithBlock(std.testing.allocator, "template-a");
    defer std.testing.allocator.free(first_text);
    const second_text = try fixtureWithBlock(std.testing.allocator, "template-b");
    defer std.testing.allocator.free(second_text);
    var first_document = try mmcif.parse(std.testing.allocator, first_text);
    defer first_document.deinit();
    var second_document = try mmcif.parse(std.testing.allocator, second_text);
    defer second_document.deinit();
    const first = try zaf.encodeWithOptions(std.testing.allocator, first_document, .defaults(.archive));
    defer std.testing.allocator.free(first);
    const second = try zaf.encodeWithOptions(std.testing.allocator, second_document, .defaults(.archive));
    defer std.testing.allocator.free(second);
    const inputs = [_]Input{ .{ .bytes = first }, .{ .bytes = second } };
    const encoded = try pack(std.testing.allocator, &inputs, .{ .compare_no_template_baseline = false });
    defer std.testing.allocator.free(encoded);
    var original_view = try open(std.testing.allocator, encoded);
    try std.testing.expect(original_view.templates.len > 0);
    const template_offset = try castCount(original_view.templates[0].frame_offset);
    original_view.deinit();
    encoded[template_offset + frame_header_size] ^= 1;
    var damaged_view = try open(std.testing.allocator, encoded);
    defer damaged_view.deinit();
    try std.testing.expectError(
        error.ZafCollectionFramePayloadChecksumMismatch,
        verifyFull(std.testing.allocator, damaged_view),
    );
}

fn rewriteIndexChecksums(bytes: []u8) void {
    const footer_offset = bytes.len - footer_size;
    const index_offset: usize = @intCast(readU64(bytes[footer_offset + 24 ..]));
    const stored_size: usize = @intCast(readU64(bytes[index_offset + 8 ..]));
    const payload_start = index_offset + frame_header_size;
    const payload_end = payload_start + stored_size;
    const payload_crc = std.hash.crc.Crc32.hash(bytes[payload_start..payload_end]);
    writeU32(bytes[payload_end .. payload_end + 4], payload_crc);
    writeU32(bytes[footer_offset + 40 .. footer_offset + 44], payload_crc);
    writeU32(bytes[footer_offset + 44 ..], std.hash.crc.Crc32.hash(bytes[footer_offset .. footer_offset + 44]));
}

fn writeU32(bytes: []u8, value: u32) void {
    inline for (0..4) |index| bytes[index] = @truncate(value >> @intCast(index * 8));
}

fn fixtureWithBlock(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const fixture = @embedFile("fixtures/af2-profile.cif");
    const newline = std.mem.indexOfScalar(u8, fixture, '\n').?;
    return std.mem.concat(allocator, u8, &.{ "data_", name, fixture[newline..] });
}
