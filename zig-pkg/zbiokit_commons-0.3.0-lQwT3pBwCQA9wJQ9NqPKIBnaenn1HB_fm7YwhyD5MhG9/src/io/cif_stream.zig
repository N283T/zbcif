//! Provenance: ported from zmine/src/cif/tokenizer.zig @ d325bc1.
//!
//! Byte-streaming lexical scanner for the initial PDBx/mmCIF subset.
//!
//! This is an internal working surface: names and ownership details may change
//! as the parser is exercised against the M0 corpus.

const std = @import("std");

pub const Location = struct {
    byte_offset: u64,
    line: u64,
    column: u64,
};

pub const TokenKind = enum {
    data_block,
    loop,
    item_name,
    value,
    unsupported_keyword,
};

pub const ValueState = enum {
    present,
    not_applicable,
    unknown,
};

pub const ValueForm = enum {
    unquoted,
    single_quoted,
    double_quoted,
    semicolon_text,
};

pub const Token = struct {
    kind: TokenKind,
    /// Decoded token text borrowed from the tokenizer until the next `next`
    /// call. Quoting and semicolon delimiters are not included. A data-block
    /// token contains the name after its `data_` prefix.
    text: []const u8,
    location: Location,
    /// Set only for `.value` tokens.
    value_state: ?ValueState = null,
    /// Set only for present `.value` tokens.
    value_form: ?ValueForm = null,
};

pub const Error = error{
    OutOfMemory,
    ReadFailed,
    UnterminatedQuotedValue,
    UnterminatedMultilineValue,
    InvalidMultilineDelimiter,
};

