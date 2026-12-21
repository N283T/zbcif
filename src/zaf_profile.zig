const std = @import("std");
const model = @import("zbiokit_bcif").document;

pub const Issue = enum {
    multiple_data_blocks,
    invalid_document_shape,
    invalid_identifier,
    unknown_category,
    missing_atom_site_column,
    unknown_atom_site_column,
    atom_site_column_order,
    empty_atom_site,
    missing_sequence_mapping,
    non_single_model,
    non_atom_record,
    non_standard_residue,
    alternate_location,
    insertion_code,
    non_unit_occupancy,
    formal_charge,
    atom_id_mismatch,
    atom_topology_mismatch,
    element_mismatch,
    label_auth_mismatch,
    sequence_mismatch,
    invalid_coordinate,
    coordinate_overflow,
    invalid_confidence,
    b_factor_not_residue_constant,
    missing_local_confidence,
    local_confidence_mismatch,
    other_local_confidence,
};

pub const issue_count = @typeInfo(Issue).@"enum".field_names.len;

pub const FeatureGroup = enum {
    structural_recipe,
    identifiers,
    cross_references,
    confidence,
    provenance,
    citations,
    software_protocol,
    secondary_structure,
};

pub const Report = struct {
    issues: [issue_count]usize = @splat(0),
    chains: usize = 0,
    residues: usize = 0,
    atoms: usize = 0,
    coordinate_decimal_places: u8 = 0,
    coordinate_scale: u64 = 1,
    scaled_coordinate_min: i64 = 0,
    scaled_coordinate_max: i64 = 0,
    coordinate_varint_raw_bytes: usize = 0,
    coordinate_varint_axis_delta_bytes: usize = 0,
    coordinate_varint_axis_delta2_bytes: usize = 0,
    coordinate_varint_residue_delta_bytes: usize = 0,

    pub fn eligible(self: Report) bool {
        for (self.issues) |issue_total| if (issue_total != 0) return false;
        return true;
    }

    /// Archive retains unknown metadata categories opaquely. All structural
    /// predicate failures, including extra atom-site columns, remain fatal.
    pub fn eligibleForArchive(self: Report) bool {
        for (self.issues, 0..) |issue_total, index| {
            if (index == @backingInt(Issue.unknown_category) or
                index == @backingInt(Issue.other_local_confidence)) continue;
            if (issue_total != 0) return false;
        }
        return true;
    }

    pub fn count(self: Report, issue: Issue) usize {
        return self.issues[@backingInt(issue)];
    }

    fn add(self: *Report, issue: Issue) void {
        self.issues[@backingInt(issue)] += 1;
    }
};

/// Chain/entity shapes whose identifiers can be reconstructed without storing
/// them. `general` is the lossless fallback and retains explicit identifiers.
pub const ChainShape = enum(u2) {
    general = 0,
    monomer = 1,
    homodimer = 2,
    heterodimer = 3,
};

/// Chooses the most compact shape whose implicit chain/entity grammar exactly
/// matches an already analyzed document. A structural profile failure is not a
/// compact-shape fallback: callers must still reject reports that are not
/// eligible for their selected metadata policy.
pub fn preferredChainShape(document: model.Document, report: Report) ChainShape {
    if (!report.eligibleForArchive() or document.blocks.len != 1) return .general;
    const block = document.blocks[0];
    const atom_site = block.category("atom_site") orelse return .general;
    const struct_asym = block.category("struct_asym") orelse return .general;
    if (report.atoms != atom_site.rowCount()) return .general;

    const shape = classifyCanonicalChainShape(atom_site, struct_asym);
    const expected_chains: usize = switch (shape) {
        .general => return .general,
        .monomer => 1,
        .homodimer, .heterodimer => 2,
    };
    return if (report.chains == expected_chains) shape else .general;
}

fn classifyCanonicalChainShape(atom_site: model.Category, struct_asym: model.Category) ChainShape {
    const atom_asym = atom_site.column("label_asym_id") orelse return .general;
    const atom_entity = atom_site.column("label_entity_id") orelse return .general;
    const atom_rows = atom_site.rowCount();
    if (atom_rows == 0 or atom_asym.values.len != atom_rows or atom_entity.values.len != atom_rows)
        return .general;

    var saw_a = false;
    var saw_b = false;
    var a_entity: ?[]const u8 = null;
    var b_entity: ?[]const u8 = null;
    for (0..atom_rows) |row| {
        const asym_value = atom_asym.values[row];
        const entity_value = atom_entity.values[row];
        if (asym_value.kind != .present or entity_value.kind != .present) return .general;
        if (std.mem.eql(u8, asym_value.text, "A")) {
            if (saw_b or (!std.mem.eql(u8, entity_value.text, "1") and
                !std.mem.eql(u8, entity_value.text, "2"))) return .general;
            if (a_entity) |expected| {
                if (!std.mem.eql(u8, entity_value.text, expected)) return .general;
            } else {
                a_entity = entity_value.text;
            }
            saw_a = true;
        } else if (std.mem.eql(u8, asym_value.text, "B")) {
            if (!saw_a) return .general;
            saw_b = true;
            if (b_entity) |expected| {
                if (!std.mem.eql(u8, entity_value.text, expected)) return .general;
            } else {
                b_entity = entity_value.text;
            }
        } else {
            return .general;
        }
    }
    if (!saw_a) return .general;

    const asym_id = struct_asym.column("id") orelse return .general;
    const asym_entity = struct_asym.column("entity_id") orelse return .general;
    const expected_rows: usize = if (saw_b) 2 else 1;
    if (struct_asym.rowCount() != expected_rows or
        asym_id.values.len != expected_rows or asym_entity.values.len != expected_rows)
        return .general;
    const first_entity = a_entity orelse return .general;
    if (!presentTextEqual(asym_id.values[0], "A") or
        !presentTextEqual(asym_entity.values[0], first_entity))
        return .general;
    if (!saw_b) return if (std.mem.eql(u8, first_entity, "1")) .monomer else .general;
    if (!presentTextEqual(asym_id.values[1], "B")) return .general;

    const entity = b_entity orelse return .general;
    if (std.mem.eql(u8, first_entity, "1") and std.mem.eql(u8, entity, "1") and
        presentTextEqual(asym_entity.values[1], "1"))
        return .homodimer;
    if (!std.mem.eql(u8, first_entity, entity) and
        ((std.mem.eql(u8, first_entity, "1") and std.mem.eql(u8, entity, "2")) or
            (std.mem.eql(u8, first_entity, "2") and std.mem.eql(u8, entity, "1"))) and
        presentTextEqual(asym_entity.values[1], entity))
        return .heterodimer;
    return .general;
}

