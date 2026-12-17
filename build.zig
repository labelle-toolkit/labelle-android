//! labelle-android — shared Android platform services for the labelle backends
//! (labelle-bgfx#149, phase 1).
//!
//! ONE module, `labelle_android` (the assembler's `labelle_<name>` alias for a
//! plugin named `android`), rooted at `src/root.zig`. Every package file is
//! reached from that root by relative import INSIDE the module; consumers only
//! ever `@import("labelle_android")` and never root a second module at
//! `dep.path("src/...")` (a file may belong to exactly one module root).
//!
//! Unlike `labelle-android-gamepad` (which hands its `.c` to the consumer),
//! this package compiles its own JNI C: it owns the NDK sysroot helper, so it
//! can wire the Bionic headers onto its own module. The same helper is
//! exported for consumers (`@import("labelle_android").addAndroidSysroot`).
const std = @import("std");

// The NDK helpers live in `platform.hook.zig`, the std-only platform provider
// hook (labelle-assembler#996 contract v1, labelle-android#59). They are
// re-exported here unchanged so a renderer that still does a top-level
// `@import("labelle_android")` from its build script (labelle-bgfx before #303)
// keeps compiling.
const hook = @import("platform.hook.zig");
pub const NdkPaths = hook.NdkPaths;
pub const isAndroidTarget = hook.isAndroidTarget;
pub const unsupported_abi_message = hook.unsupported_abi_message;
pub const isUnsupportedAndroidTarget = hook.isUnsupportedAndroidTarget;
pub const ResolveOptions = hook.ResolveOptions;
pub const resolveNdk = hook.resolveNdk;
pub const addAndroidSysroot = hook.addAndroidSysroot;
pub const nativeAppGlueDir = hook.nativeAppGlueDir;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const is_android = isAndroidTarget(target.result);
    // Decided before any NDK discovery: a 32-bit Android target must get the
    // one clear message even with no NDK installed (labelle-android#10).
    const unsupported = isUnsupportedAndroidTarget(target.result);

    const mod = b.addModule("labelle_android", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        // libc `setenv`/`getenv` + the JNI C below. Off Android nothing in the
        // module references libc (nor the AAudio/MediaCodec externs:
        // `aaudio.zig`'s `ensureStarted`/`stop` and `video/*`'s decoders are
        // comptime-gated stubs off Android).
        .link_libc = is_android,
    });
    if (is_android and !unsupported) {
        // Sysroot BEFORE the C sources (see `addAndroidSysroot`).
        _ = addAndroidSysroot(b, mod, target);
        mod.addCSourceFiles(.{
            .files = &.{
                "src/jni/intent_extras.c",
                "src/jni/debuggable.c",
                "src/jni/window_relayout.c",
                "src/jni/renderer_query.c",
                "src/jni/activity_finish.c",
                "src/jni/asset_fd.c",
                "src/jni/text_input.c",
            },
            .flags = &.{ "-std=c11", "-Wall" },
        });
        mod.linkSystemLibrary("android", .{});
        mod.linkSystemLibrary("log", .{});
        // `dlsym` (crash_guard's runtime lookup of labelle-bgfx's frame
        // counter, labelle-android#28).
        mod.linkSystemLibrary("dl", .{});
        // `aaudio.zig` (the AAudio output device, phase 1c) is pure `extern fn`
        // against libaaudio (API 26+); the link propagates to any consumer
        // module that imports `labelle_android`.
        mod.linkSystemLibrary("aaudio", .{});
        // `video/decoder.zig` + `video/audio_track.zig` (MediaCodec video and
        // audio-track decode, phase 1d) are pure `extern fn` against
        // libmediandk (AMediaExtractor / AMediaCodec / AImageReader, API 28+
        // for the `*64` fd variants); the link propagates the same way.
        mod.linkSystemLibrary("mediandk", .{});
    }

    const test_step = b.step("test", "Run labelle-android unit tests");

    // 32-bit Android: fail every step with the one clear message rather than
    // a wall of atomics errors from `aaudio.zig` (labelle-android#10).
    if (unsupported) {
        const fail = b.addFail(unsupported_abi_message);
        b.default_step.dependOn(&fail.step);
        test_step.dependOn(&fail.step);
    }

    // Host-run tests (pure Zig: the intent allow-list / decision, the video
    // `yuv`/`planes` helpers), pinned to the host so
    // `-Dtarget=aarch64-linux-android` never tries to execute a foreign
    // binary.
    const host = b.resolveTargetQuery(.{});
    const host_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = host,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(host_tests).step);

    // The NDK-selection rule and `isAndroidTarget` are tested in THIS file;
    // a test artifact rooted here runs them on the host.
    const build_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("build.zig"),
            .target = host,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(build_tests).step);

    // ── Provider host tool (labelle-cli#405) ──────────────────────────────
    // `bin/labelle-android`, the one executable every command/hook in
    // `plugin.labelle` names. The CLI builds it with `zig build --system
    // <cache> install-provider`, which disables dependency fetching, so it
    // must stay dependency-free (std only). Always built for the host,
    // whatever `-Dtarget` says.
    const provider_module = b.createModule(.{
        .root_source_file = b.path("tools/main.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        // The launcher-icon PNG decode/encode: stb_image / stb_image_write,
        // vendored as C (no package fetch under `--system`).
        .link_libc = true,
    });
    provider_module.addCSourceFile(.{ .file = b.path("tools/vendor/stb_image_impl.c"), .flags = &.{"-std=c99"} });
    provider_module.addIncludePath(b.path("tools/vendor"));
    // `tools/main.zig`'s test checks its routing table against the manifest.
    provider_module.addAnonymousImport("plugin.labelle", .{ .root_source_file = b.path("plugin.labelle") });
    // The prebuilt `LabelleActivity` dex the packager writes into every APK
    // (`java/build-dex.sh` regenerates it), so packaging needs no JDK compiler.
    provider_module.addAnonymousImport("classes.dex", .{ .root_source_file = b.path("java/classes.dex") });
    const provider = b.addExecutable(.{ .name = "labelle-android", .root_module = provider_module });
    b.step("install-provider", "Install the labelle-cli provider tool (bin/labelle-android)")
        .dependOn(&b.addInstallArtifact(provider, .{}).step);
    const provider_tests = b.addRunArtifact(b.addTest(.{ .root_module = provider_module }));
    b.step("test-provider", "Run the provider host-tool tests (wire contract, settings, doctor)")
        .dependOn(&provider_tests.step);
    test_step.dependOn(&provider_tests.step);

    // Android compile-check (object emission, as labelle-bgfx's
    // `android_app_tests` does): proves the JNI C and the `extern "c"`
    // bindings compile against the NDK. Depends on the compile step, never a
    // run step.
    if (is_android and !unsupported) {
        const android_check = b.addTest(.{ .root_module = mod });
        test_step.dependOn(&android_check.step);
    }
}

test {
    _ = hook;
}
