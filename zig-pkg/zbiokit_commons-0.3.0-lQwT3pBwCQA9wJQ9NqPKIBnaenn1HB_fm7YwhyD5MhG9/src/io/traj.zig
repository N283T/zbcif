//! Standalone molecular dynamics trajectory and topology I/O.
//!
//! Provenance: migrated from `ztraj`'s `ztraj-io` module (`@ 6a9780c`) so
//! trajectory consumers (`zsasa`, `ztopo`, `zinterface`, `zdepict`, `zpocket`)
//! can read XTC, TRR, DCD, NetCDF, GRO, and PRMTOP without depending on `ztraj`
//! (eliminating the `zsasa` <-> `ztraj` repository cycle).
//!
//! `fromBytes` readers (`xtc`, `trr`, `dcd`) and text topology parsers (`gro`,
//! `prmtop`) compile cleanly on `wasm32-freestanding`.

pub const types = @import("traj/types.zig");
pub const element = @import("../core/element.zig");

pub const xtc = @import("traj/xtc.zig");
pub const trr = @import("traj/trr.zig");
pub const dcd = @import("traj/dcd.zig");
pub const nc = @import("traj/nc.zig");
pub const gro = @import("traj/gro.zig");
pub const prmtop = @import("traj/prmtop.zig");
pub const xdr = @import("traj/xdr.zig");
pub const source = @import("traj/source.zig");

/// Compatibility namespace matching `ztraj.io` (`ztraj.io.xtc`, etc.).
pub const io = struct {
    pub const xtc = @import("traj/xtc.zig");
    pub const trr = @import("traj/trr.zig");
    pub const dcd = @import("traj/dcd.zig");
    pub const nc = @import("traj/nc.zig");
    pub const gro = @import("traj/gro.zig");
    pub const prmtop = @import("traj/prmtop.zig");
    pub const xdr = @import("traj/xdr.zig");
    pub const source = @import("traj/source.zig");
};

test {
    _ = types;
    _ = xtc;
    _ = trr;
    _ = dcd;
    _ = nc;
    _ = gro;
    _ = prmtop;
    _ = xdr;
    _ = source;
}
