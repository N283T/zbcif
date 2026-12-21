//! Provenance: evolved from zdepict/src/bcif.zig @ e76fab3 and hardened with
//! zbcif/src/msgpack_reader.zig + zbcif/src/bcif_reader.zig @ e9ef60f.
//!
//! Lazy, compact, WASM-safe column-level BinaryCIF reader.
//!
//! Unlike `decode.parse` (which materializes every category into decimal text
//! strings), `column.Container` unpacks only the MessagePack skeleton and
//! decodes only the specific columns requested by the caller. Scaled numbers
//! (`FixedPoint`, `IntervalQuantization`) and dictionary strings (`StringArray`)
//! stay compact (4 bytes/row) and are resolved per row on demand.

const std = @import("std");
const msgpack = @import("msgpack.zig");

const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error || error{BadBinaryCif};

pub const max_rows: usize = 1 << 28;
pub const max_encoding_depth: usize = 16;

/// Fast magic check: whether `source` looks like a BinaryCIF MessagePack map.
/// mmCIF text and PDB files never start with a MessagePack map marker.
pub fn looksLike(source: []const u8) bool {
    if (source.len < 16) return false;
    const first = source[0];
    const is_map = (first >= 0x80 and first <= 0x8f) or first == 0xde or first == 0xdf;
    return is_map and std.mem.indexOf(u8, source[0..@min(source.len, 256)], "dataBlocks") != null;
}

/// A column decoded as far as needed for compact random access.
pub const Decoded = union(enum) {
    /// Not unpacked, and not owned.
    bytes: []const u8,
    ints: []i32,
    floats: []f64,
    floats32: []f32,
    /// `ints[row] / factor`.
    fixed: struct { ints: []i32, factor: f64 },
    /// `lo + delta * ints[row]`.
    quantized: struct { ints: []i32, lo: f64, delta: f64 },
    strings: Strings,

    pub const Strings = struct {
        indices: []i32,
        /// Byte offsets into `text` (already converted from UTF-16 code units if `text` is non-ASCII).
        offsets: []i32,
        /// Slice borrowing the input bytes.
        text: []const u8,

        /// Negative index is how some writers mark an absent value.
        pub fn at(self: Strings, row: usize) []const u8 {
            const index = self.indices[row];
            if (index < 0 or @as(usize, @intCast(index)) + 1 >= self.offsets.len) return "";
            const from: usize = @intCast(self.offsets[@intCast(index)]);
            const to: usize = @intCast(self.offsets[@intCast(index + 1)]);
            return self.text[from..to];
        }
    };

    pub fn rows(self: Decoded) usize {
        return switch (self) {
            .bytes => 0,
            .ints => |v| v.len,
            .floats => |v| v.len,
            .floats32 => |v| v.len,
            .fixed => |v| v.ints.len,
            .quantized => |v| v.ints.len,
            .strings => |v| v.indices.len,
        };
    }

    pub fn real(self: Decoded, row: usize) ?f64 {
        return switch (self) {
            .floats => |v| v[row],
            .floats32 => |v| v[row],
            .fixed => |v| @as(f64, @floatFromInt(v.ints[row])) / v.factor,
            .quantized => |v| v.lo + v.delta * @as(f64, @floatFromInt(v.ints[row])),
            else => null,
        };
    }

    pub fn free(self: Decoded, work: Allocator) void {
        switch (self) {
            .bytes => {},
            .ints => |v| work.free(v),
            .floats => |v| work.free(v),
            .floats32 => |v| work.free(v),
            .fixed => |v| work.free(v.ints),
            .quantized => |v| work.free(v.ints),
            .strings => |v| {
                work.free(v.indices);
                work.free(v.offsets);
            },
        }
    }

    /// Move buffers from `work` into `scratch` (typically an arena) and free `work`.
    pub fn kept(self: Decoded, work: Allocator, scratch: Allocator) Allocator.Error!Decoded {
        defer self.free(work);
        return switch (self) {
            .bytes => self,
            .ints => |v| .{ .ints = try scratch.dupe(i32, v) },
            .floats => |v| .{ .floats = try scratch.dupe(f64, v) },
            .floats32 => |v| .{ .floats32 = try scratch.dupe(f32, v) },
            .fixed => |v| .{ .fixed = .{ .ints = try scratch.dupe(i32, v.ints), .factor = v.factor } },
            .quantized => |v| .{ .quantized = .{ .ints = try scratch.dupe(i32, v.ints), .lo = v.lo, .delta = v.delta } },
            .strings => |v| .{ .strings = .{
                .indices = try scratch.dupe(i32, v.indices),
                .offsets = try scratch.dupe(i32, v.offsets),
                .text = v.text,
            } },
        };
    }
};

