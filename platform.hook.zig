//! labelle-android platform provider hook (labelle-assembler#996 contract v1,
//! labelle-android#59).
//!
//! std only: the assembler stages this file next to a generated game's
//! `build.zig`, where no labelle-android module exists. Everything here takes
//! its inputs from `b` and `ctx`.
//!
//! - `configure` runs before the renderer's `b.dependency`. It resolves the NDK
//!   once and returns the settings a renderer's build script needs as
//!   `dep_options` (forwarded by name when the renderer's manifest lists them
//!   in `.platform_options`):
//!     android_ndk_sysroot      `<ndk>/toolchains/llvm/prebuilt/<host>/sysroot`
//!     android_api              the `__ANDROID_API__` C is compiled against
//!     android_native_app_glue  `<ndk>/sources/android/native_app_glue`
//!   A standalone renderer build (no assembler) passes the same names as
//!   `-D` options.
//! - `wire` runs once on the game `.so`: the per-API NDK library path and the
//!   `libc.txt` Zig needs to link against Bionic.
//!
//! The same helpers (`resolveNdk`, `addAndroidSysroot`, `nativeAppGlueDir`, ...)
//! are re-exported from `build.zig` for renderers that still import
//! `labelle_android` from their build script. NDK discovery runs only for an
//! Android target: the assembler never selects this provider for another one.
const std = @import("std");
const builtin = @import("builtin");

/// The platform hook contract this file implements.
pub const contract_version: u32 = 1;

/// Resolved NDK sysroot paths + API level for one Android target.
pub const NdkPaths = struct {
    /// `<ndk>/toolchains/llvm/prebuilt/<host>/sysroot`.
    sysroot: []const u8,
    /// `<sysroot>/usr/include`.
    inc_common: []const u8,
    /// `<sysroot>/usr/include/<triple>`.
    inc_arch: []const u8,
    /// `<sysroot>/usr/lib/<triple>/<api>` — where `libandroid.so`, `liblog.so`
    /// etc. live.
    lib_path: []const u8,
    /// The `__ANDROID_API__` the C is compiled against.
    android_api: []const u8,
};

/// True for the four Android ABIs (arm64/x86_64 `.android`, arm/x86
/// `.androideabi`).
pub fn isAndroidTarget(t: std.Target) bool {
    return t.abi == .android or t.abi == .androideabi;
}

/// labelle-android#10: the toolkit builds, packages and ships 64-bit Android
/// only — the labelle CLI's `AbiArch` is `arm64`/`x86_64`, the bgfx
/// hooks accept `-Dandroid_arch=arm64|x86_64`, and shipped APKs carry only
/// `lib/arm64-v8a`. 32-bit `armeabi-v7a` / `x86` are unsupported (and
/// `aaudio.zig`'s 64-bit atomics cannot lower on 32-bit ARM). Kept in sync
/// with `unsupported_abi_message` in `src/root.zig`, which is the same guard
/// for consumers that compile the module from their own build.
pub const unsupported_abi_message =
    "labelle-android supports 64-bit Android only (arm64-v8a = aarch64-linux-android, " ++
    "x86_64 = x86_64-linux-android); 32-bit armeabi-v7a / x86 are not supported";

/// True for a 32-bit Android target (arm/thumb `.androideabi`, x86
/// `.android`): see `unsupported_abi_message`.
pub fn isUnsupportedAndroidTarget(t: std.Target) bool {
    return isAndroidTarget(t) and t.ptrBitWidth() != 64;
}

pub const ResolveOptions = struct {
    /// Matches the toolkit's default Android `min_sdk` (28). Must be >= 23:
    /// Bionic exposes `stdout`/`stderr` as real symbols only from API 23.
    android_api: []const u8 = "28",
};

