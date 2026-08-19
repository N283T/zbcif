const std = @import("std");

/// Minimal MessagePack encoder for the BinaryCIF container types.
pub const Encoder = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) Encoder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Encoder) void {
        self.bytes.deinit(self.allocator);
    }

    pub fn finish(self: *Encoder) std.mem.Allocator.Error![]u8 {
        return self.bytes.toOwnedSlice(self.allocator);
    }

    pub fn map(self: *Encoder, len: usize) !void {
        if (len <= 15) return self.byte(0x80 | @as(u8, @intCast(len)));
        if (len <= std.math.maxInt(u16)) {
            try self.byte(0xde);
            return self.beInt(u16, @intCast(len));
        }
        try self.byte(0xdf);
        try self.beInt(u32, @intCast(len));
    }

    pub fn array(self: *Encoder, len: usize) !void {
        if (len <= 15) return self.byte(0x90 | @as(u8, @intCast(len)));
        if (len <= std.math.maxInt(u16)) {
            try self.byte(0xdc);
            return self.beInt(u16, @intCast(len));
        }
        try self.byte(0xdd);
        try self.beInt(u32, @intCast(len));
    }

    pub fn string(self: *Encoder, value: []const u8) !void {
        try self.stringHeader(value.len);
        try self.bytes.appendSlice(self.allocator, value);
    }

    pub fn stringWithPrefix(self: *Encoder, prefix: []const u8, value: []const u8) !void {
        try self.stringHeader(prefix.len + value.len);
        try self.bytes.appendSlice(self.allocator, prefix);
        try self.bytes.appendSlice(self.allocator, value);
    }

    fn stringHeader(self: *Encoder, len: usize) !void {
        if (len <= 31) {
            try self.byte(0xa0 | @as(u8, @intCast(len)));
        } else if (len <= std.math.maxInt(u8)) {
            try self.byte(0xd9);
            try self.byte(@intCast(len));
        } else if (len <= std.math.maxInt(u16)) {
            try self.byte(0xda);
            try self.beInt(u16, @intCast(len));
        } else {
            try self.byte(0xdb);
            try self.beInt(u32, @intCast(len));
        }
    }

    pub fn binary(self: *Encoder, value: []const u8) !void {
        if (value.len <= std.math.maxInt(u8)) {
            try self.byte(0xc4);
            try self.byte(@intCast(value.len));
        } else if (value.len <= std.math.maxInt(u16)) {
            try self.byte(0xc5);
            try self.beInt(u16, @intCast(value.len));
        } else {
            try self.byte(0xc6);
            try self.beInt(u32, @intCast(value.len));
        }
        try self.bytes.appendSlice(self.allocator, value);
    }

    pub fn uint(self: *Encoder, value: usize) !void {
        if (value <= 127) return self.byte(@intCast(value));
        if (value <= std.math.maxInt(u8)) {
            try self.byte(0xcc);
            return self.byte(@intCast(value));
        }
        if (value <= std.math.maxInt(u16)) {
            try self.byte(0xcd);
            return self.beInt(u16, @intCast(value));
        }
        if (value <= std.math.maxInt(u32)) {
            try self.byte(0xce);
            return self.beInt(u32, @intCast(value));
        }
        try self.byte(0xcf);
        try self.beInt(u64, @intCast(value));
    }

    pub fn sint(self: *Encoder, value: i64) !void {
        if (value >= 0) return self.uint(@intCast(value));
        if (value >= -32) return self.byte(@bitCast(@as(i8, @intCast(value))));
        if (value >= std.math.minInt(i8)) {
            try self.byte(0xd0);
            return self.byte(@bitCast(@as(i8, @intCast(value))));
        }
        if (value >= std.math.minInt(i16)) {
            try self.byte(0xd1);
            return self.beInt(i16, @intCast(value));
        }
        if (value >= std.math.minInt(i32)) {
            try self.byte(0xd2);
            return self.beInt(i32, @intCast(value));
        }
        try self.byte(0xd3);
        try self.beInt(i64, value);
    }

    pub fn boolean(self: *Encoder, value: bool) !void {
        try self.byte(if (value) 0xc3 else 0xc2);
    }

    fn byte(self: *Encoder, value: u8) !void {
        try self.bytes.append(self.allocator, value);
    }

    fn beInt(self: *Encoder, comptime T: type, value: T) !void {
        var buffer: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buffer, value, .big);
        try self.bytes.appendSlice(self.allocator, &buffer);
    }
};
