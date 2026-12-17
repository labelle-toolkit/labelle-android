//! The NativeActivity lifecycle, minus Android (labelle-android#60).
//!
//! One `Instance` per activity instance (one `android_native_app_glue` app
//! thread). It turns glue events (`APP_CMD_*`) into `core.platform` calls and
//! the game's init / surface-lost / surface-restored callbacks, and decides,
//! through the process-wide `surface_owner.Arbiter` (#143), which instance may
//! hold the renderer context.
//!
//! Everything it does to the outside world goes through `Host`, a comptime
//! type the real runtime fills with the glue/`core.platform` calls and the
//! host tests fill with a recorder, so the whole state machine runs on the
//! host without an NDK.
//!
//! Locking: `Shared` (the arbiter) is touched from every instance's thread,
//! so each access is bracketed by `host.lock()` / `host.unlock()` (the
//! runtime's process mutex). The lock is NEVER held across a `Host` effect
//! that brings the renderer up or down, as in the bgfx shell: a claim
//! reserves the context before `surfaceCreated` runs, and the owner releases
//! it only after `surfaceDestroyed` returned, so no other instance can touch
//! the renderer in between. `init_done` is only touched by the owner.
//!
//! `Host` must provide (all `fn (self: *Host, ...) void`):
//!   * `surfaceCreated(window: Window, width: i32, height: i32)`,
//!     `surfaceDestroyed()`, `surfaceResized(width: i32, height: i32)`,
//!     `paused()`, `resumed()`: the `core.platform` calls;
//!   * `gameInit()`, `gameSurfaceLost()`, `gameSurfaceRestored()`: the
//!     game's callbacks (each optional on the runtime side, never here);
//!   * `lock()`, `unlock()`: the process mutex;
//!   * under the lock: `claimed(claim: Arbiter.Claim)` after every claim
//!     (wake the owner on `requested_yield`, park on `wait`, adopt the
//!     process-wide accessors on a grant), `released()` after this instance
//!     gave the context up or dropped its reservation (wake parked
//!     instances), and `ended()` once the instance is gone.
//!
//! The ordering contract (unchanged from the bgfx shell):
//!   * up:   `surfaceCreated` → `gameInit` (first time in the process) or
//!           `gameSurfaceRestored`;
//!   * down: `gameSurfaceLost` → `surfaceDestroyed`, the engine first and
//!           then the GPU, on the owner's own thread.
//! `core.platform.teardown()` is never called: the engine outlives the
//! activity (`init_done` is per process) and `teardown` would clear the
//! renderer hooks the next instance needs.
const std = @import("std");
const surface_owner = @import("surface_owner.zig");

