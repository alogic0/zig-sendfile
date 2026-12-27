const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sendfile = b.dependency("zig_sendfile", .{ .target = target, .optimize = optimize });
    const module = b.createModule(.{
        .root_source_file = b.path("fixture.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "sendfile", .module = sendfile.module("sendfile") }},
    });
    b.installArtifact(b.addExecutable(.{ .name = "sendfile-fixture", .root_module = module }));
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
    tests.has_side_effects = true;
    b.step("test", "Check the independent loopback fixture").dependOn(&tests.step);
}
