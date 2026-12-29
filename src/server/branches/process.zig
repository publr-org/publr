//! The copies' servers: found by the session they leave beside their databases, started
//! apart from this process, asked to stop or to make a sign-in link with their operator key.
//! Each is reached under the site's own address, at `/branches/<name>` (an environment at
//! `/environments/<name>`): the site's server passes those requests to it (`forward.zig`),
//! or, where something in front routes copies by name, that does. The browser build runs none.
const std = @import("std");
const builtin = @import("builtin");
const environment = @import("../../publr/environment.zig");
const processes = @import("../../publr/extend/processes.zig");
const place = @import("place.zig");

const operator = processes;
const supported = builtin.os.tag != .wasi;

/// What a copy's server answers its operator with: stop, and make a sign-in link.
pub const stop_route = "/_publr/branch/stop";
pub const handoff_route = "/_publr/branch/handoff";
/// What the way into the machine asks the live server for a copy that is not running: start
/// it.
pub const wake_route = "/_publr/branch/wake";
/// What the live server asks a running copy when someone signs out of it: end their sessions
/// there.
pub const sign_out_route = "/_publr/branch/sign_out";
/// Where a copy's server turns the link it made into its own session: core's callback for
/// the `branch` sign-in provider.
pub const redeem_path = "/auth/branch/callback";
/// Where the live server signs someone in to one of the copies, as the account they use
/// there.
pub const vouch_path = "/auth/branch/vouch";

const wait_step_ms: i64 = 100;
/// A first start writes the compiler out before listening (1.5 s), and a large site's apps
/// load before the port is announced.
pub const start_wait_ms: i64 = 30_000;
pub const stop_wait_ms: i64 = 10_000;
/// `serve`'s flags a copy's server takes from the server that started it: how it serves
/// (built or live), never where or for which CDN. A copy is where work happens, so nothing
/// in front keeps its pages (`--edge-max-age` stays with the live server).
const inherited_flags = [_][]const u8{ "--dev", "--dynamic" };
const flags_max: u32 = inherited_flags.len;
const flags_text_max: u32 = 64;
/// The address every copy has where something in front routes to it by name, `*` standing
/// for its name (`https://ada--*.publr.app`); unset, the site's own server reaches its copies.
pub const address_variable = "PUBLR_COPY_ADDRESS";
/// The project's admin address where a host keeps it apart from the site (`https://host.example/
/// ada/shop`): each copy's admin is under it, at `/environments/<name>` or `/branches/<name>`.
pub const admin_variable = "PUBLR_COPY_ADMIN";
/// Where the site and its admin are, as the server that started a copy passes them on, so
/// the copy is reached under them and sends people there to sign in.
pub const site_variable = "PUBLR_LIVE_SITE";
pub const live_admin_variable = "PUBLR_LIVE_ADMIN";
/// The copy a server was started for (`production` too, when another copy is live): what a
/// plugin choosing which copy `serve` serves leaves as it is.
pub const copy_variable = "PUBLR_COPY_NAME";
/// How long a copy runs without a request before it stops; it starts again when asked for.
const idle_stop_s = "900";
/// A copy served only to people signed in to it, as a host routing copies by name asks.
const private_variable = "PUBLR_COPY_PRIVATE";
const address_len_max: u32 = 512;

/// Where the site and its admin are reached (`http://127.0.0.1:8080`,
/// `http://admin.localhost:8080`): the live server's own addresses, under which every copy is
/// reached. Empty where no server has said (a command run on its own).
pub const Addresses = struct {
    site: []const u8 = "",
    admin: []const u8 = "",

    pub fn known(addresses: Addresses) bool {
        std.debug.assert(addresses.site.len <= address_len_max);

        return addresses.site.len > 0 and addresses.admin.len > 0;
    }
};

/// The addresses the server that started this process passed on; empty when none did.
pub fn inherited() Addresses {
    std.debug.assert(address_len_max > 0);

    const site = environment.get(site_variable) orelse "";
    const admin = environment.get(live_admin_variable) orelse "";
    const fits = site.len <= address_len_max and admin.len <= address_len_max;

    if (!fits) {
        return .{};
    }

    return .{
        .site = site,
        .admin = admin,
    };
}

