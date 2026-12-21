//! CIF 1.1 Zero-Copy SIMD Tokenizer.
//!
//! Provenance:
//! - Base: zsasa/src/cif_tokenizer.zig @ 5802283 (64-byte SIMD fast paths, Spanned, line/col)
//! - CIF 1.1 fixes merged from ztopo/src/input_cif.zig @ 76b00b3,
//!   zdepict/src/cif.zig @ 7f6c002, and zmine/src/cif/tokenizer.zig @ d325bc1:
//!   1. `loop_`, `global_`, `stop_` require a word boundary (`loop_1` is a value, not `.loop`).
//!   2. Quoted strings and semicolon text blocks set `Value.quoted = true`, so `'.'` and `'?'`
//!      are literal strings, never CIF null markers.
//!   3. Single/double-quoted strings cannot span line breaks (CIF 1.1 spec).
//!   4. Semicolon text blocks keep text on the opening line and strip `\r?\n` before closing `;`.
//!   5. Cross-backend safe bool-vector -> u64 bitmask conversion via `@Vector(64, u1)`.

const std = @import("std");
const builtin = @import("builtin");

/// Value token payload.
pub const Value = struct {
    text: []const u8,
    /// True for single-quoted, double-quoted, and semicolon text fields.
    /// Per CIF 1.1, quoted `.` and `?` are literal strings, not null markers.
    quoted: bool = false,

    pub inline fn isInapplicable(self: Value) bool {
        return !self.quoted and self.text.len == 1 and self.text[0] == '.';
    }

    pub inline fn isUnknown(self: Value) bool {
        return !self.quoted and self.text.len == 1 and self.text[0] == '?';
    }

    pub inline fn isNull(self: Value) bool {
        return !self.quoted and self.text.len == 1 and (self.text[0] == '.' or self.text[0] == '?');
    }

    /// Returns `self.text`, or `null` for unquoted `.` or `?`.
    pub inline fn get(self: Value) ?[]const u8 {
        return if (self.isNull()) null else self.text;
    }
};

/// Token types for CIF 1.1 parsing.
pub const Token = union(enum) {
    /// `data_<name>` (payload is `<name>`).
    data_block: []const u8,
    /// `loop_`
    loop,
    /// `save_<name>` (payload is `<name>`).
    save_begin: []const u8,
    /// `save_`
    save_end,
    /// `global_`
    global,
    /// `stop_`
    stop,
    /// `_category.field` (including leading `_`).
    tag: []const u8,
    /// Value token (unquoted, quoted, or semicolon text field).
    value: Value,
    /// End of input.
    eof,
    /// Lexical error message.
    err: []const u8,

    pub fn isValue(self: Token) bool {
        return self == .value;
    }

    pub fn isTag(self: Token) bool {
        return self == .tag;
    }

    pub fn getString(self: Token) ?[]const u8 {
        return switch (self) {
            .value => |v| v.text,
            .tag => |t| t,
            .data_block => |d| d,
            .save_begin => |s| s,
            else => null,
        };
    }
};

/// Splits `_category.item` into its two halves (category without leading `_`).
pub fn splitTag(tag: []const u8) struct { category: []const u8, item: []const u8 } {
    const body = if (tag.len > 0 and tag[0] == '_') tag[1..] else tag;
    const dot = std.mem.indexOfScalar(u8, body, '.') orelse return .{ .category = body, .item = "" };
    return .{ .category = body[0..dot], .item = body[dot + 1 ..] };
}

pub inline fn isInapplicable(value: []const u8) bool {
    return value.len == 1 and value[0] == '.';
}

pub inline fn isUnknown(value: []const u8) bool {
    return value.len == 1 and value[0] == '?';
}

pub inline fn isNull(value: []const u8) bool {
    return isInapplicable(value) or isUnknown(value);
}

