const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const linkage = b.option(std.builtin.LinkMode, "linkage", "Library linkage mode") orelse .dynamic;
    const ndk = b.option([]const u8, "ndk", "Android NDK path (for Android targets)");
    const ios_sysroot = b.option([]const u8, "ios-sysroot", "iOS/macOS SDK path (for Apple targets)");
    const strip = b.option(bool, "strip", "Omit debug symbols") orelse true;

    const dep = b.dependency("ytmusic", .{
        .target = target,
        .optimize = optimize,
        .linkage = linkage,
        .ndk = ndk,
        .@"ios-sysroot" = ios_sysroot,
        .strip = strip,
    });

    const is_android = blk: {
        const abi = target.query.abi orelse break :blk false;
        break :blk abi == .android or abi == .androideabi;
    };
    // Mirrors ytmusic's build.zig: on Android with dynamic linkage
    // the .so is produced by an NDK clang step on the dependency's
    // install step (no installable artifact is registered), so run
    // that step and copy the .so into our prefix. Everywhere else
    // the dependency registers its library artifact; install it.
    if (is_android and linkage == .dynamic and ndk != null) {
        const dep_install_step = dep.builder.getInstallStep();
        b.getInstallStep().dependOn(dep_install_step);
        const src_path = dep.builder.getInstallPath(.lib, "libytmusic.so");
        const dest_path = b.getInstallPath(.lib, "libytmusic.so");
        if (!std.mem.eql(u8, src_path, dest_path)) {
            const copy = b.addInstallFileWithDir(.{ .cwd_relative = src_path }, .lib, "libytmusic.so");
            copy.step.dependOn(dep_install_step);
            b.getInstallStep().dependOn(&copy.step);
        }
    } else {
        b.installArtifact(dep.artifact("ytmusic"));
    }
}
