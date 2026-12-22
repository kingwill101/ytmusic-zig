const std = @import("std");

/// The ytmusic library module for `target`. `web_fetch` turns on the
/// host-fetch HTTP transport (browser wasm builds; see examples/web).
fn libModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip: bool,
    web_fetch: bool,
    ndk_sysroot: ?[]const u8,
    ios_sysroot: ?[]const u8,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .pic = true,
    });
    const opts = b.addOptions();
    opts.addOption(bool, "web_fetch", web_fetch);
    mod.addImport("build_options", opts.createModule());

    // QuickJS: vendored bellard sources (the engine rquickjs embeds),
    // glued in src/qjs.zig. zig-quickjs-ng was tried first and dropped:
    // its engine needed >600s to preprocess the current player script
    // where upstream QuickJS takes ~43s (see PORTING.md).
    mod.link_libc = true;
    // QuickJS uses setjmp/longjmp for JS exceptions; wasi-libc's
    // setjmp.h requires the wasm exception-handling proposal (sjlj).
    const is_wasm = blk: {
        const tag = target.query.os_tag orelse break :blk false;
        break :blk tag == .wasi or tag == .emscripten or tag == .freestanding;
    };
    mod.addIncludePath(b.path("vendor/quickjs"));
    const c_flags: []const []const u8 = if (is_wasm)
        &.{ "-O2", "-DCONFIG_VERSION=\"2025-04-26\"", "-D_GNU_SOURCE", "-Wno-unused-parameter", "-Wno-sign-compare", "-mexception-handling", "-mllvm", "-wasm-enable-sjlj" }
    else
        &.{ "-O2", "-DCONFIG_VERSION=\"2025-04-26\"", "-D_GNU_SOURCE", "-Wno-unused-parameter", "-Wno-sign-compare" };
    mod.addCSourceFiles(.{
        .files = &.{
            "vendor/quickjs/quickjs.c",
            "vendor/quickjs/libregexp.c",
            "vendor/quickjs/libunicode.c",
            "vendor/quickjs/dtoa.c",
            "vendor/quickjs/cutils.c",
        },
        .flags = c_flags,
    });
    // Android links libm at the final NDK Clang step, after the static archive.
    const is_apple = blk: {
        const tag = target.query.os_tag orelse break :blk false;
        break :blk tag == .ios or tag == .macos or tag == .tvos or tag == .watchos or tag == .visionos or tag == .maccatalyst or tag == .driverkit;
    };
    if (!is_apple and target.query.abi != .android and target.query.abi != .androideabi and target.query.abi != .musl) {
        mod.linkSystemLibrary("m", .{});
    }
    if (ios_sysroot) |sr| {
        mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sr, "usr/include" }) });
        mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sr, "usr/lib" }) });
    }
    if (target.query.abi == .android or target.query.abi == .androideabi) {
        mod.addCSourceFile(.{ .file = b.path("src/android_signals.c") });
        if (ndk_sysroot) |sr| {
            const arch_dir = blk: {
                const a = target.query.cpu_arch orelse break :blk null;
                break :blk switch (a) {
                    .aarch64 => "aarch64-linux-android",
                    .x86_64 => "x86_64-linux-android",
                    .arm => "arm-linux-androideabi",
                    else => null,
                };
            };
            if (arch_dir) |ad| {
                mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sr, "usr/include" }) });
                mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sr, "usr/include", ad }) });
                mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sr, "usr/lib", ad }) });
            }
        }
    }
    return mod;
}

fn dirExists(b: *std.Build, path: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(b.graph.io, path, .{}) catch return false;
    dir.close(b.graph.io);
    return true;
}

fn ndkSysrootFor(b: *std.Build, ndk_dir: []const u8) ?[]const u8 {
    const prebuilt = switch (b.graph.host.result.os.tag) {
        .macos => "darwin-x86_64",
        .windows => "windows-x86_64",
        else => "linux-x86_64",
    };
    const candidate = b.pathJoin(&.{ ndk_dir, "toolchains/llvm/prebuilt", prebuilt, "sysroot" });
    return if (dirExists(b, candidate)) candidate else null;
}

