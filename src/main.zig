const std = @import("std");
const Io = std.Io;
const zbcif = @import("zbcif");
const max_input_bytes: usize = 1024 * 1024 * 1024;

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        std.debug.print("zbcif: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);

    var stderr_buffer: [1024]u8 = undefined;
    // Streaming mode advances the shared stderr descriptor. This keeps the
    // top-level error line from overwriting buffered command diagnostics when
    // stderr is redirected to a regular file.
    var stderr_file_writer: Io.File.Writer = .initStreaming(.stderr(), init.io, &stderr_buffer);
    const stderr = &stderr_file_writer.interface;
    defer stderr.flush() catch {};

    if (args.len < 2) {
        try usage(stderr);
        return error.InvalidArguments;
    }

    if (std.mem.eql(u8, args[1], "zaf-collect")) {
        // Collection pack and full verification repeatedly decode records.
        // Unlike the process-lifetime argument arena, this allocator honors
        // the frees performed between records and keeps memory bounded by the
        // live batch rather than its cumulative decoded size.
        return runZafCollect(init, init.gpa, args, stderr);
    }

    if (std.mem.eql(u8, args[1], "zaf-archive-shard")) {
        return runZafArchiveShard(init, init.gpa, args, stderr);
    }

    if (std.mem.eql(u8, args[1], "zafq-encode")) {
        return runZafqEncode(init, allocator, args, stderr);
    }

    if (std.mem.eql(u8, args[1], "zafq-decode")) {
        return runZafqDecode(init, allocator, args, stderr);
    }

    if (std.mem.eql(u8, args[1], "zafq-inspect")) {
        return runZafqInspect(init, allocator, args, stderr);
    }

    if (std.mem.eql(u8, args[1], "inspect") and args.len == 3) {
        const input = try readInput(init, allocator, args[2]);
        var document = try parseInput(allocator, args[2], input);
        defer document.deinit();

        var stdout_buffer: [4096]u8 = undefined;
        var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
        const stdout = &stdout_file_writer.interface;
        defer stdout.flush() catch {};
        for (document.blocks) |block| {
            try stdout.print("data_{s}: {d} categories\n", .{ block.name, block.categories.len });
            for (block.categories) |category| {
                try stdout.print("  _{s}: {d} rows, {d} columns\n", .{
                    category.name, category.rowCount(), category.columns.len,
                });
            }
        }
        return;
    }

    if (std.mem.eql(u8, args[1], "zaf-analyze") and args.len == 3) {
        const input = try readInput(init, allocator, args[2]);
        var document = try parseInput(allocator, args[2], input);
        defer document.deinit();
        const report = try zbcif.zaf_profile.analyze(allocator, document);
        const chain_shape = zbcif.zaf_profile.preferredChainShape(document, report);

        var stdout_buffer: [4096]u8 = undefined;
        var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
        const stdout = &stdout_file_writer.interface;
        defer stdout.flush() catch {};
        try stdout.print(
            "eligible: {s}\narchive_eligible: {s}\nstandalone_size_eligible: {s}\ncompact_shape_candidate: {s}\nchains: {d}\nresidues: {d}\natoms: {d}\ncoordinate_scale: {d}\nscaled_coordinate_range: {d}..{d}\ncoordinate_varint_raw_bytes: {d}\ncoordinate_varint_axis_delta_bytes: {d}\ncoordinate_varint_axis_delta2_bytes: {d}\ncoordinate_varint_residue_delta_bytes: {d}\n",
            .{
                if (report.eligible()) "yes" else "no",
                if (report.eligibleForArchive()) "yes" else "no",
                if (zbcif.zaf.fitsStandaloneLimits(report)) "yes" else "no",
                @tagName(chain_shape),
                report.chains,
                report.residues,
                report.atoms,
                report.coordinate_scale,
                report.scaled_coordinate_min,
                report.scaled_coordinate_max,
                report.coordinate_varint_raw_bytes,
                report.coordinate_varint_axis_delta_bytes,
                report.coordinate_varint_axis_delta2_bytes,
                report.coordinate_varint_residue_delta_bytes,
            },
        );
        for (std.enums.values(zbcif.zaf_profile.Issue)) |issue| {
            const count = report.count(issue);
            if (count != 0) try stdout.print("issue.{s}: {d}\n", .{ @tagName(issue), count });
        }
        return;
    }

    if (std.mem.eql(u8, args[1], "zaf-coordinate-stream") and args.len == 5) {
        const predictor = std.meta.stringToEnum(zbcif.zaf_coordinates.Predictor, args[2]) orelse {
            try stderr.writeAll("predictor must be raw, axis_delta, or axis_delta2\n");
            return error.InvalidArguments;
        };
        const input = try readInput(init, allocator, args[3]);
        var document = try parseInput(allocator, args[3], input);
        defer document.deinit();
        var encoded = try zbcif.zaf_coordinates.encode(allocator, document, predictor);
        defer encoded.deinit();
        try writeOutput(init, args[4], encoded.bytes);
        try stderr.print("atoms={d} scale={d} bytes={d}\n", .{
            encoded.atom_count, encoded.scale, encoded.bytes.len,
        });
        return;
    }

    if (std.mem.eql(u8, args[1], "zaf-encode") and args.len >= 6) {
        if (!std.mem.eql(u8, args[2], "--preset")) {
            try stderr.writeAll("zaf-encode requires --preset archive, arena, or minimal\n");
            return error.InvalidArguments;
        }
        const base_preset = std.meta.stringToEnum(zbcif.zaf.Preset, args[3]) orelse {
            try stderr.writeAll("preset must be archive, arena, or minimal\n");
            return error.InvalidArguments;
        };
        if (base_preset == .custom) {
            try stderr.writeAll("custom is a wire preset and cannot be selected directly\n");
            return error.InvalidArguments;
        }
        var keep_mask: u16 = 0;
        var drop_mask: u16 = 0;
        var shape_mode: zbcif.zaf.ShapeMode = .auto;
        var saw_shape = false;
        var argument: usize = 4;
        while (argument + 2 < args.len) : (argument += 2) {
            if (argument + 1 >= args.len - 2) break;
            if (std.mem.eql(u8, args[argument], "--shape")) {
                if (saw_shape) {
                    try stderr.writeAll("--shape may be specified only once\n");
                    return error.InvalidArguments;
                }
                shape_mode = std.meta.stringToEnum(zbcif.zaf.ShapeMode, args[argument + 1]) orelse {
                    try stderr.writeAll("shape must be auto, general, monomer, homodimer, or heterodimer\n");
                    return error.InvalidArguments;
                };
                saw_shape = true;
                continue;
            }
            const mask = featureListMask(args[argument + 1]) orelse {
                try stderr.writeAll("unknown keep/drop group\n");
                return error.InvalidArguments;
            };
            if (std.mem.eql(u8, args[argument], "--keep"))
                keep_mask |= mask
            else if (std.mem.eql(u8, args[argument], "--drop"))
                drop_mask |= mask
            else {
                try stderr.writeAll("expected --keep or --drop before input/output\n");
                return error.InvalidArguments;
            }
        }
        if (argument != args.len - 2 or keep_mask & drop_mask != 0) {
            try stderr.writeAll("keep/drop groups must not overlap and must precede input/output\n");
            return error.InvalidArguments;
        }
        var options = zbcif.zaf.EncodeOptions.defaults(base_preset);
        options.omissions &= ~keep_mask;
        options.omissions |= drop_mask;
        options.shape_mode = shape_mode;
        const input_path = args[args.len - 2];
        const output_path = args[args.len - 1];
        if (!std.mem.endsWith(u8, output_path, ".zaf")) {
            try stderr.writeAll("ZAF output must end in .zaf\n");
            return error.InvalidArguments;
        }
        const input = try readInput(init, allocator, input_path);
        var document = try parseInput(allocator, input_path, input);
        defer document.deinit();
        const encoded = try zbcif.zaf.encodeWithOptions(allocator, document, options);
        try writeOutput(init, output_path, encoded);
        return;
    }

    if (std.mem.eql(u8, args[1], "zaf-decode") and args.len == 4) {
        const input = try readInput(init, allocator, args[2]);
        var decoded = try zbcif.zaf.decode(allocator, input);
        defer decoded.deinit();
        const mmcif = try zbcif.zaf.writeMmcif(allocator, decoded);
        const output_path = if (std.mem.endsWith(u8, args[3], ".gz"))
            args[3][0 .. args[3].len - 3]
        else
            args[3];
        if (!std.mem.endsWith(u8, output_path, ".cif") and !std.mem.endsWith(u8, output_path, ".mmcif")) {
            try stderr.writeAll("decoded output must end in .cif, .mmcif, or one of those followed by .gz\n");
            return error.InvalidArguments;
        }
        const output = if (std.mem.endsWith(u8, args[3], ".gz"))
            try zbcif.compression.gzipAlloc(allocator, mmcif)
        else
            mmcif;
        try writeOutput(init, args[3], output);
        return;
    }

    if (std.mem.eql(u8, args[1], "zaf-inspect") and args.len == 3) {
        const input = try readInput(init, allocator, args[2]);
        var decoded = try zbcif.zaf.decode(allocator, input);
        defer decoded.deinit();
        var stdout_buffer: [4096]u8 = undefined;
        var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
        const stdout = &stdout_file_writer.interface;
        defer stdout.flush() catch {};
        try stdout.print(
            "format: ZAF v1\nprofile: af2-standard-aa\nshape: {s}\ncoordinate_predictor: {s}\nwire_preset: {s}\nbase_preset: {s}\nchains: {d}\nresidues: {d}\natoms: {d}\ncoordinate_scale: {d}\nplddt_scale: {d}\nomission_manifest: 0x{x}\nmetadata_bytes: {d}\n",
            .{
                @tagName(decoded.shape),
                @tagName(decoded.coordinate_predictor),
                @tagName(decoded.wire_preset),
                @tagName(decoded.base_preset),
                decoded.chains.len,
                decoded.residueCount(),
                decoded.atomCount(),
                zbcif.zaf_profile.pow10(decoded.coordinate_places).?,
                zbcif.zaf_profile.pow10(decoded.plddt_places).?,
                decoded.omissions,
                decoded.metadata_bcif.len,
            },
        );
        try printFeaturePolicy(stdout, decoded.omissions);
        return;
    }

    if (std.mem.eql(u8, args[1], "convert") and args.len == 4) {
        const input = try readInput(init, allocator, args[2]);
        var document = try parseInput(allocator, args[2], input);
        defer document.deinit();
        const output_without_gzip = if (std.mem.endsWith(u8, args[3], ".gz")) args[3][0 .. args[3].len - 3] else args[3];
        const encoded = if (std.mem.endsWith(u8, output_without_gzip, ".cif") or std.mem.endsWith(u8, output_without_gzip, ".mmcif"))
            try zbcif.mmcif_writer.encode(allocator, document)
        else if (std.mem.endsWith(u8, output_without_gzip, ".bcif"))
            try zbcif.bcif.encode(allocator, document)
        else {
            try stderr.writeAll("output must end in .cif, .mmcif, .bcif, or one of those followed by .gz\n");
            return error.InvalidArguments;
        };
        const output = if (std.mem.endsWith(u8, args[3], ".gz"))
            try zbcif.compression.gzipAlloc(allocator, encoded)
        else
            encoded;

        try writeOutput(init, args[3], output);
        return;
    }

    try usage(stderr);
    return error.InvalidArguments;
}

