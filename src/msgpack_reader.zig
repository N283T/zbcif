const std = @import("std");

pub const Error = error{
    InvalidMessagePack,
    UnexpectedEndOfInput,
    UnsupportedMessagePackType,
    TrailingData,
};

pub const Pair = struct {
    key: Value,
    value: Value,
};

/// A deliberately small MessagePack value model covering all value types used
/// by BinaryCIF. Strings and binary blobs borrow from the input; arrays and
/// maps are allocated by the reader's allocator.
pub const Value = union(enum) {
    nil,
    boolean: bool,
    integer: i64,
    unsigned: u64,
    float: f64,
    string: []const u8,
    binary: []const u8,
    array: []const Value,
    map: []const Pair,

    pub fn field(self: Value, name: []const u8) ?Value {
        const pairs = switch (self) {
            .map => |map| map,
            else => return null,
        };
        for (pairs) |pair| {
            const key = switch (pair.key) {
                .string => |key| key,
                // Some BinaryCIF producers (notably python-ihm with
                // msgpack's use_bin_type/storeStringsAsBytes modes) encode
                // schema keys as MessagePack bin values rather than str.
                .binary => |key| key,
                else => continue,
            };
            if (std.mem.eql(u8, key, name)) return pair.value;
        }
        return null;
    }

    /// Free array/map storage recursively. Borrowed string and binary payloads
    /// are never freed. This is unnecessary when Reader uses an arena.
    pub fn deinit(self: Value, allocator: std.mem.Allocator) void {
        switch (self) {
            .array => |values| {
                for (values) |value| value.deinit(allocator);
                allocator.free(values);
            },
            .map => |pairs| {
                for (pairs) |pair| {
                    pair.key.deinit(allocator);
                    pair.value.deinit(allocator);
                }
                allocator.free(pairs);
            },
            else => {},
        }
    }
};

pub const Reader = struct {
    allocator: std.mem.Allocator,
    input: []const u8,
    position: usize = 0,
    max_container_items: usize = 1_000_000,
    max_depth: usize = 64,
    container_items: usize = 0,

    pub fn init(allocator: std.mem.Allocator, input: []const u8) Reader {
        return .{ .allocator = allocator, .input = input };
    }

    pub fn initWithLimits(
        allocator: std.mem.Allocator,
        input: []const u8,
        max_container_items: usize,
        max_depth: usize,
    ) Reader {
        return .{
            .allocator = allocator,
            .input = input,
            .max_container_items = max_container_items,
            .max_depth = max_depth,
        };
    }

    /// Read exactly one MessagePack value and reject trailing bytes.
    pub fn read(self: *Reader) (Error || std.mem.Allocator.Error)!Value {
        const value = try self.readValue(0);
        if (self.position != self.input.len) {
            value.deinit(self.allocator);
            return error.TrailingData;
        }
        return value;
    }

    fn readValue(self: *Reader, depth: usize) (Error || std.mem.Allocator.Error)!Value {
        if (depth > self.max_depth) return error.InvalidMessagePack;
        const marker = try self.byte();
        if (marker <= 0x7f) return .{ .unsigned = marker };
        if (marker >= 0x80 and marker <= 0x8f) return self.readMap(marker & 0x0f, depth + 1);
        if (marker >= 0x90 and marker <= 0x9f) return self.readArray(marker & 0x0f, depth + 1);
        if (marker >= 0xa0 and marker <= 0xbf) return .{ .string = try self.bytes(marker & 0x1f) };
        if (marker >= 0xe0) return .{ .integer = @as(i8, @bitCast(marker)) };

        return switch (marker) {
            0xc0 => .nil,
            0xc2 => .{ .boolean = false },
            0xc3 => .{ .boolean = true },
            0xc4 => .{ .binary = try self.bytes(try self.byte()) },
            0xc5 => .{ .binary = try self.bytes(try self.big(u16)) },
            0xc6 => .{ .binary = try self.bytes(try self.length32()) },
            0xca => .{ .float = @as(f64, @floatCast(@as(f32, @bitCast(try self.big(u32))))) },
            0xcb => .{ .float = @bitCast(try self.big(u64)) },
            0xcc => .{ .unsigned = try self.byte() },
            0xcd => .{ .unsigned = try self.big(u16) },
            0xce => .{ .unsigned = try self.big(u32) },
            0xcf => .{ .unsigned = try self.big(u64) },
            0xd0 => .{ .integer = @as(i8, @bitCast(try self.byte())) },
            0xd1 => .{ .integer = @as(i16, @bitCast(try self.big(u16))) },
            0xd2 => .{ .integer = @as(i32, @bitCast(try self.big(u32))) },
            0xd3 => .{ .integer = @bitCast(try self.big(u64)) },
            0xd9 => .{ .string = try self.bytes(try self.byte()) },
            0xda => .{ .string = try self.bytes(try self.big(u16)) },
            0xdb => .{ .string = try self.bytes(try self.length32()) },
            0xdc => self.readArray(try self.big(u16), depth + 1),
            0xdd => self.readArray(try self.length32(), depth + 1),
            0xde => self.readMap(try self.big(u16), depth + 1),
            0xdf => self.readMap(try self.length32(), depth + 1),
            else => error.UnsupportedMessagePackType,
        };
    }

    fn readArray(self: *Reader, length: usize, depth: usize) !Value {
        try self.reserveContainerItems(length);
        const values = try self.allocator.alloc(Value, length);
        var initialized: usize = 0;
        errdefer {
            for (values[0..initialized]) |value| value.deinit(self.allocator);
            self.allocator.free(values);
        }
        while (initialized < length) : (initialized += 1) values[initialized] = try self.readValue(depth);
        return .{ .array = values };
    }

    fn readMap(self: *Reader, length: usize, depth: usize) !Value {
        try self.reserveContainerItems(length);
        const pairs = try self.allocator.alloc(Pair, length);
        var initialized: usize = 0;
        errdefer {
            for (pairs[0..initialized]) |pair| {
                pair.key.deinit(self.allocator);
                pair.value.deinit(self.allocator);
            }
            self.allocator.free(pairs);
        }
        while (initialized < length) : (initialized += 1) {
            const key = try self.readValue(depth);
            const value = self.readValue(depth) catch |err| {
                key.deinit(self.allocator);
                return err;
            };
            pairs[initialized] = .{ .key = key, .value = value };
        }
        return .{ .map = pairs };
    }

    fn byte(self: *Reader) Error!u8 {
        if (self.position == self.input.len) return error.UnexpectedEndOfInput;
        defer self.position += 1;
        return self.input[self.position];
    }

    fn bytes(self: *Reader, length: usize) Error![]const u8 {
        if (length > self.input.len -| self.position) return error.UnexpectedEndOfInput;
        defer self.position += length;
        return self.input[self.position..][0..length];
    }

    fn big(self: *Reader, comptime T: type) Error!T {
        const raw = try self.bytes(@sizeOf(T));
        return std.mem.readInt(T, raw[0..@sizeOf(T)], .big);
    }

    fn length32(self: *Reader) Error!usize {
        return std.math.cast(usize, try self.big(u32)) orelse error.InvalidMessagePack;
    }

    fn reserveContainerItems(self: *Reader, length: usize) Error!void {
        self.container_items = std.math.add(usize, self.container_items, length) catch
            return error.InvalidMessagePack;
        if (self.container_items > self.max_container_items) return error.InvalidMessagePack;
    }
};