/// The flags of `serve` this process runs with that its copies take too, kept in its own
/// environment (`note_serve`) so `launch` finds them: "dev", "dynamic", or both.
const flags_variable = "PUBLR_COPY_SERVE_FLAGS";

const libc = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
};

/// `serve`'s arguments as this process runs it: the flags its copies take are kept.
pub fn note_serve(args: []const []const u8) void {
    std.debug.assert(args.len > 0);

    var buffer: [flags_text_max:0]u8 = undefined;
    var used: u32 = 0;

    for (args) |arg| {
        for (inherited_flags) |flag| {
            if (std.mem.eql(u8, arg, flag) and used + flag.len + 1 <= flags_text_max) {
                @memcpy(buffer[used..][0..flag.len], flag);
                buffer[used + flag.len] = ' ';
                used += @intCast(flag.len + 1);
            }
        }
    }

    std.debug.assert(used <= flags_text_max);
    buffer[used] = 0;

    if (comptime builtin.link_libc) {
        if (libc.setenv(flags_variable, buffer[0..used :0].ptr, 1) != 0) {
            std.log.warn("a copy's server will not take this server's flags", .{});
        }
    }
}

/// The flags kept by `note_serve`, as arguments.
fn serve_flags(arena: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
    const text = environment.get(flags_variable) orelse return &.{};
    var flags: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeScalar(u8, text, ' ');

    while (words.next()) |word| {
        for (inherited_flags) |flag| {
            if (std.mem.eql(u8, word, flag)) {
                try flags.append(arena, flag);
            }
        }
    }

    std.debug.assert(flags.items.len <= flags_max);

    return flags.items;
}

/// A copy as its address is worked out.
pub const Wanted = struct {
    kind: place.Kind,
    name: []const u8,
    /// Its server's port when it runs.
    port: ?u16 = null,
    /// It is the copy the site's own address serves.
    live: bool = false,
};

/// Where a copy is reached: the live one at the site's own address; another under it
/// (`<site>/branches/<name>`), by name where something in front routes to copies
/// (`PUBLR_COPY_ADDRESS`); else, with no address known, on its own port while it runs, and
/// nowhere ("") while it does not.
pub fn address_of(
    arena: std.mem.Allocator,
    addresses: Addresses,
    wanted: Wanted,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(wanted.name.len > 0);

    if (wanted.live) {
        if (project_address(arena)) |root| {
            return root;
        }

        if (addresses.known()) {
            return addresses.site;
        }
    } else {
        if (routed_address(arena, wanted.name)) |routed| {
            return routed;
        }

        if (addresses.known()) {
            return under(arena, addresses.site, wanted.kind, wanted.name);
        }
    }

    const port = wanted.port orelse return "";

    return std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{port});
}

/// The admin of the copy `name` in `folder`, whose site is at `address`: under the
/// project's where a host keeps it apart, else under the site's admin (`<admin>/branches/<name>`),
/// else beside its own site.
pub fn admin_address_of(
    arena: std.mem.Allocator,
    addresses: Addresses,
    wanted: Wanted,
    address: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(wanted.name.len > 0);

    if (admin_of(arena, wanted.kind, wanted.name)) |admin| {
        return admin;
    }

    if (addresses.known() and !wanted.live) {
        return under(arena, addresses.admin, wanted.kind, wanted.name);
    }

    if (addresses.known()) {
        return addresses.admin;
    }

    return admin_beside(arena, address);
}

/// `<address>/<branches|environments>/<name>`.
fn under(
    arena: std.mem.Allocator,
    address: []const u8,
    kind: place.Kind,
    name: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(address.len > 0);
    std.debug.assert(name.len > 0);

    const trimmed = std.mem.trimEnd(u8, address, "/");

    return std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ trimmed, place.dir_of(kind), name });
}