pub const Tokenizer = struct {
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    token_buffer: std.ArrayListUnmanaged(u8) = .empty,
    position: Location = .{ .byte_offset = 0, .line = 1, .column = 1 },
    previous_was_cr: bool = false,
    last_error_location: ?Location = null,

    pub fn init(allocator: std.mem.Allocator, reader: *std.Io.Reader) Tokenizer {
        return .{
            .allocator = allocator,
            .reader = reader,
        };
    }

    pub fn deinit(self: *Tokenizer) void {
        self.token_buffer.deinit(self.allocator);
        self.* = undefined;
    }

    /// Returns the next token, or `null` at clean end of input.
    ///
    /// `Token.text` is owned by this tokenizer and is invalidated by the next
    /// call. A consumer retaining it must copy it.
    pub fn next(self: *Tokenizer) Error!?Token {
        self.token_buffer.clearRetainingCapacity();
        self.last_error_location = null;

        try self.skipIgnored();
        const location = self.position;
        const first = try self.peekByte() orelse return null;

        if (first == ';' and location.column == 1) {
            return try self.scanSemicolonText(location);
        }
        if (first == '\'' or first == '"') {
            return try self.scanQuoted(location, first);
        }
        return try self.scanUnquoted(location);
    }

    /// Location at which the most recent tokenization error became knowable.
    pub fn errorLocation(self: *const Tokenizer) ?Location {
        return self.last_error_location;
    }

    fn skipIgnored(self: *Tokenizer) Error!void {
        while (try self.peekByte()) |byte| {
            if (std.ascii.isWhitespace(byte)) {
                _ = try self.takeByte();
                continue;
            }
            if (byte == '#') {
                while (try self.peekByte()) |comment_byte| {
                    _ = try self.takeByte();
                    if (comment_byte == '\n' or comment_byte == '\r') break;
                }
                continue;
            }
            return;
        }
    }

    fn scanUnquoted(self: *Tokenizer, location: Location) Error!Token {
        while (try self.peekByte()) |byte| {
            if (std.ascii.isWhitespace(byte)) break;
            try self.token_buffer.append(self.allocator, (try self.takeByte()).?);
        }

        const text = self.token_buffer.items;
        if (std.ascii.startsWithIgnoreCase(text, "data_")) {
            return .{ .kind = .data_block, .text = text["data_".len..], .location = location };
        }
        if (std.ascii.eqlIgnoreCase(text, "loop_")) {
            return .{ .kind = .loop, .text = text, .location = location };
        }
        if (text.len > 0 and text[0] == '_') {
            return .{ .kind = .item_name, .text = text, .location = location };
        }
        if (isUnsupportedKeyword(text)) {
            return .{ .kind = .unsupported_keyword, .text = text, .location = location };
        }
        if (std.mem.eql(u8, text, ".")) {
            return .{
                .kind = .value,
                .text = text,
                .location = location,
                .value_state = .not_applicable,
            };
        }
        if (std.mem.eql(u8, text, "?")) {
            return .{
                .kind = .value,
                .text = text,
                .location = location,
                .value_state = .unknown,
            };
        }
        return presentValue(text, location, .unquoted);
    }

    fn scanQuoted(self: *Tokenizer, location: Location, quote: u8) Error!Token {
        _ = try self.takeByte();

        while (true) {
            const byte = try self.peekByte() orelse return self.fail(
                error.UnterminatedQuotedValue,
            );
            if (byte == '\n' or byte == '\r') {
                _ = try self.takeByte();
                if (byte == '\r' and (try self.peekByte()) == '\n') {
                    _ = try self.takeByte();
                }
                return self.fail(error.UnterminatedQuotedValue);
            }
            if (byte == quote) {
                _ = try self.takeByte();
                const following = try self.peekByte();
                if (following == null or std.ascii.isWhitespace(following.?)) {
                    return presentValue(
                        self.token_buffer.items,
                        location,
                        if (quote == '\'') .single_quoted else .double_quoted,
                    );
                }
                try self.token_buffer.append(self.allocator, quote);
                continue;
            }
            try self.token_buffer.append(self.allocator, (try self.takeByte()).?);
        }
    }

    fn scanSemicolonText(self: *Tokenizer, location: Location) Error!Token {
        _ = try self.takeByte();

        while (true) {
            const byte = try self.peekByte() orelse return self.fail(
                error.UnterminatedMultilineValue,
            );
            if (self.position.column == 1 and byte == ';') {
                const delimiter_location = self.position;
                _ = try self.takeByte();
                const following = try self.peekByte();
                if (following == null or isCifWhitespace(following.?)) {
                    trimDelimiterNewline(&self.token_buffer);
                    return presentValue(self.token_buffer.items, location, .semicolon_text);
                }
                return self.failAt(error.InvalidMultilineDelimiter, delimiter_location);
            }
            try self.token_buffer.append(self.allocator, (try self.takeByte()).?);
        }
    }

    fn peekByte(self: *Tokenizer) Error!?u8 {
        return self.reader.peekByte() catch |err| switch (err) {
            error.EndOfStream => null,
            error.ReadFailed => {
                self.last_error_location = self.position;
                return error.ReadFailed;
            },
        };
    }

    fn takeByte(self: *Tokenizer) Error!?u8 {
        const byte = try self.peekByte() orelse return null;
        self.reader.toss(1);
        self.position.byte_offset += 1;

        if (byte == '\r') {
            self.position.line += 1;
            self.position.column = 1;
            self.previous_was_cr = true;
        } else if (byte == '\n') {
            if (!self.previous_was_cr) self.position.line += 1;
            self.position.column = 1;
            self.previous_was_cr = false;
        } else {
            self.position.column += 1;
            self.previous_was_cr = false;
        }
        return byte;
    }

    fn fail(self: *Tokenizer, err: Error) Error {
        self.last_error_location = self.position;
        return err;
    }

    fn failAt(self: *Tokenizer, err: Error, location: Location) Error {
        self.last_error_location = location;
        return err;
    }
};

fn isCifWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

fn presentValue(text: []const u8, location: Location, form: ValueForm) Token {
    return .{
        .kind = .value,
        .text = text,
        .location = location,
        .value_state = .present,
        .value_form = form,
    };
}

fn isUnsupportedKeyword(text: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(text, "save_") or
        std.ascii.eqlIgnoreCase(text, "global_") or
        std.ascii.eqlIgnoreCase(text, "stop_");
}

fn trimDelimiterNewline(buffer: *std.ArrayListUnmanaged(u8)) void {
    if (buffer.items.len == 0) return;
    if (buffer.items[buffer.items.len - 1] == '\n') {
        buffer.items.len -= 1;
        if (buffer.items.len > 0 and buffer.items[buffer.items.len - 1] == '\r') {
            buffer.items.len -= 1;
        }
    } else if (buffer.items[buffer.items.len - 1] == '\r') {
        buffer.items.len -= 1;
    }
}

