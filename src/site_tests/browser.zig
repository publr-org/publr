//! The browser the tests run in: found on this computer, started without a window in a
//! profile of its own that is thrown away after, and stopped with everything it started.

const std = @import("std");
const builtin = @import("builtin");
const Connection = @import("connection.zig").Connection;

const start_wait_ms: u32 = 30_000;
const poll_ms: u32 = 20;

pub const Error = error{
    NoBrowser,
    BrowserDidNotStart,
};

const mac_browsers = [_][]const u8{
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
    "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
};
const path_browsers = [_][]const u8{
    "chrome-headless-shell",
    "google-chrome",
    "google-chrome-stable",
    "chromium",
    "chromium-browser",
    "microsoft-edge",
    "brave-browser",
};

/// The browser to run: the one `PUBLR_BROWSER` names, else the first there is. `headed`: one
/// that has a window.
pub fn find(init: std.process.Init, headed: bool) ![]const u8 {
    const arena = init.arena.allocator();

    std.debug.assert(path_browsers.len > 0);

    if (init.environ_map.get("PUBLR_BROWSER")) |named| {
        if (named.len > 0 and !(headed and only_headless(named))) {
            return named;
        }
    }

    if (builtin.os.tag == .macos) {
        for (mac_browsers) |path| {
            if (there(init.io, path)) {
                return path;
            }
        }
    }

    var folders = std.mem.tokenizeScalar(u8, init.environ_map.get("PATH") orelse "", ':');

    while (folders.next()) |folder| {
        for (path_browsers) |name| {
            if (headed and only_headless(name)) {
                continue;
            }
            const path = try std.fs.path.join(arena, &.{ folder, name });

            if (there(init.io, path)) {
                return path;
            }
        }
    }

    return error.NoBrowser;
}

fn only_headless(program: []const u8) bool {
    std.debug.assert(program.len > 0);

    return std.mem.indexOf(u8, std.fs.path.basename(program), "headless-shell") != null;
}

fn there(io: std.Io, path: []const u8) bool {
    // Dropped error: a browser that cannot be reached is not one to run.
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;

    return true;
}

pub const Browser = struct {
    io: std.Io,
    child: std.process.Child,
    connection: Connection,
    profile: []const u8,

    /// `profile` is a folder that does not exist yet.
    pub fn start(
        init: std.process.Init,
        program: []const u8,
        profile: []const u8,
        headed: bool,
    ) !Browser {
        std.debug.assert(program.len > 0);
        std.debug.assert(profile.len > 0);

        const arena = init.arena.allocator();

        try std.Io.Dir.cwd().createDirPath(init.io, profile);
        errdefer discard(init.io, profile);

        if (headed) {
            try quiet_profile(init.io, arena, profile);
        }

        const window = if (headed) "--window-size=1280,860" else "--headless=new";
        const flags = [_][]const u8{
            window,
            "--remote-debugging-port=0",
            try std.fmt.allocPrint(arena, "--user-data-dir={s}", .{profile}),
            "--no-first-run",
            "--no-default-browser-check",
            "--no-service-autorun",
            "--hide-scrollbars",
            "--mute-audio",
            "--disable-back-forward-cache",
            "--disable-background-networking",
            "--disable-background-timer-throttling",
            "--disable-backgrounding-occluded-windows",
            "--disable-renderer-backgrounding",
            "--disable-component-update",
            "--disable-default-apps",
            "--disable-extensions",
            "--disable-sync",
            "--disable-dev-shm-usage",
            "--disable-hang-monitor",
            "--disable-popup-blocking",
            "--disable-prompt-on-repost",
            "--metrics-recording-only",
            "--password-store=basic",
            "--use-mock-keychain",
            "--force-color-profile=srgb",
            "--disable-features=Translate,MediaRouter,OptimizationHints,HttpsUpgrades," ++
                "AcceptCHFrame,PaintHolding,ThirdPartyStoragePartitioning",
            "about:blank",
        };
        var child = try std.process.spawn(init.io, .{
            .argv = try argv_of(arena, program, headed, &flags),
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer child.kill(init.io);

        const address = try address_of(init.io, arena, profile);

        return .{
            .io = init.io,
            .child = child,
            .connection = try Connection.open(init.io, init.gpa, address.port, address.path),
            .profile = profile,
        };
    }

    pub fn stop(browser: *Browser) void {
        std.debug.assert(browser.profile.len > 0);

        // Asked first, so it ends the processes it started itself.
        // Dropped error: one that does not listen any more is stopped below.
        browser.connection.send("{\"id\":0,\"method\":\"Browser.close\"}") catch |err| {
            std.log.debug("the browser was gone before it was asked to stop: {t}", .{err});
        };

        var waited: u32 = 0;

        while (waited < 3_000) : (waited += 100) {
            // Dropped error: the closed connection is what this waits for.
            _ = browser.connection.receive(100) catch break;
        }

        browser.connection.close();
        browser.child.kill(browser.io);
        discard(browser.io, browser.profile);
        browser.* = undefined;
    }
};

const Address = struct {
    port: u16,
    /// The socket's path.
    path: []const u8,
};

/// Where a starting browser listens, as it writes it in its profile: the port it took, then
/// the socket's path.
fn address_of(
    io: std.Io,
    arena: std.mem.Allocator,
    profile: []const u8,
) !Address {
    const path = try std.fs.path.join(arena, &.{ profile, "DevToolsActivePort" });
    var waited: u32 = 0;

    while (waited < start_wait_ms) : (waited += poll_ms) {
        if (std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4096))) |text| {
            var lines = std.mem.tokenizeScalar(u8, text, '\n');
            // Dropped error: a file half written is read again.
            const port = std.fmt.parseInt(u16, lines.next() orelse "", 10) catch 0;
            const socket = lines.next() orelse "";

            if (port > 0 and socket.len > 1 and socket[0] == '/') {
                return .{
                    .port = port,
                    .path = socket,
                };
            }
        } else |err| {
            if (err != error.FileNotFound) {
                return err;
            }
        }

        try io.sleep(.fromMilliseconds(poll_ms), .awake);
    }

    return error.BrowserDidNotStart;
}