fn runZafArchiveShard(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stderr: *Io.Writer,
) !void {
    var jobs: usize = 0;
    var input_list_path: ?[]const u8 = null;
    var templates = true;
    var argument: usize = 2;
    while (argument + 1 < args.len) {
        if (std.mem.eql(u8, args[argument], "--jobs") and argument + 1 < args.len - 1) {
            if (jobs != 0) return error.DuplicateOption;
            jobs = std.fmt.parseInt(usize, args[argument + 1], 10) catch
                return error.InvalidArguments;
            if (jobs == 0) return error.InvalidArguments;
            argument += 2;
        } else if (std.mem.eql(u8, args[argument], "--input-list") and argument + 1 < args.len - 1) {
            if (input_list_path != null) return error.DuplicateOption;
            input_list_path = args[argument + 1];
            argument += 2;
        } else if (std.mem.eql(u8, args[argument], "--templates") and argument + 1 < args.len - 1) {
            if (std.mem.eql(u8, args[argument + 1], "auto"))
                templates = true
            else if (std.mem.eql(u8, args[argument + 1], "none"))
                templates = false
            else
                return error.InvalidArguments;
            argument += 2;
        } else {
            break;
        }
    }
    if (input_list_path == null or argument != args.len - 1) {
        try stderr.writeAll("zaf-archive-shard requires --input-list FILE and output.zafc\n");
        return error.InvalidArguments;
    }
    const output_path = args[argument];
    if (!std.mem.endsWith(u8, output_path, ".zafc")) {
        try stderr.writeAll("archive shard output must end in .zafc\n");
        return error.InvalidArguments;
    }
    try ensureOutputAbsent(init, output_path);

    const list = try Io.Dir.cwd().readFileAlloc(
        init.io,
        input_list_path.?,
        allocator,
        .limited(max_input_bytes),
    );
    defer allocator.free(list);
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(allocator);
    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |line_with_cr| {
        const line = std.mem.trimEnd(u8, line_with_cr, "\r");
        if (line.len != 0) try paths.append(allocator, line);
    }
    if (paths.items.len == 0) return error.EmptyShard;

    var result = try zbcif.zaf_batch.encodeArchiveShard(allocator, init.io, paths.items, .{
        .jobs = jobs,
        .templates = templates,
        // The transfer orchestrator verifies the persisted file. Avoid doing
        // the same full record reconstruction once here and again after I/O.
        .verify_full = false,
    });
    defer result.deinit();
    if (!result.succeeded()) {
        for (result.items) |item| {
            if (item.failure) |failure|
                try stderr.print("FAIL\t{s}\t{s}\n", .{ item.path, @errorName(failure) });
        }
        try stderr.print("archive shard failed: {d} of {d} inputs\n", .{
            result.failure_count,
            result.items.len,
        });
        // Keep the top-level error line after the buffered per-file details
        // even when stderr is redirected to a regular file.
        try stderr.flush();
        return error.ShardHasFailures;
    }
    try writeOutputPreserve(init, output_path, result.collection.?);
    try stderr.print(
        "record_count: {d}\ninput_bytes: {d}\nzaf_bytes: {d}\ncollection_bytes: {d}\nverification: pending-persisted-full\n",
        .{ result.items.len, result.input_bytes, result.zaf_bytes, result.collection.?.len },
    );
}

