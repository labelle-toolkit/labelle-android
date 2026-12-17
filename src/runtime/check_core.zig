//! A stand-in for the slice of labelle-core >= 3.2.0 the runtime calls
//! (`platform`, `android`), with the same signatures, so the NDK
//! compile-check instantiates `app.Runtime` without a core dependency. The
//! real-NDK e2e links it against the released core.
pub const platform = struct {
    pub const NativeSurface = extern struct {
        handle: *anyopaque,
        width: i32,
        height: i32,
    };
    pub fn surfaceCreated(s: NativeSurface) void {
        _ = s;
    }
    pub fn surfaceResized(width: i32, height: i32) void {
        _ = width;
        _ = height;
    }
    pub fn surfaceDestroyed() void {}
    pub fn paused() void {}
    pub fn resumed() void {}
};

pub const android = struct {
    pub const AInputEvent = opaque {};
    pub const NativeActivityProvider = *const fn () callconv(.c) ?*anyopaque;
    pub fn setNativeActivityProvider(p: NativeActivityProvider) void {
        _ = p;
    }
    pub fn dispatchInputEvent(event: *AInputEvent) bool {
        _ = event;
        return false;
    }
};
