//! The NativeActivity glue for the runtime (labelle-android#60): the
//! `android_main` loop that used to be labelle-bgfx's `src/android_app.zig`,
//! with every renderer call replaced by `core.platform` and every engine call
//! by the game's callbacks. No renderer is imported.
//!
//! `Runtime(core)` is generic over the game's `labelle-core`, so a renderer
//! that registers `core.platform.setRendererHooks` and an input listener on
//! `core.android` sees the SAME core the game runs on. The state machine it
//! drives (`lifecycle.zig`) and the arbiter (`surface_owner.zig`) are host
//! tested; this file is only the Android ABI around them, compiled by the
//! NDK compile-check and linked by the real-NDK e2e.
//!
//! Threads, as in the bgfx shell:
//!   * each activity instance runs `run()` on its own glue app thread, and is
//!     the only thread that brings the renderer up or down for that instance;
//!   * the UI thread runs `focusHook` (immersive re-hide, #127 relayout);
//!   * `owner_mutex` guards the arbiter, the parked list and the
//!     process-wide accessors, and is never held across a renderer effect.
const std = @import("std");
const lifecycle = @import("lifecycle.zig");
const launch_intent = @import("../launch_intent.zig");
const debuggable = @import("../debuggable.zig");
const relayout = @import("../relayout.zig");
const text_input = @import("../text_input.zig");
const activity_mod = @import("../activity.zig");

// ── NDK / native_app_glue ABI (hand-declared, as in labelle-bgfx) ────

pub const ANativeWindow = opaque {};
pub const AInputQueue = opaque {};
pub const AInputEvent = opaque {};
pub const ALooper = opaque {};
pub const AConfiguration = opaque {};

/// `android/native_activity.h` — `ANativeActivityCallbacks`. Field order is
/// ABI: only `onWindowFocusChanged` (chained) is typed.
pub const ANativeActivityCallbacks = extern struct {
    onStart: ?*const anyopaque,
    onResume: ?*const anyopaque,
    onSaveInstanceState: ?*const anyopaque,
    onPause: ?*const anyopaque,
    onStop: ?*const anyopaque,
    onDestroy: ?*const anyopaque,
    onWindowFocusChanged: ?*const fn (*ANativeActivity, c_int) callconv(.c) void,
    onNativeWindowCreated: ?*const anyopaque,
    onNativeWindowResized: ?*const anyopaque,
    onNativeWindowRedrawNeeded: ?*const anyopaque,
    onNativeWindowDestroyed: ?*const anyopaque,
    onInputQueueCreated: ?*const anyopaque,
    onInputQueueDestroyed: ?*const anyopaque,
    onContentRectChanged: ?*const anyopaque,
    onConfigurationChanged: ?*const anyopaque,
    onLowMemory: ?*const anyopaque,
};

/// `android/native_activity.h` — `ANativeActivity` (NDK r27, 10 slots).
pub const ANativeActivity = extern struct {
    callbacks: *ANativeActivityCallbacks,
    vm: ?*anyopaque,
    _env: ?*anyopaque,
    clazz: ?*anyopaque,
    internal_data_path: ?[*:0]const u8,
    _external_data_path: ?*anyopaque,
    _sdk_version: ?*anyopaque,
    /// native_app_glue stores this activity's `struct android_app` here.
    instance: ?*anyopaque,
    _tail: [2]?*anyopaque,
};

comptime {
    const slot = @sizeOf(?*anyopaque);
    if (@sizeOf(ANativeActivity) != 10 * slot or @offsetOf(ANativeActivity, "instance") != 7 * slot) {
        @compileError("ANativeActivity layout drifted");
    }
}

pub const android_poll_source = extern struct {
    id: i32,
    app: *android_app,
    process: ?*const fn (app: *android_app, source: *android_poll_source) callconv(.c) void,
};

pub const ARect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };

/// `struct android_app` from `android_native_app_glue.h` (NDK r27); the
/// glue-private tail is never read.
pub const android_app = extern struct {
    userData: ?*anyopaque,
    onAppCmd: ?*const fn (app: *android_app, cmd: i32) callconv(.c) void,
    onInputEvent: ?*const fn (app: *android_app, event: *AInputEvent) callconv(.c) c_int,
    activity: ?*ANativeActivity,
    config: ?*AConfiguration,
    savedState: ?*anyopaque,
    savedStateSize: usize,
    looper: ?*ALooper,
    inputQueue: ?*AInputQueue,
    window: ?*ANativeWindow,
    contentRect: ARect,
    activityState: c_int,
    destroyRequested: c_int,
    _glue_private: [256]u8,
};

pub const APP_CMD_INIT_WINDOW: i32 = 1;
pub const APP_CMD_TERM_WINDOW: i32 = 2;
pub const APP_CMD_WINDOW_RESIZED: i32 = 3;
pub const APP_CMD_CONTENT_RECT_CHANGED: i32 = 5;
pub const APP_CMD_GAINED_FOCUS: i32 = 6;
pub const APP_CMD_LOST_FOCUS: i32 = 7;
pub const APP_CMD_CONFIG_CHANGED: i32 = 8;
pub const APP_CMD_START: i32 = 10;
pub const APP_CMD_RESUME: i32 = 11;
pub const APP_CMD_PAUSE: i32 = 13;
pub const APP_CMD_STOP: i32 = 14;
pub const APP_CMD_DESTROY: i32 = 15;

extern fn ALooper_pollOnce(timeoutMillis: c_int, outFd: ?*c_int, outEvents: ?*c_int, outData: ?*?*anyopaque) c_int;
extern fn ALooper_wake(looper: *ALooper) void;
extern fn ANativeWindow_getWidth(window: *ANativeWindow) i32;
extern fn ANativeWindow_getHeight(window: *ANativeWindow) i32;
extern fn AConfiguration_getDensity(config: *AConfiguration) i32;
extern fn AConfiguration_getLanguage(config: *AConfiguration, out: *[2]u8) void;
extern fn AConfiguration_getCountry(config: *AConfiguration, out: *[2]u8) void;
extern fn ANativeActivity_showSoftInput(activity: *ANativeActivity, flags: u32) void;
extern fn ANativeActivity_hideSoftInput(activity: *ANativeActivity, flags: u32) void;
const ANATIVEACTIVITY_SHOW_SOFT_INPUT_FORCED: u32 = 0x0002;
const ACONFIGURATION_DENSITY_ANY: i32 = 0xfffe;
const ACONFIGURATION_DENSITY_NONE: i32 = 0xffff;

/// Pre-surface defaults when the window reports no size yet.
const default_width: i32 = 800;
const default_height: i32 = 600;
/// While an older instance hands the renderer over, retry this often (ms).
const handoff_poll_ms: c_int = 16;

/// A surface narrower or shorter than this is the 1x1 restore placeholder
/// (labelle-bgfx#127), not a real surface.
pub fn isDegenerateSurface(width: i32, height: i32) bool {
    return width < 8 or height < 8;
}

/// `density / 160`, Android's `dp` baseline; 1.0 for either "unknown"
/// sentinel (both are positive i32s, so `> 0` alone lets them through).
pub fn densityScale(density: i32) f32 {
    if (density <= 0 or density == ACONFIGURATION_DENSITY_ANY or density == ACONFIGURATION_DENSITY_NONE) return 1.0;
    return @as(f32, @floatFromInt(density)) / 160.0;
}

/// `ll` or `ll-CC` from the configuration's two-letter codes into `buf`;
/// returns the length (0 with no language).
pub fn formatLocale(lang: [2]u8, country: [2]u8, buf: []u8) usize {
    if (lang[0] == 0 or buf.len < 2) return 0;
    buf[0] = lang[0];
    buf[1] = lang[1];
    if (country[0] == 0 or buf.len < 5) return 2;
    buf[2] = '-';
    buf[3] = country[0];
    buf[4] = country[1];
    return 5;
}