/// The project's own address, which the live server answers: the copies' address without
/// its copy (`https://ada.publr.app` of `https://ada--*.publr.app`); null without one.
pub fn project_address(arena: std.mem.Allocator) ?[]const u8 {
    std.debug.assert(address_len_max > 0);

    const template = environment.get(address_variable) orelse return null;
    const marker = "--*";
    const at = std.mem.indexOf(u8, template, marker) orelse return null;

    if (template.len > address_len_max) {
        return null;
    }

    return std.fmt.allocPrint(arena, "{s}{s}", .{
        template[0..at],
        template[at + marker.len ..],
    }) catch null;
}

/// Whether something in front routes to copies by name (`PUBLR_COPY_ADDRESS`).
pub fn copies_routed() bool {
    return environment.get(address_variable) != null;
}

/// The project's admin address on the dashboard; null where the admin is the site's own.
pub fn project_admin() ?[]const u8 {
    const admin = environment.get(admin_variable) orelse return null;

    return if (admin.len > 0 and admin.len <= address_len_max) admin else null;
}

/// The live site's admin: the project's on the dashboard where a host keeps it apart, else the
/// one the live server named; null where no server has said (a command run on its own).
pub fn live_admin(addresses: Addresses) ?[]const u8 {
    std.debug.assert(addresses.site.len <= address_len_max);
    std.debug.assert(addresses.admin.len <= address_len_max);

    if (project_admin()) |admin| {
        return admin;
    }

    return if (addresses.known()) addresses.admin else null;
}

/// Whether the live server passes this copy's requests on (`branches/forward.zig`): it named
/// its addresses, and nothing in front routes copies or keeps the admin apart.
pub fn live_forwards(addresses: Addresses) bool {
    std.debug.assert(addresses.site.len <= address_len_max);
    std.debug.assert(addresses.admin.len <= address_len_max);

    return addresses.known() and !copies_routed() and project_admin() == null;
}

/// The admin of a server on this machine at a port of its own: `serve` puts it on
/// `admin.localhost`, and a session made on `127.0.0.1` would not count there.
pub fn local_admin(arena: std.mem.Allocator, port: u16) error{OutOfMemory}![]const u8 {
    std.debug.assert(port > 0);

    return std.fmt.allocPrint(arena, "http://admin.localhost:{d}", .{port});
}

/// The admin beside a copy's site: `local_admin` at `http://127.0.0.1:<port>`, else the site.
pub fn admin_beside(arena: std.mem.Allocator, address: []const u8) error{OutOfMemory}![]const u8 {
    std.debug.assert(address.len <= address_len_max);

    const local = "http://127.0.0.1:";

    if (!std.mem.startsWith(u8, address, local)) {
        return address;
    }

    const port = std.fmt.parseInt(u16, address[local.len..], 10) catch return address;

    return local_admin(arena, port);
}

/// The admin of the copy `name` under the project's where a host keeps it apart:
/// `<admin>/branches/<name>` or `<admin>/environments/<name>`; null where the admin is the
/// site's own.
pub fn admin_of(arena: std.mem.Allocator, kind: place.Kind, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len > 0);

    const admin = project_admin() orelse return null;

    return std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ admin, place.dir_of(kind), name }) catch
        null;
}

/// The copy's address as the routing in front names it; null without one.
fn routed_address(arena: std.mem.Allocator, name: []const u8) ?[]const u8 {
    std.debug.assert(name.len > 0);

    const template = environment.get(address_variable) orelse return null;
    const star = std.mem.indexOfScalar(u8, template, '*') orelse return null;

    if (template.len > address_len_max) {
        return null;
    }

    return std.fmt.allocPrint(arena, "{s}{s}{s}", .{
        template[0..star],
        name,
        template[star + 1 ..],
    }) catch null;
}

/// A copy a server is started for.
pub const Copy = struct {
    name: []const u8,
    kind: place.Kind,
    folder: []const u8,
    db_path: []const u8,
};

/// The port the server of the database at `db_path` listens on; null when none runs.
pub fn running(io: std.Io, arena: std.mem.Allocator, db_path: []const u8) !?u16 {
    std.debug.assert(db_path.len > 0);

    if (comptime !supported) {
        return null;
    }

    const session = try operator.find_running(io, arena, db_path) orelse return null;

    std.debug.assert(session.port > 0);

    return session.port;
}

