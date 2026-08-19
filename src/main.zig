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
    else
        bytes;
}

fn parseInput(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !zbcif.Document {
    const without_gzip = if (std.mem.endsWith(u8, path, ".gz")) path[0 .. path.len - 3] else path;
    return if (std.mem.endsWith(u8, without_gzip, ".bcif"))
        zbcif.bcif_reader.parse(allocator, bytes)
    else
        zbcif.mmcif.parse(allocator, bytes);
}

fn usage(writer: *Io.Writer) !void {
    try writer.writeAll(
        \\usage:
        \\  zbcif inspect <input.cif>
        \\  zbcif convert <input.{cif,bcif}[.gz]> <output.{cif,bcif}[.gz]>
        \\
    );
}
