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

pub fn gunzipAllocLimit(allocator: std.mem.Allocator, input: []const u8, limit: usize) ![]u8 {
    var source: Io.Reader = .fixed(input);
    var history: [flate.max_window_len]u8 = undefined;
    var decompressor: flate.Decompress = .init(&source, .gzip, &history);
    return readRemainingAlloc(allocator, &decompressor.reader, limit);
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
