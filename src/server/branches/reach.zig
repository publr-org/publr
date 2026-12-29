//! A copy's server reached from a server that answers requests, never waiting for it: one at
//! rest is started and `error.Starting` answered until it listens; one running an older build
//! of the binary (or, for its path, serving at none) is asked to stop and started again once
//! it has. Whoever asked asks again in a moment: a request routed again (`forward.zig`), a
//! command answered `BeingMade` (`branch.open`). The copies on their way are kept on the host
//! (`starting.zig`), so none starts twice; past `process.start_wait_ms` (or
//! `process.stop_wait_ms` while stopping) the answer is an error.
const std = @import("std");
const process = @import("process.zig");
const starting = @import("starting.zig");
const actions = @import("actions.zig");
const processes = @import("../../publr/extend/processes.zig");
const Host = @import("host.zig").Host;

/// The port of the copy `name`'s server, once it listens; `under_path`: only one serving
/// under the copy's own path will do (what its address forwards to).
pub fn reach(
    host: *Host,
    arena: std.mem.Allocator,
    name: []const u8,
    live: []const u8,
    under_path: bool,
) !u16 {
    std.debug.assert(name.len > 0);
    std.debug.assert(live.len > 0);

    const located = try host.locate(arena, name) orelse return error.NotFound;
    const now_ms = @max(std.Io.Timestamp.now(host.io, .awake).toMilliseconds(), 1);
    const table = &host.starting;
    const runs = try process.running_copy(host.io, arena, located.kind, name, located.db_path);

    if (runs) |running| {
        if (running.current and (running.under or !under_path)) {
            starting.clear(table, name);
            return running.port;
        }

        return stopping(host, arena, name, located.db_path, now_ms);
    }

    if (starting.of(table, name)) |on_its_way| {
        if (!on_its_way.stopping) {
            return still_starting(host, name, located.db_path, now_ms - on_its_way.since_ms);
        }

        starting.clear(table, name);
    }

    // Room made first where copies share a machine: asked again while copies stop for it.
    const begun = actions.begin_copy(host, arena, name, live) catch |err| {
        return if (err == error.MakingRoom) error.Starting else err;
    };
    const port = begun orelse {
        starting.mark(table, name, now_ms, false);
        return error.Starting;
    };

    return port;
}

/// A copy running what will not do, asked to stop once (its answer never waited for), then
/// waited for without waiting.
fn stopping(
    host: *Host,
    arena: std.mem.Allocator,
    name: []const u8,
    db_path: []const u8,
    now_ms: i64,
) !u16 {
    std.debug.assert(name.len > 0);
    std.debug.assert(now_ms > 0);

    const table = &host.starting;

    if (starting.of(table, name)) |on_its_way| {
        if (on_its_way.stopping and now_ms - on_its_way.since_ms < process.stop_wait_ms) {
            return error.Starting;
        }

        if (on_its_way.stopping) {
            starting.clear(table, name);
            return error.ServerDidNotStop;
        }
    }

    std.log.info("copy {s}: its server does not fit; it starts again", .{name});
    _ = try process.ask_stop(host.io, arena, db_path);
    starting.mark(table, name, now_ms, true);

    return error.Starting;
}

/// A copy started `waited_ms` ago that does not answer yet: still starting, or given up on.
fn still_starting(host: *Host, name: []const u8, db_path: []const u8, waited_ms: i64) !u16 {
    std.debug.assert(name.len > 0);
    std.debug.assert(waited_ms >= 0);

    // Held with the site, it starts only once the site is let go: not waited for here.
    if (try processes.is_held(host.io, db_path)) {
        starting.clear(&host.starting, name);
        return error.Held;
    }

    if (waited_ms < process.start_wait_ms) {
        return error.Starting;
    }

    starting.clear(&host.starting, name);

    return error.ServerDidNotStart;
}
