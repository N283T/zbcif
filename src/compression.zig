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

test "gzip round trip" {
    const input = "BinaryCIF BinaryCIF BinaryCIF BinaryCIF";
    const compressed = try gzipAlloc(std.testing.allocator, input);
    defer std.testing.allocator.free(compressed);
    const restored = try gunzipAlloc(std.testing.allocator, compressed);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings(input, restored);
}