fn presentTextEqual(value: model.Value, expected: []const u8) bool {
    return value.kind == .present and std.mem.eql(u8, value.text, expected);
}

const RequiredColumns = struct {
    group_pdb: model.Column,
    id: model.Column,
    type_symbol: model.Column,
    label_atom_id: model.Column,
    label_alt_id: model.Column,
    label_comp_id: model.Column,
    label_asym_id: model.Column,
    label_entity_id: model.Column,
    label_seq_id: model.Column,
    insertion_code: model.Column,
    x: model.Column,
    y: model.Column,
    z: model.Column,
    occupancy: model.Column,
    b_factor: model.Column,
    formal_charge: model.Column,
    auth_seq_id: model.Column,
    auth_asym_id: model.Column,
    model_num: model.Column,
    auth_comp_id: model.Column,
};

pub fn analyze(allocator: std.mem.Allocator, document: model.Document) !Report {
    var report: Report = .{};
    if (document.blocks.len != 1) {
        report.add(.multiple_data_blocks);
        if (document.blocks.len == 0) return report;
    }
    const block = document.blocks[0];
    if (!identifierSafe(block.name)) report.add(.invalid_identifier);
    for (block.categories, 0..) |category, category_index| {
        for (block.categories[0..category_index]) |previous| {
            if (std.ascii.eqlIgnoreCase(category.name, previous.name))
                report.add(.invalid_document_shape);
        }
        if (category.columns.len == 0) {
            report.add(.invalid_document_shape);
            return report;
        }
        const row_count = category.rowCount();
        for (category.columns, 0..) |column, column_index| {
            for (category.columns[0..column_index]) |previous| {
                if (std.ascii.eqlIgnoreCase(column.name, previous.name))
                    report.add(.invalid_document_shape);
            }
            if (column.values.len != row_count) {
                report.add(.invalid_document_shape);
                return report;
            }
        }
    }
    for (block.categories) |category| {
        if (classifyCategory(category.name) == null) report.add(.unknown_category);
    }
    const atom_site = block.category("atom_site") orelse {
        report.add(.missing_atom_site_column);
        return report;
    };
    for (atom_site.columns, 0..) |column, index| {
        if (!knownAtomSiteColumn(column.name)) {
            report.add(.unknown_atom_site_column);
        } else if (index >= known_atom_site_columns.len or
            !std.mem.eql(u8, column.name, known_atom_site_columns[index]))
        {
            report.add(.atom_site_column_order);
        }
    }
    const columns = requiredColumns(atom_site) orelse {
        report.add(.missing_atom_site_column);
        return report;
    };
    report.atoms = atom_site.rowCount();

    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();
    var sequence = std.StringHashMap([]const u8).init(scratch);
    defer sequence.deinit();
    var chain_entities = std.StringHashMap([]const u8).init(scratch);
    defer chain_entities.deinit();
    var entity_lengths = std.StringHashMap(usize).init(scratch);
    defer entity_lengths.deinit();
    var seen_chains = std.StringHashMap(void).init(scratch);
    defer seen_chains.deinit();
    var residue_confidence = std.StringHashMap(ConfidenceRef).init(scratch);
    defer residue_confidence.deinit();
    try loadSequenceMaps(block, &sequence, &chain_entities, &entity_lengths, &report);

    if (report.atoms == 0) {
        report.add(.empty_atom_site);
        return report;
    }

    var last_chain: ?[]const u8 = null;
    var last_seq: ?[]const u8 = null;
    var residue_comp: []const u8 = "";
    var residue_atom_index: usize = 0;
    var residue_b: []const u8 = "";
    var expected_seq: usize = 0;
    var last_entity: ?[]const u8 = null;

    for (0..report.atoms) |row| {
        const chain = text(columns.label_asym_id, row);
        const seq = text(columns.label_seq_id, row);
        const comp = text(columns.label_comp_id, row);
        const new_residue = last_chain == null or
            !std.mem.eql(u8, last_chain.?, chain) or
            !std.mem.eql(u8, last_seq.?, seq);
        if (new_residue) {
            if (last_chain != null) {
                finishResidue(&report, residue_comp, residue_atom_index);
                if (!std.mem.eql(u8, last_chain.?, chain))
                    finishChain(&report, last_entity.?, expected_seq, &entity_lengths);
            }
            if (last_chain == null or !std.mem.eql(u8, last_chain.?, chain)) {
                if (!identifierSafe(chain) or !identifierSafe(text(columns.label_entity_id, row)))
                    report.add(.invalid_identifier);
                if (seen_chains.contains(chain)) report.add(.sequence_mismatch);
                try seen_chains.put(chain, {});
                report.chains += 1;
                expected_seq = 1;
            } else {
                expected_seq += 1;
            }
            const parsed_seq = std.fmt.parseInt(usize, seq, 10) catch 0;
            if (parsed_seq != expected_seq) report.add(.sequence_mismatch);
            report.residues += 1;
            last_chain = chain;
            last_entity = text(columns.label_entity_id, row);
            last_seq = seq;
            residue_comp = comp;
            residue_atom_index = 0;
            residue_b = text(columns.b_factor, row);
            const confidence = parsePlainDecimal(residue_b);
            if (confidence == null or !decimalInRange(residue_b, 0, 100))
                report.add(.invalid_confidence);
            const confidence_key = try sequenceKey(scratch, chain, seq);
            try residue_confidence.put(confidence_key, .{ .comp = comp, .value = residue_b });
        } else if (!std.mem.eql(u8, residue_comp, comp)) {
            report.add(.atom_topology_mismatch);
        }

        if (!std.mem.eql(u8, text(columns.group_pdb, row), "ATOM")) report.add(.non_atom_record);
        if (!std.mem.eql(u8, text(columns.model_num, row), "1")) report.add(.non_single_model);
        if (columns.label_alt_id.values[row].kind != .not_applicable) report.add(.alternate_location);
        if (columns.insertion_code.values[row].kind != .unknown) report.add(.insertion_code);
        if (!decimalEqualInteger(text(columns.occupancy, row), 1)) report.add(.non_unit_occupancy);
        if (columns.formal_charge.values[row].kind != .unknown) report.add(.formal_charge);

        const expected_id = std.fmt.parseInt(usize, text(columns.id, row), 10) catch 0;
        if (expected_id != row + 1) report.add(.atom_id_mismatch);

        const topology = atomTopology(comp) orelse {
            report.add(.non_standard_residue);
            residue_atom_index += 1;
            continue;
        };
        const atom_name = text(columns.label_atom_id, row);
        if (residue_atom_index >= topology.len or
            !std.mem.eql(u8, topology[residue_atom_index], atom_name))
        {
            report.add(.atom_topology_mismatch);
        }
        residue_atom_index += 1;

        const expected_element = atomElement(atom_name);
        if (!std.mem.eql(u8, expected_element, text(columns.type_symbol, row)))
            report.add(.element_mismatch);

        if (!std.mem.eql(u8, comp, text(columns.auth_comp_id, row)) or
            !std.mem.eql(u8, chain, text(columns.auth_asym_id, row)) or
            !std.mem.eql(u8, seq, text(columns.auth_seq_id, row)))
            report.add(.label_auth_mismatch);

        if (chain_entities.get(chain)) |entity| {
            if (!std.mem.eql(u8, entity, text(columns.label_entity_id, row)))
                report.add(.sequence_mismatch);
            var key_buffer: [128]u8 = undefined;
            if (sequenceKeyBuffer(&key_buffer, entity, seq)) |key| {
                if (sequence.get(key)) |sequence_comp| {
                    if (!std.mem.eql(u8, sequence_comp, comp)) report.add(.sequence_mismatch);
                } else {
                    report.add(.sequence_mismatch);
                }
            } else {
                report.add(.sequence_mismatch);
            }
        } else {
            report.add(.sequence_mismatch);
        }

        if (!decimalEqual(residue_b, text(columns.b_factor, row)))
            report.add(.b_factor_not_residue_constant);

        analyzeCoordinate(&report, text(columns.x, row));
        analyzeCoordinate(&report, text(columns.y, row));
        analyzeCoordinate(&report, text(columns.z, row));
    }
    if (last_chain != null) {
        finishResidue(&report, residue_comp, residue_atom_index);
        finishChain(&report, last_entity.?, expected_seq, &entity_lengths);
    }
    if (seen_chains.count() != chain_entities.count()) report.add(.sequence_mismatch);
    var chain_iterator = chain_entities.keyIterator();
    while (chain_iterator.next()) |chain| {
        if (!seen_chains.contains(chain.*)) report.add(.sequence_mismatch);
    }
    var entity_iterator = entity_lengths.keyIterator();
    while (entity_iterator.next()) |entity| {
        var referenced = false;
        var mapped_entities = chain_entities.valueIterator();
        while (mapped_entities.next()) |mapped| {
            if (std.mem.eql(u8, entity.*, mapped.*)) {
                referenced = true;
                break;
            }
        }
        if (!referenced) report.add(.sequence_mismatch);
    }
    try validateLocalConfidence(block, &residue_confidence, report.residues, &report);

    report.coordinate_scale = pow10(report.coordinate_decimal_places) orelse {
        report.add(.coordinate_overflow);
        return report;
    };
    var have_coordinate = false;
    var previous: [3]i64 = @splat(0);
    var previous_delta: [3]i64 = @splat(0);
    var have_previous: [3]bool = @splat(false);
    var second_pass_chain: ?[]const u8 = null;
    var second_pass_seq: ?[]const u8 = null;
    for (0..report.atoms) |row| {
        const chain = text(columns.label_asym_id, row);
        const seq = text(columns.label_seq_id, row);
        const new_residue = second_pass_chain == null or
            !std.mem.eql(u8, second_pass_chain.?, chain) or
            !std.mem.eql(u8, second_pass_seq.?, seq);
        second_pass_chain = chain;
        second_pass_seq = seq;
        for ([_]model.Column{ columns.x, columns.y, columns.z }, 0..) |column, axis| {
            const parsed = parsePlainDecimal(text(column, row)) orelse continue;
            const multiplier = pow10(report.coordinate_decimal_places - parsed.places) orelse {
                report.add(.coordinate_overflow);
                continue;
            };
            const scaled = std.math.mul(i64, parsed.coefficient, @intCast(multiplier)) catch {
                report.add(.coordinate_overflow);
                continue;
            };
            if (!have_coordinate) {
                report.scaled_coordinate_min = scaled;
                report.scaled_coordinate_max = scaled;
                have_coordinate = true;
            } else {
                report.scaled_coordinate_min = @min(report.scaled_coordinate_min, scaled);
                report.scaled_coordinate_max = @max(report.scaled_coordinate_max, scaled);
            }
            report.coordinate_varint_raw_bytes += signedVarintLen(scaled);
            if (have_previous[axis]) {
                const delta = std.math.sub(i64, scaled, previous[axis]) catch {
                    report.add(.coordinate_overflow);
                    continue;
                };
                report.coordinate_varint_axis_delta_bytes += signedVarintLen(delta);
                const delta2 = std.math.sub(i64, delta, previous_delta[axis]) catch {
                    report.add(.coordinate_overflow);
                    continue;
                };
                report.coordinate_varint_axis_delta2_bytes += signedVarintLen(delta2);
                report.coordinate_varint_residue_delta_bytes += signedVarintLen(if (new_residue) scaled else delta);
                previous_delta[axis] = delta;
            } else {
                const bytes = signedVarintLen(scaled);
                report.coordinate_varint_axis_delta_bytes += bytes;
                report.coordinate_varint_axis_delta2_bytes += bytes;
                report.coordinate_varint_residue_delta_bytes += bytes;
                have_previous[axis] = true;
            }
            previous[axis] = scaled;
        }
    }
    return report;
}

