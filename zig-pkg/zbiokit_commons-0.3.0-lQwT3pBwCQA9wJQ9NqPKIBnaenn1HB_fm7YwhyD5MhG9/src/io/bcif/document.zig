//! Provenance: ported from zbcif/src/document.zig @ e9ef60f.
//!
//! Schema-independent CIF/BinaryCIF document model.

const std = @import("std");

pub const ValueKind = enum {
    present,
    not_applicable,
    unknown,
};

pub const Value = struct {
    text: []const u8,
    kind: ValueKind = .present,
};

pub const Column = struct {
    name: []const u8,
    values: []const Value,
};

pub const Category = struct {
    name: []const u8,
    columns: []const Column,

    pub fn rowCount(self: Category) usize {
        return if (self.columns.len == 0) 0 else self.columns[0].values.len;
    }

    pub fn column(self: Category, name: []const u8) ?Column {
        for (self.columns) |candidate| {
            if (std.mem.eql(u8, candidate.name, name)) return candidate;
        }
        return null;
    }
};

pub const DataBlock = struct {
    name: []const u8,
    categories: []const Category,

    pub fn category(self: DataBlock, name: []const u8) ?Category {
        for (self.categories) |candidate| {
            if (std.mem.eql(u8, candidate.name, name)) return candidate;
        }
        return null;
    }
};

/// An owned, schema-independent CIF document.
///
/// All slices in the document remain valid until `deinit` is called.
pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    blocks: []const DataBlock,

    pub fn deinit(self: *Document) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