inline fn boolVecToU64(v: @Vector(64, bool)) u64 {
    if (builtin.zig_backend == .stage2_llvm) {
        return @bitCast(@as(@Vector(64, u1), @intFromBool(v)));
    }
    var mask: u64 = 0;
    inline for (0..64) |i| {
        if (v[i]) mask |= @as(u64, 1) << i;
    }
    return mask;
}

/// Zero-copy CIF 1.1 Tokenizer over an in-memory buffer.
pub const Tokenizer = struct {
    source: []const u8,
    pos: usize,
    line: usize,
    col: usize,

    pub fn init(source: []const u8) Tokenizer {
        return .{
            .source = source,
            .pos = 0,
            .line = 1,
            .col = 1,
        };
    }

    pub const Spanned = struct {
        token: Token,
        start: usize,
        end: usize,
    };

    pub fn nextSpanned(self: *Tokenizer) Spanned {
        self.skipWhitespaceAndComments();
        const start = self.pos;
        const token = self.next();
        return .{ .token = token, .start = start, .end = self.pos };
    }

    pub fn next(self: *Tokenizer) Token {
        self.skipWhitespaceAndComments();

        if (self.pos >= self.source.len) return .eof;

        const c = self.source[self.pos];

        if (c == ';' and self.col == 1) return self.readSemicolonText();
        if (c == '\'' or c == '"') return self.readQuotedString(c);
        if (c == '_') return self.readTag();

        const start = self.pos;
        var end = start + 1;
        while (end < self.source.len and !whitespace[self.source[end]]) end += 1;
        const word = self.source[start..end];
        self.col += end - start;
        self.pos = end;

        if (word.len >= 5) {
            const first = c | 0x20;
            if (first == 'd' and std.ascii.eqlIgnoreCase(word[0..5], "data_")) {
                return .{ .data_block = word[5..] };
            }
            if (first == 'l' and word.len == 5 and std.ascii.eqlIgnoreCase(word, "loop_")) {
                return .loop;
            }
            if (first == 's') {
                if (std.ascii.eqlIgnoreCase(word[0..5], "save_")) {
                    if (word.len == 5) return .save_end;
                    return .{ .save_begin = word[5..] };
                }
                if (word.len == 5 and std.ascii.eqlIgnoreCase(word, "stop_")) {
                    return .stop;
                }
            }
            if (first == 'g' and word.len == 7 and std.ascii.eqlIgnoreCase(word, "global_")) {
                return .global;
            }
        }

        return .{ .value = .{ .text = word, .quoted = false } };
    }

    /// Fast path: returns the next unquoted non-keyword value slice, or null
    /// (leaving tokenizer unchanged) if the next token needs full `next()`.
    pub fn nextPlainValue(self: *Tokenizer) ?[]const u8 {
        const source = self.source;
        var pos = self.pos;
        var line = self.line;
        var col = self.col;
        while (pos < source.len) {
            const c = source[pos];
            if (c == ' ' or c == '\t' or c == '\r') {
                pos += 1;
                col += 1;
            } else if (c == '\n') {
                pos += 1;
                line += 1;
                col = 1;
            } else break;
        }
        if (pos >= source.len) return null;

        switch (source[pos]) {
            '#', '\'', '"', '_' => return null,
            ';' => if (col == 1) return null,
            'd', 'D', 'l', 'L', 's', 'S' => if (pos + 4 < source.len and source[pos + 4] == '_') return null,
            'g', 'G' => if (pos + 6 < source.len and source[pos + 6] == '_') return null,
            else => {},
        }

        var end = pos + 1;
        while (end < source.len and !whitespace[source[end]]) end += 1;
        self.pos = end;
        self.line = line;
        self.col = col + (end - pos);
        return source[pos..end];
    }

    /// SIMD 64-byte batch reader for consecutive plain values.
    pub fn nextPlainValues(self: *Tokenizer, out: [][]const u8) usize {
        const source = self.source;
        const Block = @Vector(block_len, u8);
        var n: usize = 0;

        // +6 margin covers `global_` lookahead (7th byte = index +6).
        blocks: while (n < out.len and self.pos + block_len + 6 <= source.len) {
            const base = self.pos;
            const block: Block = source[base..][0..block_len].*;
            const is_newline = block == @as(Block, @splat('\n'));
            const is_other_blank = (block == @as(Block, @splat(' '))) |
                (block == @as(Block, @splat('\t'))) |
                (block == @as(Block, @splat('\r')));
            const newlines: u64 = boolVecToU64(is_newline);
            const blank: u64 = boolVecToU64(is_newline | is_other_blank);

            var used: usize = 0;
            var stop = false;
            while (n < out.len) {
                const rest = ~blank >> @intCast(used);
                if (rest == 0) {
                    used = block_len;
                    break;
                }
                const start = used + @ctz(rest);
                const after = blank >> @intCast(start);
                if (after == 0) {
                    if (start == 0) break :blocks;
                    used = start;
                    break;
                }
                const end = start + @ctz(after);

                const first = source[base + start];
                const class = start_class[first];
                if (class != .plain) {
                    stop = switch (class) {
                        .plain => unreachable,
                        .other => true,
                        .keyword5 => source[base + start + 4] == '_',
                        .keyword7 => source[base + start + 6] == '_',
                        .semicolon => base + start == 0 or source[base + start - 1] == '\n',
                    };
                    if (stop) {
                        used = start;
                        break;
                    }
                }
                out[n] = source[base + start .. base + end];
                n += 1;
                used = end;
            }

            const consumed_mask: u64 = if (used == block_len) ~@as(u64, 0) else (@as(u64, 1) << @intCast(used)) - 1;
            const consumed_newlines = newlines & consumed_mask;
            if (consumed_newlines != 0) {
                self.line += @popCount(consumed_newlines);
                self.col = used - (63 - @as(usize, @clz(consumed_newlines)));
            } else {
                self.col += used;
            }
            self.pos = base + used;
            if (stop) return n;
        }

        while (n < out.len) {
            out[n] = self.nextPlainValue() orelse break;
            n += 1;
        }
        return n;
    }

    /// SIMD 64-byte skipper for consecutive plain values (e.g. skipping non-target loops).
    pub fn skipPlainValues(self: *Tokenizer) usize {
        const source = self.source;
        const Block = @Vector(block_len, u8);
        var n: usize = 0;
        var between_tokens = true;

        while (self.pos + block_len + 6 <= source.len) {
            const base = self.pos;
            const block: Block = source[base..][0..block_len].*;
            const is_newline = block == @as(Block, @splat('\n'));
            const is_other_blank = (block == @as(Block, @splat(' '))) |
                (block == @as(Block, @splat('\t'))) |
                (block == @as(Block, @splat('\r')));
            const newlines: u64 = boolVecToU64(is_newline);
            const blank: u64 = boolVecToU64(is_newline | is_other_blank);

            const after_blank = between_tokens or whitespace[source[base - 1]];
            const starts = ~blank & ((blank << 1) | @intFromBool(after_blank));

            const lower = block | @as(Block, @splat(0x20));
            const is_kw5 = (lower == @as(Block, @splat('d'))) |
                (lower == @as(Block, @splat('l'))) |
                (lower == @as(Block, @splat('s')));
            const is_kw7 = lower == @as(Block, @splat('g'));
            const is_underscore = block == @as(Block, @splat('_'));
            const is_other_start = (block == @as(Block, @splat('#'))) |
                (block == @as(Block, @splat('\''))) |
                (block == @as(Block, @splat('"'))) |
                is_underscore;

            const underscores: u64 = boolVecToU64(is_underscore);
            const kw5_letters: u64 = boolVecToU64(is_kw5);
            const kw7_letters: u64 = boolVecToU64(is_kw7);
            const semicolons: u64 = boolVecToU64(block == @as(Block, @splat(';')));
            const after_newline = base == 0 or source[base - 1] == '\n';
            const unclear = boolVecToU64(is_other_start) |
                (kw5_letters & ((underscores >> 4) | (@as(u64, 0xF) << 60))) |
                (kw7_letters & ((underscores >> 6) | (@as(u64, 0x3F) << 58))) |
                (semicolons & ((newlines << 1) | @intFromBool(after_newline)));
            const stops = starts & unclear;

            const used: usize = if (stops == 0) block_len else @ctz(stops);
            const consumed_mask: u64 = if (used == block_len) ~@as(u64, 0) else (@as(u64, 1) << @intCast(used)) - 1;
            n += @popCount(starts & consumed_mask);
            const consumed_newlines = newlines & consumed_mask;
            if (consumed_newlines != 0) {
                self.line += @popCount(consumed_newlines);
                self.col = used - (63 - @as(usize, @clz(consumed_newlines)));
            } else {
                self.col += used;
            }
            self.pos = base + used;

            between_tokens = stops != 0;
            if (stops != 0) {
                if (self.nextPlainValue() == null) return n;
                n += 1;
            }
        }

        if (!between_tokens and !whitespace[source[self.pos - 1]]) {
            const start = self.pos;
            while (self.pos < source.len and !whitespace[source[self.pos]]) self.pos += 1;
            self.col += self.pos - start;
        }
        while (self.nextPlainValue() != null) n += 1;
        return n;
    }

    const block_len = 64;

    const StartClass = enum(u8) {
        plain,
        keyword5,
        keyword7,
        semicolon,
        other,
    };

    const start_class: [256]StartClass = blk: {
        var table: [256]StartClass = @splat(.plain);
        for ("dDlLsS") |c| table[c] = .keyword5;
        for ("gG") |c| table[c] = .keyword7;
        for ("#'\"_") |c| table[c] = .other;
        table[';'] = .semicolon;
        break :blk table;
    };

    const whitespace: [256]bool = blk: {
        var table: [256]bool = @splat(false);
        for (" \t\r\n") |c| table[c] = true;
        break :blk table;
    };

    fn skipWhitespaceAndComments(self: *Tokenizer) void {
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == ' ' or c == '\t' or c == '\r') {
                self.pos += 1;
                self.col += 1;
            } else if (c == '\n') {
                self.pos += 1;
                self.line += 1;
                self.col = 1;
            } else if (c == '#') {
                while (self.pos < self.source.len and self.source[self.pos] != '\n') {
                    self.pos += 1;
                }
            } else {
                break;
            }
        }
    }

    fn readTag(self: *Tokenizer) Token {
        const start = self.pos;
        var end = self.pos + 1;
        while (end < self.source.len and !whitespace[self.source[end]]) end += 1;
        self.col += end - self.pos;
        self.pos = end;
        return .{ .tag = self.source[start..self.pos] };
    }

    fn readQuotedString(self: *Tokenizer, quote: u8) Token {
        self.pos += 1;
        self.col += 1;
        const start = self.pos;

        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == '\n' or c == '\r') {
                return .{ .err = "Unterminated quoted string (newline before closing quote)" };
            }
            if (c == quote) {
                const next_pos = self.pos + 1;
                if (next_pos >= self.source.len or whitespace[self.source[next_pos]]) {
                    const value = self.source[start..self.pos];
                    self.pos += 1;
                    self.col += 1;
                    return .{ .value = .{ .text = value, .quoted = true } };
                }
            }
            self.pos += 1;
            self.col += 1;
        }
        return .{ .err = "Unterminated quoted string" };
    }

    fn readSemicolonText(self: *Tokenizer) Token {
        self.pos += 1;
        self.col += 1;
        const start = self.pos;

        while (self.pos < self.source.len) {
            if (self.col == 1 and self.source[self.pos] == ';') {
                var end = self.pos - 1;
                if (end > start and self.source[end - 1] == '\r') end -= 1;
                const value = self.source[start..end];
                self.pos += 1;
                self.col += 1;
                return .{ .value = .{ .text = value, .quoted = true } };
            }
            if (self.source[self.pos] == '\n') {
                self.line += 1;
                self.col = 1;
            } else {
                self.col += 1;
            }
            self.pos += 1;
        }
        return .{ .err = "Unterminated semicolon text block" };
    }

    pub fn getLine(self: *const Tokenizer) usize {
        return self.line;
    }

    pub fn getColumn(self: *const Tokenizer) usize {
        return self.col;
    }
};

