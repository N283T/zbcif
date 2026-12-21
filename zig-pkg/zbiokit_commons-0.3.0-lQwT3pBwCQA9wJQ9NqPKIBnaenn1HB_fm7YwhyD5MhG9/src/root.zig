//! zbiokit-commons — shared Zig 0.17 infrastructure for ZBioKit tools.

pub const io = struct {
    pub const cif = @import("io/cif.zig");
    pub const cif_stream = @import("io/cif_stream.zig");
    pub const bcif = @import("io/bcif.zig");
    pub const gzip = @import("io/gzip.zig");
    pub const zstd = @import("io/zstd.zig");
    pub const compress = @import("io/compress.zig");
    pub const file = @import("io/file.zig");
    pub const traj = @import("io/traj.zig");
};

pub const thread = @import("thread.zig");
pub const simd = @import("simd.zig");
pub const spatial = @import("spatial.zig");
pub const core = @import("core.zig");

test {
    _ = io.cif;
    _ = io.cif_stream;
    _ = io.bcif;
    _ = io.gzip;
    _ = io.zstd;
    _ = io.compress;
    _ = io.file;
    _ = io.traj;
    _ = thread;
    _ = simd;
    _ = spatial;
    _ = core;
}