const ConfidenceRef = struct { comp: []const u8, value: []const u8 };

fn validateLocalConfidence(
    block: model.DataBlock,
    residues: *const std.StringHashMap(ConfidenceRef),
    residue_count: usize,
    report: *Report,
) !void {
    const metric = block.category("ma_qa_metric") orelse {
        report.add(.missing_local_confidence);
        return;
    };
    const metric_id = metric.column("id") orelse {
        report.add(.missing_local_confidence);
        return;
    };
    const metric_name = metric.column("name") orelse {
        report.add(.missing_local_confidence);
        return;
    };
    const metric_mode = metric.column("mode") orelse {
        report.add(.missing_local_confidence);
        return;
    };
    var plddt_id: ?[]const u8 = null;
    for (0..metric.rowCount()) |row| {
        if (std.mem.eql(u8, text(metric_name, row), "pLDDT") and
            std.mem.eql(u8, text(metric_mode, row), "local"))
        {
            if (plddt_id != null) report.add(.local_confidence_mismatch);
            plddt_id = text(metric_id, row);
        }
    }
    const expected_metric_id = plddt_id orelse {
        report.add(.missing_local_confidence);
        return;
    };

    const local = block.category("ma_qa_metric_local") orelse {
        report.add(.missing_local_confidence);
        return;
    };
    const asym = local.column("label_asym_id") orelse {
        report.add(.missing_local_confidence);
        return;
    };
    const comp = local.column("label_comp_id") orelse {
        report.add(.missing_local_confidence);
        return;
    };
    const seq = local.column("label_seq_id") orelse {
        report.add(.missing_local_confidence);
        return;
    };
    const id = local.column("metric_id") orelse {
        report.add(.missing_local_confidence);
        return;
    };
    const value = local.column("metric_value") orelse {
        report.add(.missing_local_confidence);
        return;
    };
    var matched: usize = 0;
    var seen = std.StringHashMap(void).init(residues.allocator);
    defer seen.deinit();
    var key_buffer: [128]u8 = undefined;
    for (0..local.rowCount()) |row| {
        if (!std.mem.eql(u8, text(id, row), expected_metric_id)) {
            report.add(.other_local_confidence);
            continue;
        }
        matched += 1;
        const key = sequenceKeyBuffer(&key_buffer, text(asym, row), text(seq, row)) orelse {
            report.add(.local_confidence_mismatch);
            continue;
        };
        if (seen.contains(key)) report.add(.local_confidence_mismatch);
        try seen.put(try residues.allocator.dupe(u8, key), {});
        const expected = residues.get(key) orelse {
            report.add(.local_confidence_mismatch);
            continue;
        };
        if (!std.mem.eql(u8, expected.comp, text(comp, row)) or
            !decimalEqual(expected.value, text(value, row)))
            report.add(.local_confidence_mismatch);
    }
    if (matched != residue_count) report.add(.local_confidence_mismatch);
}

