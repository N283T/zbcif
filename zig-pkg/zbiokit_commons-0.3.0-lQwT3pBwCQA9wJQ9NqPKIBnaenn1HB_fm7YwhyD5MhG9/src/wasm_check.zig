//! Compile-time verification that WASM-safe modules build cleanly on wasm32-freestanding.

const cif = @import("io/cif.zig");
const cif_stream = @import("io/cif_stream.zig");
const bcif = @import("io/bcif.zig");
const gzip = @import("io/gzip.zig");
const zstd = @import("io/zstd.zig");
const compress = @import("io/compress.zig");
const traj = @import("io/traj.zig");
const simd = @import("simd.zig");
const spatial = @import("spatial.zig");
const core = @import("core.zig");

export fn check_cif(ptr: [*]const u8, len: usize) usize {
    var tok = cif.Tokenizer.init(ptr[0..len]);
    var count: usize = 0;
    while (true) {
        switch (tok.next()) {
            .eof, .err => break,
            else => count += 1,
        }
    }
    return count;
}

export fn check_simd(x: f64) f64 {
    const d = simd.distanceSquaredBatch4(.{ .x = x, .y = 0, .z = 0 }, .{
        .{ .x = 1, .y = 0, .z = 0 },
        .{ .x = 0, .y = 1, .z = 0 },
        .{ .x = 0, .y = 0, .z = 1 },
        .{ .x = 1, .y = 1, .z = 1 },
    });
    return d[0] + simd.fastAcos(0.5) + simd.fastAtan2(1.0, 2.0);
}

export fn check_core(z: u8) f64 {
    const el = core.element.fromAtomicNumber(z);
    const fs = core.FixedString(4).fromSlice(el.symbol());
    return el.mass() + @as(f64, @floatFromInt(fs.len));
}

export fn check_compress_sniff(ptr: [*]const u8, len: usize) u8 {
    return @backingInt(compress.detectMagic(ptr[0..len]));
}

export fn check_spatial_inv(reach: f64) f64 {
    return spatial.invCell(reach);
}

export fn check_bcif_sniff(ptr: [*]const u8, len: usize) u8 {
    return @intFromBool(bcif.looksLike(ptr[0..len]));
}

comptime {
    _ = cif_stream.Tokenizer;
    _ = bcif.encode;
    _ = bcif.parse;
    _ = bcif.column.Container.open;
    _ = gzip.decompressSlice;
    _ = gzip.compressSlice;
    _ = gzip.GzipReader;
    _ = zstd.decompressSlice;
    _ = compress.decompressMaybeSlice;
    _ = traj.xtc.XtcReader.fromBytes;
    _ = traj.trr.TrrReader.fromBytes;
    _ = traj.dcd.DcdReader.fromBytes;
    _ = traj.gro.parse;
    _ = traj.prmtop.parseTopology;
    _ = spatial.Grid;
    _ = spatial.SparseGrid;
    _ = spatial.AutoGrid;
    _ = core.altloc.resolve;
}
