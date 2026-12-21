//! Standalone entry point for the `traj` module.
//!
//! Lives directly under `src/` so relative imports into `src/io/traj/` and
//! `src/core/` stay inside the module root directory when consumers import
//! `zbiokit_commons.module("traj")` without the umbrella module.

const traj = @import("io/traj.zig");

pub const types = traj.types;
pub const element = traj.element;
pub const xtc = traj.xtc;
pub const trr = traj.trr;
pub const dcd = traj.dcd;
pub const nc = traj.nc;
pub const gro = traj.gro;
pub const prmtop = traj.prmtop;
pub const xdr = traj.xdr;
pub const source = traj.source;
pub const io = traj.io;
