const std = @import("std");
const Io = std.Io;
const flate = std.compress.flate;
pub const default_decompressed_limit: usize = 1024 * 1024 * 1024;

pub fn gzipAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var output: Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try output.ensureUnusedCapacity(64 * 1024);
    var history: [flate.max_window_len]u8 = undefined;
    var compressor = try flate.Compress.init(&output.writer, &history, .gzip, .best);
    try compressor.writer.writeAll(input);
    try compressor.finish();
    return output.toOwnedSlice();
}

pub fn gunzipAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    return gunzipAllocLimit(allocator, input, default_decompressed_limit);
}

const gzip_magic = [2]u8{ 0x1f, 0x8b };

pub fn gunzipAllocLimit(allocator: std.mem.Allocator, input: []const u8, limit: usize) ![]u8 {
    var source: Io.Reader = .fixed(input);
    var history: [flate.max_window_len]u8 = undefined;
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);

    while (true) {
        var decompressor: flate.Decompress = .init(&source, .gzip, &history);
        var crc = std.hash.Crc32.init();
        const member_start = output.items.len;

        var buffer: [64 * 1024]u8 = undefined;
        while (true) {
            const count = try decompressor.reader.readSliceShort(&buffer);
            if (count > limit -| output.items.len) return error.DecompressedTooLarge;
            crc.update(buffer[0..count]);
            try output.appendSlice(allocator, buffer[0..count]);
            if (count != buffer.len) break;
        }

        const meta = decompressor.container_metadata.gzip;
        if (crc.final() != meta.crc) return error.WrongGzipChecksum;
        if (@as(u32, @truncate(output.items.len - member_start)) != meta.count) return error.WrongGzipSize;

        const peeked = source.peek(gzip_magic.len) catch |err| switch (err) {
            error.EndOfStream => {
                if (source.bufferedLen() == 0) break;
                return error.TrailingGzipData;
            },
            error.ReadFailed => return error.ReadFailed,
        };
        if (!std.mem.eql(u8, peeked[0..gzip_magic.len], &gzip_magic)) {
            return error.TrailingGzipData;
        }
    }

    return output.toOwnedSlice(allocator);
}

pub fn unzstdAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    return unzstdAllocLimit(allocator, input, default_decompressed_limit);
}

pub fn unzstdAllocLimit(allocator: std.mem.Allocator, input: []const u8, limit: usize) ![]u8 {
    var source: Io.Reader = .fixed(input);
    const window = try allocator.alloc(
        u8,
        std.compress.zstd.default_window_len + std.compress.zstd.block_size_max,
    );
    defer allocator.free(window);
    var decompressor: std.compress.zstd.Decompress = .init(&source, window, .{});
    return readRemainingAlloc(allocator, &decompressor.reader, limit);
}

fn readRemainingAlloc(allocator: std.mem.Allocator, reader: *Io.Reader, limit: usize) ![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var buffer: [64 * 1024]u8 = undefined;
    while (true) {
        const count = try reader.readSliceShort(&buffer);
        if (count > limit -| output.items.len) return error.DecompressedTooLarge;
        try output.appendSlice(allocator, buffer[0..count]);
        if (count != buffer.len) break;
    }
    return output.toOwnedSlice(allocator);
}

test "gzip round trip" {
    const input = "BinaryCIF BinaryCIF BinaryCIF BinaryCIF";
    const compressed = try gzipAlloc(std.testing.allocator, input);
    defer std.testing.allocator.free(compressed);
    const restored = try gunzipAlloc(std.testing.allocator, compressed);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings(input, restored);
    try std.testing.expectError(
        error.DecompressedTooLarge,
        gunzipAllocLimit(std.testing.allocator, compressed, input.len - 1),
    );

    // Corrupted CRC32 must be rejected.
    var bad_crc = try std.testing.allocator.dupe(u8, compressed);
    defer std.testing.allocator.free(bad_crc);
    bad_crc[bad_crc.len - 8] ^= 0xff;
    try std.testing.expectError(error.WrongGzipChecksum, gunzipAlloc(std.testing.allocator, bad_crc));

    // Concatenated multi-member gzip must be decoded completely.
    const doubled = try std.mem.concat(std.testing.allocator, u8, &.{ compressed, compressed });
    defer std.testing.allocator.free(doubled);
    const restored2 = try gunzipAlloc(std.testing.allocator, doubled);
    defer std.testing.allocator.free(restored2);
    try std.testing.expectEqualStrings(input ++ input, restored2);
}

test "zstd decompression" {
    // RFC 8878 single-segment frame containing "hello" as a raw block.
    const compressed = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x05, 0x29, 0x00, 0x00, 'h', 'e', 'l', 'l', 'o' };
    const restored = try unzstdAlloc(std.testing.allocator, &compressed);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings("hello", restored);
    try std.testing.expectError(
        error.DecompressedTooLarge,
        unzstdAllocLimit(std.testing.allocator, &compressed, 4),
    );
}
