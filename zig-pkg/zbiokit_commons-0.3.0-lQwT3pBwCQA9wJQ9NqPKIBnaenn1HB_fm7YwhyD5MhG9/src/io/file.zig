//! Cross-platform read-only file mapping and single-read whole-file I/O.
//!
//! Provenance:
//! - Base: zsasa/src/mmap_reader.zig @ 5802283 + zsasa/src/input_io.zig @ 5802283.
//! - Native OS module (POSIX mmap / Windows heap read with stat-size divergence fix).

const std = @import("std");
const builtin = @import("builtin");

pub const is_windows = builtin.target.os.tag == .windows;

pub const InputIoMode = enum {
    auto,
    mmap,
    read,

    pub fn parse(value: []const u8) ?InputIoMode {
        if (std.mem.eql(u8, value, "auto")) return .auto;
        if (std.mem.eql(u8, value, "mmap")) return .mmap;
        if (std.mem.eql(u8, value, "read")) return .read;
        return null;
    }

    pub fn resolve(self: InputIoMode, auto_mode: InputIoMode) InputIoMode {
        std.debug.assert(auto_mode != .auto);
        return if (self == .auto) auto_mode else self;
    }
};

pub const MappedFile = struct {
    data: if (is_windows) []const u8 else []align(std.heap.page_size_min) const u8,
    allocator: if (is_windows) std.mem.Allocator else void,

    pub fn deinit(self: MappedFile) void {
        if (self.data.len == 0) return;
        if (is_windows) {
            self.allocator.free(self.data);
        } else {
            std.posix.munmap(@alignCast(self.data));
        }
    }
};

pub fn mmapFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !MappedFile {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    const stat = try file.stat(io);
    const size: usize = std.math.cast(usize, stat.size) orelse return error.FileTooBig;
    if (size == 0) return .{ .data = &.{}, .allocator = if (is_windows) allocator else {} };

    if (is_windows) {
        var read_buf: [65536]u8 = undefined;
        var r = file.reader(io, &read_buf);
        const data = try r.interface.allocRemaining(allocator, .unlimited);
        return .{ .data = data, .allocator = allocator };
    } else {
        const mapped = try std.posix.mmap(
            null,
            size,
            .{ .READ = true },
            .{ .TYPE = .PRIVATE },
            file.handle,
            0,
        );
        return .{ .data = mapped, .allocator = {} };
    }
}

pub fn readFileOnce(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    if (!is_windows) sized: {
        const stat = file.stat(io) catch break :sized;
        const size = std.math.cast(usize, stat.size) orelse return error.FileTooBig;
        const buf = try allocator.alloc(u8, size + 1);
        const n = file.readPositionalAll(io, buf, 0) catch {
            allocator.free(buf);
            break :sized;
        };
        if (n > size) {
            allocator.free(buf);
            break :sized;
        }
        if (allocator.resize(buf, n)) return buf[0..n];
        defer allocator.free(buf);
        return allocator.dupe(u8, buf[0..n]);
    }

    var read_buf: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    return reader.interface.allocRemaining(allocator, .unlimited);
}

test "mmapFile and readFileOnce return identical bytes" {
    const alloc = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "sample.txt", .data = "ATOM 1 N MET\n" });
    const path = try tmp_dir.dir.realPathFileAlloc(std.testing.io, "sample.txt", alloc);
    defer alloc.free(path);

    const mapped = try mmapFile(alloc, std.testing.io, path);
    defer mapped.deinit();
    const once = try readFileOnce(alloc, std.testing.io, path);
    defer alloc.free(once);

    try std.testing.expectEqualStrings("ATOM 1 N MET\n", mapped.data);
    try std.testing.expectEqualSlices(u8, mapped.data, once);
}
