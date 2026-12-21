const std = @import("std");
const model = @import("zbiokit_bcif").document;

pub const EncodeError = error{
    EmptyDocument,
    InvalidName,
    EmptyCategory,
    InconsistentRowCount,
    UnrepresentableValue,
};

/// Validate that a document can be emitted as mmCIF without allocating the
/// encoded text. This is also used by archive-profile encoders before they
/// promise a semantic CIF reconstruction.
pub fn validate(document: model.Document) EncodeError!void {
    if (document.blocks.len == 0) return error.EmptyDocument;
    for (document.blocks) |block| {
        if (!validName(block.name, false)) return error.InvalidName;
        for (block.categories) |category| {
            if (!validName(category.name, true)) return error.InvalidName;
            if (category.columns.len == 0) return error.EmptyCategory;
            const row_count = category.rowCount();
            for (category.columns) |column| {
                if (!validName(column.name, false)) return error.InvalidName;
                if (column.values.len != row_count) return error.InconsistentRowCount;
                for (column.values) |value| {
                    if (value.kind == .present) _ = try valueStyle(value.text);
                }
            }
        }
    }
}

const ValueStyle = enum {
    unquoted,
    single_quoted,
    double_quoted,
    multiline,
};

/// Encode a schema-independent document as a standards-compatible mmCIF text
/// file. Categories are emitted uniformly as loops, including one-row
/// categories; this preserves CIF semantics without retaining source layout.
pub fn encode(allocator: std.mem.Allocator, document: model.Document) (EncodeError || std.mem.Allocator.Error)![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);

    try validate(document);

    for (document.blocks, 0..) |block, block_index| {
        if (!validName(block.name, false)) return error.InvalidName;
        if (block_index != 0) try output.append(allocator, '\n');
        try output.appendSlice(allocator, "data_");
        try output.appendSlice(allocator, block.name);
        try output.appendSlice(allocator, "\n#\n");

        for (block.categories) |category| try encodeCategory(allocator, &output, category);
    }
    return output.toOwnedSlice(allocator);
}

fn encodeCategory(allocator: std.mem.Allocator, output: *std.ArrayList(u8), category: model.Category) !void {
    if (!validName(category.name, true)) return error.InvalidName;
    if (category.columns.len == 0) return error.EmptyCategory;
    const row_count = category.rowCount();
    for (category.columns) |column| {
        if (!validName(column.name, false)) return error.InvalidName;
        if (column.values.len != row_count) return error.InconsistentRowCount;
    }

    try output.appendSlice(allocator, "loop_\n");
    for (category.columns) |column| {
        try output.append(allocator, '_');
        try output.appendSlice(allocator, category.name);
        try output.append(allocator, '.');
        try output.appendSlice(allocator, column.name);
        try output.append(allocator, '\n');
    }

    // One token per line is slightly less conventional than aligned tables,
    // but remains compact and guarantees multiline delimiters begin a line.
    for (0..row_count) |row| {
        for (category.columns) |column| {
            try encodeValue(allocator, output, column.values[row]);
            try output.append(allocator, '\n');
        }
    }
    try output.appendSlice(allocator, "#\n");
}

fn encodeValue(allocator: std.mem.Allocator, output: *std.ArrayList(u8), value: model.Value) !void {
    switch (value.kind) {
        .not_applicable => return output.append(allocator, '.'),
        .unknown => return output.append(allocator, '?'),
        .present => {},
    }

    switch (try valueStyle(value.text)) {
        .unquoted => try output.appendSlice(allocator, value.text),
        .single_quoted => {
            try output.append(allocator, '\'');
            try output.appendSlice(allocator, value.text);
            try output.append(allocator, '\'');
        },
        .double_quoted => {
            try output.append(allocator, '"');
            try output.appendSlice(allocator, value.text);
            try output.append(allocator, '"');
        },
        .multiline => {
            try output.append(allocator, ';');
            // CIF readers discard CR/LF directly after the opening delimiter.
            // Add a framing newline when the actual value begins with one.
            if (value.text.len > 0 and (value.text[0] == '\r' or value.text[0] == '\n'))
                try output.append(allocator, '\n');
            try output.appendSlice(allocator, value.text);
            // A final framing newline is always added; if the value itself ends
            // in LF, the extra blank line preserves that trailing LF.
            try output.appendSlice(allocator, "\n;");
        },
    }
}

fn valueStyle(text: []const u8) EncodeError!ValueStyle {
    if (!std.unicode.utf8ValidateSlice(text) or containsInvalidControl(text)) return error.UnrepresentableValue;
    if (canBeUnquoted(text)) return .unquoted;

    const has_line_break = std.mem.indexOfAny(u8, text, "\r\n") != null;
    if (!has_line_break) {
        if (quoteIsSafe(text, '\'')) return .single_quoted;
        if (quoteIsSafe(text, '"')) return .double_quoted;
    }

    if (std.mem.indexOf(u8, text, "\n;") != null or std.mem.indexOf(u8, text, "\r;") != null)
        return error.UnrepresentableValue;
    if (text.len > 0 and text[text.len - 1] == '\r') return error.UnrepresentableValue;
    return .multiline;
}

fn canBeUnquoted(text: []const u8) bool {
    if (text.len == 0 or std.ascii.isWhitespace(text[0])) return false;
    if (std.mem.eql(u8, text, ".") or std.mem.eql(u8, text, "?")) return false;
    if (std.mem.indexOfAny(u8, text, " \t\r\n'\"") != null) return false;
    if (std.mem.indexOfScalar(u8, "_#$;[]", text[0]) != null) return false;

    const reserved_prefixes = [_][]const u8{ "data_", "save_", "loop_", "stop_", "global_" };
    for (reserved_prefixes) |prefix| {
        if (text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix)) return false;
    }
    return true;
}