fn loadSequenceMaps(
    block: model.DataBlock,
    sequence: *std.StringHashMap([]const u8),
    chain_entities: *std.StringHashMap([]const u8),
    entity_lengths: *std.StringHashMap(usize),
    report: *Report,
) !void {
    const seq_category = block.category("entity_poly_seq") orelse {
        report.add(.missing_sequence_mapping);
        return;
    };
    const entity = seq_category.column("entity_id") orelse {
        report.add(.missing_sequence_mapping);
        return;
    };
    const num = seq_category.column("num") orelse {
        report.add(.missing_sequence_mapping);
        return;
    };
    const mon = seq_category.column("mon_id") orelse {
        report.add(.missing_sequence_mapping);
        return;
    };
    for (0..seq_category.rowCount()) |row| {
        const entity_id = text(entity, row);
        const number = std.fmt.parseInt(usize, text(num, row), 10) catch 0;
        const expected = (entity_lengths.get(entity_id) orelse 0) + 1;
        if (number != expected) report.add(.sequence_mismatch);
        try entity_lengths.put(entity_id, number);
        const key = try sequenceKey(sequence.allocator, entity_id, text(num, row));
        try sequence.put(key, text(mon, row));
    }

    const asym = block.category("struct_asym") orelse {
        report.add(.missing_sequence_mapping);
        return;
    };
    const asym_id = asym.column("id") orelse {
        report.add(.missing_sequence_mapping);
        return;
    };
    const asym_entity = asym.column("entity_id") orelse {
        report.add(.missing_sequence_mapping);
        return;
    };
    for (0..asym.rowCount()) |row| {
        if (!identifierSafe(text(asym_id, row)) or !identifierSafe(text(asym_entity, row)))
            report.add(.invalid_identifier);
        if (chain_entities.contains(text(asym_id, row))) report.add(.sequence_mismatch);
        try chain_entities.put(text(asym_id, row), text(asym_entity, row));
    }
}

fn sequenceKey(allocator: std.mem.Allocator, entity: []const u8, seq: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}:{s}", .{ entity, seq });
}

fn sequenceKeyBuffer(buffer: []u8, entity: []const u8, seq: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buffer, "{s}:{s}", .{ entity, seq }) catch null;
}

fn finishResidue(report: *Report, comp: []const u8, actual_count: usize) void {
    const topology = atomTopology(comp) orelse return;
    if (actual_count != topology.len) report.add(.atom_topology_mismatch);
}

fn finishChain(
    report: *Report,
    entity: []const u8,
    actual_residues: usize,
    entity_lengths: *const std.StringHashMap(usize),
) void {
    const expected = entity_lengths.get(entity) orelse {
        report.add(.sequence_mismatch);
        return;
    };
    if (actual_residues != expected) report.add(.sequence_mismatch);
}

fn identifierSafe(value: []const u8) bool {
    if (value.len == 0 or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.')) return false;
    }
    return true;
}