/// How the browser is started. A window to watch on a Mac is opened by `open`, as a person's
/// click would: a browser started straight from a terminal stays behind the window in front,
/// where nobody sees it. `-W` keeps `open` until the browser ends, so it is the child here.
fn argv_of(
    arena: std.mem.Allocator,
    program: []const u8,
    headed: bool,
    flags: []const []const u8,
) ![]const []const u8 {
    std.debug.assert(program.len > 0);

    const bundle_end = std.mem.indexOf(u8, program, ".app/");

    if (builtin.os.tag != .macos or !headed or bundle_end == null) {
        return std.mem.concat(arena, []const u8, &.{ &.{program}, flags });
    }

    const bundle = program[0 .. bundle_end.? + ".app".len];

    return std.mem.concat(arena, []const u8, &.{
        &.{ "open", "-n", "-W", "-a", bundle, "--args" },
        flags,
    });
}

test "a window to watch on a Mac is opened as a person would open it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
    const watched = try argv_of(arena, chrome, true, &.{"--no-first-run"});
    const hidden = try argv_of(arena, chrome, false, &.{"--no-first-run"});

    try std.testing.expectEqualStrings(chrome, hidden[0]);

    if (builtin.os.tag == .macos) {
        try std.testing.expectEqualStrings("open", watched[0]);
        try std.testing.expectEqualStrings("/Applications/Google Chrome.app", watched[4]);
        try std.testing.expectEqualStrings("--no-first-run", watched[6]);
    }
}

/// A window to watch offers nothing over the page: no offer to translate it.
fn quiet_profile(io: std.Io, arena: std.mem.Allocator, profile: []const u8) !void {
    std.debug.assert(profile.len > 0);

    const dir = try std.fs.path.join(arena, &.{ profile, "Default" });
    const cwd = std.Io.Dir.cwd();

    try cwd.createDirPath(io, dir);
    try cwd.writeFile(io, .{
        .sub_path = try std.fs.path.join(arena, &.{ dir, "Preferences" }),
        .data = "{\"translate\":{\"enabled\":false}}",
    });
}

fn discard(io: std.Io, profile: []const u8) void {
    std.debug.assert(profile.len > 0);

    // Its last processes may still write: a few tries, then it is said.
    for (0..20) |_| {
        // Dropped error: tried again, and said when the tries are over.
        std.Io.Dir.cwd().deleteTree(io, profile) catch {
            // Dropped error: the run is being stopped, so nothing waits any longer.
            io.sleep(.fromMilliseconds(50), .awake) catch return;
            continue;
        };

        return;
    }

    std.log.warn("the browser's folder stays at {s}", .{profile});
}
