const std = @import("std");
const model = @import("zbiokit_bcif").document;

pub const ParseError = error{
    ExpectedDataBlock,
    ExpectedTag,
    ExpectedValue,
    InvalidTag,
    DuplicateColumn,
    MixedCategoryLoop,
    IncompleteLoopRow,
    UnsupportedGlobalBlock,
    UnsupportedSaveFrame,
    UnterminatedQuotedValue,
    UnterminatedMultilineValue,
};

const TokenStyle = enum { unquoted, quoted };
const Token = struct { text: []const u8, style: TokenStyle };

const Tokenizer = struct {
    input: []const u8,
    pos: usize = 0,

    fn next(self: *Tokenizer) ParseError!?Token {
        self.skipSpaceAndComments();
        if (self.pos == self.input.len) return null;

        if (self.input[self.pos] == ';' and self.atLineStart(self.pos))
            return try self.multiline();

        const first = self.input[self.pos];
        if (first == '\'' or first == '"') return try self.quoted(first);

        const start = self.pos;
        while (self.pos < self.input.len and !std.ascii.isWhitespace(self.input[self.pos]))
            self.pos += 1;
        return .{ .text = self.input[start..self.pos], .style = .unquoted };
    }

    fn skipSpaceAndComments(self: *Tokenizer) void {
        while (self.pos < self.input.len) {
            if (std.ascii.isWhitespace(self.input[self.pos])) {
                self.pos += 1;
                continue;
            }
            if (self.input[self.pos] == '#') {
                while (self.pos < self.input.len and self.input[self.pos] != '\n') self.pos += 1;
                continue;
            }
            break;
        }
    }

    fn quoted(self: *Tokenizer, quote: u8) ParseError!Token {
        self.pos += 1;
        const start = self.pos;
        while (self.pos < self.input.len) : (self.pos += 1) {
            if (self.input[self.pos] != quote) continue;
            const end = self.pos;
            if (self.pos + 1 == self.input.len or std.ascii.isWhitespace(self.input[self.pos + 1])) {
                self.pos += 1;
                return .{ .text = self.input[start..end], .style = .quoted };
            }
        }
        return error.UnterminatedQuotedValue;
    }

    fn multiline(self: *Tokenizer) ParseError!Token {
        self.pos += 1;
        if (self.pos < self.input.len and self.input[self.pos] == '\r') self.pos += 1;
        if (self.pos < self.input.len and self.input[self.pos] == '\n') self.pos += 1;
        const start = self.pos;
        while (self.pos < self.input.len) {
            if (self.input[self.pos] == ';' and self.atLineStart(self.pos)) {
                var end = self.pos;
                if (end > start and self.input[end - 1] == '\n') end -= 1;
                if (end > start and self.input[end - 1] == '\r') end -= 1;
                self.pos += 1;
                while (self.pos < self.input.len and self.input[self.pos] != '\n') self.pos += 1;
                return .{ .text = self.input[start..end], .style = .quoted };
            }
            self.pos += 1;
        }
        return error.UnterminatedMultilineValue;
    }

    fn atLineStart(self: Tokenizer, index: usize) bool {
        return index == 0 or self.input[index - 1] == '\n';
    }
};

const ColumnBuilder = struct {
    name: []const u8,
    values: std.ArrayList(model.Value) = .empty,
};

const CategoryBuilder = struct {
    name: []const u8,
    columns: std.ArrayList(ColumnBuilder) = .empty,
};

const BlockBuilder = struct {
    name: []const u8,
    categories: std.ArrayList(CategoryBuilder) = .empty,
};

const Tag = struct { category: []const u8, column: []const u8 };