/// A quote occurring immediately before whitespace would terminate a CIF
/// quoted string. A quote at the end of `text` is safe because the added outer
/// delimiter follows it before the token-separating newline.
fn quoteIsSafe(text: []const u8, quote: u8) bool {
    var index: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, index, quote)) |found| {
        if (found + 1 < text.len and std.ascii.isWhitespace(text[found + 1])) return false;
        index = found + 1;
    }
    return true;
}

fn containsInvalidControl(text: []const u8) bool {
    for (text) |byte| {
        if ((byte < 0x20 and byte != '\t' and byte != '\n' and byte != '\r') or byte == 0x7f) return true;
    }
    return false;
}

fn validName(name: []const u8, category: bool) bool {
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |byte| {
        if (byte <= 0x20 or byte == 0x7f or byte == '#' or byte == ';' or byte == '\'' or byte == '"') return false;
        if (category and byte == '.') return false;
    }
    return true;
}

test "round trips all blocks categories columns values and masks" {
    const parser = @import("mmcif.zig");
    const input =
        \\data_first
        \\loop_
        \\_example.id
        \\_example.note
        \\_example.literal
        \\1 'simple space' '.'
        \\2
        \\;line one
        \\line two
        \\;
        \\?
        \\3
        \\;He said "it's fine"
        \\;
        \\"loop_"
        \\4
        \\;trailing newline
        \\
        \\;
        \\.
        \\loop_
        \\_edge.value
        \\;; a' b" c
        \\;
        \\;
        \\
        \\leading newline
        \\;
        \\data_second
        \\_entry.id SECOND
    ;
    var original = try parser.parse(std.testing.allocator, input);
    defer original.deinit();
    const encoded = try encode(std.testing.allocator, original);
    defer std.testing.allocator.free(encoded);
    var decoded = try parser.parse(std.testing.allocator, encoded);
    defer decoded.deinit();
    try expectDocumentsEqual(original, decoded);
}

test "quotes reserved and syntactically special present values" {
    const parser = @import("mmcif.zig");
    var document = try parser.parse(std.testing.allocator,
        \\data_demo
        \\loop_
        \\_text.value
        \\'?'
        \\'data_demo'
        \\'#comment'
        \\''
        \\'a"b'
    );
    defer document.deinit();
    const encoded = try encode(std.testing.allocator, document);
    defer std.testing.allocator.free(encoded);
    var decoded = try parser.parse(std.testing.allocator, encoded);
    defer decoded.deinit();
    try expectDocumentsEqual(document, decoded);
}

test "rejects inconsistent rows empty categories and unsafe multiline delimiters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const inconsistent_columns = [_]model.Column{
        .{ .name = "a", .values = &.{.{ .text = "1" }} },
        .{ .name = "b", .values = &.{ .{ .text = "1" }, .{ .text = "2" } } },
    };
    const inconsistent_categories = [_]model.Category{.{ .name = "x", .columns = &inconsistent_columns }};
    const inconsistent_blocks = [_]model.DataBlock{.{ .name = "x", .categories = &inconsistent_categories }};
    var inconsistent = model.Document{ .arena = arena, .blocks = &inconsistent_blocks };
    try std.testing.expectError(error.InconsistentRowCount, encode(std.testing.allocator, inconsistent));
    inconsistent = undefined;

    var empty_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer empty_arena.deinit();
    const empty_categories = [_]model.Category{.{ .name = "empty", .columns = &.{} }};
    const empty_blocks = [_]model.DataBlock{.{ .name = "x", .categories = &empty_categories }};
    var empty = model.Document{ .arena = empty_arena, .blocks = &empty_blocks };
    try std.testing.expectError(error.EmptyCategory, encode(std.testing.allocator, empty));
    empty = undefined;

    var unsafe_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer unsafe_arena.deinit();
    const unsafe_values = [_]model.Value{.{ .text = "line one\n;would close" }};
    const unsafe_columns = [_]model.Column{.{ .name = "value", .values = &unsafe_values }};
    const unsafe_categories = [_]model.Category{.{ .name = "text", .columns = &unsafe_columns }};
    const unsafe_blocks = [_]model.DataBlock{.{ .name = "x", .categories = &unsafe_categories }};
    var unsafe = model.Document{ .arena = unsafe_arena, .blocks = &unsafe_blocks };
    try std.testing.expectError(error.UnrepresentableValue, encode(std.testing.allocator, unsafe));
    unsafe = undefined;
}

fn expectDocumentsEqual(expected: model.Document, actual: model.Document) !void {
    try std.testing.expectEqual(expected.blocks.len, actual.blocks.len);
    for (expected.blocks, actual.blocks) |expected_block, actual_block| {
        try std.testing.expectEqualStrings(expected_block.name, actual_block.name);
        try std.testing.expectEqual(expected_block.categories.len, actual_block.categories.len);
        for (expected_block.categories, actual_block.categories) |expected_category, actual_category| {
            try std.testing.expectEqualStrings(expected_category.name, actual_category.name);
            try std.testing.expectEqual(expected_category.columns.len, actual_category.columns.len);
            for (expected_category.columns, actual_category.columns) |expected_column, actual_column| {
                try std.testing.expectEqualStrings(expected_column.name, actual_column.name);
                try std.testing.expectEqual(expected_column.values.len, actual_column.values.len);
                for (expected_column.values, actual_column.values) |expected_value, actual_value| {
                    try std.testing.expectEqual(expected_value.kind, actual_value.kind);
                    try std.testing.expectEqualStrings(expected_value.text, actual_value.text);
                }
            }
        }
    }
}
