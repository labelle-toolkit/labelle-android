//! The NativeActivity runtime behind `core.platform` (labelle-android#60).
//!
//! `surface_owner` (which instance holds the renderer context, #143) and
//! `lifecycle` (glue events -> `core.platform` + game callbacks) are pure and
//! host-tested; the Android glue that drives them lives in `runtime/app.zig`
//! and is only compiled for Android.
pub const surface_owner = @import("runtime/surface_owner.zig");
pub const lifecycle = @import("runtime/lifecycle.zig");
pub const Lifecycle = lifecycle.Lifecycle;

test {
    _ = surface_owner;
    _ = lifecycle;
}