// ── The game's callbacks (same names and types as the bgfx shell) ────

pub const TickFn = *const fn () callconv(.c) void;
pub const InitFn = *const fn () callconv(.c) void;
pub const SurfaceFn = *const fn () callconv(.c) void;
pub const ImmersiveCb = *const fn () callconv(.c) void;

/// The renderer's on-screen-keyboard seam (labelle-bgfx#303 registers its
/// imgui text input): does a text field have focus, where to put what the
/// keyboard typed, and (optional) did a finger go down since the last frame
/// (re-shows a keyboard the player hid with BACK).
pub const TextInputSource = struct {
    wants: *const fn () bool,
    apply: *const fn (typed: []const i32) void,
    take_tap: ?*const fn () bool = null,
};

/// `core` is the game's `labelle-core` (>= 3.2.0: `platform` + `android`).
pub fn Runtime(comptime core: type) type {
    return struct {
        const Self = @This();
        const platform = core.platform;

        const L = lifecycle.Lifecycle(*android_app, *ANativeWindow, Host);

        // ── process-wide state ───────────────────────────────────────
        var owner_mutex: std.c.pthread_mutex_t = .{};
        var shared: L.Shared = .{};
        /// Instances waiting for a NEWER owner block in `pollOnce(-1)` and are
        /// woken here when the context or a reservation frees up.
        var parked: [8]?*android_app = @splat(null);
        /// Follow the renderer owner (adopted on grant), else the first
        /// instance to start. Atomic: the UI thread and other instances read.
        var native_activity: ?*ANativeActivity = null;
        var app_ptr: ?*android_app = null;
        /// The activity whose focus change `focusHook` is handling.
        threadlocal var focus_activity: ?*ANativeActivity = null;
        var glue_focus_cb: ?*const fn (*ANativeActivity, c_int) callconv(.c) void = null;

        var tick_fn: ?TickFn = null;
        var init_fn: ?InitFn = null;
        var surface_lost_fn: ?SurfaceFn = null;
        var surface_restored_fn: ?SurfaceFn = null;
        var immersive_cb: ?ImmersiveCb = null;
        var text_source: ?TextInputSource = null;
        var quit_query: ?*const fn () bool = null;

        pub fn setTickCallback(cb: TickFn) void {
            tick_fn = cb;
        }
        /// Fired once per PROCESS, after the first `surface_created`.
        pub fn setInitCallback(cb: InitFn) void {
            init_fn = cb;
        }
        /// Fired before `surface_destroyed`, while the GPU state is still valid.
        pub fn setSurfaceLostCallback(cb: SurfaceFn) void {
            surface_lost_fn = cb;
        }
        /// Fired after every later `surface_created` (never the first).
        pub fn setSurfaceRestoredCallback(cb: SurfaceFn) void {
            surface_restored_fn = cb;
        }
        /// Run on the UI thread on every focus gain (the engine's immersive hide).
        pub fn setImmersiveCallback(cb: ImmersiveCb) void {
            immersive_cb = cb;
        }
        pub fn setTextInputSource(src: TextInputSource) void {
            text_source = src;
        }
        /// The game asked to quit (`window.quitRequested` in labelle-bgfx):
        /// the runtime then finishes the activity (FP#979).
        pub fn setQuitQuery(q: *const fn () bool) void {
            quit_query = q;
        }

        fn lockOwner() void {
            _ = std.c.pthread_mutex_lock(&owner_mutex);
        }
        fn unlockOwner() void {
            _ = std.c.pthread_mutex_unlock(&owner_mutex);
        }

        fn parkLocked(app: *android_app) bool {
            for (&parked) |*slot| if (slot.* == app) return true;
            for (&parked) |*slot| if (slot.* == null) {
                slot.* = app;
                return true;
            };
            return false;
        }
        fn unparkLocked(app: *android_app) void {
            for (&parked) |*slot| if (slot.* == app) {
                slot.* = null;
            };
        }
        fn wakeParkedLocked() void {
            for (&parked) |*slot| if (slot.*) |app| {
                if (app.looper) |looper| ALooper_wake(looper);
                slot.* = null;
            };
        }
        fn adoptAccessorsLocked(app: *android_app) void {
            @atomicStore(?*ANativeActivity, &native_activity, app.activity, .release);
            @atomicStore(?*android_app, &app_ptr, app, .release);
        }

        /// One per activity instance: the `lifecycle` effects for it.
        const Host = struct {
            app: *android_app,
            parked: bool = false,
            waiting_logged: bool = false,
            keyboard_shown: bool = false,

            pub fn surfaceCreated(_: *Host, window: *ANativeWindow, width: i32, height: i32) void {
                platform.surfaceCreated(.{ .handle = window, .width = width, .height = height });
                std.log.info("labelle-android: surface {d}x{d} created", .{ width, height });
            }
            pub fn surfaceDestroyed(_: *Host) void {
                platform.surfaceDestroyed();
                std.log.info("labelle-android: surface destroyed", .{});
            }
            pub fn surfaceResized(_: *Host, width: i32, height: i32) void {
                platform.surfaceResized(width, height);
            }
            pub fn paused(_: *Host) void {
                platform.paused();
            }
            pub fn resumed(_: *Host) void {
                platform.resumed();
            }
            pub fn gameInit(_: *Host) void {
                if (init_fn) |cb| cb();
            }
            pub fn gameSurfaceLost(_: *Host) void {
                if (surface_lost_fn) |cb| cb();
            }
            pub fn gameSurfaceRestored(_: *Host) void {
                if (surface_restored_fn) |cb| cb();
            }
            pub fn lock(_: *Host) void {
                lockOwner();
            }
            pub fn unlock(_: *Host) void {
                unlockOwner();
            }
            pub fn claimed(self: *Host, claim: L.Arbiter.Claim) void {
                // Wake the owner so it notices the request even while paused
                // and blocked in `pollOnce(-1)`; its looper is alive (it
                // releases under this lock before `run()` returns).
                if (claim == .requested_yield) {
                    if (shared.arbiter.owner) |owner| if (owner.looper) |looper| ALooper_wake(looper);
                }
                if (claim == .wait) {
                    self.parked = parkLocked(self.app);
                } else {
                    unparkLocked(self.app);
                    self.parked = false;
                }
                switch (claim) {
                    .granted, .already_owner => {
                        adoptAccessorsLocked(self.app);
                        self.waiting_logged = false;
                    },
                    .requested_yield, .wait => if (!self.waiting_logged) {
                        self.waiting_logged = true;
                        std.log.info("labelle-android: {s} (#143)", .{if (claim == .requested_yield)
                            "an older activity instance owns the renderer; waiting for it to hand over"
                        else
                            "a newer activity instance owns the renderer; this one stays dark"});
                    },
                }
            }
            pub fn released(self: *Host) void {
                unparkLocked(self.app);
                self.parked = false;
                wakeParkedLocked();
            }
            pub fn ended(self: *Host) void {
                unparkLocked(self.app);
                if (app_ptr == self.app) {
                    @atomicStore(?*ANativeActivity, &native_activity, null, .release);
                    @atomicStore(?*android_app, &app_ptr, null, .release);
                }
            }
        };

        /// What the glue callbacks reach through `app.userData`.
        const Instance = struct {
            host: Host,
            lc: L.Instance,
        };

        fn instanceOf(app: *android_app) *Instance {
            return @ptrCast(@alignCast(app.userData.?));
        }

        fn liveSize(w: *ANativeWindow) [2]i32 {
            const width = ANativeWindow_getWidth(w);
            const height = ANativeWindow_getHeight(w);
            return .{ if (width > 0) width else default_width, if (height > 0) height else default_height };
        }

        fn onAppCmd(app: *android_app, cmd: i32) callconv(.c) void {
            const inst = instanceOf(app);
            switch (cmd) {
                APP_CMD_INIT_WINDOW => if (app.window) |w| {
                    // Always the NEW window's size: a resume can come back in
                    // the other orientation (labelle-bgfx#66).
                    const size = liveSize(w);
                    inst.lc.handle(.{ .window_created = .{ .window = w, .width = size[0], .height = size[1] } });
                },
                APP_CMD_TERM_WINDOW => inst.lc.handle(.window_destroyed),
                // In-place geometry changes (labelle-bgfx#66): whichever of the
                // three the OS delivers, hand the renderer the live size.
                APP_CMD_WINDOW_RESIZED, APP_CMD_CONFIG_CHANGED, APP_CMD_CONTENT_RECT_CHANGED => if (app.window) |w| {
                    const size = liveSize(w);
                    inst.lc.handle(.{ .window_resized = .{ .width = size[0], .height = size[1] } });
                },
                APP_CMD_GAINED_FOCUS, APP_CMD_RESUME, APP_CMD_START => inst.lc.handle(.@"resume"),
                APP_CMD_LOST_FOCUS, APP_CMD_PAUSE, APP_CMD_STOP => inst.lc.handle(.pause),
                // The surface is normally gone via TERM_WINDOW already; the
                // engine survives (no `platform.teardown`), the next activity
                // in this process restores it.
                APP_CMD_DESTROY => inst.lc.handle(.destroy),
                else => {},
            }
        }

        /// Every input event goes to the `core.android` listeners (the
        /// renderer's touch/gamepad translation, a plugin's input source).
        pub fn onInputEvent(_: *android_app, event: *AInputEvent) callconv(.c) c_int {
            return if (core.android.dispatchInputEvent(@ptrCast(event))) 1 else 0;
        }

        /// UI thread: forward to the glue, then on focus gain run the
        /// immersive re-hide and the #127 relayout.
        fn focusHook(activity: *ANativeActivity, has_focus: c_int) callconv(.c) void {
            if (glue_focus_cb) |cb| cb(activity, has_focus);
            if (has_focus == 0) return;
            // A newly focused activity may still be waiting for the handoff
            // (#143): answer the native-activity accessor with THIS one for
            // the duration of the (synchronous) callback.
            focus_activity = activity;
            defer focus_activity = null;
            if (immersive_cb) |cb| cb();
            recoverDegenerateWindow(activity);
        }

        /// A restored window can come back 1x1 and never get its resize
        /// (labelle-bgfx#127); only the UI thread may make it relayout.
        fn recoverDegenerateWindow(activity: *ANativeActivity) void {
            const instance = activity.instance orelse return;
            const app: *android_app = @ptrCast(@alignCast(instance));
            const w = @atomicLoad(?*ANativeWindow, &app.window, .acquire) orelse return;
            const width = ANativeWindow_getWidth(w);
            const height = ANativeWindow_getHeight(w);
            if (!isDegenerateSurface(width, height)) return;
            const ok = relayout.forceWindowRelayout(@ptrCast(activity));
            std.log.info("labelle-android: restored window is {d}x{d}; forcing a relayout (#127): {s}", .{ width, height, if (ok) "requested" else "JNI failed" });
        }

        /// Show the on-screen keyboard while the renderer's text field has
        /// focus (re-show on a tap), and hand it what was typed.
        fn syncSoftKeyboard(app: *android_app, host: *Host) void {
            const src = text_source orelse return;
            var typed: [64]i32 = undefined;
            src.apply(text_input.poll(&typed));
            const want = src.wants();
            const tapped = if (src.take_tap) |t| t() else false;
            if (want == host.keyboard_shown and !(want and tapped)) return;
            const activity = app.activity orelse return;
            if (!text_input.setVisible(@ptrCast(activity), want)) {
                if (want) {
                    ANativeActivity_showSoftInput(activity, ANATIVEACTIVITY_SHOW_SOFT_INPUT_FORCED);
                } else {
                    ANativeActivity_hideSoftInput(activity, 0);
                }
            }
            host.keyboard_shown = want;
        }

        /// The glue's entry: drive one activity instance until it is destroyed.
        pub fn run(app: *android_app) void {
            var inst: Instance = .{ .host = .{ .app = app }, .lc = undefined };
            inst.lc = L.Instance.begin(&shared, &inst.host, app);
            app.userData = &inst;
            app.onAppCmd = onAppCmd;
            app.onInputEvent = onInputEvent;

            lockOwner();
            if (app_ptr == null) adoptAccessorsLocked(app);
            unlockOwner();
            core.android.setNativeActivityProvider(&nativeActivityC);

            // Launch-intent extras -> env, before the game's init reads them.
            if (app.activity) |activity| launch_intent.apply(@ptrCast(activity));
            if (app.activity) |activity| {
                glue_focus_cb = activity.callbacks.onWindowFocusChanged;
                activity.callbacks.onWindowFocusChanged = &focusHook;
            }

            while (app.destroyRequested == 0) {
                var fd: c_int = 0;
                var events: c_int = 0;
                var data: ?*anyopaque = null;
                // Drain everything, then draw: 0 while drawing, the handoff
                // poll while an older instance hands over, else block.
                while (ALooper_pollOnce(
                    if (!inst.lc.idle())
                        0
                    else if (!inst.lc.surface_up and app.window != null and !inst.host.parked)
                        handoff_poll_ms
                    else
                        -1,
                    &fd,
                    &events,
                    &data,
                ) >= 0) {
                    if (data) |d| {
                        const source: *android_poll_source = @ptrCast(@alignCast(d));
                        if (source.process) |proc| proc(source.app, source);
                    }
                    if (app.destroyRequested != 0) break;
                }
                if (app.destroyRequested != 0) break;

                // Yield to a newer instance on this (the renderer's) thread,
                // or retry a claim that was waiting.
                const live = inst.lc.poll();
                if (live and !inst.lc.is_paused) {
                    if (tick_fn) |cb| cb();
                    syncSoftKeyboard(app, &inst.host);
                    if (quit_query) |q| if (q()) {
                        if (app.activity) |activity| _ = activity_mod.finish(@ptrCast(activity));
                    };
                }
            }

            // Bring the surface down on this thread and forget the instance
            // before its glue state and looper go away.
            inst.lc.handle(.destroy);
            app.userData = null;
        }

        // ── Accessors (renderer-neutral C ABI) ───────────────────────

        fn nativeActivityC() callconv(.c) ?*anyopaque {
            if (focus_activity) |activity| return @ptrCast(activity);
            return @ptrCast(@atomicLoad(?*ANativeActivity, &native_activity, .acquire));
        }
        pub fn getNativeActivity() ?*anyopaque {
            return nativeActivityC();
        }
        pub fn internalDataPath() ?[*:0]const u8 {
            const activity = @atomicLoad(?*ANativeActivity, &native_activity, .acquire) orelse return null;
            return activity.internal_data_path;
        }
        pub fn isDebuggable() bool {
            const activity = @atomicLoad(?*ANativeActivity, &native_activity, .acquire) orelse return false;
            return debuggable.isDebuggable(@ptrCast(activity));
        }
        fn displayScaleC() callconv(.c) f32 {
            const app = @atomicLoad(?*android_app, &app_ptr, .acquire) orelse return 1.0;
            const config = app.config orelse return 1.0;
            return densityScale(AConfiguration_getDensity(config));
        }
        fn internalDataPathC() callconv(.c) ?[*:0]const u8 {
            return internalDataPath();
        }
        fn isDebuggableC() callconv(.c) bool {
            return isDebuggable();
        }
        fn systemLocaleC(buf: [*]u8, len: usize) callconv(.c) usize {
            const app = @atomicLoad(?*android_app, &app_ptr, .acquire) orelse return 0;
            const config = app.config orelse return 0;
            var lang: [2]u8 = .{ 0, 0 };
            var country: [2]u8 = .{ 0, 0 };
            AConfiguration_getLanguage(config, &lang);
            AConfiguration_getCountry(config, &country);
            return formatLocale(lang, country, buf[0..len]);
        }
        fn androidMainC(app: *android_app) callconv(.c) void {
            run(app);
        }

        /// Emit `android_main` and the accessors. `labelle_platform_*` is the
        /// renderer-neutral name; the `labelle_bgfx_*` aliases keep labelle-bgfx's
        /// `extern` reads resolving for one release after labelle-bgfx#303.
        pub fn exportSymbols(comptime with_main: bool) void {
            if (with_main) @export(&androidMainC, .{ .name = "android_main", .linkage = .strong });
            inline for (.{ "labelle_platform_", "labelle_bgfx_" }) |prefix| {
                @export(&displayScaleC, .{ .name = prefix ++ "display_scale", .linkage = .strong });
                @export(&internalDataPathC, .{ .name = prefix ++ "internal_data_path", .linkage = .strong });
                @export(&isDebuggableC, .{ .name = prefix ++ "is_debuggable", .linkage = .strong });
                @export(&systemLocaleC, .{ .name = prefix ++ "system_locale", .linkage = .strong });
                @export(&nativeActivityC, .{ .name = prefix ++ "get_native_activity", .linkage = .strong });
            }
        }
    };
}

