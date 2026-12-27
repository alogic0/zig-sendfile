const std = @import("std");

const release_version = "0.1.0";

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("sendfile", .{
        .root_source_file = b.path("src/root.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = optimize,
    });
    if (b.pkg_hash.len != 0) return;

    const check = b.step("check", "Type-check the writer and tests without running them");
    check.dependOn(&b.addTest(.{ .root_module = module }).step);
    b.getInstallStep().dependOn(check);

    const tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
    tests.has_side_effects = true;
    const test_step = b.step("test", "Run unit and loopback tests");
    test_step.dependOn(&tests.step);

    if (b.lazyDependency("package_version", .{
        .target = b.graph.host,
        .optimize = optimize,
    })) |package_version| {
        const updater = package_version.artifact("zig-package-version");
        const run_version = b.addRunArtifact(updater);
        run_version.setCwd(b.path("."));
        run_version.addPassthruArgs();
        b.step("version", "Read or set the package version").dependOn(&run_version.step);

        const check_version = b.addRunArtifact(updater);
        check_version.setCwd(b.path("."));
        check_version.addArg("get");
        check_version.expectStdOutEqual(release_version ++ "\n");
        check_version.has_side_effects = true;

        const version_tests = b.addTest(.{ .root_module = package_version.module("package_version") });
        const test_version = b.step("test-package-version", "Check release fields and run the version helper tests");
        test_version.dependOn(&check_version.step);
        test_version.dependOn(&b.addRunArtifact(version_tests).step);
        test_step.dependOn(test_version);
    }
}