pub fn Lifecycle(comptime Id: type, comptime Window: type, comptime Host: type) type {
    return struct {
        pub const Arbiter = surface_owner.Arbiter(Id);

        /// Process-wide state, shared by every instance.
        pub const Shared = struct {
            arbiter: Arbiter = .{},
            /// The game's `init` ran (it runs once per process; a later
            /// instance or surface only restores).
            init_done: bool = false,
            /// What `core.platform` was last told: `paused()` without a
            /// `resumed()` since. `core.platform` is process-wide and keeps
            /// its pause state across surfaces, so this is too.
            platform_paused: bool = false,
        };

        pub const Event = union(enum) {
            /// APP_CMD_INIT_WINDOW: a window is available, with its size.
            window_created: struct { window: Window, width: i32, height: i32 },
            /// APP_CMD_TERM_WINDOW.
            window_destroyed,
            /// WINDOW_RESIZED / CONFIG_CHANGED / CONTENT_RECT_CHANGED, with
            /// the LIVE window size.
            window_resized: struct { width: i32, height: i32 },
            /// PAUSE / STOP / LOST_FOCUS.
            pause,
            /// RESUME / START / GAINED_FOCUS.
            @"resume",
            /// APP_CMD_DESTROY, or `run()` returning.
            destroy,
        };

        pub const Instance = struct {
            id: Id,
            gen: u64,
            shared: *Shared,
            host: *Host,
            /// The window the glue last gave us (whether or not we own the
            /// renderer yet).
            window: ?Window = null,
            width: i32 = 0,
            height: i32 = 0,
            /// `surfaceCreated` was called for `window` and not yet undone.
            surface_up: bool = false,
            is_paused: bool = false,
            destroyed: bool = false,

            pub fn begin(shared: *Shared, host: *Host, id: Id) Instance {
                host.lock();
                defer host.unlock();
                return .{ .id = id, .gen = shared.arbiter.begin(), .shared = shared, .host = host };
            }

            pub fn handle(self: *Instance, event: Event) void {
                if (self.destroyed) return;
                switch (event) {
                    .window_created => |w| {
                        if (self.surface_up) self.down();
                        self.window = w.window;
                        self.width = w.width;
                        self.height = w.height;
                        self.tryUp();
                    },
                    .window_destroyed => {
                        self.down();
                        self.window = null;
                        // No window, no claim: drop a reservation made while
                        // waiting, and let parked instances retry.
                        self.host.lock();
                        defer self.host.unlock();
                        self.shared.arbiter.withdraw(self.id);
                        self.host.released();
                    },
                    .window_resized => |s| {
                        if (self.window == null) return;
                        if (s.width == self.width and s.height == self.height) return;
                        self.width = s.width;
                        self.height = s.height;
                        if (self.surface_up) self.host.surfaceResized(s.width, s.height);
                    },
                    .pause => if (!self.is_paused) {
                        self.is_paused = true;
                        if (self.surface_up) self.syncPause();
                    },
                    .@"resume" => if (self.is_paused) {
                        self.is_paused = false;
                        if (self.surface_up) self.syncPause();
                    },
                    .destroy => {
                        self.down();
                        self.window = null;
                        self.destroyed = true;
                        self.host.lock();
                        defer self.host.unlock();
                        self.shared.arbiter.end(self.id);
                        self.host.ended();
                        self.host.released();
                    },
                }
            }

            /// One loop iteration's housekeeping: yield to a newer instance,
            /// or retry a claim that was waiting. Returns true while this
            /// instance owns a live surface (the runtime ticks then).
            pub fn poll(self: *Instance) bool {
                if (self.destroyed) return false;
                self.host.lock();
                const yield = self.shared.arbiter.shouldYield(self.id);
                self.host.unlock();
                if (yield) self.down();
                if (!self.surface_up and self.window != null) self.tryUp();
                return self.surface_up;
            }

            /// The loop should block (not spin) while it has nothing to draw.
            pub fn idle(self: *const Instance) bool {
                return !self.surface_up or self.is_paused;
            }

            fn tryUp(self: *Instance) void {
                const window = self.window orelse return;
                self.host.lock();
                const claim = self.shared.arbiter.claim(self.id, self.gen);
                self.host.claimed(claim);
                self.host.unlock();
                switch (claim) {
                    .granted, .already_owner => {},
                    .requested_yield, .wait => return,
                }
                self.host.surfaceCreated(window, self.width, self.height);
                self.surface_up = true;
                self.syncPause();
                if (!self.shared.init_done) {
                    self.shared.init_done = true;
                    self.host.gameInit();
                } else {
                    self.host.gameSurfaceRestored();
                }
            }

            /// Bring `core.platform`'s pause state in line with this
            /// instance's, in either direction. Only the owner of the surface
            /// speaks for the app. A pause or resume that arrives while this
            /// instance has no surface is caught up here when it comes up:
            /// returning from Home, RESUME usually arrives before
            /// INIT_WINDOW, and dropping it left `core.platform` paused for
            /// good, ignoring every later pause (labelle-bgfx#315).
            fn syncPause(self: *Instance) void {
                if (self.is_paused == self.shared.platform_paused) return;
                self.shared.platform_paused = self.is_paused;
                if (self.is_paused) self.host.paused() else self.host.resumed();
            }

            fn down(self: *Instance) void {
                if (!self.surface_up) return;
                self.host.gameSurfaceLost();
                self.host.surfaceDestroyed();
                self.surface_up = false;
                self.host.lock();
                defer self.host.unlock();
                self.shared.arbiter.release(self.id);
                self.host.released();
            }
        };
    };
}

// ── Tests: a fake renderer behind a recording host ───────────────────
const testing = std.testing;