/// Parse an mmCIF byte slice into an owned document.
pub fn parse(child_allocator: std.mem.Allocator, input: []const u8) (ParseError || std.mem.Allocator.Error)!model.Document {
    var arena = std.heap.ArenaAllocator.init(child_allocator);
    errdefer arena.deinit();
    const allocator = arena.allocator();

    var tokenizer = Tokenizer{ .input = input };
    var blocks: std.ArrayList(BlockBuilder) = .empty;
    var pending: ?Token = null;

    while (try take(&tokenizer, &pending)) |token| {
        if (isKeyword(token, "global_")) return error.UnsupportedGlobalBlock;
        if (!startsKeyword(token, "data_")) return error.ExpectedDataBlock;
        const block_name = token.text[5..];
        try blocks.append(allocator, .{ .name = try allocator.dupe(u8, block_name) });
        const block = &blocks.items[blocks.items.len - 1];

        while (try take(&tokenizer, &pending)) |item| {
            if (startsKeyword(item, "data_")) {
                pending = item;
                break;
            }
            if (isKeyword(item, "global_")) return error.UnsupportedGlobalBlock;
            if (startsKeyword(item, "save_")) return error.UnsupportedSaveFrame;
            if (isKeyword(item, "loop_")) {
                try parseLoop(allocator, &tokenizer, &pending, block);
            } else if (item.style == .unquoted and item.text.len > 0 and item.text[0] == '_') {
                const value = (try take(&tokenizer, &pending)) orelse return error.ExpectedValue;
                if (isControl(value)) return error.ExpectedValue;
                try addSingle(allocator, block, try parseTag(item.text), try copyValue(allocator, value));
            } else if (!isKeyword(item, "stop_")) {
                return error.ExpectedTag;
            }
        }
    }

    if (blocks.items.len == 0) return error.ExpectedDataBlock;
    const result_blocks = try allocator.alloc(model.DataBlock, blocks.items.len);
    for (blocks.items, result_blocks) |*source, *dest| dest.* = try finishBlock(allocator, source);
    return .{ .arena = arena, .blocks = result_blocks };
}

fn parseLoop(allocator: std.mem.Allocator, tokenizer: *Tokenizer, pending: *?Token, block: *BlockBuilder) !void {
    var tags: std.ArrayList(Tag) = .empty;
    while (try take(tokenizer, pending)) |token| {
        if (token.style == .unquoted and token.text.len > 0 and token.text[0] == '_') {
            try tags.append(allocator, try parseTag(token.text));
        } else {
            pending.* = token;
            break;
        }
    }
    if (tags.items.len == 0) return error.ExpectedTag;
    const category_name = tags.items[0].category;
    for (tags.items[1..]) |tag| {
        if (!std.mem.eql(u8, category_name, tag.category)) return error.MixedCategoryLoop;
    }

    const category = try getOrAddCategory(allocator, block, category_name);
    const first_column = category.columns.items.len;
    for (tags.items) |tag| try addColumn(allocator, category, tag.column);

    var value_count: usize = 0;
    while (try take(tokenizer, pending)) |token| {
        if (isKeyword(token, "stop_")) break;
        if (isControl(token) or (token.style == .unquoted and token.text.len > 0 and token.text[0] == '_')) {
            if (value_count % tags.items.len != 0) return error.IncompleteLoopRow;
            pending.* = token;
            break;
        }
        const index = first_column + value_count % tags.items.len;
        try category.columns.items[index].values.append(allocator, try copyValue(allocator, token));
        value_count += 1;
    }
    if (value_count % tags.items.len != 0) return error.IncompleteLoopRow;
}

fn addSingle(allocator: std.mem.Allocator, block: *BlockBuilder, tag: Tag, value: model.Value) !void {
    const category = try getOrAddCategory(allocator, block, tag.category);
    for (category.columns.items) |column| {
        if (std.mem.eql(u8, column.name, tag.column)) return error.DuplicateColumn;
    }
    if (category.columns.items.len > 0 and category.columns.items[0].values.items.len != 1)
        return error.DuplicateColumn;
    try category.columns.append(allocator, .{
        .name = try allocator.dupe(u8, tag.column),
        .values = try std.ArrayList(model.Value).initCapacity(allocator, 1),
    });
    try category.columns.items[category.columns.items.len - 1].values.append(allocator, value);
}

fn getOrAddCategory(allocator: std.mem.Allocator, block: *BlockBuilder, name: []const u8) !*CategoryBuilder {
    for (block.categories.items) |*category| {
        if (std.mem.eql(u8, category.name, name)) return category;
    }
    try block.categories.append(allocator, .{ .name = try allocator.dupe(u8, name) });
    return &block.categories.items[block.categories.items.len - 1];
}

fn addColumn(allocator: std.mem.Allocator, category: *CategoryBuilder, name: []const u8) !void {
    for (category.columns.items) |column| {
        if (std.mem.eql(u8, column.name, name)) return error.DuplicateColumn;
    }
    try category.columns.append(allocator, .{ .name = try allocator.dupe(u8, name) });
}

