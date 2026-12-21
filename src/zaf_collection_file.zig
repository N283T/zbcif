const std = @import("std");
const Io = std.Io;
const zbiokit_bcif = @import("zbiokit_bcif");
const model = zbiokit_bcif.document;
const bcif_reader = zbiokit_bcif.decode_mod;
const compression = @import("compression.zig");
const zaf = @import("zaf.zig");
const collection = @import("zaf_collection.zig");

/// A conservative allocation ceiling for a single record frame. The embedded
/// metadata has a tighter collection limit; this additional cap also covers
/// the standalone core prefix containing sequence, confidence, and coordinates.
pub const max_record_frame_bytes: usize = collection.default_limits.max_record_frame_bytes;

pub const ReadStats = struct {
    calls: usize = 0,
    bytes: u64 = 0,
};

/// A directory-only view over an open collection file. `openFile` owns the
/// directory allocations but not the file handle. The caller must keep `file`
/// open until this object is deinitialized and no operation is in progress.
pub const FileView = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    file: Io.File,
    file_size: u64,
    index_offset: u64,
    templates: []const collection.TemplateInfo,
    records: []const collection.RecordInfo,
    reads: ReadStats,

    pub fn deinit(self: *FileView) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn find(self: FileView, id: []const u8) ?usize {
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

    pub fn list(self: FileView) []const collection.RecordInfo {
        return self.records;
    }

    pub fn readStats(self: FileView) ReadStats {
        return self.reads;
    }

    pub fn extract(self: *FileView, allocator: std.mem.Allocator, id: []const u8) ![]u8 {
        const record_index = self.find(id) orelse return error.CollectionRecordNotFound;
        return self.extractIndex(allocator, record_index);
    }

    pub fn extractIndex(self: *FileView, allocator: std.mem.Allocator, record_index: usize) ![]u8 {
        if (record_index >= self.records.len) return error.CollectionRecordNotFound;
        const info = self.records[record_index];
        const record_bytes = try self.readDirectoryFrame(
            allocator,
            info.frame_offset,
            info.frame_size,
            max_record_frame_bytes,
        );
        defer allocator.free(record_bytes);
        const frame = try parseFrameBytes(record_bytes, frame_record);
        if (frame.frame_size != info.frame_size or frame.payload_crc != info.payload_crc)
            return error.CollectionDirectoryFrameMismatch;

        var cursor = Cursor{ .bytes = frame.payload };
        if (try cursor.fixed16() != 1) return error.UnsupportedCollectionRecordSchema;
        const record_flags = try cursor.fixed16();
        if (record_flags & ~@as(u16, 1) != 0) return error.UnsupportedCollectionRecordFlags;
        const payload_id = try cursor.stringBorrowed(collection.default_limits.max_record_id_bytes);
        if (!std.mem.eql(u8, payload_id, info.id)) return error.CollectionRecordIdMismatch;
        const core_prefix_size = try cursor.count();
        if (core_prefix_size > collection.default_limits.max_core_prefix_bytes)
            return error.CollectionCoreTooLarge;
        const core_prefix = try cursor.slice(core_prefix_size);
        const core = try zaf.scanCorePrefixForCollection(core_prefix);
        if (!std.mem.eql(u8, core.block_name, info.id) or core.wire_preset != info.wire_preset or
            core.omissions != info.effective_omissions)
            return error.CollectionRecordCoreMismatch;
        const base_preset = std.enums.fromInt(zaf.Preset, try cursor.byte()) orelse
            return error.UnsupportedZafPreset;
        if (base_preset == .custom) return error.UnsupportedZafPreset;
        const atom_site_index = try cursor.count();
        const category_count = try cursor.count();
        if (category_count > collection.default_limits.max_categories_per_record)
            return error.TooManyCollectionCategories;

        const plan = try allocator.alloc(PlanItem, category_count);
        defer allocator.free(plan);
        const template_used = try allocator.alloc(bool, self.templates.len);
        defer allocator.free(template_used);
        @memset(template_used, false);
        var inline_max: usize = 0;
        for (plan) |*item| {
            item.source = std.enums.fromInt(Source, try cursor.byte()) orelse
                return error.InvalidCollectionMetadataPlan;
            item.reference = try cursor.count();
            switch (item.source) {
                .template => {
                    if (item.reference == 0 or item.reference > self.templates.len)
                        return error.InvalidCollectionTemplateReference;
                    if (template_used[item.reference - 1])
                        return error.DuplicateCollectionTemplateReference;
                    template_used[item.reference - 1] = true;
                },
                .local => {
                    if (item.reference >= category_count)
                        return error.InvalidCollectionInlineReference;
                    const after_reference = std.math.add(usize, item.reference, 1) catch
                        return error.InvalidCollectionInlineReference;
                    inline_max = @max(inline_max, after_reference);
                },
            }
        }
        const inline_logical_size = try cursor.count();
        if (inline_logical_size > collection.default_limits.max_inline_bytes)
            return error.CollectionInlineTooLarge;
        const inline_stored = try cursor.slice(try cursor.count());
        if (cursor.offset != cursor.bytes.len) return error.TrailingCollectionRecordData;

        if (core.wire_preset == .minimal) {
            if (record_flags != 0 or base_preset != .minimal or atom_site_index != 0 or
                category_count != 0 or inline_logical_size != 0 or inline_stored.len != 0)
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

        var template_documents: std.ArrayList(model.Document) = .empty;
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
                    const template_info = self.templates[item.reference - 1];
                    const template_bytes = try self.readDirectoryFrame(
                        allocator,
                        template_info.frame_offset,
                        template_info.frame_size,
                        collection.default_limits.max_template_bytes + collection.frame_header_size + 4 + 32,
                    );
                    defer allocator.free(template_bytes);
                    var document = try parseTemplate(allocator, template_bytes, template_info);
                    errdefer document.deinit();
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
        const resolved = try collection.encodeCategories(allocator, core.block_name, categories);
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

    pub fn verifyFull(self: *FileView, allocator: std.mem.Allocator) !void {
        for (self.templates) |template_info| {
            const template_bytes = try self.readDirectoryFrame(
                allocator,
                template_info.frame_offset,
                template_info.frame_size,
                collection.default_limits.max_template_bytes + collection.frame_header_size + 4 + 32,
            );
            defer allocator.free(template_bytes);
            var document = try parseTemplate(allocator, template_bytes, template_info);
            document.deinit();
        }
        for (self.records, 0..) |_, index| {
            const standalone = try self.extractIndex(allocator, index);
            allocator.free(standalone);
        }
    }

    fn readDirectoryFrame(
        self: *FileView,
        allocator: std.mem.Allocator,
        offset: u64,
        size: u64,
        limit: usize,
    ) ![]u8 {
        if (offset < collection.prologue_size or offset > self.index_offset or
            size > self.index_offset - offset)
            return error.InvalidCollectionDirectoryFrameBounds;
        const length = try castCount(size);
        if (length > limit) return error.ZafCollectionFrameTooLarge;
        return self.readAlloc(allocator, offset, length);
    }

    fn readAlloc(
        self: *FileView,
        allocator: std.mem.Allocator,
        offset: u64,
        length: usize,
    ) ![]u8 {
        const result = try allocator.alloc(u8, length);
        errdefer allocator.free(result);
        const read = try self.file.readPositionalAll(self.io, result, offset);
        self.reads.calls = std.math.add(usize, self.reads.calls, 1) catch
            return error.ZafCollectionSizeOverflow;
        self.reads.bytes = std.math.add(u64, self.reads.bytes, read) catch
            return error.ZafCollectionSizeOverflow;
        if (read != result.len) return error.TruncatedZafCollection;
        return result;
    }
};

pub fn openFile(allocator: std.mem.Allocator, io: Io, file: Io.File) !FileView {
    const file_size = try file.length(io);
    const minimum_size = collection.prologue_size + collection.frame_header_size + 4 + collection.footer_size;
    if (file_size < minimum_size) return error.TruncatedZafCollection;

    var stats: ReadStats = .{};
    var prologue: [collection.prologue_size]u8 = undefined;
    try positionalReadExact(file, io, &prologue, 0, &stats);
    try validatePrologue(&prologue);

    var footer: [collection.footer_size]u8 = undefined;
    try positionalReadExact(file, io, &footer, file_size - collection.footer_size, &stats);
    const footer_info = try parseFooter(&footer, file_size);
    if (footer_info.index_size > collection.default_limits.max_index_bytes + collection.frame_header_size + 4)
        return error.CollectionIndexTooLarge;
    const index_size = try castCount(footer_info.index_size);
    const index_bytes = try allocator.alloc(u8, index_size);
    defer allocator.free(index_bytes);
    try positionalReadExact(file, io, index_bytes, footer_info.index_offset, &stats);
    const index_frame = try parseFrameBytes(index_bytes, frame_index);
    if (index_frame.frame_size != footer_info.index_size or
        index_frame.payload_crc != footer_info.index_payload_crc)
        return error.ZafCollectionIndexChecksumMismatch;
    if (index_frame.payload.len > collection.default_limits.max_index_bytes)
        return error.CollectionIndexTooLarge;

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const directory = try parseDirectory(
        arena.allocator(),
        index_frame.payload,
        footer_info.index_offset,
    );
    return .{
        .arena = arena,
        .io = io,
        .file = file,
        .file_size = file_size,
        .index_offset = footer_info.index_offset,
        .templates = directory.templates,
        .records = directory.records,
        .reads = stats,
    };
}

const frame_template: u8 = 1;
const frame_record: u8 = 2;
const frame_index: u8 = 3;

const Source = enum(u8) { template = 0, local = 1 };
const PlanItem = struct { source: Source, reference: usize };
const Frame = struct { frame_size: u64, payload: []const u8, payload_crc: u32 };
const FooterInfo = struct { index_offset: u64, index_size: u64, index_payload_crc: u32 };
const Directory = struct {
    templates: []const collection.TemplateInfo,
    records: []const collection.RecordInfo,
};

fn positionalReadExact(
    file: Io.File,
    io: Io,
    buffer: []u8,
    offset: u64,
    stats: *ReadStats,
) !void {
    const read = try file.readPositionalAll(io, buffer, offset);
    stats.calls = std.math.add(usize, stats.calls, 1) catch return error.ZafCollectionSizeOverflow;
    stats.bytes = std.math.add(u64, stats.bytes, read) catch return error.ZafCollectionSizeOverflow;
    if (read != buffer.len) return error.TruncatedZafCollection;
}

fn validatePrologue(bytes: []const u8) !void {
    if (!std.mem.eql(u8, bytes[0..8], &collection.magic)) return error.BadZafCollectionMagic;
    if (readU16(bytes[8..]) != collection.major_version) return error.UnsupportedZafCollectionMajor;
    if (readU16(bytes[10..]) > collection.minor_version) return error.UnsupportedZafCollectionMinor;
    if (readU32(bytes[12..]) != 0 or readU32(bytes[16..]) != collection.prologue_size)
        return error.UnsupportedZafCollectionHeader;
    if (std.hash.Crc32.hash(bytes[0..20]) != readU32(bytes[20..]))
        return error.ZafCollectionHeaderChecksumMismatch;
}

fn parseFooter(bytes: []const u8, file_size: u64) !FooterInfo {
    if (!std.mem.eql(u8, bytes[0..8], &collection.footer_magic))
        return error.BadZafCollectionFooter;
    if (readU16(bytes[8..]) != collection.major_version) return error.UnsupportedZafCollectionMajor;
    if (readU16(bytes[10..]) > collection.minor_version) return error.UnsupportedZafCollectionMinor;
    if (readU32(bytes[12..]) != 0) return error.UnsupportedZafCollectionFlags;
    if (readU64(bytes[16..]) != file_size) return error.ZafCollectionSizeMismatch;
    if (std.hash.Crc32.hash(bytes[0..44]) != readU32(bytes[44..]))
        return error.ZafCollectionFooterChecksumMismatch;
    const index_offset = readU64(bytes[24..]);
    const index_size = readU64(bytes[32..]);
    const footer_offset = file_size - collection.footer_size;
    if (index_offset < collection.prologue_size or index_offset > footer_offset or
        index_size > footer_offset - index_offset or index_size != footer_offset - index_offset)
        return error.InvalidZafCollectionIndexBounds;
    return .{
        .index_offset = index_offset,
        .index_size = index_size,
        .index_payload_crc = readU32(bytes[40..]),
    };
}

fn parseFrameBytes(bytes: []const u8, expected_type: u8) !Frame {
    if (bytes.len < collection.frame_header_size + 4) return error.TruncatedZafCollectionFrame;
    const header = bytes[0..collection.frame_header_size];
    if (header[0] != expected_type) return error.UnexpectedZafCollectionFrame;
    if (header[1] != 0 or readU16(header[2..]) != 0 or
        readU32(header[4..]) != collection.frame_header_size or readU32(header[24..]) != 0)
        return error.UnsupportedZafCollectionFrame;
    if (std.hash.Crc32.hash(header[0..28]) != readU32(header[28..]))
        return error.ZafCollectionFrameHeaderChecksumMismatch;
    const stored_size = readU64(header[8..]);
    const logical_size = readU64(header[16..]);
    if (stored_size != logical_size) return error.UnsupportedZafCollectionCodec;
    const stored_count = try castCount(stored_size);
    const expected_size = std.math.add(usize, collection.frame_header_size + 4, stored_count) catch
        return error.ZafCollectionSizeOverflow;
    if (expected_size != bytes.len) return error.TruncatedZafCollectionFrame;
    const payload = bytes[collection.frame_header_size .. collection.frame_header_size + stored_count];
    const payload_crc = readU32(bytes[collection.frame_header_size + stored_count ..]);
    if (std.hash.Crc32.hash(payload) != payload_crc)
        return error.ZafCollectionFramePayloadChecksumMismatch;
    return .{ .frame_size = expected_size, .payload = payload, .payload_crc = payload_crc };
}

fn parseDirectory(allocator: std.mem.Allocator, payload: []const u8, index_offset: u64) !Directory {
    var cursor = Cursor{ .bytes = payload };
    if (try cursor.fixed16() != 1 or try cursor.fixed16() != 0)
        return error.UnsupportedCollectionIndexSchema;
    const template_count = try castCount(try cursor.fixed32());
    const record_count = try castCount(try cursor.fixed64());
    if (record_count == 0 or template_count > collection.default_limits.max_templates or
        record_count > collection.default_limits.max_records)
        return error.CollectionIndexCountLimit;
    const template_bytes = std.math.mul(usize, template_count, 56) catch
        return error.ZafCollectionSizeOverflow;
    const template_directory = try cursor.slice(template_bytes);
    const offset_count = std.math.add(usize, record_count, 1) catch
        return error.ZafCollectionSizeOverflow;
    const offsets_bytes = std.math.mul(usize, offset_count, 8) catch
        return error.ZafCollectionSizeOverflow;
    const record_offsets = try cursor.slice(offsets_bytes);
    const record_blob = cursor.remaining();

    const templates = try allocator.alloc(collection.TemplateInfo, template_count);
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
        if (total_template_frame_bytes > collection.default_limits.max_total_template_bytes)
            return error.CollectionTemplatesTooLarge;
    }

    const records = try allocator.alloc(collection.RecordInfo, record_count);
    var previous_offset: usize = 0;
    var total_record_id_bytes: usize = 0;
    for (0..offset_count) |index| {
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
            const id = try entry_cursor.string(allocator, collection.default_limits.max_record_id_bytes);
            if (!zaf.validProfileIdentifier(id)) return error.InvalidCollectionRecordId;
            total_record_id_bytes = std.math.add(usize, total_record_id_bytes, id.len) catch
                return error.CollectionRecordIdsTooLarge;
            if (total_record_id_bytes > collection.default_limits.max_total_record_id_bytes)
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
            if (entry_cursor.offset != entry_cursor.bytes.len)
                return error.TrailingCollectionIndexEntry;
            if (index != 0 and std.mem.order(u8, records[index - 1].id, id) != .lt)
                return error.UnsortedCollectionRecordIndex;
            try validateDirectoryFrameBounds(
                records[index].frame_offset,
                records[index].frame_size,
                index_offset,
            );
            if (records[index].frame_size > collection.default_limits.max_record_frame_bytes)
                return error.CollectionRecordTooLarge;
        }
        if (index == 0 and relative != 0) return error.InvalidCollectionRecordOffsets;
        previous_offset = relative;
    }
    try validateNonOverlappingFrames(allocator, templates, records, index_offset);
    return .{ .templates = templates, .records = records };
}