test "CIF 1.1 keywords require word boundary (loop_1 is a value)" {
    var tok = Tokenizer.init("loop_ loop_1 stop_ stop_x global_ global_x data_1ABC save_f save_");
    try std.testing.expectEqual(Token.loop, tok.next());
    const v1 = tok.next().value;
    try std.testing.expectEqualStrings("loop_1", v1.text);
    try std.testing.expect(!v1.quoted);
    try std.testing.expectEqual(Token.stop, tok.next());
    try std.testing.expectEqualStrings("stop_x", tok.next().value.text);
    try std.testing.expectEqual(Token.global, tok.next());
    try std.testing.expectEqualStrings("global_x", tok.next().value.text);
    try std.testing.expectEqualStrings("1ABC", tok.next().data_block);
    try std.testing.expectEqualStrings("f", tok.next().save_begin);
    try std.testing.expectEqual(Token.save_end, tok.next());
    try std.testing.expectEqual(Token.eof, tok.next());
}

test "quoted '.' and '?' are literal values, not CIF null" {
    var tok = Tokenizer.init(". ? '.' \"?\"");
    const t0 = tok.next().value;
    try std.testing.expect(t0.isInapplicable() and t0.isNull() and t0.get() == null);
    const t1 = tok.next().value;
    try std.testing.expect(t1.isUnknown() and t1.isNull() and t1.get() == null);
    const t2 = tok.next().value;
    try std.testing.expect(!t2.isNull() and t2.quoted and std.mem.eql(u8, t2.get().?, "."));
    const t3 = tok.next().value;
    try std.testing.expect(!t3.isNull() and t3.quoted and std.mem.eql(u8, t3.get().?, "?"));
}