const Fake = struct {
    log: std.ArrayList(u8) = .empty,
    /// The fake renderer: a surface is live exactly between created and
    /// destroyed, and must never be created twice.
    live: ?u32 = null,
    renderer_paused: bool = false,
    /// The process mutex: never held across a renderer effect.
    locked: bool = false,

    fn put(self: *Fake, comptime fmt: []const u8, args: anytype) void {
        if (self.log.items.len != 0) self.log.append(testing.allocator, ' ') catch unreachable;
        self.log.print(testing.allocator, fmt, args) catch unreachable;
    }
    pub fn surfaceCreated(self: *Fake, window: u32, w: i32, h: i32) void {
        std.debug.assert(!self.locked);
        std.debug.assert(self.live == null);
        self.live = window;
        self.put("created:{d}:{d}x{d}", .{ window, w, h });
    }
    pub fn surfaceDestroyed(self: *Fake) void {
        std.debug.assert(!self.locked);
        std.debug.assert(self.live != null);
        self.live = null;
        // Like `core.platform`: the pause state outlives the surface.
        self.put("destroyed", .{});
    }
    pub fn surfaceResized(self: *Fake, w: i32, h: i32) void {
        std.debug.assert(self.live != null);
        self.put("resized:{d}x{d}", .{ w, h });
    }
    pub fn paused(self: *Fake) void {
        self.renderer_paused = true;
        self.put("paused", .{});
    }
    pub fn resumed(self: *Fake) void {
        self.renderer_paused = false;
        self.put("resumed", .{});
    }
    pub fn gameInit(self: *Fake) void {
        self.put("init", .{});
    }
    pub fn gameSurfaceLost(self: *Fake) void {
        std.debug.assert(self.live != null); // the engine goes first
        self.put("lost", .{});
    }
    pub fn gameSurfaceRestored(self: *Fake) void {
        self.put("restored", .{});
    }
    pub fn lock(self: *Fake) void {
        std.debug.assert(!self.locked);
        self.locked = true;
    }
    pub fn unlock(self: *Fake) void {
        std.debug.assert(self.locked);
        self.locked = false;
    }
    pub fn claimed(self: *Fake, claim: L.Arbiter.Claim) void {
        std.debug.assert(self.locked);
        if (claim == .requested_yield) self.put("wake", .{});
    }
    pub fn released(self: *Fake) void {
        std.debug.assert(self.locked);
    }
    pub fn ended(self: *Fake) void {
        std.debug.assert(self.locked);
    }
    fn expect(self: *Fake, want: []const u8) !void {
        try testing.expectEqualStrings(want, self.log.items);
        self.log.clearRetainingCapacity();
    }
    fn deinit(self: *Fake) void {
        self.log.deinit(testing.allocator);
    }
};

const L = Lifecycle(u8, u32, Fake);

test "create, pause, resume, surface cycle, finish" {
    var host: Fake = .{};
    defer host.deinit();
    var shared: L.Shared = .{};
    var a = L.Instance.begin(&shared, &host, 1);

    a.handle(.{ .window_created = .{ .window = 10, .width = 1080, .height = 2400 } });
    try host.expect("created:10:1080x2400 init");
    try testing.expect(a.poll());

    a.handle(.pause);
    a.handle(.pause); // STOP after PAUSE: once
    try host.expect("paused");
    try testing.expect(a.idle());
    a.handle(.@"resume");
    try host.expect("resumed");

    // TERM_WINDOW, then INIT_WINDOW with a NEW handle: restore, not init.
    a.handle(.window_destroyed);
    try host.expect("lost destroyed");
    try testing.expect(!a.poll());
    a.handle(.{ .window_created = .{ .window = 11, .width = 1080, .height = 2400 } });
    try host.expect("created:11:1080x2400 restored");

    // Activity finish: the surface goes down; no teardown.
    a.handle(.destroy);
    try host.expect("lost destroyed");
    try testing.expect(host.live == null);
    try testing.expect(shared.arbiter.owner == null);
    a.handle(.pause); // late events after destroy are ignored
    try host.expect("");
}

test "resize forwards the live size only when it changed" {
    var host: Fake = .{};
    defer host.deinit();
    var shared: L.Shared = .{};
    var a = L.Instance.begin(&shared, &host, 1);
    a.handle(.{ .window_resized = .{ .width = 5, .height = 5 } }); // no window yet
    a.handle(.{ .window_created = .{ .window = 10, .width = 1080, .height = 2400 } });
    a.handle(.{ .window_resized = .{ .width = 1080, .height = 2400 } });
    a.handle(.{ .window_resized = .{ .width = 2400, .height = 1080 } });
    try host.expect("created:10:1080x2400 init resized:2400x1080");
}

test "a window that arrives while paused comes up paused" {
    var host: Fake = .{};
    defer host.deinit();
    var shared: L.Shared = .{};
    var a = L.Instance.begin(&shared, &host, 1);
    a.handle(.pause);
    try host.expect("");
    a.handle(.{ .window_created = .{ .window = 10, .width = 1, .height = 1 } });
    try host.expect("created:10:1x1 paused init");
    try testing.expect(a.idle());
}