/// One decoded column, readable by row with automatic numeric/string coercion.
pub const Column = struct {
    data: Decoded = .{ .bytes = "" },
    mask: ?[]i32 = null,
    scratch: Allocator,

    pub fn present(self: *const Column, row: usize) bool {
        if (self.mask) |mask| {
            if (row < mask.len and mask[row] != 0) return false;
        }
        return row < self.data.rows();
    }

    pub fn float(self: *const Column, row: usize) ?f32 {
        const v = self.float64(row) orelse return null;
        return @floatCast(v);
    }

    pub fn float64(self: *const Column, row: usize) ?f64 {
        if (!self.present(row)) return null;
        return switch (self.data) {
            .ints => |v| @floatFromInt(v[row]),
            .strings => |v| std.fmt.parseFloat(f64, v.at(row)) catch null,
            .bytes => null,
            else => self.data.real(row),
        };
    }

    pub fn int(self: *const Column, row: usize) ?i32 {
        if (!self.present(row)) return null;
        return switch (self.data) {
            .ints => |v| v[row],
            .strings => |v| std.fmt.parseInt(i32, v.at(row), 10) catch null,
            .bytes => null,
            else => {
                const value = self.data.real(row).?;
                return if (std.math.isFinite(value) and @abs(value) < 2e9) @intFromFloat(value) else null;
            },
        };
    }

    /// Text of the value. Numeric columns are formatted into `scratch`.
    pub fn str(self: *const Column, row: usize) Allocator.Error!?[]const u8 {
        if (!self.present(row)) return null;
        return switch (self.data) {
            .strings => |v| v.at(row),
            .ints => |v| try std.fmt.allocPrint(self.scratch, "{d}", .{v[row]}),
            .bytes => null,
            else => try std.fmt.allocPrint(self.scratch, "{d}", .{self.data.real(row).?}),
        };
    }
};

pub const Category = struct {
    value: msgpack.Value,
    rows: usize,
    scratch: Allocator,
    /// Temporary allocator for intermediate decode steps before moving the final
    /// buffer into `scratch`. Pass an arena-backed `scratch` + GPA `work` to avoid
    /// retaining intermediate steps in the arena.
    work: Allocator,

    pub fn column(self: Category, name: []const u8) Error!Column {
        var out: Column = .{ .scratch = self.scratch };
        const columns = self.value.field("columns") orelse return out;
        if (columns != .array) return error.BadBinaryCif;
        for (columns.array) |candidate| {
            const col_name = (candidate.field("name") orelse continue).text() orelse continue;
            if (!std.mem.eql(u8, col_name, name)) continue;
            const data = candidate.field("data") orelse return error.BadBinaryCif;
            const bytes = data.field("data") orelse return error.BadBinaryCif;
            if (bytes != .binary) return error.BadBinaryCif;
            const decoded = try decodeChain(self.work, data.field("encoding") orelse return error.BadBinaryCif, bytes.binary, 0);
            out.data = try decoded.kept(self.work, self.scratch);
            if (candidate.field("mask")) |mask| {
                if (mask == .map) {
                    const mask_bytes = mask.field("data") orelse return error.BadBinaryCif;
                    if (mask_bytes != .binary) return error.BadBinaryCif;
                    const flags = try decodeInts(self.work, mask.field("encoding") orelse return error.BadBinaryCif, mask_bytes.binary, 0);
                    defer self.work.free(flags);
                    out.mask = try self.scratch.dupe(i32, flags);
                }
            }
            return out;
        }
        return out;
    }
};

pub const Block = struct {
    value: msgpack.Value,
    scratch: Allocator,
    work: Allocator,

    pub fn header(self: Block) []const u8 {
        return (self.value.field("header") orelse return "").text() orelse "";
    }

    pub fn category(self: Block, name: []const u8) Error!?Category {
        const categories = self.value.field("categories") orelse return error.BadBinaryCif;
        if (categories != .array) return error.BadBinaryCif;
        for (categories.array) |cat| {
            const raw_name = (cat.field("name") orelse continue).text() orelse continue;
            const bare = if (std.mem.startsWith(u8, raw_name, "_")) raw_name[1..] else raw_name;
            if (!std.mem.eql(u8, bare, name)) continue;
            const rows_i64 = (cat.field("rowCount") orelse return error.BadBinaryCif).asI64() orelse return error.BadBinaryCif;
            if (rows_i64 < 0 or @as(u64, @intCast(rows_i64)) > max_rows) return error.BadBinaryCif;
            return .{
                .value = cat,
                .rows = @intCast(rows_i64),
                .scratch = self.scratch,
                .work = self.work,
            };
        }
        return null;
    }
};