fn requiredColumns(category: model.Category) ?RequiredColumns {
    return .{
        .group_pdb = category.column("group_PDB") orelse return null,
        .id = category.column("id") orelse return null,
        .type_symbol = category.column("type_symbol") orelse return null,
        .label_atom_id = category.column("label_atom_id") orelse return null,
        .label_alt_id = category.column("label_alt_id") orelse return null,
        .label_comp_id = category.column("label_comp_id") orelse return null,
        .label_asym_id = category.column("label_asym_id") orelse return null,
        .label_entity_id = category.column("label_entity_id") orelse return null,
        .label_seq_id = category.column("label_seq_id") orelse return null,
        .insertion_code = category.column("pdbx_PDB_ins_code") orelse return null,
        .x = category.column("Cartn_x") orelse return null,
        .y = category.column("Cartn_y") orelse return null,
        .z = category.column("Cartn_z") orelse return null,
        .occupancy = category.column("occupancy") orelse return null,
        .b_factor = category.column("B_iso_or_equiv") orelse return null,
        .formal_charge = category.column("pdbx_formal_charge") orelse return null,
        .auth_seq_id = category.column("auth_seq_id") orelse return null,
        .auth_asym_id = category.column("auth_asym_id") orelse return null,
        .model_num = category.column("pdbx_PDB_model_num") orelse return null,
        .auth_comp_id = category.column("auth_comp_id") orelse return null,
    };
}

fn knownAtomSiteColumn(name: []const u8) bool {
    for (known_atom_site_columns) |known| if (std.mem.eql(u8, name, known)) return true;
    return false;
}

const known_atom_site_columns = [_][]const u8{
    "group_PDB",          "id",              "type_symbol",
    "label_atom_id",      "label_alt_id",    "label_comp_id",
    "label_asym_id",      "label_entity_id", "label_seq_id",
    "pdbx_PDB_ins_code",  "Cartn_x",         "Cartn_y",
    "Cartn_z",            "occupancy",       "B_iso_or_equiv",
    "pdbx_formal_charge", "auth_seq_id",     "auth_asym_id",
    "pdbx_PDB_model_num", "auth_comp_id",
};

fn text(column: model.Column, row: usize) []const u8 {
    return column.values[row].text;
}

pub const ParsedDecimal = struct { coefficient: i64, places: u8 };

pub fn parsePlainDecimal(input: []const u8) ?ParsedDecimal {
    if (input.len == 0) return null;
    var index: usize = 0;
    var negative = false;
    if (input[index] == '-' or input[index] == '+') {
        negative = input[index] == '-';
        index += 1;
        if (index == input.len) return null;
    }
    var coefficient: i64 = 0;
    var places: u8 = 0;
    var saw_digit = false;
    var saw_dot = false;
    while (index < input.len) : (index += 1) {
        const byte = input[index];
        if (byte == '.' and !saw_dot) {
            saw_dot = true;
            continue;
        }
        if (byte < '0' or byte > '9') return null;
        saw_digit = true;
        coefficient = std.math.mul(i64, coefficient, 10) catch return null;
        coefficient = std.math.add(i64, coefficient, byte - '0') catch return null;
        if (saw_dot) places = std.math.add(u8, places, 1) catch return null;
    }
    if (!saw_digit) return null;
    if (negative) coefficient = -coefficient;
    return .{ .coefficient = coefficient, .places = places };
}

fn analyzeCoordinate(report: *Report, input: []const u8) void {
    const parsed = parsePlainDecimal(input) orelse {
        report.add(.invalid_coordinate);
        return;
    };
    report.coordinate_decimal_places = @max(report.coordinate_decimal_places, parsed.places);
}

fn decimalEqualInteger(input: []const u8, expected: i64) bool {
    const parsed = parsePlainDecimal(input) orelse return false;
    const scale = pow10(parsed.places) orelse return false;
    return parsed.coefficient == std.math.mul(i64, expected, @intCast(scale)) catch return false;
}

fn decimalEqual(left: []const u8, right: []const u8) bool {
    const left_parsed = parsePlainDecimal(left) orelse return false;
    const right_parsed = parsePlainDecimal(right) orelse return false;
    const places = @max(left_parsed.places, right_parsed.places);
    const left_multiplier = pow10(places - left_parsed.places) orelse return false;
    const right_multiplier = pow10(places - right_parsed.places) orelse return false;
    const left_scaled = std.math.mul(i64, left_parsed.coefficient, @intCast(left_multiplier)) catch return false;
    const right_scaled = std.math.mul(i64, right_parsed.coefficient, @intCast(right_multiplier)) catch return false;
    return left_scaled == right_scaled;
}

fn decimalInRange(input: []const u8, min: i64, max: i64) bool {
    const parsed = parsePlainDecimal(input) orelse return false;
    const scale = pow10(parsed.places) orelse return false;
    const minimum = std.math.mul(i64, min, @intCast(scale)) catch return false;
    const maximum = std.math.mul(i64, max, @intCast(scale)) catch return false;
    return parsed.coefficient >= minimum and parsed.coefficient <= maximum;
}

pub fn pow10(exponent: u8) ?u64 {
    var result: u64 = 1;
    for (0..exponent) |_| result = std.math.mul(u64, result, 10) catch return null;
    return result;
}

fn signedVarintLen(value: i64) usize {
    var encoded: u64 = if (value >= 0)
        @as(u64, @intCast(value)) * 2
    else
        @as(u64, @intCast(-(value + 1))) * 2 + 1;
    var bytes: usize = 1;
    while (encoded >= 128) : (bytes += 1) encoded >>= 7;
    return bytes;
}

fn atomElement(atom_name: []const u8) []const u8 {
    if (atom_name.len == 0) return "";
    return atom_name[0..1];
}