// ── Host tests (the pure helpers; the glue is covered by the NDK check) ──
const testing = std.testing;

test "input goes to the game's core.android listeners; a consumed event is handled (#60)" {
    const FakeCore = struct {
        pub const platform = struct {};
        pub const android = struct {
            pub const CoreEvent = opaque {};
            var seen: usize = 0;
            var consume = false;
            pub fn dispatchInputEvent(event: *CoreEvent) bool {
                _ = event;
                seen += 1;
                return consume;
            }
        };
    };
    const R = Runtime(FakeCore);
    var dummy: u8 = 0;
    const event: *AInputEvent = @ptrCast(&dummy);
    var app: android_app = undefined;
    try testing.expectEqual(@as(c_int, 0), R.onInputEvent(&app, event));
    FakeCore.android.consume = true;
    try testing.expectEqual(@as(c_int, 1), R.onInputEvent(&app, event));
    try testing.expectEqual(@as(usize, 2), FakeCore.android.seen);
}

test "isDegenerateSurface: the 1x1 restore placeholder, not real surfaces (#127)" {
    try testing.expect(isDegenerateSurface(1, 1));
    try testing.expect(isDegenerateSurface(2000, 1));
    try testing.expect(!isDegenerateSurface(1080, 2400));
}

test "densityScale: dp baseline, and both unknown sentinels are 1.0" {
    try testing.expectEqual(@as(f32, 2.0), densityScale(320));
    try testing.expectEqual(@as(f32, 1.0), densityScale(0));
    try testing.expectEqual(@as(f32, 1.0), densityScale(ACONFIGURATION_DENSITY_ANY));
    try testing.expectEqual(@as(f32, 1.0), densityScale(ACONFIGURATION_DENSITY_NONE));
}

test "formatLocale: ll, ll-CC, and nothing without a language" {
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("pt-BR", buf[0..formatLocale(.{ 'p', 't' }, .{ 'B', 'R' }, &buf)]);
    try testing.expectEqualStrings("en", buf[0..formatLocale(.{ 'e', 'n' }, .{ 0, 0 }, &buf)]);
    try testing.expectEqual(@as(usize, 0), formatLocale(.{ 0, 0 }, .{ 'B', 'R' }, &buf));
    try testing.expectEqual(@as(usize, 2), formatLocale(.{ 'p', 't' }, .{ 'B', 'R' }, buf[0..3]));
}
