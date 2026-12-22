const std = @import("std");

fn dirExists(b: *std.Build, path: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(b.graph.io, path, .{}) catch return false;
    dir.close(b.graph.io);
    return true;
}

fn hasSysroot(b: *std.Build, ndk_dir: []const u8) bool {
    const prebuilt = switch (b.graph.host.result.os.tag) {
        .macos => "darwin-x86_64",
        .windows => "windows-x86_64",
        else => "linux-x86_64",
    };
    return dirExists(b, b.pathJoin(&.{ ndk_dir, "toolchains/llvm/prebuilt", prebuilt, "sysroot" }));
}

/// Explicit `-Dndk` wins; otherwise ANDROID_NDK_HOME, then the
/// highest-version NDK under the usual SDK locations. Mirrors the
/// autodetection in the repo-root build.zig (the hook recipe passes
/// neither, and the Android clang-link branch below needs to know
/// whether the dependency will produce the .so itself).
fn resolveNdk(b: *std.Build, explicit: ?[]const u8, target: std.Build.ResolvedTarget) ?[]const u8 {
    if (target.query.abi != .android and target.query.abi != .androideabi) return null;
    if (explicit) |p| {
        if (p.len != 0) return p;
    }
    const env = &b.graph.environ_map;
    if (env.get("ANDROID_NDK_HOME")) |p| {
        if (hasSysroot(b, p)) return p;
    }
    var roots: [4]?[]const u8 = .{ null, null, null, null };
    if (env.get("ANDROID_SDK_ROOT")) |p| roots[0] = b.pathJoin(&.{ p, "ndk" });
    if (env.get("ANDROID_HOME")) |p| roots[1] = b.pathJoin(&.{ p, "ndk" });
    if (env.get("HOME")) |h| {
        roots[2] = b.pathJoin(&.{ h, "Android/Sdk/ndk" });
        roots[3] = b.pathJoin(&.{ h, "Library/Android/sdk/ndk" });
    }
    var best: ?[]const u8 = null;
    var best_name: []const u8 = "";
    // std.Io.Dir.iterate() panics with BADF in the build runner on
    // Zig 0.16.0, hence listing via the host `ls` (as in build.zig).
    for (roots) |maybe_root| {
        const root = maybe_root orelse continue;
        const result = std.process.run(b.allocator, b.graph.io, .{ .argv = &.{ "ls", "-1", root } }) catch continue;
        defer b.allocator.free(result.stdout);
        defer b.allocator.free(result.stderr);
        var lines = std.mem.splitScalar(u8, result.stdout, '\n');
        while (lines.next()) |name_raw| {
            const name = std.mem.trim(u8, name_raw, " \t\r");
            if (name.len == 0 or name[0] == '.') continue;
            const cand = b.pathJoin(&.{ root, name });
            if (hasSysroot(b, cand) and std.mem.order(u8, name, best_name) == .gt) {
                best_name = name;
                best = cand;
            }
        }
    }
    return best;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const linkage = b.option(std.builtin.LinkMode, "linkage", "Library linkage mode") orelse .dynamic;
    const ndk = resolveNdk(b, b.option([]const u8, "ndk", "Android NDK path (for Android targets)"), target);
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