/// The port of the server of the database at `db_path` when it runs this build of the
/// binary or a newer one; null when none runs. One running an older build is stopped
/// first, so whoever asks starts it again. A copy on an older build never stops a newer
/// server (a branch's merge switching to the live copy would end it).
pub fn current(io: std.Io, arena: std.mem.Allocator, name: []const u8, db_path: []const u8) !?u16 {
    std.debug.assert(name.len > 0);
    std.debug.assert(db_path.len > 0);

    if (comptime !supported) {
        return null;
    }

    const session = try operator.find_running(io, arena, db_path) orelse return null;

    if (session.build >= operator.build_stamp(io, arena)) {
        return session.port;
    }

    std.log.info("copy {s}: its server runs an older build; it starts again", .{name});
    _ = try stop(io, arena, db_path);

    return null;
}

/// A server for `copy`, started apart from this process (its output in `data/serve.log`
/// there) on a free port, which is returned once it listens. One already running is returned
/// as it is, unless it runs an older build of this binary: then it is stopped and started
/// again, so a rebuild reaches every copy.
pub fn start(io: std.Io, arena: std.mem.Allocator, copy: Copy, addresses: Addresses) !u16 {
    std.debug.assert(copy.folder.len > 0);
    std.debug.assert(copy.db_path.len > 0);

    if (comptime !supported) {
        return error.Unsupported;
    }

    if (try current(io, arena, copy.name, copy.db_path)) |port| {
        return port;
    }

    if (try processes.is_held(io, copy.db_path)) {
        return error.Held;
    }

    try launch(io, arena, copy, addresses);

    var waited_ms: i64 = 0;

    while (waited_ms < start_wait_ms) : (waited_ms += wait_step_ms) {
        if (try running(io, arena, copy.db_path)) |port| {
            return port;
        }

        // Held with the site, it starts only once the site is let go: not waited for here.
        if (try processes.is_held(io, copy.db_path)) {
            return error.Held;
        }

        try io.sleep(.fromMilliseconds(wait_step_ms), .awake);
    }

    std.debug.assert(waited_ms >= start_wait_ms);

    return error.ServerDidNotStart;
}

/// As `start`, never waiting for it: the port when the copy's server answers already, null
/// once one is started and does not answer yet. Whoever asked looks again in a moment.
pub fn begin(io: std.Io, arena: std.mem.Allocator, copy: Copy, addresses: Addresses) !?u16 {
    std.debug.assert(copy.folder.len > 0);
    std.debug.assert(copy.db_path.len > 0);

    if (comptime !supported) {
        return error.Unsupported;
    }

    if (try running(io, arena, copy.db_path)) |port| {
        return port;
    }

    if (try processes.is_held(io, copy.db_path)) {
        return error.Held;
    }

    try launch(io, arena, copy, addresses);

    return null;
}

