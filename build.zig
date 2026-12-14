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
    // libm is part of libc on Android/musl/Apple targets; only link it separately on glibc.
    const is_apple = blk: {
        const tag = target.query.os_tag orelse break :blk false;
        break :blk tag == .ios or tag == .macos or tag == .tvos or tag == .watchos or tag == .visionos or tag == .maccatalyst or tag == .driverkit;
    };
    if (!is_apple and target.query.abi != .android and target.query.abi != .musl) {
        mod.linkSystemLibrary("m", .{});
    }
    if (ios_sysroot) |sr| {
        mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sr, "usr/include" }) });
        mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sr, "usr/lib" }) });
    }
    if (target.query.abi == .android) {
        if (ndk_sysroot) |sr| {
            mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sr, "usr/include" }) });
            mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sr, "usr/include/aarch64-linux-android" }) });
            mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sr, "usr/lib/aarch64-linux-android" }) });
        }
    }
    return mod;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Android: `zig build -Dtarget=aarch64-linux-android [-Dndk=/path/to/ndk]`.
    // Zig does not bundle an Android libc; headers/libs come from the NDK sysroot.
    const ndk_opt = b.option([]const u8, "ndk", "Android NDK path (for Android targets)");
    const ndk_sysroot = if (ndk_opt) |ndk| b.pathJoin(&.{ ndk, "toolchains/llvm/prebuilt/linux-x86_64/sysroot" }) else null;
    // iOS/macOS: `zig build -Dtarget=aarch64-ios [-Dios-sysroot=/path/to/iPhoneOS.sdk]`.
    // Needs macOS + Xcode (Zig cannot provide Apple SDK headers); the
    // sysroot option adds the SDK's include/lib paths like `-Dndk` does.
    const ios_sysroot = b.option([]const u8, "ios-sysroot", "iOS/macOS SDK path (for Apple targets)");
    const requested = b.standardOptimizeOption(.{});
    // The vendored QuickJS C relies on benign UB (shifts, type punning)
    // that Zig's safety checks trap on in Debug/ReleaseSafe; build
    // ReleaseFast (as cc-rs does for rquickjs).
    const optimize = if (requested == .Debug or requested == .ReleaseSafe) .ReleaseFast else requested;

    // Zig 0.16.0's DWARF writer panics ("DWARF TODO: 'NoSpaceLeft'") on this
    // codebase in Debug; strip debug symbols by default (-Dstrip=false re-enables).
    const strip = b.option(bool, "strip", "Omit debug symbols") orelse true;

    const mod = libModule(b, target, optimize, strip, false, ndk_sysroot, ios_sysroot);

    const lib = b.addLibrary(.{
        .name = "ytmusic",
        .root_module = mod,
        .use_llvm = true,
    });
    b.installArtifact(lib);

    // The probe example (examples/probe.rs port). Desktop CLI only:
    // linking an executable needs crt objects Zig provides solely for
    // desktop targets — Android/iOS/wasm consumers link libytmusic
    // into their own binary instead.
    const os_tag = target.query.os_tag orelse .other;
    const is_apple = blk: {
        const tag = target.query.os_tag orelse break :blk false;
        break :blk tag == .ios or tag == .macos or tag == .tvos or tag == .watchos or tag == .visionos or tag == .maccatalyst or tag == .driverkit;
    };
    const no_probe = is_apple or target.query.abi == .android or os_tag == .wasi or os_tag == .emscripten or os_tag == .freestanding;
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
        "-Ivendor/quickjs",
        "--dep", "ytmusic",
        "-Mroot=examples/web/main.zig",
        "-cflags", "-O2", "-DCONFIG_VERSION=\"2025-04-26\"", "-D_GNU_SOURCE", "-Wno-unused-parameter", "-Wno-sign-compare", "-mexception-handling", "-mllvm", "-wasm-enable-sjlj", "--",
        "vendor/quickjs/quickjs.c",
        "vendor/quickjs/libregexp.c",
        "vendor/quickjs/libunicode.c",
        "vendor/quickjs/dtoa.c",
        "vendor/quickjs/cutils.c",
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