/// Explicit `-Dndk` wins; otherwise ANDROID_NDK_HOME, then the
/// highest-version NDK under the usual SDK locations.
fn resolveNdkSysroot(b: *std.Build, explicit: ?[]const u8, target: std.Build.ResolvedTarget) ?[]const u8 {
    if (target.query.abi != .android and target.query.abi != .androideabi) return null;
    if (explicit) |ndk| return ndkSysrootFor(b, ndk) orelse b.pathJoin(&.{ ndk, "toolchains/llvm/prebuilt/linux-x86_64/sysroot" });
    const env = &b.graph.environ_map;
    if (env.get("ANDROID_NDK_HOME")) |p| {
        if (ndkSysrootFor(b, p)) |s| return s;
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
    // Note: std.Io.Dir.iterate() panics with BADF in the build runner
    // on Zig 0.16.0 (and @cImport has no libc headers there), hence
    // listing via the host `ls` for this autodetection fallback.
    for (roots) |maybe_root| {
        const root = maybe_root orelse continue;
        const result = std.process.run(b.allocator, b.graph.io, .{ .argv = &.{ "ls", "-1", root } }) catch continue;
        defer b.allocator.free(result.stdout);
        defer b.allocator.free(result.stderr);
        var lines = std.mem.splitScalar(u8, result.stdout, '\n');
        while (lines.next()) |name_raw| {
            const name = std.mem.trim(u8, name_raw, " \t\r");
            if (name.len == 0 or name[0] == '.') continue;
            const cand_root = b.pathJoin(&.{ root, name });
            if (ndkSysrootFor(b, cand_root)) |s| {
                if (std.mem.order(u8, name, best_name) == .gt) {
                    best_name = name;
                    best = s;
                }
            }
        }
    }
    return best;
}

/// Explicit `-Dios-sysroot` wins; otherwise $SDKROOT, then the
/// default Xcode SDK for the target (device vs simulator).
fn resolveIosSysroot(b: *std.Build, explicit: ?[]const u8, target: std.Build.ResolvedTarget) ?[]const u8 {
    if (explicit) |s| return s;
    const tag = target.query.os_tag orelse return null;
    switch (tag) {
        .ios, .macos, .tvos, .watchos, .visionos, .maccatalyst => {},
        else => return null,
    }
    if (b.graph.environ_map.get("SDKROOT")) |sdk| {
        if (dirExists(b, sdk)) return sdk;
    }
    const candidates = [_][]const u8{
        "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk",
        "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator.sdk",
    };
    const want_sim = target.query.abi == .simulator;
    const ordered = if (want_sim) [_][]const u8{ candidates[1], candidates[0] } else candidates;
    for (ordered) |c| {
        if (dirExists(b, c)) return c;
    }
    return null;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Android: `zig build -Dtarget=aarch64-linux-android [-Dndk=/path/to/ndk]`.
    // Zig does not bundle an Android libc; headers/libs come from the NDK sysroot.
    const ndk_opt = b.option([]const u8, "ndk", "Android NDK path (for Android targets)");
    const ndk_sysroot = resolveNdkSysroot(b, ndk_opt, target);
    // iOS/macOS: `zig build -Dtarget=aarch64-ios [-Dios-sysroot=/path/to/iPhoneOS.sdk]`.
    // Needs macOS + Xcode (Zig cannot provide Apple SDK headers); the
    // sysroot option adds the SDK's include/lib paths like `-Dndk` does.
    const ios_opt = b.option([]const u8, "ios-sysroot", "iOS/macOS SDK path (for Apple targets)");
    const ios_sysroot = resolveIosSysroot(b, ios_opt, target);
    const requested = b.standardOptimizeOption(.{});
    // The vendored QuickJS C relies on benign UB (shifts, type punning)
    // that Zig's safety checks trap on in Debug/ReleaseSafe; build
    // ReleaseFast (as cc-rs does for rquickjs).
    const optimize = if (requested == .Debug or requested == .ReleaseSafe) .ReleaseFast else requested;

    // Zig 0.16.0's DWARF writer panics ("DWARF TODO: 'NoSpaceLeft'") on this
    // codebase in Debug; strip debug symbols by default (-Dstrip=false re-enables).
    const strip = b.option(bool, "strip", "Omit debug symbols") orelse true;
    // Dynamic linkage is what Dart FFI (native_toolchain_zig) and other
    // embedding hosts consume; static remains the CLI default.
    const linkage = b.option(std.builtin.LinkMode, "linkage", "Library linkage mode") orelse .static;

    const mod = libModule(b, target, optimize, strip, false, ndk_sysroot, ios_sysroot);

    // Zig 0.16 cannot provide an Android libc, so it cannot link a
    // dynamic library for android triples itself. Compile the static
    // archive with Zig (PIC objects, NDK headers) and link the shared
    // object with the NDK clang driver against the bionic sysroot.
    const android_clang_link = (target.query.abi == .android or target.query.abi == .androideabi) and linkage == .dynamic and ndk_sysroot != null;
    if (android_clang_link) {
        const lib = b.addLibrary(.{
            .name = "ytmusic",
            .linkage = .static,
            .root_module = mod,
            .use_llvm = true,
        });
        // NDK Clang lacks some quad-precision helpers emitted by Zig
        // (including roundq) on ARMv7 and x86_64.
        switch (target.result.cpu.arch) {
            .arm, .x86_64 => lib.bundle_compiler_rt = true,
            else => {},
        }
        const sr = ndk_sysroot.?;
        const clang = b.pathJoin(&.{ sr, "..", "bin", "clang" });
        const clang_target = blk: {
            const a = target.query.cpu_arch orelse break :blk "aarch64-linux-android29";
            break :blk switch (a) {
                .aarch64 => "aarch64-linux-android29",
                .x86_64 => "x86_64-linux-android29",
                .arm => "armv7a-linux-androideabi29",
                else => "aarch64-linux-android29",
            };
        };
        const out_path = b.getInstallPath(.lib, "libytmusic.so");
        const clang_script = b.fmt("mkdir -p \"$0\" && exec \"$1\" --sysroot=\"$2\" --target={s} -shared -o \"$3\" -Wl,--whole-archive \"$4\" -Wl,--no-whole-archive -lm -llog -Wl,--no-undefined", .{clang_target});
        const clang_cmd = b.addSystemCommand(&.{ "sh", "-c", clang_script, b.getInstallPath(.lib, "."), clang, sr, out_path });
        clang_cmd.addFileArg(lib.getEmittedBin());
        b.getInstallStep().dependOn(&clang_cmd.step);
    } else {
        const lib = b.addLibrary(.{
            .name = "ytmusic",
            .linkage = linkage,
            .root_module = mod,
            .use_llvm = true,
        });
        b.installArtifact(lib);
    }

    // The probe example (examples/probe.rs port). Desktop CLI only:
    // linking an executable needs crt objects Zig provides solely for
    // desktop targets — Android/iOS/wasm consumers link libytmusic
    // into their own binary instead.
    const os_tag = target.query.os_tag orelse .other;
    const is_apple = blk: {
        const tag = target.query.os_tag orelse break :blk false;
        break :blk tag == .ios or tag == .macos or tag == .tvos or tag == .watchos or tag == .visionos or tag == .maccatalyst or tag == .driverkit;
    };
    const no_probe = is_apple or target.query.abi == .android or target.query.abi == .androideabi or os_tag == .wasi or os_tag == .emscripten or os_tag == .freestanding;
    if (!no_probe) {
        const probe_mod = b.createModule(.{
            .root_source_file = b.path("examples/probe.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
        });
        // The ytmusic module carries the QuickJS C sources; adding them here
        // again would duplicate every symbol at link time.
        probe_mod.addImport("ytmusic", mod);
        const probe = b.addExecutable(.{
            .name = "probe",
            .root_module = probe_mod,
            .use_llvm = true,
        });
        b.installArtifact(probe);
    }

    const tests = b.addTest(.{ .root_module = mod, .use_llvm = true });
    // Wasm consumers need a real stack matching the raised QuickJS
    // logical cap in deobf.zig (JS_STACK); native executables get
    // this from the OS thread stack instead.
    if (os_tag == .wasi or os_tag == .emscripten or os_tag == .freestanding) {
        tests.stack_size = 128 * 1024 * 1024;
    }
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run unit tests").dependOn(&run_tests.step);

    // Browser build: `zig build web` → web/ytmusic.wasm (wasm32-wasi
    // module with the host-fetch transport; driven by web/app.js).
    // Driven through `zig build-exe` directly because wasi executables
    // export only memory/_start by default and the build API offers no
    // way to pass `--export=<symbol>`; the page drives ytm_* functions.
    const web_step = b.step("web", "Build the browser wasm module to web/ytmusic.wasm");
    const web_cmd = b.addSystemCommand(&[_][]const u8{
        b.graph.zig_exe,
        "build-exe",
        "-target", "wasm32-wasi",
        b.fmt("-O{s}", .{@tagName(optimize)}),
        "-fllvm",
        "-lc",
        "--dep", "ytmusic",
        "-Mroot=examples/web/main.zig",
        "-cflags", "-O2", "-DCONFIG_VERSION=\"2025-04-26\"", "-D_GNU_SOURCE", "-Wno-unused-parameter", "-Wno-sign-compare", "-mexception-handling", "-mllvm", "-wasm-enable-sjlj", "--",
        "vendor/quickjs/quickjs.c",
        "vendor/quickjs/libregexp.c",
        "vendor/quickjs/libunicode.c",
        "vendor/quickjs/dtoa.c",
        "vendor/quickjs/cutils.c",
        "-Ivendor/quickjs",
        "--dep", "build_options",
        "-Mytmusic=src/lib.zig",
        "-Mbuild_options=examples/web/build_options.zig",
        "--export=ytm_search",
        "--export=ytm_version",
        "--export=ytm_result_len",
        "--export=ytm_alloc",
        "--export=ytm_free",
        "--export=ytm_setResponse",
        "--stack", "134217728", // 128 MiB: match deobf.zig's wasm JS stack cap
        "--name", "ytmusic",
        "-femit-bin=web/ytmusic.wasm",
    });
    web_cmd.setCwd(b.path("."));
    if (strip) web_cmd.addArg("-fstrip");
    web_step.dependOn(&web_cmd.step);
}
