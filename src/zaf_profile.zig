const std = @import("std");
const model = @import("document.zig");

pub const Issue = enum {
    multiple_data_blocks,
    unknown_category,
    missing_atom_site_column,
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
};

pub const issue_count = @typeInfo(Issue).@"enum".fields.len;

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

    pub fn count(self: Report, issue: Issue) usize {
        return self.issues[@intFromEnum(issue)];
    }

    fn add(self: *Report, issue: Issue) void {
        self.issues[@intFromEnum(issue)] += 1;
    }
};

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
    for (block.categories) |category| {
        if (classifyCategory(category.name) == null) report.add(.unknown_category);
    }
    const atom_site = block.category("atom_site") orelse {
        report.add(.missing_atom_site_column);
        return report;
    };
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
    var seen_chains = std.StringHashMap(void).init(scratch);
    defer seen_chains.deinit();
    var residue_confidence = std.StringHashMap(ConfidenceRef).init(scratch);
    defer residue_confidence.deinit();
    try loadSequenceMaps(block, &sequence, &chain_entities, &report);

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

    for (0..report.atoms) |row| {
        const chain = text(columns.label_asym_id, row);
        const seq = text(columns.label_seq_id, row);
        const comp = text(columns.label_comp_id, row);
        const new_residue = last_chain == null or
            !std.mem.eql(u8, last_chain.?, chain) or
            !std.mem.eql(u8, last_seq.?, seq);
        if (new_residue) {
            if (last_chain != null) finishResidue(&report, residue_comp, residue_atom_index);
            if (last_chain == null or !std.mem.eql(u8, last_chain.?, chain)) {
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
    if (last_chain != null) finishResidue(&report, residue_comp, residue_atom_index);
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
            plddt_id = text(metric_id, row);
            break;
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
        if (!std.mem.eql(u8, text(id, row), expected_metric_id)) continue;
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
        const key = try sequenceKey(sequence.allocator, text(entity, row), text(num, row));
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
    for (0..asym.rowCount()) |row|
        try chain_entities.put(text(asym_id, row), text(asym_entity, row));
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