fn validateDirectoryFrameBounds(offset: u64, size: u64, index_offset: u64) !void {
    if (size < collection.frame_header_size + 4 or offset < collection.prologue_size or
        offset > index_offset or size > index_offset - offset)
        return error.InvalidCollectionDirectoryFrameBounds;
}

const FrameRange = struct { start: u64, end: u64 };

fn validateNonOverlappingFrames(
    allocator: std.mem.Allocator,
    templates: []const collection.TemplateInfo,
    records: []const collection.RecordInfo,
    index_offset: u64,
) !void {
    const range_count = std.math.add(usize, templates.len, records.len) catch
        return error.ZafCollectionSizeOverflow;
    const ranges = try allocator.alloc(FrameRange, range_count);
    defer allocator.free(ranges);
    var range_index: usize = 0;
    for (templates) |item| {
        const end = std.math.add(u64, item.frame_offset, item.frame_size) catch
            return error.ZafCollectionSizeOverflow;
        ranges[range_index] = .{ .start = item.frame_offset, .end = end };
        range_index += 1;
    }
    for (records) |item| {
        const end = std.math.add(u64, item.frame_offset, item.frame_size) catch
            return error.ZafCollectionSizeOverflow;
        ranges[range_index] = .{ .start = item.frame_offset, .end = end };
        range_index += 1;
    }
    std.mem.sort(FrameRange, ranges, {}, struct {
        fn lessThan(_: void, left: FrameRange, right: FrameRange) bool {
            return left.start < right.start;
        }
    }.lessThan);
    var previous_end: u64 = collection.prologue_size;
    for (ranges) |range| {
        if (range.start != previous_end or range.end > index_offset)
            return error.OverlappingCollectionFrames;
        previous_end = range.end;
    }
    if (previous_end != index_offset) return error.UnindexedCollectionFrameData;
}