const ala = [_][]const u8{ "N", "CA", "C", "CB", "O" };
const arg = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG", "CD", "NE", "NH1", "NH2", "CZ" };
const asn = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG", "ND2", "OD1" };
const asp = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG", "OD1", "OD2" };
const cys = [_][]const u8{ "N", "CA", "C", "CB", "O", "SG" };
const gln = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG", "CD", "NE2", "OE1" };
const glu = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG", "CD", "OE1", "OE2" };
const gly = [_][]const u8{ "N", "CA", "C", "O" };
const his = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG", "CD2", "ND1", "CE1", "NE2" };
const ile = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG1", "CG2", "CD1" };
const leu = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG", "CD1", "CD2" };
const lys = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG", "CD", "CE", "NZ" };
const met = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG", "SD", "CE" };
const phe = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG", "CD1", "CD2", "CE1", "CE2", "CZ" };
const pro = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG", "CD" };
const ser = [_][]const u8{ "N", "CA", "C", "CB", "O", "OG" };
const thr = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG2", "OG1" };
const trp = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG", "CD1", "CD2", "CE2", "CE3", "NE1", "CH2", "CZ2", "CZ3" };
const tyr = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG", "CD1", "CD2", "CE1", "CE2", "OH", "CZ" };
const val = [_][]const u8{ "N", "CA", "C", "CB", "O", "CG1", "CG2" };

pub fn atomTopology(comp: []const u8) ?[]const []const u8 {
    if (std.mem.eql(u8, comp, "ALA")) return &ala;
    if (std.mem.eql(u8, comp, "ARG")) return &arg;
    if (std.mem.eql(u8, comp, "ASN")) return &asn;
    if (std.mem.eql(u8, comp, "ASP")) return &asp;
    if (std.mem.eql(u8, comp, "CYS")) return &cys;
    if (std.mem.eql(u8, comp, "GLN")) return &gln;
    if (std.mem.eql(u8, comp, "GLU")) return &glu;
    if (std.mem.eql(u8, comp, "GLY")) return &gly;
    if (std.mem.eql(u8, comp, "HIS")) return &his;
    if (std.mem.eql(u8, comp, "ILE")) return &ile;
    if (std.mem.eql(u8, comp, "LEU")) return &leu;
    if (std.mem.eql(u8, comp, "LYS")) return &lys;
    if (std.mem.eql(u8, comp, "MET")) return &met;
    if (std.mem.eql(u8, comp, "PHE")) return &phe;
    if (std.mem.eql(u8, comp, "PRO")) return &pro;
    if (std.mem.eql(u8, comp, "SER")) return &ser;
    if (std.mem.eql(u8, comp, "THR")) return &thr;
    if (std.mem.eql(u8, comp, "TRP")) return &trp;
    if (std.mem.eql(u8, comp, "TYR")) return &tyr;
    if (std.mem.eql(u8, comp, "VAL")) return &val;
    return null;
}

pub fn residueCode(comp: []const u8) ?u8 {
    const names = [_][]const u8{
        "ALA", "ARG", "ASN", "ASP", "CYS", "GLN", "GLU", "GLY", "HIS", "ILE",
        "LEU", "LYS", "MET", "PHE", "PRO", "SER", "THR", "TRP", "TYR", "VAL",
    };
    for (names, 0..) |name, code| {
        if (std.mem.eql(u8, comp, name)) return @intCast(code);
    }
    return null;
}

pub fn residueName(code: u8) ?[]const u8 {
    const names = [_][]const u8{
        "ALA", "ARG", "ASN", "ASP", "CYS", "GLN", "GLU", "GLY", "HIS", "ILE",
        "LEU", "LYS", "MET", "PHE", "PRO", "SER", "THR", "TRP", "TYR", "VAL",
    };
    return if (code < names.len) names[code] else null;
}

pub fn residueLetter(code: u8) ?u8 {
    const letters = "ARNDCQEGHILKMFPSTWYV";
    return if (code < letters.len) letters[code] else null;
}

pub fn classifyCategory(name: []const u8) ?FeatureGroup {
    const Entry = struct { name: []const u8, group: FeatureGroup };
    const categories = [_]Entry{
        .{ .name = "chem_comp", .group = .structural_recipe },
        .{ .name = "struct_asym", .group = .structural_recipe },
        .{ .name = "atom_type", .group = .structural_recipe },
        .{ .name = "entity_poly_seq", .group = .structural_recipe },
        .{ .name = "atom_site", .group = .structural_recipe },
        .{ .name = "pdbx_poly_seq_scheme", .group = .structural_recipe },
        .{ .name = "entry", .group = .identifiers },
        .{ .name = "entity", .group = .identifiers },
        .{ .name = "entity_poly", .group = .identifiers },
        .{ .name = "ma_data", .group = .identifiers },
        .{ .name = "ma_model_list", .group = .identifiers },
        .{ .name = "struct_ref", .group = .cross_references },
        .{ .name = "struct_ref_seq", .group = .cross_references },
        .{ .name = "database_2", .group = .cross_references },
        .{ .name = "ma_target_ref_db_details", .group = .cross_references },
        .{ .name = "ma_target_entity", .group = .cross_references },
        .{ .name = "ma_target_entity_instance", .group = .cross_references },
        .{ .name = "ma_qa_metric", .group = .confidence },
        .{ .name = "ma_qa_metric_global", .group = .confidence },
        .{ .name = "ma_qa_metric_local", .group = .confidence },
        .{ .name = "audit_conform", .group = .provenance },
        .{ .name = "pdbx_data_usage", .group = .provenance },
        .{ .name = "pdbx_database_status", .group = .provenance },
        .{ .name = "pdbx_audit_revision_history", .group = .provenance },
        .{ .name = "pdbx_audit_revision_details", .group = .provenance },
        .{ .name = "audit_author", .group = .provenance },
        .{ .name = "citation", .group = .citations },
        .{ .name = "citation_author", .group = .citations },
        .{ .name = "software", .group = .software_protocol },
        .{ .name = "ma_software_group", .group = .software_protocol },
        .{ .name = "ma_software_parameter", .group = .software_protocol },
        .{ .name = "ma_protocol_step", .group = .software_protocol },
        .{ .name = "struct_conf_type", .group = .secondary_structure },
        .{ .name = "struct_conf", .group = .secondary_structure },
    };
    for (categories) |category| {
        if (std.mem.eql(u8, name, category.name)) return category.group;
    }
    return null;
}

test "plain decimals preserve an exact scale" {
    try std.testing.expectEqual(ParsedDecimal{ .coefficient = -1200, .places = 3 }, parsePlainDecimal("-1.200").?);
    try std.testing.expect(parsePlainDecimal("1e3") == null);
    try std.testing.expect(decimalEqualInteger("1.000", 1));
    try std.testing.expect(decimalEqual("91.25", "91.250"));
    try std.testing.expectEqual(@as(usize, 1), signedVarintLen(-64));
    try std.testing.expectEqual(@as(usize, 2), signedVarintLen(64));
}