test "pause, surface lost, resume, surface created: the resume is not lost (labelle-bgfx#315)" {
    // Returning from Home: PAUSE while the surface is up, TERM_WINDOW,
    // then RESUME before INIT_WINDOW. The resume must still reach
    // `core.platform`, or it stays paused and ignores every later pause.
    var host: Fake = .{};
    defer host.deinit();
    var shared: L.Shared = .{};
    var a = L.Instance.begin(&shared, &host, 1);
    a.handle(.{ .window_created = .{ .window = 10, .width = 1, .height = 1 } });
    try host.expect("created:10:1x1 init");

    a.handle(.pause);
    a.handle(.window_destroyed);
    a.handle(.@"resume");
    try host.expect("paused lost destroyed");
    try testing.expect(host.renderer_paused);

    a.handle(.{ .window_created = .{ .window = 11, .width = 1, .height = 1 } });
    try host.expect("created:11:1x1 resumed restored");
    try testing.expect(!host.renderer_paused);
    try testing.expect(!a.idle());

    // The next trip to the background is reported again.
    a.handle(.pause);
    try host.expect("paused");
    a.handle(.@"resume");
    try host.expect("resumed");
}

test "a pause and resume both missed while the surface is down report nothing" {
    var host: Fake = .{};
    defer host.deinit();
    var shared: L.Shared = .{};
    var a = L.Instance.begin(&shared, &host, 1);
    a.handle(.{ .window_created = .{ .window = 10, .width = 1, .height = 1 } });
    a.handle(.window_destroyed);
    a.handle(.pause);
    a.handle(.@"resume");
    a.handle(.{ .window_created = .{ .window = 11, .width = 1, .height = 1 } });
    try host.expect("created:10:1x1 init lost destroyed created:11:1x1 restored");
    try testing.expect(!host.renderer_paused);
}

test "destroy, then a new activity in the same process, same hooks (#143)" {
    var host: Fake = .{};
    defer host.deinit();
    var shared: L.Shared = .{};
    var a = L.Instance.begin(&shared, &host, 1);
    a.handle(.{ .window_created = .{ .window = 10, .width = 100, .height = 200 } });
    a.handle(.destroy);
    try host.expect("created:10:100x200 init lost destroyed");

    var b = L.Instance.begin(&shared, &host, 2);
    b.handle(.{ .window_created = .{ .window = 20, .width = 100, .height = 200 } });
    try host.expect("created:20:100x200 restored");
}

test "a second live instance takes over only after the first yields on its thread" {
    var host: Fake = .{};
    defer host.deinit();
    var shared: L.Shared = .{};
    var a = L.Instance.begin(&shared, &host, 1);
    a.handle(.{ .window_created = .{ .window = 10, .width = 100, .height = 200 } });
    try host.expect("created:10:100x200 init");

    // The new instance starts; the old one is only paused.
    var b = L.Instance.begin(&shared, &host, 2);
    b.handle(.{ .window_created = .{ .window = 20, .width = 100, .height = 200 } });
    try host.expect("wake");
    try testing.expect(!b.poll()); // still waiting
    try host.expect("wake");

    a.handle(.pause);
    try host.expect("paused");
    // The old thread wakes and yields; it still has a window but must not
    // re-claim (the context is reserved for the newer instance).
    try testing.expect(!a.poll());
    try host.expect("lost destroyed");
    // The new instance is in the foreground: it takes back the pause the old
    // one reported, or `core.platform` would stay paused (labelle-bgfx#315).
    try testing.expect(b.poll());
    try host.expect("created:20:100x200 resumed restored");
    try testing.expect(!host.renderer_paused);
    try testing.expect(!a.poll());
    try host.expect("");

    // The old instance is destroyed later; the new owner is untouched.
    a.handle(.destroy);
    try host.expect("");
    try testing.expect(shared.arbiter.isOwner(2));
    try testing.expect(host.live.? == 20);
}

test "a claimant that loses its window lets the old owner keep the context" {
    var host: Fake = .{};
    defer host.deinit();
    var shared: L.Shared = .{};
    var a = L.Instance.begin(&shared, &host, 1);
    a.handle(.{ .window_created = .{ .window = 10, .width = 1, .height = 1 } });
    var b = L.Instance.begin(&shared, &host, 2);
    b.handle(.{ .window_created = .{ .window = 20, .width = 1, .height = 1 } });
    b.handle(.window_destroyed);
    try host.expect("created:10:1x1 init wake");
    // `a` was asked to yield: it costs one surface cycle, then re-acquires.
    try testing.expect(a.poll());
    try host.expect("lost destroyed created:10:1x1 restored");
}