pub const Container = struct {
    root: msgpack.Value,
    blocks: []const msgpack.Value,
    scratch: Allocator,
    work: Allocator,

    /// Unpack the MessagePack skeleton into `scratch` (recommended: an ArenaAllocator).
    /// `source` must outlive the `Container` and any decoded `Column` strings.
    pub fn open(scratch: Allocator, work: Allocator, source: []const u8) Error!Container {
        var reader = msgpack.Reader.initWithLimits(scratch, source, 1_000_000, 32);
        const root = reader.read() catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.BadBinaryCif,
        };
        const blocks_val = root.field("dataBlocks") orelse return error.BadBinaryCif;
        if (blocks_val != .array or blocks_val.array.len == 0) return error.BadBinaryCif;
        return .{
            .root = root,
            .blocks = blocks_val.array,
            .scratch = scratch,
            .work = work,
        };
    }

    pub fn firstBlock(self: Container) Block {
        return .{ .value = self.blocks[0], .scratch = self.scratch, .work = self.work };
    }

    pub fn block(self: Container, index: usize) ?Block {
        if (index >= self.blocks.len) return null;
        return .{ .value = self.blocks[index], .scratch = self.scratch, .work = self.work };
    }
};

fn bytesToNumbers(work: Allocator, bytes: []const u8, kind: i64) Error!Decoded {
    const size: usize = switch (kind) {
        1, 4 => 1,
        2, 5 => 2,
        3, 6, 32 => 4,
        33 => 8,
        else => return error.BadBinaryCif,
    };
    if (bytes.len % size != 0) return error.BadBinaryCif;
    const n = bytes.len / size;
    if (n > max_rows) return error.BadBinaryCif;
    if (kind == 32) {
        const out = try work.alloc(f32, n);
        for (out, 0..) |*value, i| value.* = @bitCast(std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little));
        return .{ .floats32 = out };
    }
    if (kind == 33) {
        const out = try work.alloc(f64, n);
        for (out, 0..) |*value, i| value.* = @bitCast(std.mem.readInt(u64, bytes[i * 8 ..][0..8], .little));
        return .{ .floats = out };
    }
    const out = try work.alloc(i32, n);
    for (out, 0..) |*value, i| {
        value.* = switch (kind) {
            1 => @as(i8, @bitCast(bytes[i])),
            4 => bytes[i],
            2 => std.mem.readInt(i16, bytes[i * 2 ..][0..2], .little),
            5 => std.mem.readInt(u16, bytes[i * 2 ..][0..2], .little),
            3 => std.mem.readInt(i32, bytes[i * 4 ..][0..4], .little),
            else => @bitCast(std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little)),
        };
    }
    return .{ .ints = out };
}

fn intsOf(decoded: Decoded) Error![]i32 {
    return switch (decoded) {
        .ints => |ints| ints,
        else => error.BadBinaryCif,
    };
}

fn decodeInts(work: Allocator, encodings: msgpack.Value, bytes: []const u8, depth: usize) Error![]i32 {
    const decoded = try decodeChain(work, encodings, bytes, depth);
    return intsOf(decoded) catch |err| {
        decoded.free(work);
        return err;
    };
}

fn isAscii(text: []const u8) bool {
    for (text) |b| if (b >= 0x80) return false;
    return true;
}