/// Resolve the NDK sysroot paths for an Android `target`. `ANDROID_NDK_HOME`
/// first, else `ANDROID_HOME/ndk/<greatest version dir that HAS a sysroot>`
/// (the stricter rule from labelle-bgfx's `backend.hook.zig`: a stray or
/// partial NDK install cannot shadow an older valid one). Panics with an
/// actionable message when nothing resolves or the arch is unsupported — the
/// caller only invokes this when `isAndroidTarget` is true.
pub fn resolveNdk(b: *std.Build, target: std.Build.ResolvedTarget, opts: ResolveOptions) NdkPaths {
    const sysroot = getAndroidNdkSysroot(b) orelse
        @panic("Could not find Android NDK. Set ANDROID_NDK_HOME or ANDROID_HOME.");
    const triple: []const u8 = switch (target.result.cpu.arch) {
        .aarch64 => "aarch64-linux-android",
        .x86_64 => "x86_64-linux-android",
        .arm, .thumb => "arm-linux-androideabi",
        .x86 => "i686-linux-android",
        else => @panic("unsupported Android arch for labelle-android"),
    };
    return .{
        .sysroot = sysroot,
        .inc_common = b.pathJoin(&.{ sysroot, "usr/include" }),
        .inc_arch = b.pathJoin(&.{ sysroot, "usr/include", triple }),
        .lib_path = b.pathJoin(&.{ sysroot, "usr/lib", triple, opts.android_api }),
        .android_api = opts.android_api,
    };
}

/// Add the NDK sysroot system-include paths, the arch/API library path,
/// `__ANDROID_API__` and `pic = true` to `mod`, so its C/C++ translation
/// units resolve the Bionic headers and its objects can be archived into an
/// Android `.so`. MUST be called BEFORE `mod.addCSourceFile(s)`: include paths
/// do not retro-apply to sources already added.
pub fn addAndroidSysroot(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget) NdkPaths {
    const n = resolveNdk(b, target, .{});
    mod.addSystemIncludePath(b.graph.cwdRelativePath(n.inc_common));
    mod.addSystemIncludePath(b.graph.cwdRelativePath(n.inc_arch));
    mod.addLibraryPath(b.graph.cwdRelativePath(n.lib_path));
    mod.addCMacro("__ANDROID_API__", n.android_api);
    mod.pic = true;
    return n;
}

/// `<ndk>/sources/android/native_app_glue` (ships `android_native_app_glue.c`
/// + `.h`), resolved from the same NDK `resolveNdk` picks. Null when the NDK
/// or the glue dir cannot be found. For the phase-2 NativeActivity shell;
/// unused by this phase.
pub fn nativeAppGlueDir(b: *std.Build) ?[]const u8 {
    const io = b.graph.io;
    const root = ndkRoot(b) orelse return null;
    const glue = b.pathJoin(&.{ root, "sources", "android", "native_app_glue" });
    if (std.Io.Dir.cwd().access(io, glue, .{})) |_| return glue else |_| return null;
}

// ── Platform provider contract (labelle-assembler#996) ─────────────────────

/// Build options a renderer's build script takes from this provider.
pub const DepOptions = struct {
    android_ndk_sysroot: []const u8,
    android_api: []const u8,
    android_native_app_glue: []const u8,
};

/// What `configure` returns; `wire` receives it back as `ctx.configured`.
pub const Configured = struct {
    dep_options: DepOptions,
    ndk: NdkPaths,
};

/// Resolve the NDK for the game's Android target, before any renderer
/// dependency is configured. A missing NDK or glue dir, a 32-bit ABI or a
/// non-Android target stops the build with one actionable message.
pub fn configure(b: *std.Build, ctx: anytype) Configured {
    const t = ctx.target.result;
    if (isUnsupportedAndroidTarget(t)) @panic(unsupported_abi_message);
    if (!isAndroidTarget(t)) @panic("labelle-android: the android platform provider was configured for a non-Android target");
    const ndk = resolveNdk(b, ctx.target, .{});
    const glue = nativeAppGlueDir(b) orelse
        @panic("labelle-android: the Android NDK has no sources/android/native_app_glue. Reinstall the NDK or set ANDROID_NDK_HOME to a complete one.");
    return .{
        .dep_options = .{
            .android_ndk_sysroot = ndk.sysroot,
            .android_api = ndk.android_api,
            .android_native_app_glue = glue,
        },
        .ndk = ndk,
    };
}

