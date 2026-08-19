const std = @import("std");
const Io = std.Io;
const zbcif = @import("zbcif");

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
    var stderr_file_writer: Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);
    const stderr = &stderr_file_writer.interface;
    defer stderr.flush() catch {};

    if (args.len < 2) {
        try usage(stderr);
        return error.InvalidArguments;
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

        var stdout_buffer: [4096]u8 = undefined;
        var stdout_file_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
        const stdout = &stdout_file_writer.interface;
        defer stdout.flush() catch {};
        try stdout.print(
            "eligible: {s}\nchains: {d}\nresidues: {d}\natoms: {d}\ncoordinate_scale: {d}\nscaled_coordinate_range: {d}..{d}\ncoordinate_varint_raw_bytes: {d}\ncoordinate_varint_axis_delta_bytes: {d}\ncoordinate_varint_axis_delta2_bytes: {d}\ncoordinate_varint_residue_delta_bytes: {d}\n",
            .{
                if (report.eligible()) "yes" else "no",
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
        const file = try Io.Dir.cwd().createFile(init.io, args[4], .{});
        defer file.close(init.io);
        var file_buffer: [64 * 1024]u8 = undefined;
        var file_writer: Io.File.Writer = .init(file, init.io, &file_buffer);
        try file_writer.interface.writeAll(encoded.bytes);
        try file_writer.interface.flush();
        try stderr.print("atoms={d} scale={d} bytes={d}\n", .{
            encoded.atom_count, encoded.scale, encoded.bytes.len,
        });
        return;
    }

    if (std.mem.eql(u8, args[1], "zaf-encode") and args.len == 6 and
        std.mem.eql(u8, args[2], "--preset") and std.mem.eql(u8, args[3], "minimal"))
    {
        if (!std.mem.endsWith(u8, args[5], ".zaf")) {
            try stderr.writeAll("minimal ZAF output must end in .zaf\n");
            return error.InvalidArguments;
        }
        const input = try readInput(init, allocator, args[4]);
        var document = try parseInput(allocator, args[4], input);
        defer document.deinit();
        const encoded = try zbcif.zaf.encodeMinimal(allocator, document);
        try writeOutput(init, args[5], encoded);
        return;
    }

    if (std.mem.eql(u8, args[1], "zaf-decode") and args.len == 4) {
        const input = try readInput(init, allocator, args[2]);
        var decoded = try zbcif.zaf.decode(allocator, input);
        defer decoded.deinit();
        const mmcif = try zbcif.zaf.writeMinimalMmcif(allocator, decoded);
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
            "format: ZAF v1\nprofile: af2-standard-aa\npreset: minimal\nchains: {d}\nresidues: {d}\natoms: {d}\ncoordinate_scale: {d}\nplddt_scale: {d}\nomission_manifest: 0x{x}\n",
            .{
                decoded.chains.len,
                decoded.residueCount(),
                decoded.atomCount(),
                zbcif.zaf_profile.pow10(decoded.coordinate_places).?,
                zbcif.zaf_profile.pow10(decoded.plddt_places).?,
                decoded.omissions,
            },
        );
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

        const file = try Io.Dir.cwd().createFile(init.io, args[3], .{});
        defer file.close(init.io);
        var file_buffer: [64 * 1024]u8 = undefined;
        var file_writer: Io.File.Writer = .init(file, init.io, &file_buffer);
        try file_writer.interface.writeAll(output);
        try file_writer.interface.flush();
        return;
    }

    try usage(stderr);
    return error.InvalidArguments;
}

fn readInput(init: std.process.Init, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const bytes = try Io.Dir.cwd().readFileAlloc(init.io, path, allocator, .limited(std.math.maxInt(usize)));
    return if (std.mem.endsWith(u8, path, ".gz"))
        zbcif.compression.gunzipAlloc(allocator, bytes)
    else if (std.mem.endsWith(u8, path, ".zst"))
        zbcif.compression.unzstdAlloc(allocator, bytes)
    else
        bytes;
}

fn writeOutput(init: std.process.Init, path: []const u8, bytes: []const u8) !void {
    const file = try Io.Dir.cwd().createFile(init.io, path, .{});
    defer file.close(init.io);
    var file_buffer: [64 * 1024]u8 = undefined;
    var file_writer: Io.File.Writer = .init(file, init.io, &file_buffer);
    try file_writer.interface.writeAll(bytes);
    try file_writer.interface.flush();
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
        \\  zbcif zaf-encode --preset minimal <input.cif[.zst]> <output.zaf>
        \\  zbcif zaf-decode <input.zaf[.zst]> <output.cif[.gz]>
        \\  zbcif zaf-inspect <input.zaf[.zst]>
        \\  zbcif convert <input.{cif,bcif}[.gz]> <output.{cif,bcif}[.gz]>
        \\
    );
}