test "quoted string rejects embedded newline per CIF 1.1" {
    var tok = Tokenizer.init("'unclosed\nnext line'");
    try std.testing.expectEqual(std.meta.Tag(Token).err, std.meta.activeTag(tok.next()));
}

test "semicolon text block keeps opening line and handles CRLF" {
    var tok = Tokenizer.init(";A\r\nB\r\n;\r\n");
    const v = tok.next().value;
    try std.testing.expect(v.quoted);
    try std.testing.expectEqualStrings("A\r\nB", v.text);
}

test "SIMD nextPlainValues and skipPlainValues match scalar next()" {
    const line = "ATOM 1 N N . MET A 1 1 ? 27.340 24.430 2.614 1.00 9.67 ? 1 MET A N 1\n";
    const big = (line ++ line ++ line ++ line ++ line ++ line) ++ "_next.tag val\n";

    var t_simd = Tokenizer.init(big);
    var t_scalar = Tokenizer.init(big);

    var buf: [21]usize = undefined;
    _ = &buf;
    var slices: [21][]const u8 = undefined;
    var total: usize = 0;
    while (true) {
        const k = t_simd.nextPlainValues(&slices);
        if (k == 0) break;
        for (slices[0..k]) |s| {
            const expected = t_scalar.next().value;
            try std.testing.expectEqualStrings(expected.text, s);
            total += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 21 * 6), total);
    try std.testing.expectEqualStrings("_next.tag", t_simd.next().tag);

    var t_skip = Tokenizer.init(big);
    try std.testing.expectEqual(@as(usize, 21 * 6), t_skip.skipPlainValues());
    try std.testing.expectEqualStrings("_next.tag", t_skip.next().tag);
}