fn runZafCollect(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stderr: *Io.Writer,
) !void {
    if (args.len < 4) {
        try stderr.writeAll("zaf-collect requires pack, list, extract, unpack, or verify\n");
        return error.InvalidArguments;
    }
    const command = args[2];
    if (std.mem.eql(u8, command, "pack")) {
        var templates = true;
        var input_list_path: ?[]const u8 = null;
        var argument: usize = 3;
        while (argument < args.len and std.mem.startsWith(u8, args[argument], "--")) {
            if (std.mem.eql(u8, args[argument], "--templates") and argument + 1 < args.len) {
                if (std.mem.eql(u8, args[argument + 1], "auto"))
                    templates = true
                else if (std.mem.eql(u8, args[argument + 1], "none"))
                    templates = false
                else {
                    try stderr.writeAll("--templates must be auto or none\n");
                    return error.InvalidArguments;
                }
                argument += 2;
            } else if (std.mem.eql(u8, args[argument], "--input-list") and argument + 1 < args.len) {
                input_list_path = args[argument + 1];
                argument += 2;
            } else {
                try stderr.writeAll("unknown zaf-collect pack option\n");
                return error.InvalidArguments;
            }
        }
        if (argument >= args.len) return error.InvalidArguments;
        const output_path = args[argument];
        argument += 1;
        if (!std.mem.endsWith(u8, output_path, ".zafc")) {
            try stderr.writeAll("collection output must end in .zafc\n");
            return error.InvalidArguments;
        }
        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(allocator);
        var input_list: ?[]u8 = null;
        defer if (input_list) |list| allocator.free(list);
        for (args[argument..]) |path| try paths.append(allocator, path);
        if (input_list_path) |list_path| {
            const list = try Io.Dir.cwd().readFileAlloc(init.io, list_path, allocator, .limited(max_input_bytes));
            input_list = list;
            var lines = std.mem.splitScalar(u8, list, '\n');
            while (lines.next()) |line_with_cr| {
                const line = std.mem.trimEnd(u8, line_with_cr, "\r");
                if (line.len != 0) try paths.append(allocator, line);
            }
        }
        if (paths.items.len == 0) {
            try stderr.writeAll("zaf-collect pack requires at least one input\n");
            return error.InvalidArguments;
        }
        try ensureOutputAbsent(init, output_path);
        const inputs = try allocator.alloc(zbcif.zaf_collection.Input, paths.items.len);
        defer allocator.free(inputs);
        var loaded_inputs: usize = 0;
        defer for (inputs[0..loaded_inputs]) |input| allocator.free(input.bytes);
        var total_input_bytes: usize = 0;
        for (paths.items, 0..) |path, index| {
            const uncompressed_path = if (std.mem.endsWith(u8, path, ".zst")) path[0 .. path.len - 4] else path;
            if (!std.mem.endsWith(u8, uncompressed_path, ".zaf")) {
                try stderr.print("collection input must end in .zaf or .zaf.zst: {s}\n", .{path});
                return error.InvalidArguments;
            }
            const bytes = try readInput(init, allocator, path);
            errdefer allocator.free(bytes);
            total_input_bytes = std.math.add(usize, total_input_bytes, bytes.len) catch
                return error.InputTooLarge;
            if (total_input_bytes > max_input_bytes) return error.InputTooLarge;
            inputs[index] = .{ .bytes = bytes };
            loaded_inputs += 1;
        }
        const encoded = try zbcif.zaf_collection.pack(allocator, inputs, .{ .templates = templates });
        defer allocator.free(encoded);
        try writeOutputPreserve(init, output_path, encoded);
        var view = try zbcif.zaf_collection.open(allocator, encoded);
        defer view.deinit();
        const stats = try zbcif.zaf_collection.statistics(view);
        try stderr.print(
            "record_count: {d}\ntemplate_count: {d}\ntemplate_refs: {d}\ninline_categories: {d}\ninput_bytes: {d}\ncollection_bytes: {d}\n",
            .{ view.records.len, view.templates.len, stats.template_references, stats.inline_categories, total_input_bytes, encoded.len },
        );
        return;
    }

    if (std.mem.eql(u8, command, "list")) {
        if (args.len != 4 and !(args.len == 5 and std.mem.eql(u8, args[3], "--long")))
            return error.InvalidArguments;
        const path = args[args.len - 1];
        try rejectExternallyCompressedCollection(path);
        const file = try Io.Dir.cwd().openFile(init.io, path, .{});
        defer file.close(init.io);
        var view = try zbcif.zaf_collection_file.openFile(allocator, init.io, file);
        defer view.deinit();
        var stdout_buffer: [64 * 1024]u8 = undefined;
        var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
        const stdout = &stdout_file_writer.interface;
        defer stdout.flush() catch {};
        try stdout.print(
            "format: ZAF collection v1\ntemplate_count: {d}\nrecord_count: {d}\n",
            .{ view.templates.len, view.records.len },
        );
        for (view.records) |record| {
            if (args.len == 5)
                try stdout.print("{s}\t{s}\t0x{x}\t{d}\t{d}\t{d}\n", .{
                    record.id,
                    @tagName(record.wire_preset),
                    record.effective_omissions,
                    record.chains,
                    record.residues,
                    record.atoms,
                })
            else
                try stdout.print("{s}\n", .{record.id});
        }
        return;
    }

    if (std.mem.eql(u8, command, "extract") and args.len == 6) {
        try rejectExternallyCompressedCollection(args[3]);
        try ensureOutputAbsent(init, args[5]);
        const file = try Io.Dir.cwd().openFile(init.io, args[3], .{});
        defer file.close(init.io);
        var view = try zbcif.zaf_collection_file.openFile(allocator, init.io, file);
        defer view.deinit();
        const standalone = try view.extract(allocator, args[4]);
        defer allocator.free(standalone);
        try writeOutputPreserve(init, args[5], standalone);
        return;
    }

    if (std.mem.eql(u8, command, "unpack") and args.len == 5) {
        try rejectExternallyCompressedCollection(args[3]);
        try Io.Dir.cwd().createDir(init.io, args[4], .default_dir);
        errdefer Io.Dir.cwd().deleteTree(init.io, args[4]) catch {};
        const file = try Io.Dir.cwd().openFile(init.io, args[3], .{});
        defer file.close(init.io);
        var view = try zbcif.zaf_collection_file.openFile(allocator, init.io, file);
        defer view.deinit();
        for (view.records, 0..) |record, index| {
            const standalone = try view.extractIndex(allocator, index);
            defer allocator.free(standalone);
            const output_path = try std.fmt.allocPrint(allocator, "{s}/{s}.zaf", .{ args[4], record.id });
            defer allocator.free(output_path);
            try writeOutputPreserve(init, output_path, standalone);
        }
        return;
    }

    if (std.mem.eql(u8, command, "verify")) {
        const full = args.len == 5 and std.mem.eql(u8, args[3], "--full");
        if ((!full and args.len != 4) or (full and args.len != 5)) return error.InvalidArguments;
        const path = args[args.len - 1];
        try rejectExternallyCompressedCollection(path);
        const file = try Io.Dir.cwd().openFile(init.io, path, .{});
        defer file.close(init.io);
        var view = try zbcif.zaf_collection_file.openFile(allocator, init.io, file);
        defer view.deinit();
        if (full) try view.verifyFull(allocator);
        try stderr.print("verified records={d} templates={d} mode={s}\n", .{
            view.records.len,
            view.templates.len,
            if (full) "full" else "index",
        });
        return;
    }

    try stderr.writeAll("unknown zaf-collect command\n");
    return error.InvalidArguments;
}