fn expectToken(
    tokenizer: *Tokenizer,
    kind: TokenKind,
    text: []const u8,
    state: ?ValueState,
    form: ?ValueForm,
) !Token {
    const token = (try tokenizer.next()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(kind, token.kind);
    try std.testing.expectEqualStrings(text, token.text);
    try std.testing.expectEqual(state, token.value_state);
    try std.testing.expectEqual(form, token.value_form);
    return token;
}

test "tokenizes the M0 scalar forms and null states" {
    // Mirrors tests/fixtures/synthetic/valid/scalars.cif. The source module is
    // rooted at src/, so Zig intentionally disallows embedding that sibling
    // path directly.
    const input =
        \\# Leading comment and blank lines are insignificant.
        \\
        \\data_scalars
        \\_entry.id SYNTHETIC
        \\_test.unquoted bare_value
        \\_test.single 'single quoted value'
        \\_test.double "double quoted value"
        \\_test.hash 'value # is not a comment'
        \\_test.not_applicable .
        \\_test.unknown ?
        \\_test.multiline
        \\;first line
        \\second line
        \\;
        \\# Trailing comment is also insignificant.
        \\
    ;
    var reader = std.Io.Reader.fixed(input);
    var tokenizer = Tokenizer.init(std.testing.allocator, &reader);
    defer tokenizer.deinit();

    const block = try expectToken(&tokenizer, .data_block, "scalars", null, null);
    try std.testing.expectEqual(Location{ .byte_offset = 54, .line = 3, .column = 1 }, block.location);

    _ = try expectToken(&tokenizer, .item_name, "_entry.id", null, null);
    _ = try expectToken(&tokenizer, .value, "SYNTHETIC", .present, .unquoted);
    _ = try expectToken(&tokenizer, .item_name, "_test.unquoted", null, null);
    _ = try expectToken(&tokenizer, .value, "bare_value", .present, .unquoted);
    _ = try expectToken(&tokenizer, .item_name, "_test.single", null, null);
    _ = try expectToken(&tokenizer, .value, "single quoted value", .present, .single_quoted);
    _ = try expectToken(&tokenizer, .item_name, "_test.double", null, null);
    _ = try expectToken(&tokenizer, .value, "double quoted value", .present, .double_quoted);
    _ = try expectToken(&tokenizer, .item_name, "_test.hash", null, null);
    _ = try expectToken(&tokenizer, .value, "value # is not a comment", .present, .single_quoted);
    _ = try expectToken(&tokenizer, .item_name, "_test.not_applicable", null, null);
    _ = try expectToken(&tokenizer, .value, ".", .not_applicable, null);
    _ = try expectToken(&tokenizer, .item_name, "_test.unknown", null, null);
    _ = try expectToken(&tokenizer, .value, "?", .unknown, null);
    _ = try expectToken(&tokenizer, .item_name, "_test.multiline", null, null);
    _ = try expectToken(&tokenizer, .value, "first line\nsecond line", .present, .semicolon_text);
    try std.testing.expectEqual(null, try tokenizer.next());
}

test "tokenizes loops, multiple blocks, and mixed-category item names" {
    // Mirrors tests/fixtures/synthetic/valid/loops_and_blocks.cif.
    const input =
        \\data_first
        \\loop_
        \\_entry.id
        \\_struct.entry_id
        \\FIRST FIRST
        \\
        \\loop_
        \\_entity.id
        \\_entity.type
        \\_entity.pdbx_description
        \\1 polymer 'first entity'
        \\2 non-polymer .
        \\3 water ?
        \\
        \\data_second
        \\_entry.id SECOND
        \\
    ;
    var reader = std.Io.Reader.fixed(input);
    var tokenizer = Tokenizer.init(std.testing.allocator, &reader);
    defer tokenizer.deinit();

    var block_count: usize = 0;
    var loop_count: usize = 0;
    var item_count: usize = 0;
    var value_count: usize = 0;
    var null_count: usize = 0;
    while (try tokenizer.next()) |token| {
        switch (token.kind) {
            .data_block => block_count += 1,
            .loop => loop_count += 1,
            .item_name => item_count += 1,
            .value => {
                value_count += 1;
                if (token.value_state != .present) null_count += 1;
            },
            .unsupported_keyword => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqual(2, block_count);
    try std.testing.expectEqual(2, loop_count);
    try std.testing.expectEqual(6, item_count);
    try std.testing.expectEqual(12, value_count);
    try std.testing.expectEqual(2, null_count);
}

test "reserved words are case-insensitive and unsupported words are explicit" {
    var reader = std.Io.Reader.fixed("DaTa_X LoOp_ SaVe_frame GLOBAL_ stop_ '.' \"?\"");
    var tokenizer = Tokenizer.init(std.testing.allocator, &reader);
    defer tokenizer.deinit();

    _ = try expectToken(&tokenizer, .data_block, "X", null, null);
    _ = try expectToken(&tokenizer, .loop, "LoOp_", null, null);
    _ = try expectToken(&tokenizer, .unsupported_keyword, "SaVe_frame", null, null);
    _ = try expectToken(&tokenizer, .unsupported_keyword, "GLOBAL_", null, null);
    _ = try expectToken(&tokenizer, .unsupported_keyword, "stop_", null, null);
    _ = try expectToken(&tokenizer, .value, ".", .present, .single_quoted);
    _ = try expectToken(&tokenizer, .value, "?", .present, .double_quoted);
}

test "keyword prefixes and comment markers inside values remain values" {
    var reader = std.Io.Reader.fixed("global_extra stop_extra loop_extra value#part # comment\nnext");
    var tokenizer = Tokenizer.init(std.testing.allocator, &reader);
    defer tokenizer.deinit();

    _ = try expectToken(&tokenizer, .value, "global_extra", .present, .unquoted);
    _ = try expectToken(&tokenizer, .value, "stop_extra", .present, .unquoted);
    _ = try expectToken(&tokenizer, .value, "loop_extra", .present, .unquoted);
    _ = try expectToken(&tokenizer, .value, "value#part", .present, .unquoted);
    const next = try expectToken(&tokenizer, .value, "next", .present, .unquoted);
    try std.testing.expectEqual(Location{ .byte_offset = 56, .line = 2, .column = 1 }, next.location);
}

test "semicolon text preserves an immediate opening newline and accepts padded closing delimiters" {
    const input = ";\nfirst\nnot;trailing\nlast\n;  \n;one\r\ntwo\r\n;\t\r\n";
    var reader = std.Io.Reader.fixed(input);
    var tokenizer = Tokenizer.init(std.testing.allocator, &reader);
    defer tokenizer.deinit();

    _ = try expectToken(
        &tokenizer,
        .value,
        "\nfirst\nnot;trailing\nlast",
        .present,
        .semicolon_text,
    );
    _ = try expectToken(
        &tokenizer,
        .value,
        "one\r\ntwo",
        .present,
        .semicolon_text,
    );
    try std.testing.expectEqual(null, try tokenizer.next());
}

test "semicolon at the start of a content line is invalid" {
    var reader = std.Io.Reader.fixed(";first\n;trailing\n;\n");
    var tokenizer = Tokenizer.init(std.testing.allocator, &reader);
    defer tokenizer.deinit();

    try std.testing.expectError(error.InvalidMultilineDelimiter, tokenizer.next());
    try std.testing.expectEqual(
        Location{ .byte_offset = 7, .line = 2, .column = 1 },
        tokenizer.errorLocation().?,
    );
}

test "CRLF advances one logical line and preserves byte offsets" {
    var reader = std.Io.Reader.fixed("data_x\r\n# ignored\r\n_entry.id value\r\n");
    var tokenizer = Tokenizer.init(std.testing.allocator, &reader);
    defer tokenizer.deinit();

    _ = try tokenizer.next();
    const item = (try tokenizer.next()).?;
    try std.testing.expectEqual(Location{ .byte_offset = 19, .line = 3, .column = 1 }, item.location);
    const value = (try tokenizer.next()).?;
    try std.testing.expectEqual(Location{ .byte_offset = 29, .line = 3, .column = 11 }, value.location);
}

test "unterminated quoted and multiline values report the EOF location" {
    const quoted_input = "data_bad\n_entry.id 'never closes\n";
    var quoted_reader = std.Io.Reader.fixed(quoted_input);
    var quoted = Tokenizer.init(std.testing.allocator, &quoted_reader);
    defer quoted.deinit();
    _ = try quoted.next();
    _ = try quoted.next();
    try std.testing.expectError(error.UnterminatedQuotedValue, quoted.next());
    try std.testing.expectEqual(
        Location{ .byte_offset = quoted_input.len, .line = 3, .column = 1 },
        quoted.errorLocation().?,
    );

    const text_input = "data_bad\n_struct.title\n;never closes\nand continues\n";
    var text_reader = std.Io.Reader.fixed(text_input);
    var text = Tokenizer.init(std.testing.allocator, &text_reader);
    defer text.deinit();
    _ = try text.next();
    _ = try text.next();
    try std.testing.expectError(error.UnterminatedMultilineValue, text.next());
    try std.testing.expectEqual(
        Location{ .byte_offset = text_input.len, .line = 5, .column = 1 },
        text.errorLocation().?,
    );
}

test "matching quote must be followed by whitespace or EOF" {
    var reader = std.Io.Reader.fixed("'embedded'quote' \"double\"quote\"");
    var tokenizer = Tokenizer.init(std.testing.allocator, &reader);
    defer tokenizer.deinit();

    _ = try expectToken(&tokenizer, .value, "embedded'quote", .present, .single_quoted);
    _ = try expectToken(&tokenizer, .value, "double\"quote", .present, .double_quoted);
}
