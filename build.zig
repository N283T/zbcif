const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const commons = b.dependency("zbiokit_commons", .{
        .target = target,
        .optimize = optimize,
    });

    const library = b.addModule("zbcif", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "zbiokit_bcif", .module = commons.module("bcif") },
        },
    });

    const exe = b.addExecutable(.{
        .name = "zbcif",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zbcif", .module = library }},
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run zbcif").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = library });
    b.step("test", "Run library tests").dependOn(&b.addRunArtifact(tests).step);
}
