const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Fine-grained standalone modules (narrow dependencies).
    const cif_mod = b.addModule("cif", .{
        .root_source_file = b.path("src/io/cif.zig"),
        .target = target,
        .optimize = optimize,
    });
    const cif_stream_mod = b.addModule("cif_stream", .{
        .root_source_file = b.path("src/io/cif_stream.zig"),
        .target = target,
        .optimize = optimize,
    });
    const bcif_mod = b.addModule("bcif", .{
        .root_source_file = b.path("src/io/bcif.zig"),
        .target = target,
        .optimize = optimize,
    });
    const compress_mod = b.addModule("compress", .{
        .root_source_file = b.path("src/io/compress.zig"),
        .target = target,
        .optimize = optimize,
    });
    const file_mod = b.addModule("file", .{
        .root_source_file = b.path("src/io/file.zig"),
        .target = target,
        .optimize = optimize,
    });
    const traj_mod = b.addModule("traj", .{
        .root_source_file = b.path("src/traj_root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const thread_mod = b.addModule("thread", .{
        .root_source_file = b.path("src/thread.zig"),
        .target = target,
        .optimize = optimize,
    });
    const simd_mod = b.addModule("simd", .{
        .root_source_file = b.path("src/simd.zig"),
        .target = target,
        .optimize = optimize,
    });
    const spatial_mod = b.addModule("spatial", .{
        .root_source_file = b.path("src/spatial.zig"),
        .target = target,
        .optimize = optimize,
    });
    const core_mod = b.addModule("core", .{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Umbrella module re-exporting all submodules.
    const root_mod = b.addModule("zbiokit_commons", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Unit tests (plus compile-check every standalone module on its own root so
    // an out-of-module-path @import can never slip past CI).
    const test_step = b.step("test", "Run all unit tests");
    const root_tests = b.addTest(.{ .root_module = root_mod });
    test_step.dependOn(&b.addRunArtifact(root_tests).step);
    for ([_]*std.Build.Module{
        cif_mod,
        cif_stream_mod,
        bcif_mod,
        compress_mod,
        file_mod,
        traj_mod,
        thread_mod,
        simd_mod,
        spatial_mod,
        core_mod,
    }) |standalone_mod| {
        const check = b.addTest(.{ .root_module = standalone_mod });
        test_step.dependOn(&check.step);
    }

    // Compile-check WASM-safe modules for wasm32-freestanding.
    const wasm_step = b.step("wasm-check", "Compile-check WASM-safe modules on wasm32-freestanding");
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const wasm_check_mod = b.createModule(.{
        .root_source_file = b.path("src/wasm_check.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSmall,
    });
    const wasm_obj = b.addObject(.{
        .name = "zbiokit_commons_wasm_check",
        .root_module = wasm_check_mod,
    });
    wasm_step.dependOn(&wasm_obj.step);

    // Cross-compile check for Linux & Windows (compiles test binaries without running).
    const cross_step = b.step("cross-check", "Cross-compile check for Linux x86_64 and Windows x86_64");
    for ([_]std.Target.Query{
        .{ .cpu_arch = .x86_64, .os_tag = .linux },
        .{ .cpu_arch = .x86_64, .os_tag = .windows },
    }) |query| {
        const cross_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = b.resolveTargetQuery(query),
            .optimize = optimize,
        });
        const cross_tests = b.addTest(.{ .root_module = cross_mod });
        cross_step.dependOn(&cross_tests.step);
    }

    // Autodoc step.
    const docs_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "zbiokit_commons",
        .root_module = root_mod,
    });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_lib.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Emit autodoc to zig-out/docs");
    docs_step.dependOn(&install_docs.step);

    _ = .{ cif_mod, cif_stream_mod, bcif_mod, compress_mod, file_mod, traj_mod, thread_mod, simd_mod, spatial_mod, core_mod };
}