fn parseTemplate(
    allocator: std.mem.Allocator,
    frame_bytes: []const u8,
    info: collection.TemplateInfo,
) !model.Document {
    const frame = try parseFrameBytes(frame_bytes, frame_template);
    if (frame.frame_size != info.frame_size or frame.payload_crc != info.payload_crc)
        return error.CollectionDirectoryFrameMismatch;
    var cursor = Cursor{ .bytes = frame.payload };
    if (try cursor.fixed16() != 1 or try cursor.fixed16() != 0)
        return error.UnsupportedCollectionTemplateSchema;
    if (try cursor.fixed32() != info.id) return error.InvalidCollectionTemplateId;
    const category_bcif = try cursor.slice(try cursor.count());
    if (category_bcif.len > collection.default_limits.max_template_bytes)
        return error.CollectionTemplateTooLarge;
    if (cursor.offset != cursor.bytes.len) return error.TrailingCollectionTemplateData;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(category_bcif, &digest, .{});
    if (!std.mem.eql(u8, &digest, &info.sha256))
        return error.ZafCollectionTemplateHashMismatch;
    var document = try bcif_reader.parseWithLimits(allocator, category_bcif, zaf.metadata_limits);
    errdefer document.deinit();
    if (document.blocks.len != 1 or !std.mem.eql(u8, document.blocks[0].name, "template") or
        document.blocks[0].categories.len != 1 or
        std.mem.eql(u8, document.blocks[0].categories[0].name, "atom_site"))
        return error.InvalidCollectionTemplateDocument;
    return document;
}