/// Link settings for the game `.so`: the per-API NDK library path and a
/// `libc.txt` pointing Zig at the NDK sysroot (Zig bundles no Android libc).
pub fn wire(b: *std.Build, ctx: anytype) void {
    const ndk: NdkPaths = ctx.configured.ndk;
    ctx.root_module.addLibraryPath(b.graph.cwdRelativePath(ndk.lib_path));
    const content = libcTxt(b.allocator, ndk.inc_common, ndk.inc_arch, ndk.lib_path) catch @panic("OOM");
    const files = b.addWriteFiles();
    ctx.artifact.setLibCFile(files.add("android-libc.txt", content));
}

/// The `libc.txt` body for an Android link. Zig 0.17.1 requires every key,
/// `darwin_sdk_dir` included (empty off Darwin), and a non-empty `cc_dir`
/// on Linux targets: the NDK keeps crtbegin/crtend in the per-API lib dir.
pub fn libcTxt(allocator: std.mem.Allocator, include_dir: []const u8, sys_include_dir: []const u8, crt_dir: []const u8) ![]u8 {
    return std.mem.concat(allocator, u8, &.{
        "include_dir=",     include_dir,           "\n",
        "sys_include_dir=", sys_include_dir,       "\n",
        "crt_dir=",         crt_dir,               "\n",
        "cc_dir=",          crt_dir,               "\n",
        "msvc_lib_dir=\n",  "kernel32_lib_dir=\n", "darwin_sdk_dir=\n",
    });
}

test "libcTxt: every key Zig 0.17.1 requires, cc_dir = the per-API lib dir" {
    const t = try libcTxt(std.testing.allocator, "/s/usr/include", "/s/usr/include/aarch64-linux-android", "/s/usr/lib/aarch64-linux-android/28");
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings(
        "include_dir=/s/usr/include\n" ++
            "sys_include_dir=/s/usr/include/aarch64-linux-android\n" ++
            "crt_dir=/s/usr/lib/aarch64-linux-android/28\n" ++
            "cc_dir=/s/usr/lib/aarch64-linux-android/28\n" ++
            "msvc_lib_dir=\nkernel32_lib_dir=\ndarwin_sdk_dir=\n",
        t,
    );
}

// ── NDK discovery ─────────────────────────────────────────────────────────
// Env lookups go through `b.graph.environ_map` and filesystem probes through
// `std.Io.Dir.cwd().access(io, ...)` (Zig 0.16 removed `std.posix.getenv`
// and `std.fs.cwd()`).
//
// Zig 0.17 caches the configure phase, and neither environment variables nor
// raw filesystem probes are part of that cache key: without poisoning, a
// changed `ANDROID_NDK_HOME` / `ANDROID_HOME` or a newly installed NDK would
// keep resolving to the previously configured sysroot. `ndkRoot` is the one
// place the discovery happens, so it poisons the configure cache.

/// The NDK root directory (`ANDROID_NDK_HOME`, else the greatest valid
/// `ANDROID_HOME/ndk/<version>`), or null.
fn ndkRoot(b: *std.Build) ?[]const u8 {
    const io = b.graph.io;
    b.graph.poisonCache();
    if (b.graph.environ_map.get("ANDROID_NDK_HOME")) |ndk_home| {
        if (std.Io.Dir.cwd().access(io, sysrootOf(b, ndk_home), .{})) |_| return ndk_home else |_| {}
    }
    if (b.graph.environ_map.get("ANDROID_HOME")) |home| {
        const ndk_dir = b.pathJoin(&.{ home, "ndk" });
        var dir = std.Io.Dir.cwd().openDir(io, ndk_dir, .{ .iterate = true }) catch return null;
        defer dir.close(io);
        var candidates: std.ArrayList(NdkCandidate) = .empty;
        defer candidates.deinit(b.allocator);
        var iter = dir.iterate();
        while (iter.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const name = b.allocator.dupe(u8, entry.name) catch continue;
            const root = b.pathJoin(&.{ ndk_dir, name });
            const has_sysroot = if (std.Io.Dir.cwd().access(io, sysrootOf(b, root), .{})) |_| true else |_| false;
            candidates.append(b.allocator, .{ .name = name, .has_sysroot = has_sysroot }) catch continue;
        }
        if (selectGreatestValidNdk(candidates.items)) |version| {
            return b.pathJoin(&.{ ndk_dir, version });
        }
    }
    return null;
}