/// A server for `copy`: this binary, run in its folder as `serve` on a free port with this
/// server's own way of serving, not waited for. Under the site's address (`addresses`, or the
/// routing in front) it serves at the copy's path and stops when nobody asks for it for a
/// while: the next request starts it again. It runs in a process group of its own, so a Ctrl-C
/// in a terminal never reaches it, and outlives this process; while this one runs, it reaps it
/// when it ends.
pub fn launch(io: std.Io, arena: std.mem.Allocator, copy: Copy, addresses: Addresses) !void {
    std.debug.assert(copy.name.len > 0);
    std.debug.assert(copy.folder.len > 0);

    if (comptime !supported) {
        return error.Unsupported;
    }

    const self = try std.process.executablePathAlloc(io, arena);
    var argv: std.ArrayList([]const u8) = .empty;
    var variables: std.ArrayList([2][]const u8) = .empty;

    try argv.appendSlice(arena, &.{ self, "serve", "--port", "0" });
    try variables.append(arena, .{ copy_variable, copy.name });

    const routed = routed_address(arena, copy.name);

    if (routed) |address| {
        // Routed by name on a host sharing its machine, a copy renders its pages as they are asked
        // for (no build at start, no built files on the shared drive), and only for people
        // signed in to it (the host starts it again).
        try argv.appendSlice(arena, &.{ "--url", address, "--idle-stop", idle_stop_s });

        // Its admin under the project's on the dashboard, never beside its own site.
        if (admin_of(arena, copy.kind, copy.name)) |admin| {
            try argv.appendSlice(arena, &.{ "--admin-url", admin });
        }

        try variables.append(arena, .{ private_variable, "1" });
    } else if (addresses.known()) {
        const wanted: Wanted = .{
            .kind = copy.kind,
            .name = copy.name,
        };
        const site = try address_of(arena, addresses, wanted);

        // The base comes from the address: the admin's host takes it as the site's does.
        try argv.appendSlice(arena, &.{ "--url", site, "--admin-url", addresses.admin });
        try argv.appendSlice(arena, &.{ "--idle-stop", idle_stop_s });
        try argv.appendSlice(arena, try serve_flags(arena));
        try variables.append(arena, .{ site_variable, addresses.site });
        try variables.append(arena, .{ live_admin_variable, addresses.admin });
    } else {
        try argv.appendSlice(arena, try serve_flags(arena));
    }

    const child_environment = try environment_with(arena, variables.items);
    const log_path = try std.fs.path.join(arena, &.{ copy.folder, place.log_file });
    const log = try std.Io.Dir.cwd().createFile(io, log_path, .{});
    defer log.close(io);

    const child = try std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = .{
            .path = copy.folder,
        },
        .environ_map = child_environment,
        .stdin = .ignore,
        .stdout = .{
            .file = log,
        },
        .stderr = .{
            .file = log,
        },
        .pgid = 0,
    });

    if (routed != null) {
        if (child.id) |pid| {
            first_to_go(io, pid);
        }
    }

    const reaper = std.Thread.spawn(.{}, reap, .{ io, child }) catch |err| {
        std.log.warn("copy {s}: its server is not reaped when it ends: {t}", .{
            copy.name,
            err,
        });
        return;
    };

    reaper.detach();
}

/// This process's environment with `variables` set: what a copy's server is started with.
/// Null where there is no environment to read (no libc): the copy inherits this one as it is.
fn environment_with(
    arena: std.mem.Allocator,
    variables: []const [2][]const u8,
) !?*const std.process.Environ.Map {
    std.debug.assert(variables.len > 0);

    if (comptime !builtin.link_libc) {
        return null;
    }

    const map = try arena.create(std.process.Environ.Map);

    map.* = .init(arena);

    var index: usize = 0;

    while (std.c.environ[index]) |pair_z| : (index += 1) {
        const pair = std.mem.span(pair_z);
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse continue;

        try map.put(pair[0..equals], pair[equals + 1 ..]);
    }

    for (variables) |variable| {
        try map.put(variable[0], variable[1]);
    }

    return map;
}

/// A copy sharing the machine with the live server is what the kernel stops first when memory
/// runs short, never the live server (Linux; elsewhere there is nothing to mark).
fn first_to_go(io: std.Io, pid: i32) void {
    std.debug.assert(pid > 0);

    var buffer: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "/proc/{d}/oom_score_adj", .{pid}) catch return;

    std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = "1000",
    }) catch |err| {
        if (err != error.FileNotFound) {
            std.log.warn("a copy's server is not marked to go first: {t}", .{err});
        }
    };
}

/// Waits for a copy's server to end, so it never lingers as a zombie of this process.
fn reap(io: std.Io, started: std.process.Child) void {
    var child = started;

    std.debug.assert(child.id != null);

    _ = child.wait(io) catch |err| {
        std.log.warn("a copy's server was not waited for: {t}", .{err});
    };
}

/// The server of the database at `db_path` asked to stop, and waited for until it has;
/// false when none ran.
pub fn stop(io: std.Io, arena: std.mem.Allocator, db_path: []const u8) !bool {
    std.debug.assert(db_path.len > 0);

    if (comptime !supported) {
        return false;
    }

    const session = try operator.find_running(io, arena, db_path) orelse return false;

    _ = try operator.post(io, arena, session, stop_route, "{}");

    var waited_ms: i64 = 0;
    const session_path = try operator.running_file(arena, db_path);

    while (waited_ms < stop_wait_ms) : (waited_ms += wait_step_ms) {
        if (!place.exists(io, session_path)) {
            return true;
        }

        try io.sleep(.fromMilliseconds(wait_step_ms), .awake);
    }

    std.debug.assert(waited_ms >= stop_wait_ms);

    return error.ServerDidNotStop;
}

