//! BinaryCIF 0.3.x codec: MessagePack, schema-free Document encoder/decoder,
//! and lazy WASM-safe column-level reader.

pub const document = @import("bcif/document.zig");
pub const msgpack = @import("bcif/msgpack.zig");
pub const int_encoding = @import("bcif/int_encoding.zig");
pub const encode_mod = @import("bcif/encode.zig");
pub const decode_mod = @import("bcif/decode.zig");
pub const column = @import("bcif/column.zig");

pub const Document = document.Document;
pub const DataBlock = document.DataBlock;
pub const Category = document.Category;
pub const Column = document.Column;
pub const Value = document.Value;
pub const ValueKind = document.ValueKind;

pub const encode = encode_mod.encode;
pub const encodeAllStrings = encode_mod.encodeAllStrings;
pub const encodeWithOptions = encode_mod.encodeWithOptions;
pub const EncodeOptions = encode_mod.Options;
pub const EncodeError = encode_mod.EncodeError;

pub const parse = decode_mod.parse;
pub const parseWithLimits = decode_mod.parseWithLimits;
pub const Limits = decode_mod.Limits;
pub const ParseError = decode_mod.ParseError;

pub const looksLike = column.looksLike;

test {
    _ = document;
    _ = msgpack;
    _ = int_encoding;
    _ = encode_mod;
    _ = decode_mod;
    _ = column;
}