fn getAndroidNdkSysroot(b: *std.Build) ?[]const u8 {
    const root = ndkRoot(b) orelse return null;
    return sysrootOf(b, root);
}

fn sysrootOf(b: *std.Build, ndk_root: []const u8) []const u8 {
    return b.pathJoin(&.{ ndk_root, "toolchains", "llvm", "prebuilt", ndkHostTag(), "sysroot" });
}

/// A candidate `$ANDROID_HOME/ndk/<name>` dir paired with whether its
/// `toolchains/llvm/prebuilt/<host>/sysroot` actually exists.
const NdkCandidate = struct { name: []const u8, has_sysroot: bool };

/// Pick the lexicographically-greatest NDK version dir that HAS a valid
/// sysroot. Validity is part of the selection (not an after-the-fact check on
/// the greatest dir), so a stray/partial install cannot shadow an older valid
/// NDK. Returns a borrowed slice from `candidates` or null when none is valid.
fn selectGreatestValidNdk(candidates: []const NdkCandidate) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (candidates) |c| {
        if (!c.has_sysroot) continue;
        if (best) |prev| {
            if (std.mem.order(u8, c.name, prev) == .gt) best = c.name;
        } else {
            best = c.name;
        }
    }
    return best;
}

fn ndkHostTag() []const u8 {
    return switch (builtin.target.os.tag) {
        .linux => "linux-x86_64",
        .macos => "darwin-x86_64",
        .windows => "windows-x86_64",
        else => "linux-x86_64",
    };
}

test "selectGreatestValidNdk: greatest VALID dir wins; an invalid greater dir cannot shadow it" {
    const testing = std.testing;
    const c = [_]NdkCandidate{
        .{ .name = "26.1.10909125", .has_sysroot = true },
        .{ .name = "28.2.13676358", .has_sysroot = false },
        .{ .name = "27.0.12077973", .has_sysroot = true },
    };
    try testing.expectEqualStrings("27.0.12077973", selectGreatestValidNdk(&c).?);
    try testing.expect(selectGreatestValidNdk(&.{}) == null);
    try testing.expect(selectGreatestValidNdk(&.{.{ .name = "x", .has_sysroot = false }}) == null);
}

test "isUnsupportedAndroidTarget: only 32-bit Android is rejected" {
    const testing = std.testing;
    const q = std.Target.Query;
    const cases = [_]struct { q: q, unsupported: bool }{
        .{ .q = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .android }, .unsupported = false },
        .{ .q = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .android }, .unsupported = false },
        .{ .q = .{ .cpu_arch = .arm, .os_tag = .linux, .abi = .androideabi }, .unsupported = true },
        .{ .q = .{ .cpu_arch = .x86, .os_tag = .linux, .abi = .android }, .unsupported = true },
        .{ .q = .{ .cpu_arch = .arm, .os_tag = .linux, .abi = .gnueabihf }, .unsupported = false },
    };
    for (cases) |c| {
        const t = try std.zig.system.resolveTargetQuery(testing.io, c.q);
        try testing.expectEqual(c.unsupported, isUnsupportedAndroidTarget(t));
    }
}

test "isAndroidTarget: both Android ABIs, nothing else" {
    const testing = std.testing;
    var t = builtin.target;
    t.abi = .android;
    try testing.expect(isAndroidTarget(t));
    t.abi = .androideabi;
    try testing.expect(isAndroidTarget(t));
    t.abi = .gnu;
    try testing.expect(!isAndroidTarget(t));
}