fn finishBlock(allocator: std.mem.Allocator, source: *BlockBuilder) !model.DataBlock {
    const categories = try allocator.alloc(model.Category, source.categories.items.len);
    for (source.categories.items, categories) |*source_category, *dest_category| {
        const columns = try allocator.alloc(model.Column, source_category.columns.items.len);
        const expected_rows = if (source_category.columns.items.len == 0) 0 else source_category.columns.items[0].values.items.len;
        for (source_category.columns.items, columns) |*source_column, *dest_column| {
            if (source_column.values.items.len != expected_rows) return error.IncompleteLoopRow;
            dest_column.* = .{
                .name = source_column.name,
                .values = try source_column.values.toOwnedSlice(allocator),
            };
        }
        dest_category.* = .{ .name = source_category.name, .columns = columns };
    }
    return .{ .name = source.name, .categories = categories };
}

fn parseTag(text: []const u8) ParseError!Tag {
    if (text.len < 4 or text[0] != '_') return error.InvalidTag;
    const dot = std.mem.indexOfScalar(u8, text, '.') orelse return error.InvalidTag;
    if (dot <= 1 or dot + 1 == text.len) return error.InvalidTag;
    return .{ .category = text[1..dot], .column = text[dot + 1 ..] };
}

fn copyValue(allocator: std.mem.Allocator, token: Token) std.mem.Allocator.Error!model.Value {
    if (token.style == .unquoted and std.mem.eql(u8, token.text, "."))
        return .{ .text = "", .kind = .not_applicable };
    if (token.style == .unquoted and std.mem.eql(u8, token.text, "?"))
        return .{ .text = "", .kind = .unknown };
    return .{ .text = try allocator.dupe(u8, token.text) };
}

fn take(tokenizer: *Tokenizer, pending: *?Token) ParseError!?Token {
    if (pending.*) |token| {
        pending.* = null;
        return token;
    }
    return tokenizer.next();
}

fn isKeyword(token: Token, keyword: []const u8) bool {
    return token.style == .unquoted and std.ascii.eqlIgnoreCase(token.text, keyword);
}

fn startsKeyword(token: Token, prefix: []const u8) bool {
    return token.style == .unquoted and token.text.len >= prefix.len and
        std.ascii.eqlIgnoreCase(token.text[0..prefix.len], prefix);
}

fn isControl(token: Token) bool {
    return isKeyword(token, "loop_") or isKeyword(token, "stop_") or
        startsKeyword(token, "data_") or startsKeyword(token, "save_") or
        isKeyword(token, "global_");
}

test "parses scalar values, loops, masks, quotes, and multiline text" {
    const input =
        \\data_demo
        \\_entry.id DEMO
        \\_entry.note
        \\;first line
        \\second line
        \\;
        \\loop_
        \\_atom_site.id
        \\_atom_site.label_atom_id
        \\_atom_site.Cartn_x
        \\1 'CA' 1.25
        \\2 "CB" ?
        \\3 . -2.0
    ;
    var document = try parse(std.testing.allocator, input);
    defer document.deinit();

    try std.testing.expectEqual(@as(usize, 1), document.blocks.len);
    const block = document.blocks[0];
    try std.testing.expectEqualStrings("demo", block.name);
    const entry = block.category("entry").?;
    try std.testing.expectEqualStrings("DEMO", entry.column("id").?.values[0].text);
    try std.testing.expectEqualStrings("first line\nsecond line", entry.column("note").?.values[0].text);
    const atoms = block.category("atom_site").?;
    try std.testing.expectEqual(@as(usize, 3), atoms.rowCount());
    try std.testing.expectEqual(model.ValueKind.unknown, atoms.column("Cartn_x").?.values[1].kind);
    try std.testing.expectEqual(model.ValueKind.not_applicable, atoms.column("label_atom_id").?.values[2].kind);
}

test "rejects incomplete and mixed-category loops" {
    try std.testing.expectError(error.IncompleteLoopRow, parse(std.testing.allocator, "data_x\nloop_\n_a.x\n_a.y\n1\n"));
    try std.testing.expectError(error.MixedCategoryLoop, parse(std.testing.allocator, "data_x\nloop_\n_a.x\n_b.y\n1 2\n"));
}

test "quoted value may contain its quote when it is not followed by whitespace" {
    var document = try parse(std.testing.allocator, "data_x\n_item.value 'ends with quote''\n");
    defer document.deinit();
    try std.testing.expectEqualStrings("ends with quote'", document.blocks[0].category("item").?.column("value").?.values[0].text);
}
