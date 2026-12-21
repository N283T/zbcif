const std = @import("std");
const zbiokit_bcif = @import("zbiokit_bcif");

pub const document = zbiokit_bcif.document;
pub const mmcif = @import("mmcif.zig");
pub const mmcif_writer = @import("mmcif_writer.zig");
pub const bcif = zbiokit_bcif.encode_mod;
pub const bcif_reader = zbiokit_bcif.decode_mod;
pub const compression = @import("compression.zig");
pub const zaf_profile = @import("zaf_profile.zig");
pub const zaf_coordinates = @import("zaf_coordinates.zig");
pub const zaf = @import("zaf.zig");
pub const zaf_collection = @import("zaf_collection.zig");
pub const zaf_collection_file = @import("zaf_collection_file.zig");
pub const zaf_batch = @import("zaf_batch.zig");
pub const zaf_q = @import("zaf_q.zig");
pub const zafq = @import("zafq.zig");

pub const Document = document.Document;
pub const DataBlock = document.DataBlock;
pub const Category = document.Category;
pub const Column = document.Column;
pub const Value = document.Value;
pub const ValueKind = document.ValueKind;

test "reads python-ihm fixture with binary schema strings and package version" {
    const bytes = @embedFile("fixtures/python-ihm-bin-strings.fixture");
    var doc = try bcif_reader.parse(std.testing.allocator, bytes);
    defer doc.deinit();

    try std.testing.expectEqual(@as(usize, 1), doc.blocks.len);
    try std.testing.expectEqualStrings("PDBDEV_fixture", doc.blocks[0].name);
    const entry = doc.blocks[0].category("entry").?;
    try std.testing.expectEqual(@as(usize, 2), entry.rowCount());
    const ids = entry.column("id").?.values;
    try std.testing.expectEqualStrings("PDBDEV", ids[0].text);
    try std.testing.expectEqual(ValueKind.present, ids[0].kind);
    try std.testing.expectEqualStrings("", ids[1].text);
    try std.testing.expectEqual(ValueKind.unknown, ids[1].kind);
}

test {
    _ = @import("mmcif.zig");
    _ = @import("mmcif_writer.zig");
    _ = @import("compression.zig");
    _ = @import("zaf_profile.zig");
    _ = @import("zaf_coordinates.zig");
    _ = @import("zaf.zig");
    _ = @import("zaf_collection.zig");
    _ = @import("zaf_collection_file.zig");
    _ = @import("zaf_batch.zig");
    _ = @import("zaf_q.zig");
    _ = @import("zafq.zig");
}