fn runZafqEncode(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stderr: *Io.Writer,
) !void {
    if (args.len < 9) {
        try stderr.writeAll(
            "zafq-encode requires --preset, --coordinate-step, --accept-coordinate-loss, input, and output\n",
        );
        return error.InvalidArguments;
    }

    var preset: ?zbcif.zaf.Preset = null;
    var step: ?zbcif.zafq.DecimalStep = null;
    var step_text: ?[]const u8 = null;
    var accepted_loss = false;
    var argument: usize = 2;
    while (argument < args.len - 2) {
        const option = args[argument];
        if (std.mem.eql(u8, option, "--accept-coordinate-loss")) {
            if (accepted_loss) return error.DuplicateOption;
            accepted_loss = true;
            argument += 1;
            continue;
        }
        if (argument + 1 >= args.len - 2) return error.InvalidArguments;
        if (std.mem.eql(u8, option, "--preset")) {
            if (preset != null) return error.DuplicateOption;
            const parsed = std.meta.stringToEnum(zbcif.zaf.Preset, args[argument + 1]) orelse {
                try stderr.writeAll("preset must be archive, arena, or minimal\n");
                return error.InvalidArguments;
            };
            if (parsed == .custom) {
                try stderr.writeAll("custom is a wire preset and cannot be selected directly\n");
                return error.InvalidArguments;
            }
            preset = parsed;
        } else if (std.mem.eql(u8, option, "--coordinate-step")) {
            if (step != null) return error.DuplicateOption;
            step = zbcif.zafq.DecimalStep.parse(args[argument + 1]) catch {
                try stderr.writeAll("coordinate step must be a positive plain decimal no greater than 1 angstrom\n");
                return error.InvalidArguments;
            };
            step_text = args[argument + 1];
        } else {
            try stderr.print("unknown zafq-encode option: {s}\n", .{option});
            return error.InvalidArguments;
        }
        argument += 2;
    }
    if (argument != args.len - 2 or preset == null or step == null or !accepted_loss) {
        try stderr.writeAll(
            "zafq-encode requires one --preset, one --coordinate-step, and --accept-coordinate-loss\n",
        );
        return error.InvalidArguments;
    }

    const input_path = args[args.len - 2];
    const output_path = args[args.len - 1];
    if (!std.mem.endsWith(u8, output_path, ".zafq")) {
        try stderr.writeAll("ZAF-Q output must end in .zafq\n");
        return error.InvalidArguments;
    }
    const input = try readInput(init, allocator, input_path);
    var document = try parseInput(allocator, input_path, input);
    defer document.deinit();
    const encoded = try zbcif.zafq.encodeBounded(allocator, document, .{
        .step = step.?,
        .exact = .defaults(preset.?),
    });
    defer allocator.free(encoded);
    var verified = try zbcif.zafq.decode(allocator, encoded);
    defer verified.deinit();
    try writeOutput(init, output_path, encoded);
    try stderr.print(
        "overall_semantics=lossy codec=cartesian_grid_v1 step={s} atoms={d} changed_atoms={d} rmsd_angstrom={d:.6} max_axis_error_angstrom={d:.6} bytes={d}\n",
        .{
            step_text.?,
            verified.manifest.atomCount(),
            verified.manifest.changed_atom_count,
            verified.manifest.rmsdAngstrom(),
            verified.manifest.maxAxisErrorAngstrom(),
            encoded.len,
        },
    );
}