fn validateExtractedInfo(
    allocator: std.mem.Allocator,
    standalone: []const u8,
    expected: collection.RecordInfo,
) !void {
    var decoded = try zaf.decode(allocator, standalone);
    defer decoded.deinit();
    if (expected.profile != zaf.profileByte(decoded.shape) or
        !std.mem.eql(u8, decoded.block_name, expected.id) or
        decoded.wire_preset != expected.wire_preset or
        decoded.omissions != expected.effective_omissions or
        decoded.chains.len != expected.chains or
        decoded.residueCount() != expected.residues or
        decoded.atomCount() != expected.atoms)
        return error.CollectionRecordIndexMismatch;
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
        const end = std.math.add(usize, self.offset, length) catch
            return error.ZafCollectionSizeOverflow;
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

test "file view opens only directory and randomly extracts target frames" {
    const mmcif = @import("mmcif.zig");
    const first_text = try fixtureWithBlock(std.testing.allocator, "file-random-a");
    defer std.testing.allocator.free(first_text);
    const second_text = try fixtureWithBlock(std.testing.allocator, "file-random-b");
    defer std.testing.allocator.free(second_text);
    var first_document = try mmcif.parse(std.testing.allocator, first_text);
    defer first_document.deinit();
    var second_document = try mmcif.parse(std.testing.allocator, second_text);
    defer second_document.deinit();
    const first = try zaf.encodeWithOptions(std.testing.allocator, first_document, .defaults(.archive));
    defer std.testing.allocator.free(first);
    const second = try zaf.encodeWithOptions(std.testing.allocator, second_document, .defaults(.archive));
    defer std.testing.allocator.free(second);
    const inputs = [_]collection.Input{ .{ .bytes = first }, .{ .bytes = second } };
    const encoded = try collection.pack(std.testing.allocator, &inputs, .{});
    defer std.testing.allocator.free(encoded);

    var memory_view = try collection.open(std.testing.allocator, encoded);
    defer memory_view.deinit();
    const damaged = memory_view.records[0];

    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const file = try temporary.dir.createFile(io, "random.zafc", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, encoded, 0);
    // Corrupt a record before opening. Directory-only open and extraction of
    // the other record must not touch or validate this unrelated frame.
    const corrupt = [_]u8{encoded[try castCount(damaged.frame_offset) + collection.frame_header_size] ^ 1};
    try file.writePositionalAll(
        io,
        &corrupt,
        damaged.frame_offset + collection.frame_header_size,
    );

    var file_view = try openFile(std.testing.allocator, io, file);
    defer file_view.deinit();
    try std.testing.expectEqual(@as(usize, 3), file_view.readStats().calls);
    try std.testing.expect(file_view.readStats().bytes < encoded.len);
    try std.testing.expectEqual(@as(usize, 2), file_view.list().len);
    try std.testing.expectEqual(@as(?usize, 1), file_view.find("file-random-b"));

    const before = file_view.readStats();
    const restored = try file_view.extract(std.testing.allocator, "file-random-b");
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualSlices(u8, second, restored);
    const after = file_view.readStats();
    try std.testing.expect(after.calls > before.calls);
    try std.testing.expect(after.bytes > before.bytes);
    try std.testing.expect(after.bytes - before.bytes < encoded.len);
    var expected_read_bytes = memory_view.records[1].frame_size;
    for (memory_view.templates) |template| expected_read_bytes += template.frame_size;
    try std.testing.expectEqual(expected_read_bytes, after.bytes - before.bytes);
    try std.testing.expectEqual(1 + memory_view.templates.len, after.calls - before.calls);

    try std.testing.expectError(
        error.ZafCollectionFramePayloadChecksumMismatch,
        file_view.verifyFull(std.testing.allocator),
    );
}

test "file view reports a positional short read after truncation" {
    const mmcif = @import("mmcif.zig");
    const text = try fixtureWithBlock(std.testing.allocator, "file-short-read");
    defer std.testing.allocator.free(text);
    var document = try mmcif.parse(std.testing.allocator, text);
    defer document.deinit();
    const standalone = try zaf.encodeMinimal(std.testing.allocator, document);
    defer std.testing.allocator.free(standalone);
    const inputs = [_]collection.Input{.{ .bytes = standalone }};
    const encoded = try collection.pack(std.testing.allocator, &inputs, .{});
    defer std.testing.allocator.free(encoded);

    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const file = try temporary.dir.createFile(io, "short.zafc", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, encoded, 0);
    var file_view = try openFile(std.testing.allocator, io, file);
    defer file_view.deinit();
    const info = file_view.records[0];
    try file.setLength(io, info.frame_offset + info.frame_size - 1);
    try std.testing.expectError(
        error.TruncatedZafCollection,
        file_view.extractIndex(std.testing.allocator, 0),
    );
}

fn fixtureWithBlock(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const fixture = @embedFile("fixtures/af2-profile.cif");
    const newline = std.mem.indexOfScalar(u8, fixture, '\n').?;
    return std.mem.concat(allocator, u8, &.{ "data_", name, fixture[newline..] });
}
