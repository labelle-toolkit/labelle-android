//! The NativeActivity runtime behind `core.platform` (labelle-android#60).
//!
//! `surface_owner` (which instance holds the renderer context, #143) and
//! `lifecycle` (glue events -> `core.platform` + game callbacks) are pure and
//! host-tested. `app` is the Android glue that drives them: the
//! `android_main` loop that labelle-bgfx's `src/android_app.zig` used to own.
//!
//! OFF by default. A game turns it on from its root module (the generated
//! `main.zig`, after labelle-bgfx#303):
//!
//!     pub const labelle_android_runtime = true;
//!     pub const labelle_core = @import("labelle-core"); // >= 3.2.0
//!
//! and registers its callbacks on `runtime.active` (`setInitCallback`,
//! `setTickCallback`, `setSurfaceLostCallback`, `setSurfaceRestoredCallback`,
//! `setImmersiveCallback`: the bgfx shell's names), while the renderer
//! registers `core.platform.setRendererHooks`, a `core.android` input
//! listener, and the `setTextInputSource` / `setQuitQuery` seams. Only then
//! are `android_main` (unless the root sets `labelle_provides_android_main`)
//! and the `labelle_platform_*` / `labelle_bgfx_*` accessors exported, so a
//! game still on labelle-bgfx's own shell (<= 0.55) never sees two of them.
const builtin = @import("builtin");
const root = @import("root");
const is_android = @import("root.zig").is_android;

pub const surface_owner = @import("runtime/surface_owner.zig");
pub const lifecycle = @import("runtime/lifecycle.zig");
pub const app = @import("runtime/app.zig");
pub const Lifecycle = lifecycle.Lifecycle;
pub const Runtime = app.Runtime;
pub const TextInputSource = app.TextInputSource;

/// The game opted in (see the module doc).
pub const enabled = is_android and @hasDecl(root, "labelle_android_runtime") and root.labelle_android_runtime;

/// The runtime instance over the game's own core, or an empty namespace
/// when the game has not opted in.
pub const active = if (enabled) app.Runtime(root.labelle_core) else struct {};

const game_owns_main = @hasDecl(root, "labelle_provides_android_main") and root.labelle_provides_android_main;

comptime {
    if (enabled) active.exportSymbols(!game_owns_main);
}

/// NDK compile-check: instantiate the glue over a core stand-in so its
/// externs, ABI structs and exports are analyzed for the Android target
/// (the test binary is compiled, never run, there).
const CheckRuntime = app.Runtime(@import("runtime/check_core.zig"));
comptime {
    if (builtin.is_test and is_android and !enabled) CheckRuntime.exportSymbols(true);
}

test {
    _ = surface_owner;
    _ = lifecycle;
    _ = app;
}