test "standard topology uses AlphaFold atom order" {
    try std.testing.expectEqualStrings("CG2", atomTopology("THR").?[5]);
    try std.testing.expectEqualStrings("OG1", atomTopology("THR").?[6]);
    try std.testing.expect(atomTopology("MSE") == null);
}

test "NVIDIA category signature has exhaustive feature classification" {
    const categories = [_][]const u8{
        "entry",                       "entity",
        "entity_poly",                 "struct_ref",
        "struct_ref_seq",              "chem_comp",
        "struct_asym",                 "atom_type",
        "entity_poly_seq",             "atom_site",
        "audit_conform",               "pdbx_data_usage",
        "citation",                    "citation_author",
        "ma_data",                     "ma_model_list",
        "software",                    "ma_software_group",
        "ma_software_parameter",       "ma_protocol_step",
        "ma_qa_metric",                "ma_qa_metric_global",
        "database_2",                  "pdbx_database_status",
        "pdbx_audit_revision_history", "pdbx_audit_revision_details",
        "audit_author",                "ma_target_ref_db_details",
        "ma_target_entity",            "ma_target_entity_instance",
        "ma_qa_metric_local",          "pdbx_poly_seq_scheme",
        "struct_conf_type",            "struct_conf",
    };
    for (categories) |category| try std.testing.expect(classifyCategory(category) != null);
    try std.testing.expect(classifyCategory("future_category") == null);
}

test "AF2 profile fixture is eligible and uses an adaptive exact scale" {
    const mmcif = @import("mmcif.zig");
    var document = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer document.deinit();
    const report = try analyze(std.testing.allocator, document);
    try std.testing.expect(report.eligible());
    try std.testing.expectEqual(@as(usize, 1), report.chains);
    try std.testing.expectEqual(@as(usize, 1), report.residues);
    try std.testing.expectEqual(@as(usize, 4), report.atoms);
    try std.testing.expectEqual(@as(u64, 1000), report.coordinate_scale);
    try std.testing.expectEqual(@as(i64, -1200), report.scaled_coordinate_min);
    try std.testing.expectEqual(@as(i64, 4001), report.scaled_coordinate_max);
    try std.testing.expect(report.coordinate_varint_axis_delta_bytes > 0);
    try std.testing.expectEqual(ChainShape.monomer, preferredChainShape(document, report));
    var ineligible = report;
    ineligible.add(.sequence_mismatch);
    try std.testing.expectEqual(ChainShape.general, preferredChainShape(document, ineligible));
}

test "compact chain shape requires the exact implicit mapping and row order" {
    const aabb = [_]model.Value{ .{ .text = "A" }, .{ .text = "A" }, .{ .text = "B" }, .{ .text = "B" } };
    const abab = [_]model.Value{ .{ .text = "A" }, .{ .text = "B" }, .{ .text = "A" }, .{ .text = "B" } };
    const entities_homo = [_]model.Value{ .{ .text = "1" }, .{ .text = "1" }, .{ .text = "1" }, .{ .text = "1" } };
    const entities_hetero = [_]model.Value{ .{ .text = "1" }, .{ .text = "1" }, .{ .text = "2" }, .{ .text = "2" } };
    const entities_hetero_reversed = [_]model.Value{ .{ .text = "2" }, .{ .text = "2" }, .{ .text = "1" }, .{ .text = "1" } };
    const asym_ids = [_]model.Value{ .{ .text = "A" }, .{ .text = "B" } };
    const asym_homo = [_]model.Value{ .{ .text = "1" }, .{ .text = "1" } };
    const asym_hetero = [_]model.Value{ .{ .text = "1" }, .{ .text = "2" } };
    const asym_hetero_reversed = [_]model.Value{ .{ .text = "2" }, .{ .text = "1" } };

    try std.testing.expectEqual(
        ChainShape.homodimer,
        classifyShapeValues(&aabb, &entities_homo, &asym_ids, &asym_homo),
    );
    try std.testing.expectEqual(
        ChainShape.heterodimer,
        classifyShapeValues(&aabb, &entities_hetero, &asym_ids, &asym_hetero),
    );
    try std.testing.expectEqual(
        ChainShape.heterodimer,
        classifyShapeValues(&aabb, &entities_hetero_reversed, &asym_ids, &asym_hetero_reversed),
    );
    try std.testing.expectEqual(
        ChainShape.general,
        classifyShapeValues(&abab, &entities_homo, &asym_ids, &asym_homo),
    );
    try std.testing.expectEqual(
        ChainShape.general,
        classifyShapeValues(&aabb, &entities_homo, &asym_ids, &asym_hetero),
    );

    const mono_atoms = [_]model.Value{.{ .text = "A" }};
    const mono_entities = [_]model.Value{.{ .text = "1" }};
    const mono_asym = [_]model.Value{.{ .text = "A" }};
    const mono_entity = [_]model.Value{.{ .text = "1" }};
    try std.testing.expectEqual(
        ChainShape.monomer,
        classifyShapeValues(&mono_atoms, &mono_entities, &mono_asym, &mono_entity),
    );

    const noncanonical_atoms = [_]model.Value{.{ .text = "X" }};
    try std.testing.expectEqual(
        ChainShape.general,
        classifyShapeValues(&noncanonical_atoms, &mono_entities, &mono_asym, &mono_entity),
    );
    const masked_atoms = [_]model.Value{.{ .text = "A", .kind = .unknown }};
    try std.testing.expectEqual(
        ChainShape.general,
        classifyShapeValues(&masked_atoms, &mono_entities, &mono_asym, &mono_entity),
    );
}