fn convertUtf16OffsetsInPlace(work: Allocator, text: []const u8, offsets: []i32) Error!void {
    if (isAscii(text)) {
        // Every UTF-16 code unit equals one UTF-8 byte; validate bounds on used indices below.
        return;
    }
    var view = std.unicode.Utf8View.init(text) catch return error.BadBinaryCif;
    var it = view.iterator();
    var units: usize = 0;
    while (it.nextCodepointSlice()) |cp| units += if (cp.len == 4) 2 else 1;
    const map = try work.alloc(?i32, units + 1);
    defer work.free(map);
    @memset(map, null);
    map[0] = 0;
    it = view.iterator();
    units = 0;
    var byte_offset: usize = 0;
    while (it.nextCodepointSlice()) |cp| {
        units += if (cp.len == 4) 2 else 1;
        byte_offset += cp.len;
        map[units] = std.math.cast(i32, byte_offset) orelse return error.BadBinaryCif;
    }
    for (offsets) |*off| {
        if (off.* < 0) return error.BadBinaryCif;
        const u: usize = @intCast(off.*);
        if (u >= map.len) return error.BadBinaryCif;
        off.* = map[u] orelse return error.BadBinaryCif;
    }
}

fn decodeChain(work: Allocator, encodings: msgpack.Value, bytes: []const u8, depth: usize) Error!Decoded {
    if (depth > max_encoding_depth) return error.BadBinaryCif;
    if (encodings != .array) return error.BadBinaryCif;
    var current: Decoded = .{ .bytes = bytes };
    errdefer current.free(work);
    var index = encodings.array.len;
    while (index > 0) {
        index -= 1;
        const encoding = encodings.array[index];
        const name = (encoding.field("kind") orelse return error.BadBinaryCif).text() orelse return error.BadBinaryCif;
        if (std.mem.eql(u8, name, "ByteArray")) {
            if (current != .bytes) return error.BadBinaryCif;
            const kind_id = (encoding.field("type") orelse return error.BadBinaryCif).asI64() orelse return error.BadBinaryCif;
            current = try bytesToNumbers(work, current.bytes, kind_id);
        } else if (std.mem.eql(u8, name, "IntegerPacking")) {
            const packed_ints = try intsOf(current);
            const byte_count = (encoding.field("byteCount") orelse return error.BadBinaryCif).asI64() orelse return error.BadBinaryCif;
            if (byte_count != 1 and byte_count != 2) return error.BadBinaryCif;
            const unsigned = if (encoding.field("isUnsigned")) |v| v == .boolean and v.boolean else false;
            const upper: i32 = if (unsigned) (if (byte_count == 1) 0xff else 0xffff) else (if (byte_count == 1) 0x7f else 0x7fff);
            const lower: i32 = if (unsigned) upper else -upper - 1;
            var count: usize = 0;
            for (packed_ints, 0..) |t, i| {
                if ((t != upper and t != lower) or i + 1 == packed_ints.len) count += 1;
            }
            const out = try work.alloc(i32, count);
            var at: usize = 0;
            var value: i32 = 0;
            for (packed_ints, 0..) |t, i| {
                value +%= t;
                if ((t != upper and t != lower) or i + 1 == packed_ints.len) {
                    out[at] = value;
                    at += 1;
                    value = 0;
                }
            }
            work.free(packed_ints);
            current = .{ .ints = out };
        } else if (std.mem.eql(u8, name, "Delta")) {
            const ints = try intsOf(current);
            const origin = if (encoding.field("origin")) |v| v.asI64() orelse 0 else 0;
            var running: i32 = @truncate(origin);
            for (ints) |*value| {
                running +%= value.*;
                value.* = running;
            }
        } else if (std.mem.eql(u8, name, "RunLength")) {
            const ints = try intsOf(current);
            var total: usize = 0;
            var i: usize = 1;
            while (i < ints.len) : (i += 2) {
                if (ints[i] < 0) return error.BadBinaryCif;
                total = std.math.add(usize, total, @intCast(ints[i])) catch return error.BadBinaryCif;
                if (total > max_rows) return error.BadBinaryCif;
            }
            const out = try work.alloc(i32, total);
            var at: usize = 0;
            i = 0;
            while (i + 1 < ints.len) : (i += 2) {
                const count: usize = @intCast(ints[i + 1]);
                @memset(out[at..][0..count], ints[i]);
                at += count;
            }
            work.free(ints);
            current = .{ .ints = out };
        } else if (std.mem.eql(u8, name, "FixedPoint")) {
            const ints = try intsOf(current);
            const factor = (encoding.field("factor") orelse return error.BadBinaryCif).number() orelse return error.BadBinaryCif;
            if (factor == 0 or !std.math.isFinite(factor)) return error.BadBinaryCif;
            current = .{ .fixed = .{ .ints = ints, .factor = factor } };
        } else if (std.mem.eql(u8, name, "IntervalQuantization")) {
            const ints = try intsOf(current);
            const lo = (encoding.field("min") orelse return error.BadBinaryCif).number() orelse return error.BadBinaryCif;
            const hi = (encoding.field("max") orelse return error.BadBinaryCif).number() orelse return error.BadBinaryCif;
            const steps = (encoding.field("numSteps") orelse return error.BadBinaryCif).number() orelse return error.BadBinaryCif;
            if (!std.math.isFinite(lo) or !std.math.isFinite(hi) or !std.math.isFinite(steps)) return error.BadBinaryCif;
            const delta = if (steps > 1) (hi - lo) / (steps - 1) else 0;
            current = .{ .quantized = .{ .ints = ints, .lo = lo, .delta = delta } };
        } else if (std.mem.eql(u8, name, "StringArray")) {
            if (current != .bytes) return error.BadBinaryCif;
            const text = (encoding.field("stringData") orelse return error.BadBinaryCif).text() orelse return error.BadBinaryCif;
            const offsets_bin = encoding.field("offsets") orelse return error.BadBinaryCif;
            if (offsets_bin != .binary) return error.BadBinaryCif;
            const offsets = try decodeInts(work, encoding.field("offsetEncoding") orelse return error.BadBinaryCif, offsets_bin.binary, depth + 1);
            errdefer work.free(offsets);
            const indices = try decodeInts(work, encoding.field("dataEncoding") orelse return error.BadBinaryCif, current.bytes, depth + 1);
            errdefer work.free(indices);
            try convertUtf16OffsetsInPlace(work, text, offsets);
            for (indices) |string_index| {
                if (string_index < 0 or @as(usize, @intCast(string_index)) + 1 >= offsets.len) continue;
                const from = offsets[@intCast(string_index)];
                const to = offsets[@intCast(string_index + 1)];
                if (from < 0 or to < from or @as(usize, @intCast(to)) > text.len) return error.BadBinaryCif;
            }
            current = .{ .strings = .{ .indices = indices, .offsets = offsets, .text = text } };
        } else return error.BadBinaryCif;
    }
    return current;
}

