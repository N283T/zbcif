const std = @import("std");
const Io = std.Io;
const flate = std.compress.flate;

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
    var source: Io.Reader = .fixed(input);
    var history: [flate.max_window_len]u8 = undefined;
    var decompressor: flate.Decompress = .init(&source, .gzip, &history);
    var output: Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    _ = try decompressor.reader.streamRemaining(&output.writer);
    return output.toOwnedSlice();
}

pub fn unzstdAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var source: Io.Reader = .fixed(input);
    var decompressor: std.compress.zstd.Decompress = .init(&source, &.{}, .{});
    var output: Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    _ = try decompressor.reader.streamRemaining(&output.writer);
    return output.toOwnedSlice();
}

test "gzip round trip" {
    const input = "BinaryCIF BinaryCIF BinaryCIF BinaryCIF";
    const compressed = try gzipAlloc(std.testing.allocator, input);
    defer std.testing.allocator.free(compressed);
    const restored = try gunzipAlloc(std.testing.allocator, compressed);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings(input, restored);
}

test "zstd decompression" {
    // RFC 8878 single-segment frame containing "hello" as a raw block.
    const compressed = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd, 0x20, 0x05, 0x29, 0x00, 0x00, 'h', 'e', 'l', 'l', 'o' };
    const restored = try unzstdAlloc(std.testing.allocator, &compressed);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings("hello", restored);
}
