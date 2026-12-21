//! Generic stack-allocated fixed-capacity ASCII/UTF-8 string for atom/residue/chain IDs.
//!
//! Provenance:
//! - Merged from ztraj/src/types.zig @ 6a9780c, zhyd/src/model/fixed_string.zig @ 8d5b537,
//!   zsasa/src/types.zig @ 5802283, and zpocket/src/types.zig @ 05e269b.

const std = @import("std");

pub fn FixedString(comptime N: u8) type {
    comptime {
        if (N == 0) @compileError("FixedString capacity must be > 0");
    }

    return struct {
        const Self = @This();

        data: [N]u8 = @splat(0),
        len: u8 = 0,

        pub const empty: Self = .{};

        pub fn fromSlice(s: []const u8) Self {
            var result: Self = .{};
            const copy_len: u8 = @intCast(@min(s.len, N));
            @memcpy(result.data[0..copy_len], s[0..copy_len]);
            result.len = copy_len;
            return result;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.data[0..self.len];
        }

        pub fn eql(self: *const Self, other: *const Self) bool {
            return self.len == other.len and std.mem.eql(u8, self.slice(), other.slice());
        }

        pub fn eqlSlice(self: *const Self, s: []const u8) bool {
            return self.len == s.len and std.mem.eql(u8, self.slice(), s);
        }

        /// Support `{f}` formatting in Zig 0.15+.
        pub fn format(self: Self, writer: anytype) !void {
            try writer.writeAll(self.data[0..self.len]);
        }
    };
}

pub const FixedString4 = FixedString(4);
pub const FixedString5 = FixedString(5);

test "FixedString4 and FixedString5" {
    const a = FixedString4.fromSlice("CA");
    try std.testing.expect(a.eqlSlice("CA"));
    const b = FixedString5.fromSlice("LONGNAME");
    try std.testing.expectEqualStrings("LONGN", b.slice());
}
