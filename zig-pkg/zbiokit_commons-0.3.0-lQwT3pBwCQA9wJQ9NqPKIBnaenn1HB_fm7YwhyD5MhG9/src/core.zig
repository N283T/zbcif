//! Small, zero-dependency, WASM-safe core types shared across ZBioKit tools.

pub const fixed_string = @import("core/fixed_string.zig");
pub const element = @import("core/element.zig");
pub const altloc = @import("core/altloc.zig");

pub const FixedString = fixed_string.FixedString;
pub const FixedString4 = fixed_string.FixedString4;
pub const FixedString5 = fixed_string.FixedString5;
pub const Element = element.Element;
pub const AltLocMode = altloc.AltLocMode;
pub const AltLocSetting = altloc.AltLocSetting;

test {
    _ = fixed_string;
    _ = element;
    _ = altloc;
}