fn runZafqDecode(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stderr: *Io.Writer,
) !void {
    if (args.len != 4) {
        try stderr.writeAll("zafq-decode requires input.zafq and output.cif[.gz]\n");
        return error.InvalidArguments;
    }
    const input = try readInput(init, allocator, args[2]);
    var decoded = try zbcif.zafq.decode(allocator, input);
    defer decoded.deinit();
    const mmcif = try zbcif.zafq.writeMmcif(allocator, decoded);
    const output_path = if (std.mem.endsWith(u8, args[3], ".gz"))
        args[3][0 .. args[3].len - 3]
    else
        args[3];
    if (!std.mem.endsWith(u8, output_path, ".cif") and
        !std.mem.endsWith(u8, output_path, ".mmcif"))
    {
        try stderr.writeAll("decoded output must end in .cif, .mmcif, or one of those followed by .gz\n");
        return error.InvalidArguments;
    }
    const output = if (std.mem.endsWith(u8, args[3], ".gz"))
        try zbcif.compression.gzipAlloc(allocator, mmcif)
    else
        mmcif;
    try writeOutput(init, args[3], output);
}

fn runZafqInspect(
    init: std.process.Init,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stderr: *Io.Writer,
) !void {
    if (args.len != 3) {
        try stderr.writeAll("zafq-inspect requires input.zafq\n");
        return error.InvalidArguments;
    }
    const input = try readInput(init, allocator, args[2]);
    var decoded = try zbcif.zafq.decode(allocator, input);
    defer decoded.deinit();
    const step_text = try decoded.manifest.step.formatAlloc(allocator);
    var digest_hex: [64]u8 = undefined;
    encodeHexLower(&digest_hex, &decoded.manifest.source_coordinate_sha256);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_file_writer.interface;
    defer stdout.flush() catch {};
    try stdout.print(
        "format: ZAF-Q v1\noverall_semantics: lossy\ncoordinate_fidelity: bounded\ncoordinate_codec: cartesian_grid_v1\ncoordinate_step_angstrom: {s}\ntheoretical_max_axis_error_angstrom: {d:.6}\ntheoretical_max_atom_displacement_angstrom: {d:.6}\nobserved_rmsd_angstrom: {d:.6}\nobserved_max_axis_error_angstrom: {d:.6}\nobserved_max_atom_displacement_angstrom: {d:.6}\nsource_coordinate_sha256: {s}\nshape: {s}\nwire_preset: {s}\nbase_preset: {s}\nchains: {d}\nresidues: {d}\natoms: {d}\nchanged_components: {d}\nchanged_atoms: {d}\nomission_manifest: 0x{x}\n",
        .{
            step_text,
            decoded.manifest.theoreticalMaxAxisErrorAngstrom(),
            decoded.manifest.theoreticalMaxAtomDisplacementAngstrom(),
            decoded.manifest.rmsdAngstrom(),
            decoded.manifest.maxAxisErrorAngstrom(),
            decoded.manifest.maxAtomDisplacementAngstrom(),
            digest_hex,
            @tagName(decoded.inner.shape),
            @tagName(decoded.inner.wire_preset),
            @tagName(decoded.inner.base_preset),
            decoded.inner.chains.len,
            decoded.inner.residueCount(),
            decoded.inner.atomCount(),
            decoded.manifest.changed_component_count,
            decoded.manifest.changed_atom_count,
            decoded.inner.omissions,
        },
    );
    try printFeaturePolicy(stdout, decoded.inner.omissions);
}