/// The server of the database at `db_path` asked to end every session of `email`; nothing
/// when none runs.
pub fn sign_out(
    io: std.Io,
    arena: std.mem.Allocator,
    db_path: []const u8,
    email: []const u8,
) !void {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(email.len > 0);

    if (comptime !supported) {
        return;
    }

    const session = try operator.find_running(io, arena, db_path) orelse return;
    // JSON at the edge: the sign-out request posted to the copy's server, another process.
    const payload = try std.json.Stringify.valueAlloc(arena, .{
        .email = email,
    }, .{});

    try operator.send(io, arena, session, sign_out_route, payload);
}

/// A single-use token the server of the database at `db_path` made for `email`, to sign
/// them in there.
pub fn handoff_token(
    io: std.Io,
    arena: std.mem.Allocator,
    db_path: []const u8,
    email: []const u8,
) ![]const u8 {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(email.len > 0);

    if (comptime !supported) {
        return error.Unsupported;
    }

    const session = try operator.find_running(io, arena, db_path) orelse return error.NotRunning;
    // JSON at the edge: the handoff request posted to the copy's server, another process.
    const payload = try std.json.Stringify.valueAlloc(arena, .{
        .email = email,
    }, .{});
    const body = try operator.post(io, arena, session, handoff_route, payload);
    const Answer = struct {
        token: []const u8,
    };
    // JSON at the edge: the copy's server answers the handoff over HTTP.
    const answer = try std.json.parseFromSliceLeaky(Answer, arena, body, .{});

    if (answer.token.len == 0) {
        return error.NoToken;
    }

    return answer.token;
}

/// A copy's server as it runs: its port, whether it runs this build of the binary or a
/// newer one, and whether it serves under the copy's own path.
pub const Running = struct {
    port: u16,
    current: bool,
    under: bool,
};

/// The server of the copy at `db_path` as it runs; null when none does. Never waits.
pub fn running_copy(
    io: std.Io,
    arena: std.mem.Allocator,
    kind: place.Kind,
    name: []const u8,
    db_path: []const u8,
) !?Running {
    std.debug.assert(name.len > 0);
    std.debug.assert(db_path.len > 0);

    if (comptime !supported) {
        return null;
    }

    const session = try operator.find_running(io, arena, db_path) orelse return null;
    const path = try std.fmt.allocPrint(arena, "/{s}/{s}", .{ place.dir_of(kind), name });

    return .{
        .port = session.port,
        .current = session.build >= operator.build_stamp(io, arena),
        .under = std.mem.endsWith(u8, std.mem.trimEnd(u8, session.url, "/"), path),
    };
}

/// As `stop`, never waiting for it to have stopped: the server of the database at `db_path`
/// asked to stop, its answer never waited for (`operator.send`); false when none ran.
pub fn ask_stop(io: std.Io, arena: std.mem.Allocator, db_path: []const u8) !bool {
    std.debug.assert(db_path.len > 0);

    if (comptime !supported) {
        return false;
    }

    const session = try operator.find_running(io, arena, db_path) orelse return false;

    try operator.send(io, arena, session, stop_route, "{}");

    return true;
}

/// Whether the server of the database at `db_path` serves under the copy's path
/// (`/branches/<name>`), as one this site's server started does; a copy a command on its own
/// started serves on a port of its own, at no path. False when none runs.
pub fn serves_under(
    io: std.Io,
    arena: std.mem.Allocator,
    db_path: []const u8,
    kind: place.Kind,
    name: []const u8,
) !bool {
    std.debug.assert(db_path.len > 0);
    std.debug.assert(name.len > 0);

    if (comptime !supported) {
        return false;
    }

    const session = try operator.find_running(io, arena, db_path) orelse return false;
    const path = try std.fmt.allocPrint(arena, "/{s}/{s}", .{ place.dir_of(kind), name });

    return std.mem.endsWith(u8, std.mem.trimEnd(u8, session.url, "/"), path);
}
