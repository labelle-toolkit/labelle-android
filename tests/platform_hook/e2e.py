#!/usr/bin/env python3
"""platform.hook.zig e2e (labelle-android#59, labelle-assembler#996 contract v1).

Stages `platform.hook.zig` next to a tiny game build.zig, as the assembler
does, and drives `configure` and `wire` exactly as a generated build does.

Default mode (any host, no NDK): a fake NDK tree.
  - arm64 device and x86_64 emulator targets get the right sysroot, per-arch
    include and per-API lib paths, API level and native_app_glue dir;
  - a missing NDK, an NDK without native_app_glue and a 32-bit ABI each stop
    the build with their one actionable message.
--real-ndk: with ANDROID_NDK_HOME set, links a real `libgame.so` for both
arches through `wire`'s libc.txt (CI's NDK job).
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

GAME_BUILD = r'''
const std = @import("std");
const hook = @import("platform.hook.zig");

pub fn build(b: *std.Build) void {
    const arch = b.option([]const u8, "arch", "aarch64 | x86_64 | arm") orelse "aarch64";
    const query: std.Target.Query = if (std.mem.eql(u8, arch, "x86_64"))
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .android }
    else if (std.mem.eql(u8, arch, "arm"))
        .{ .cpu_arch = .arm, .os_tag = .linux, .abi = .androideabi }
    else
        .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .android };
    const target = b.resolveTargetQuery(query);
    // Same ctx fields the assembler passes (provider_dep is unused by the hook).
    const configured = hook.configure(b, .{ .platform = .android, .target = target, .optimize = .ReleaseSmall, .provider_dep = {} });
    const o = configured.dep_options;
    std.debug.print("hook-event: sysroot={s}\nhook-event: api={s}\nhook-event: glue={s}\nhook-event: inc_arch={s}\nhook-event: lib={s}\n", .{ o.android_ndk_sysroot, o.android_api, o.android_native_app_glue, configured.ndk.inc_arch, configured.ndk.lib_path });
    const mod = b.createModule(.{ .root_source_file = b.path("lib.zig"), .target = target, .optimize = .ReleaseSmall, .link_libc = true, .pic = true });
    const lib = b.addLibrary(.{ .name = "game", .linkage = .dynamic, .root_module = mod });
    hook.wire(b, .{ .platform = .android, .target = target, .optimize = .ReleaseSmall, .provider_dep = {}, .artifact = lib, .root_module = mod, .configured = configured });
    b.installArtifact(lib);
}
'''

GAME_LIB = 'export fn labelle_hook_probe() c_int { return @intCast(@import("std").c.getpid() & 1); }\n'

ZON = '''.{
    .name = .hook_game,
    .version = "0.0.0",
    .fingerprint = 0x%x,
    .minimum_zig_version = "0.17.1",
    .paths = .{""},
}
'''


def fingerprint(name):
    import zlib
    return (zlib.crc32(name.encode()) << 32) | 0x5eed1234


def host_tag():
    if sys.platform == "darwin":
        return "darwin-x86_64"
    if sys.platform.startswith("win"):
        return "windows-x86_64"
    return "linux-x86_64"


def stage(work):
    shutil.copy(os.path.join(ROOT, "platform.hook.zig"), os.path.join(work, "platform.hook.zig"))
    with open(os.path.join(work, "build.zig"), "w") as f:
        f.write(GAME_BUILD)
    with open(os.path.join(work, "lib.zig"), "w") as f:
        f.write(GAME_LIB)
    with open(os.path.join(work, "build.zig.zon"), "w") as f:
        f.write(ZON % fingerprint("hook_game"))


def run(zig, work, env, *args):
    cache = os.path.join(work, ".zig-cache-%d" % len(os.listdir(work)))
    p = subprocess.run([zig, "build", *args, "--cache-dir", cache], cwd=work, env=env, capture_output=True, text=True)
    return p.returncode, p.stdout + p.stderr


def clean_env():
    env = dict(os.environ)
    for k in ("ANDROID_NDK_HOME", "ANDROID_HOME", "ANDROID_SDK_ROOT", "ANDROID_NDK_ROOT"):
        env.pop(k, None)
    return env


def fake_ndk(base, glue=True):
    ndk = os.path.join(base, "ndk")
    os.makedirs(os.path.join(ndk, "toolchains", "llvm", "prebuilt", host_tag(), "sysroot"))
    if glue:
        os.makedirs(os.path.join(ndk, "sources", "android", "native_app_glue"))
    return ndk


def events(out):
    ev = {}
    for line in out.splitlines():
        if line.startswith("hook-event: "):
            k, _, v = line[len("hook-event: "):].partition("=")
            ev[k] = v
    return ev


def expect(cond, msg, out=""):
    if not cond:
        print("FAIL: " + msg + ("\n" + out if out else ""))
        sys.exit(1)
    print("ok: " + msg)


def norm(p):
    return os.path.normcase(os.path.normpath(p))


def fake_mode(zig):
    with tempfile.TemporaryDirectory() as tmp:
        work = os.path.join(tmp, "game")
        os.makedirs(work)
        stage(work)
        ndk = fake_ndk(tmp)
        env = clean_env()
        env["ANDROID_NDK_HOME"] = ndk
        sysroot = os.path.join(ndk, "toolchains", "llvm", "prebuilt", host_tag(), "sysroot")
        for arch, triple in (("aarch64", "aarch64-linux-android"), ("x86_64", "x86_64-linux-android")):
            rc, out = run(zig, work, env, "-l", "-Darch=" + arch)
            expect(rc == 0, arch + ": configure + wire succeed against the NDK", out)
            ev = events(out)
            expect(norm(ev.get("sysroot", "")) == norm(sysroot), arch + ": android_ndk_sysroot is the NDK sysroot", out)
            expect(ev.get("api") == "28", arch + ": android_api is the toolkit min_sdk (28)", out)
            expect(norm(ev.get("glue", "")) == norm(os.path.join(ndk, "sources", "android", "native_app_glue")), arch + ": native_app_glue dir", out)
            expect(norm(ev.get("inc_arch", "")) == norm(os.path.join(sysroot, "usr", "include", triple)), arch + ": per-arch include dir", out)
            expect(norm(ev.get("lib", "")) == norm(os.path.join(sysroot, "usr", "lib", triple, "28")), arch + ": per-API lib dir", out)

        rc, out = run(zig, work, env, "-l", "-Darch=arm")
        expect(rc != 0 and "64-bit Android only" in out, "32-bit ABI: the unsupported-ABI message", out)

        rc, out = run(zig, work, clean_env(), "-l")
        expect(rc != 0 and "Could not find Android NDK. Set ANDROID_NDK_HOME or ANDROID_HOME." in out, "missing NDK: the actionable message", out)

        noglue = os.path.join(tmp, "noglue")
        os.makedirs(noglue)
        env2 = clean_env()
        env2["ANDROID_NDK_HOME"] = fake_ndk(noglue, glue=False)
        rc, out = run(zig, work, env2, "-l")
        expect(rc != 0 and "has no sources/android/native_app_glue" in out, "NDK without native_app_glue: the actionable message", out)


def real_mode(zig):
    expect("ANDROID_NDK_HOME" in os.environ, "ANDROID_NDK_HOME is set")
    for arch in ("aarch64", "x86_64"):
        with tempfile.TemporaryDirectory() as tmp:
            work = os.path.join(tmp, "game")
            os.makedirs(work)
            stage(work)
            rc, out = run(zig, work, dict(os.environ), "-Darch=" + arch)
            so = os.path.join(work, "zig-out", "lib", "libgame.so")
            expect(rc == 0 and os.path.exists(so), arch + ": libgame.so links through wire's libc.txt", out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--zig", default="zig")
    ap.add_argument("--real-ndk", action="store_true")
    a = ap.parse_args()
    if a.real_ndk:
        real_mode(a.zig)
    else:
        fake_mode(a.zig)


if __name__ == "__main__":
    main()