fn rejectExternallyCompressedCollection(path: []const u8) !void {
    if (std.mem.endsWith(u8, path, ".zst") or std.mem.endsWith(u8, path, ".gz"))
        return error.ExternallyCompressedCollectionNotSeekable;
}

fn ensureOutputAbsent(init: std.process.Init, path: []const u8) !void {
    _ = Io.Dir.cwd().statFile(init.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    return error.OutputAlreadyExists;
}

fn readInput(init: std.process.Init, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const bytes = try Io.Dir.cwd().readFileAlloc(init.io, path, allocator, .limited(max_input_bytes));
    if (std.mem.endsWith(u8, path, ".gz")) {
        defer allocator.free(bytes);
        return zbcif.compression.gunzipAlloc(allocator, bytes);
    }
    if (std.mem.endsWith(u8, path, ".zst")) {
        defer allocator.free(bytes);
        return zbcif.compression.unzstdAlloc(allocator, bytes);
    }
    return bytes;
}

fn writeOutput(init: std.process.Init, path: []const u8, bytes: []const u8) !void {
    return writeOutputMode(init, path, bytes, false);
}

fn writeOutputPreserve(init: std.process.Init, path: []const u8, bytes: []const u8) !void {
    return writeOutputMode(init, path, bytes, true);
}

fn writeOutputMode(
    init: std.process.Init,
    path: []const u8,
    bytes: []const u8,
    preserve_destination: bool,
) !void {
    var nonce_bytes: [8]u8 = undefined;
    init.io.random(&nonce_bytes);
    const nonce = std.mem.readInt(u64, &nonce_bytes, .little);
    const temporary_path = try std.fmt.allocPrint(init.arena.allocator(), "{s}.tmp.{x}", .{ path, nonce });
    const cwd = Io.Dir.cwd();
    const file = try cwd.createFile(init.io, temporary_path, .{ .exclusive = true });
    errdefer cwd.deleteFile(init.io, temporary_path) catch {};
    {
        defer file.close(init.io);
        var file_buffer: [64 * 1024]u8 = undefined;
        var file_writer: Io.File.Writer = .init(file, init.io, &file_buffer);
        try file_writer.interface.writeAll(bytes);
        try file_writer.interface.flush();
        try file.sync(init.io);
    }
    if (preserve_destination)
        try cwd.renamePreserve(temporary_path, cwd, path, init.io)
    else
        try cwd.rename(temporary_path, cwd, path, init.io);
}

fn featureListMask(value: []const u8) ?u16 {
    var mask: u16 = 0;
    var groups = std.mem.splitScalar(u8, value, ',');
    while (groups.next()) |group| {
        const bit: u4 = if (std.mem.eql(u8, group, "identifiers"))
            0
        else if (std.mem.eql(u8, group, "cross-references"))
            1
        else if (std.mem.eql(u8, group, "optional-confidence") or
            std.mem.eql(u8, group, "global-confidence"))
            2
        else if (std.mem.eql(u8, group, "provenance"))
            3
        else if (std.mem.eql(u8, group, "citations"))
            4
        else if (std.mem.eql(u8, group, "software-protocol"))
            5
        else if (std.mem.eql(u8, group, "secondary-structure"))
            6
        else if (std.mem.eql(u8, group, "unknown-metadata"))
            7
        else if (std.mem.eql(u8, group, "structural-metadata"))
            8
        else
            return null;
        mask |= @as(u16, 1) << bit;
    }
    return mask;
}

fn printFeaturePolicy(writer: *Io.Writer, omissions: u16) !void {
    const groups = [_][]const u8{
        "identifiers",
        "cross-references",
        "optional-confidence",
        "provenance",
        "citations",
        "software-protocol",
        "secondary-structure",
        "unknown-metadata",
        "structural-metadata",
    };
    try writer.writeAll("omitted_groups:");
    for (groups, 0..) |group, bit| {
        if (omissions & (@as(u16, 1) << @intCast(bit)) != 0)
            try writer.print(" {s}", .{group});
    }
    try writer.writeAll("\nretained_optional_groups:");
    for (groups, 0..) |group, bit| {
        if (omissions & (@as(u16, 1) << @intCast(bit)) == 0)
            try writer.print(" {s}", .{group});
    }
    try writer.writeByte('\n');
}

fn encodeHexLower(output: []u8, input: []const u8) void {
    std.debug.assert(output.len == input.len * 2);
    const alphabet = "0123456789abcdef";
    for (input, 0..) |byte, index| {
        output[index * 2] = alphabet[byte >> 4];
        output[index * 2 + 1] = alphabet[byte & 0x0f];
    }
}

fn parseInput(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !zbcif.Document {
    const uncompressed_path = if (std.mem.endsWith(u8, path, ".gz"))
        path[0 .. path.len - 3]
    else if (std.mem.endsWith(u8, path, ".zst"))
        path[0 .. path.len - 4]
    else
        path;
    return if (std.mem.endsWith(u8, uncompressed_path, ".bcif"))
        zbcif.bcif_reader.parse(allocator, bytes)
    else
        zbcif.mmcif.parse(allocator, bytes);
}

fn usage(writer: *Io.Writer) !void {
    try writer.writeAll(
        \\usage:
        \\  zbcif inspect <input.{cif,bcif}[.gz|.zst]>
        \\  zbcif zaf-analyze <input.cif[.gz|.zst]>
        \\  zbcif zaf-coordinate-stream <raw|axis_delta|axis_delta2> <input.cif[.zst]> <output.bin>
        \\  zbcif zaf-encode --preset <archive|arena|minimal> [--shape <auto|general|monomer|homodimer|heterodimer>] [--keep group] [--drop group] <input> <output.zaf>
        \\  zbcif zaf-decode <input.zaf[.zst]> <output.cif[.gz]>
        \\  zbcif zaf-inspect <input.zaf[.zst]>
        \\  zbcif zafq-encode --preset <archive|arena|minimal> --coordinate-step <angstrom> --accept-coordinate-loss <input> <output.zafq>
        \\  zbcif zafq-decode <input.zafq[.zst]> <output.cif[.gz]>
        \\  zbcif zafq-inspect <input.zafq[.zst]>
        \\  zbcif zaf-collect pack [--templates auto|none] [--input-list FILE] <output.zafc> <input.zaf...>
        \\  zbcif zaf-collect list [--long] <collection.zafc>
        \\  zbcif zaf-collect extract <collection.zafc> <record-id> <output.zaf>
        \\  zbcif zaf-collect unpack <collection.zafc> <output-directory>
        \\  zbcif zaf-collect verify [--full] <collection.zafc>
        \\  zbcif zaf-archive-shard [--jobs N] --input-list FILE <output.zafc>
        \\  zbcif convert <input.{cif,bcif}[.gz]> <output.{cif,bcif}[.gz]>
        \\
    );
}