test "column reader decodes encoded BinaryCIF compactly including UTF-16 string offsets" {
    const model = @import("document.zig");
    const writer = @import("encode.zig");
    const id_vals = [_]model.Value{ .{ .text = "1" }, .{ .text = "2" }, .{ .text = "3" } };
    const x_vals = [_]model.Value{ .{ .text = "1.25" }, .{ .text = "-2.5" }, .{ .text = "", .kind = .not_applicable } };
    const name_vals = [_]model.Value{ .{ .text = "CA" }, .{ .text = "α-helix" }, .{ .text = "", .kind = .unknown } };
    const cols = [_]model.Column{
        .{ .name = "id", .values = &id_vals },
        .{ .name = "Cartn_x", .values = &x_vals },
        .{ .name = "label", .values = &name_vals },
    };
    const cats = [_]model.Category{.{ .name = "atom_site", .columns = &cols }};
    const blocks = [_]model.DataBlock{.{ .name = "1ABC", .categories = &cats }};
    var doc = model.Document{
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .blocks = &blocks,
    };
    defer doc.deinit();

    const bytes = try writer.encode(std.testing.allocator, doc);
    defer std.testing.allocator.free(bytes);

    try std.testing.expect(looksLike(bytes));
    try std.testing.expect(!looksLike("data_1ABC\n_entry.id 1ABC\n"));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const container = try Container.open(arena.allocator(), std.testing.allocator, bytes);
    const block = container.firstBlock();
    try std.testing.expectEqualStrings("1ABC", block.header());

    const cat = (try block.category("atom_site")).?;
    try std.testing.expectEqual(@as(usize, 3), cat.rows);

    const id_col = try cat.column("id");
    const x_col = try cat.column("Cartn_x");
    const label_col = try cat.column("label");
    const missing_col = try cat.column("nonexistent");

    try std.testing.expectEqual(@as(?i32, 1), id_col.int(0));
    try std.testing.expectEqual(@as(?i32, 3), id_col.int(2));
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), x_col.float64(0).?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -2.5), x_col.float64(1).?, 1e-9);
    try std.testing.expect(x_col.float64(2) == null);
    try std.testing.expectEqualStrings("CA", (try label_col.str(0)).?);
    try std.testing.expectEqualStrings("α-helix", (try label_col.str(1)).?);
    try std.testing.expect((try label_col.str(2)) == null);
    try std.testing.expect((try missing_col.str(0)) == null);
}