fn classifyShapeValues(
    atom_asym_values: []const model.Value,
    atom_entity_values: []const model.Value,
    asym_id_values: []const model.Value,
    asym_entity_values: []const model.Value,
) ChainShape {
    const atom_columns = [_]model.Column{
        .{ .name = "label_asym_id", .values = atom_asym_values },
        .{ .name = "label_entity_id", .values = atom_entity_values },
    };
    const asym_columns = [_]model.Column{
        .{ .name = "id", .values = asym_id_values },
        .{ .name = "entity_id", .values = asym_entity_values },
    };
    return classifyCanonicalChainShape(
        .{ .name = "atom_site", .columns = &atom_columns },
        .{ .name = "struct_asym", .columns = &asym_columns },
    );
}

test "AF2 profile rejects a missing canonical atom" {
    const mmcif = @import("mmcif.zig");
    const input = @embedFile("fixtures/af2-profile.cif");
    const missing_atom = std.mem.indexOf(u8, input, "ATOM 4 O O") orelse unreachable;
    var document = try mmcif.parse(std.testing.allocator, input[0..missing_atom]);
    defer document.deinit();
    const report = try analyze(std.testing.allocator, document);
    try std.testing.expect(!report.eligible());
    try std.testing.expectEqual(@as(usize, 1), report.count(.atom_topology_mismatch));
}

test "AF2 profile rejects sequence residues and chains absent from atom_site" {
    const mmcif = @import("mmcif.zig");
    const input = @embedFile("fixtures/af2-profile.cif");
    const extra_residue = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        input,
        "1 1 GLY n\n",
        "1 1 GLY n\n1 2 ALA n\n",
    );
    defer std.testing.allocator.free(extra_residue);
    var residue_document = try mmcif.parse(std.testing.allocator, extra_residue);
    defer residue_document.deinit();
    const residue_report = try analyze(std.testing.allocator, residue_document);
    try std.testing.expect(!residue_report.eligible());
    try std.testing.expect(residue_report.count(.sequence_mismatch) > 0);

    const atomless_chain = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        input,
        "A 1\n\nloop_\n_entity_poly_seq",
        "A 1\nB 1\n\nloop_\n_entity_poly_seq",
    );
    defer std.testing.allocator.free(atomless_chain);
    var chain_document = try mmcif.parse(std.testing.allocator, atomless_chain);
    defer chain_document.deinit();
    const chain_report = try analyze(std.testing.allocator, chain_document);
    try std.testing.expect(!chain_report.eligible());
    try std.testing.expect(chain_report.count(.sequence_mismatch) > 0);

    const orphan_entity = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        input,
        "1 1 GLY n\n",
        "1 1 GLY n\n2 1 ALA n\n",
    );
    defer std.testing.allocator.free(orphan_entity);
    var orphan_document = try mmcif.parse(std.testing.allocator, orphan_entity);
    defer orphan_document.deinit();
    const orphan_report = try analyze(std.testing.allocator, orphan_document);
    try std.testing.expect(orphan_report.count(.sequence_mismatch) > 0);
}

test "unknown atom-site columns are never silently reconstructed" {
    try std.testing.expect(knownAtomSiteColumn("Cartn_x"));
    try std.testing.expect(!knownAtomSiteColumn("future_extension"));

    const mmcif = @import("mmcif.zig");
    const reordered = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        @embedFile("fixtures/af2-profile.cif"),
        "_atom_site.group_PDB\n_atom_site.id\n",
        "_atom_site.id\n_atom_site.group_PDB\n",
    );
    defer std.testing.allocator.free(reordered);
    var document = try mmcif.parse(std.testing.allocator, reordered);
    defer document.deinit();
    const report = try analyze(std.testing.allocator, document);
    try std.testing.expectEqual(@as(usize, 2), report.count(.atom_site_column_order));
}

test "duplicate local confidence rows are rejected" {
    const mmcif = @import("mmcif.zig");
    const duplicated = try std.mem.replaceOwned(
        u8,
        std.testing.allocator,
        @embedFile("fixtures/af2-profile.cif"),
        "A GLY 1 1 91.250 1 1\n",
        "A GLY 1 1 91.250 1 1\nA GLY 1 1 91.250 1 2\n",
    );
    defer std.testing.allocator.free(duplicated);
    var document = try mmcif.parse(std.testing.allocator, duplicated);
    defer document.deinit();
    const report = try analyze(std.testing.allocator, document);
    try std.testing.expect(report.count(.local_confidence_mismatch) > 0);
}

test "duplicate category and column names are rejected" {
    const mmcif = @import("mmcif.zig");
    var source = try mmcif.parse(std.testing.allocator, @embedFile("fixtures/af2-profile.cif"));
    defer source.deinit();

    var duplicate_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer duplicate_arena.deinit();
    const allocator = duplicate_arena.allocator();
    const categories = try allocator.alloc(model.Category, source.blocks[0].categories.len + 1);
    @memcpy(categories[0..source.blocks[0].categories.len], source.blocks[0].categories);
    categories[categories.len - 1] = source.blocks[0].categories[0];
    const blocks = try allocator.alloc(model.DataBlock, 1);
    blocks[0] = .{ .name = source.blocks[0].name, .categories = categories };
    var duplicate_category = model.Document{ .arena = duplicate_arena, .blocks = blocks };
    const category_report = try analyze(std.testing.allocator, duplicate_category);
    try std.testing.expect(category_report.count(.invalid_document_shape) > 0);
    duplicate_category = undefined;

    var column_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer column_arena.deinit();
    const column_allocator = column_arena.allocator();
    const copied_categories = try column_allocator.dupe(model.Category, source.blocks[0].categories);
    const atom_site = source.blocks[0].category("atom_site").?;
    const columns = try column_allocator.alloc(model.Column, atom_site.columns.len + 1);
    @memcpy(columns[0..atom_site.columns.len], atom_site.columns);
    columns[columns.len - 1] = atom_site.columns[0];
    for (copied_categories) |*category| {
        if (std.mem.eql(u8, category.name, "atom_site")) category.columns = columns;
    }
    const column_blocks = try column_allocator.alloc(model.DataBlock, 1);
    column_blocks[0] = .{ .name = source.blocks[0].name, .categories = copied_categories };
    var duplicate_column = model.Document{ .arena = column_arena, .blocks = column_blocks };
    const column_report = try analyze(std.testing.allocator, duplicate_column);
    try std.testing.expect(column_report.count(.invalid_document_shape) > 0);
    duplicate_column = undefined;
}