test "reads the MessagePack subset used by BinaryCIF" {
    // { "x": [true, -2, bin(2)] }
    const input = [_]u8{ 0x81, 0xa1, 'x', 0x93, 0xc3, 0xfe, 0xc4, 0x02, 1, 2 };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var reader = Reader.init(arena.allocator(), &input);
    const root = try reader.read();
    const values = root.field("x").?.array;
    try std.testing.expect(values[0].boolean);
    try std.testing.expectEqual(@as(i64, -2), values[1].integer);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, values[2].binary);
}

test "rejects truncated and trailing input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var truncated = Reader.init(arena.allocator(), &.{ 0xd9, 2, 'a' });
    try std.testing.expectError(error.UnexpectedEndOfInput, truncated.read());
    var trailing = Reader.init(arena.allocator(), &.{ 0xc0, 0xc0 });
    try std.testing.expectError(error.TrailingData, trailing.read());
}

test "looks up MessagePack binary map keys used by python-ihm" {
    // { bin("version"): bin("0.19") }
    const input = [_]u8{ 0x81, 0xc4, 0x07, 'v', 'e', 'r', 's', 'i', 'o', 'n', 0xc4, 0x04, '0', '.', '1', '9' };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var reader = Reader.init(arena.allocator(), &input);
    const root = try reader.read();
    try std.testing.expectEqualStrings("0.19", root.field("version").?.binary);
}

test "container lengths and nesting are bounded before allocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const huge_array = [_]u8{ 0xdd, 0xff, 0xff, 0xff, 0xff };
    var items = Reader.initWithLimits(arena.allocator(), &huge_array, 16, 8);
    try std.testing.expectError(error.InvalidMessagePack, items.read());

    const nested = [_]u8{ 0x91, 0x91, 0x91, 0xc0 };
    var depth = Reader.initWithLimits(arena.allocator(), &nested, 16, 1);
    try std.testing.expectError(error.InvalidMessagePack, depth.read());
}
