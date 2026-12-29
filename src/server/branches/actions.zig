//! What `branch.*` asks of the host: listing, making, starting, stopping and deleting copies
//! of the site, and handing a signed-in administrator from one copy to another. The live copy
//! (`branch.live`: the one the site's own address serves) is never stopped or deleted, and
//! no copy stops or deletes itself. Every action that names the live copy is given its name.
const std = @import("std");
const builtin = @import("builtin");
const Databases = @import("../../publr/extend/database.zig").Databases;
const processes = @import("../../publr/extend/processes.zig");
const wall_clock_ms = @import("../../publr/extend/clock.zig").wall_clock_ms;
const version = @import("../../publr/version.zig").version;
const Error = @import("../../sdk.zig").Error;
const host_module = @import("host.zig");
const entry_module = @import("../../publr/operations/branch.zig");
const place = @import("place.zig");
const placeholders = @import("placeholders.zig");
const meta = @import("meta.zig");
const copy = @import("copy.zig");
const process = @import("process.zig");
const room = @import("room.zig");
const reach = @import("reach.zig");
const starting = @import("starting.zig");
const people = @import("people.zig");
const left_behind = @import("left_behind.zig");
pub const space = @import("space.zig");

const Host = host_module.Host;
const Located = host_module.Located;
const Entry = entry_module.Entry;
const listed_max: u32 = 1024;

/// A copy being made: a branch copied from any copy, or an environment copied from an
/// environment where environments are offered.
pub const New = struct {
    kind: entry_module.Kind,
    title: []const u8,
    from: []const u8,
    role: entry_module.Role = .none,
    /// The device making it; empty when a person is.
    made_by: []const u8 = "",
};

pub fn list(host: *Host, arena: std.mem.Allocator, live: []const u8) Error![]const Entry {
    std.debug.assert(host.data_dir_len > 0);

    return list_all(host, arena, live) catch |err| failed("list", err);
}

/// Production, then the environments, then the branches, each by name.
fn list_all(host: *Host, arena: std.mem.Allocator, live: []const u8) ![]const Entry {
    std.debug.assert(host.current_len > 0);

    var entries: std.ArrayList(Entry) = .empty;
    const production = (try host.locate(arena, place.production)).?;

    try entries.append(arena, try host.entry_of(arena, place.production, production, live));

    for ([_]place.Kind{ .environment, .branch }) |kind| {
        for (try place.list(host.io, arena, host.data(), kind)) |name| {
            const found = try host.locate(arena, name) orelse continue;

            try entries.append(arena, try host.entry_of(arena, name, found, live));
        }
    }

    std.debug.assert(entries.items.len <= listed_max * 2 + 1);

    return entries.items;
}

pub fn current(host: *Host, arena: std.mem.Allocator, live: []const u8) Error!Entry {
    std.debug.assert(host.data_dir_len > 0);

    return entry_named(host, arena, host.current_name(), live) catch |err| {
        return failed("current", err);
    };
}

/// A copy by name as listed; `NotFound` when there is none.
pub fn entry_named(
    host: *Host,
    arena: std.mem.Allocator,
    name: []const u8,
    live: []const u8,
) !Entry {
    std.debug.assert(name.len > 0);

    const found = try host.locate(arena, name) orelse return error.NotFound;

    return host.entry_of(arena, name, found, live);
}

/// What a copy of `from` lacks on the drive, as an environment and as a branch; nothing when
/// there is no `from`, or where the drive cannot be read.
pub fn short_for(host: *Host, arena: std.mem.Allocator, from: []const u8) Error!space.Shorts {
    std.debug.assert(host.data_dir_len > 0);

    const located = host.locate(arena, from) catch |err| return failed("measure", err);
    const origin = located orelse return .{};
    const source: copy.Source = .{
        .root = origin.folder,
        .db_path = origin.db_path,
    };

    return space.short_of(host.io, arena, source, host.data()) catch |err| {
        return failed("measure", err);
    };
}

pub fn create(
    host: *Host,
    arena: std.mem.Allocator,
    new: New,
    live: []const u8,
) Error!Entry {
    std.debug.assert(host.data_dir_len > 0);
    std.debug.assert(new.kind == .environment or new.role == .none);

    return make(host, arena, new, live) catch |err| failed("create", err);
}

/// `name`'s server started, making room first: under the site's address where it is known,
/// else, for a command run on its own, on a port of its own (the site's server starts it again
/// under its address when asked for it, `forwarding.zig`).
pub fn start_copy(
    host: *Host,
    arena: std.mem.Allocator,
    name: []const u8,
    live: []const u8,
) !u16 {
    std.debug.assert(name.len > 0);

    const located = try host.locate(arena, name) orelse return error.NotFound;

    try room.make(host, arena, name, live);

    return try process.start(host.io, arena, .{
        .name = name,
        .kind = located.kind,
        .folder = located.folder,
        .db_path = located.db_path,
    }, host.addresses);
}

/// As `start_copy`, never waiting for the server: its port when it answers already, null
/// once it is started and does not answer yet.
pub fn begin_copy(
    host: *Host,
    arena: std.mem.Allocator,
    name: []const u8,
    live: []const u8,
) !?u16 {
    std.debug.assert(name.len > 0);

    const located = try host.locate(arena, name) orelse return error.NotFound;

    try room.make_without_waiting(host, arena, name, live);

    return try process.begin(host.io, arena, .{
        .name = name,
        .kind = located.kind,
        .folder = located.folder,
        .db_path = located.db_path,
    }, host.addresses);
}

/// A branch made of a clone sent up: the site bundle at `site`, the base bundle at `base`. One
/// already there of that name is replaced, its base with it.
pub fn receive(
    host: *Host,
    arena: std.mem.Allocator,
    sent: Sent,
    live: []const u8,
) !Entry {
    std.debug.assert(place.valid_name(sent.name));
    std.debug.assert(sent.site.len > 0);

    if (comptime builtin.os.tag == .wasi) {
        return error.Unsupported;
    }

    const name = sent.name;

    if (try host.locate(arena, name)) |found| {
        if (found.kind != .branch) {
            return error.Conflict;
        }

        try delete(host, arena, name, live);
    }

    const target = try place.folder(arena, host.data(), .branch, name);

    errdefer std.Io.Dir.cwd().deleteTree(host.io, target) catch |err| {
        std.log.warn("removing {s}: {t}", .{ target, err });
    };

    const unpacked = try unpack_at(host, arena, target, sent.site);
    const base = try std.fs.path.join(arena, &.{ target, place.base_dir });

    _ = try unpack_at(host, arena, base, sent.base);
    _ = try placeholders.fill(host.io, arena, host.data(), target, unpacked.placeholders);
    try meta.write(host.io, arena, target, .{
        .kind = .branch,
        .title = name,
        .role = .none,
        .from = place.production,
        .created_at_ms = wall_clock_ms(host.io),
        .made_by = sent.made_by,
    });

    const db_path = try std.fs.path.join(arena, &.{ target, place.db_path });
    const production = (try host.locate(arena, place.production)).?;

    // Whatever accounts the folder sent, the branch has production's: they review it, and
    // production signs them in to it by email. What its clone left behind it takes too.
    try people.replace(host.databases, arena, db_path, production.db_path);
    try left_behind.take(host.io, host.databases, arena, db_path, production.db_path);
    try started(host, arena, name, live);

    return entry_named(host, arena, name, live);
}

/// What a clone sent up is: the branch it makes, its two bundles on disk, the device that
/// sent it.
pub const Sent = struct {
    name: []const u8,
    site: []const u8,
    base: []const u8,
    made_by: []const u8 = "",
};

/// A bundle written out as the site in `folder`, refused unless this Publr packed it; its
/// manifest.
fn unpack_at(
    host: *Host,
    arena: std.mem.Allocator,
    folder: []const u8,
    bundle: []const u8,
) !processes.Manifest {
    std.debug.assert(folder.len > 0);

    const database = try std.fs.path.join(arena, &.{ folder, place.db_path });

    try std.Io.Dir.cwd().createDirPath(host.io, std.fs.path.dirname(database).?);

    const manifest = try processes.unpack(host.io, arena, database, folder, bundle);

    if (!std.mem.eql(u8, manifest.publr, version)) {
        return error.OtherVersion;
    }

    return manifest;
}

/// An environment copies an environment; a branch copies an environment or a branch. Its
/// An environment copies an environment; a branch copies any copy. Its name is its title's
/// slug; a new environment is staging unless it says otherwise.
fn make(host: *Host, arena: std.mem.Allocator, new: New, live: []const u8) !Entry {
    std.debug.assert(host.current_len > 0);

    const slug = try meta.slug_of(arena, new.title) orelse return error.Invalid;

    if (!place.valid_name(slug)) {
        return error.Invalid;
    }

    if (try host.locate(arena, slug) != null) {
        return error.Conflict;
    }

    const origin = try host.locate(arena, new.from) orelse return error.NotFound;
    const branch = new.kind == .branch;

    if (!branch and origin.kind == .branch) {
        return error.Invalid;
    }

    const role: meta.Role = if (branch) .none else switch (new.role) {
        .development => .development,
        .staging, .none => .staging,
    };
    const target_kind: place.Kind = if (branch) .branch else .environment;
    const target = try place.folder(arena, host.data(), target_kind, slug);
    const source: copy.Source = .{
        .root = origin.folder,
        .db_path = origin.db_path,
    };

    try copy.project(host.io, arena, host.databases, source, target, branch);
    try meta.write(host.io, arena, target, .{
        .kind = if (branch) .branch else .environment,
        .title = new.title,
        .role = role,
        .from = new.from,
        .created_at_ms = wall_clock_ms(host.io),
        .made_by = new.made_by,
    });

    // Started as it is made where it can be reached, so nothing starts it twice.
    try started(host, arena, slug, live);

    return entry_named(host, arena, slug, live);
}

pub fn update(
    host: *Host,
    arena: std.mem.Allocator,
    name: []const u8,
    title: []const u8,
    role: entry_module.Role,
    live: []const u8,
) Error!Entry {
    std.debug.assert(name.len > 0);

    return rename(host, arena, name, title, role, live) catch |err| failed("update", err);
}

/// A copy's display name, and an environment's role, rewritten in its record; its slug, and
/// so its folder, stay.
fn rename(
    host: *Host,
    arena: std.mem.Allocator,
    name: []const u8,
    title: []const u8,
    role: entry_module.Role,
    live: []const u8,
) !Entry {
    std.debug.assert(name.len > 0);

    const found = try host.locate(arena, name) orelse return error.NotFound;

    if (title.len == 0 or title.len > meta.title_len_max) {
        return error.Invalid;
    }

    var record = try meta.read(host.io, arena, found.folder, host_module.fallback_of(name, found));

    record.title = title;

    // `none` leaves the role as it is; a branch has none.
    if (record.kind == .environment and role != .none) {
        record.role = if (role == .development) .development else .staging;
    }

    try meta.write(host.io, arena, found.folder, record);

    return entry_named(host, arena, name, live);
}

/// `BeingMade` on a server while the copy's server is on its way (`reach.zig`): asked again;
/// `waits` waits for it instead, for a caller that cannot ask again.
pub fn open(
    host: *Host,
    arena: std.mem.Allocator,
    name: []const u8,
    live: []const u8,
    waits: bool,
) (Error || error{BeingMade})!Entry {
    std.debug.assert(live.len > 0);

    const found = host.locate(arena, name) catch |err| return failed("open", err);
    const located = found orelse return error.NotFound;

    std.debug.assert(located.folder.len > 0);

    // The live copy's server is never restarted from a copy, whatever build it runs: it may
    // be the one in someone's terminal. Only one that is not running is started.
    const live_running = is_protected(host, name, live) and
        (process.running(host.io, arena, located.db_path) catch |err| {
            return failed("open", err);
        }) != null;

    if (!std.mem.eql(u8, name, host.current_name()) and !live_running) {
        try reached(host, arena, name, live, waits);
    }

    return entry_named(host, arena, name, live) catch |err| failed("open", err);
}

pub fn stop(host: *Host, arena: std.mem.Allocator, name: []const u8, live: []const u8) Error!bool {
    const found = host.locate(arena, name) catch |err| return failed("stop", err);
    const located = found orelse return error.NotFound;

    if (is_protected(host, name, live)) {
        return error.Invalid;
    }

    std.debug.assert(located.db_path.len > 0);

    // On a server it is asked to stop, never waited for; the command line waits.
    if (host.port != 0) {
        return process.ask_stop(host.io, arena, located.db_path) catch |err| failed("stop", err);
    }

    return process.stop(host.io, arena, located.db_path) catch |err| failed("stop", err);
}

/// Every running copy but this one asked to end the sessions of `email`; one that cannot be
/// asked is passed over, logged.
pub fn sign_out_others(host: *Host, arena: std.mem.Allocator, email: []const u8) !void {
    std.debug.assert(email.len > 0);
    std.debug.assert(host.current_len > 0);

    var names: std.ArrayList([]const u8) = .empty;

    try names.append(arena, place.production);

    for ([_]place.Kind{ .environment, .branch }) |kind| {
        try names.appendSlice(arena, try place.list(host.io, arena, host.data(), kind));
    }

    for (names.items) |name| {
        if (std.mem.eql(u8, name, host.current_name())) {
            continue;
        }

        const found = try host.locate(arena, name) orelse continue;

        process.sign_out(host.io, arena, found.db_path, email) catch |err| {
            std.log.warn("branches: {s} not signed out: {t}", .{ name, err });
        };
    }
}

/// The live copy, and the copy answering: never stopped or deleted from here.
fn is_protected(host: *const Host, name: []const u8, live: []const u8) bool {
    std.debug.assert(name.len > 0);
    std.debug.assert(live.len > 0);

    return std.mem.eql(u8, name, live) or std.mem.eql(u8, name, host.current_name());
}

pub fn delete(
    host: *Host,
    arena: std.mem.Allocator,
    name: []const u8,
    live: []const u8,
) (Error || error{BeingMade})!void {
    const found = host.locate(arena, name) catch |err| return failed("delete", err);
    const located = found orelse return error.NotFound;

    if (located.production or is_protected(host, name, live)) {
        return error.Invalid;
    }

    if (based_on(host, arena, name) catch |err| return failed("delete", err)) {
        return error.Conflict;
    }

    try stopped_for_delete(host, arena, name, located.db_path);

    std.Io.Dir.cwd().deleteTree(host.io, located.folder) catch |err| {
        return failed("delete", err);
    };

    std.debug.assert(!place.exists(host.io, located.folder));
}

/// Whether another copy was made from this one: deleting it would orphan them.
fn based_on(host: *Host, arena: std.mem.Allocator, name: []const u8) !bool {
    std.debug.assert(name.len > 0);

    for ([_]place.Kind{ .environment, .branch }) |kind| {
        for (try place.list(host.io, arena, host.data(), kind)) |other| {
            const folder = try place.folder(arena, host.data(), kind, other);

            const found: Located = .{
                .kind = kind,
                .folder = folder,
                .db_path = "",
            };
            const fallback = host_module.fallback_of(other, found);
            const record = try meta.read(host.io, arena, folder, fallback);

            if (std.mem.eql(u8, record.from, name)) {
                return true;
            }
        }
    }

    return false;
}

/// The address that signs `email` in to the running copy `name` and opens its admin: the
/// copy's server makes a one-time sign-in link, asked with its operator key. `/admin` when it
/// is this one. A copy at rest is started, never waited for on a server: `BeingMade` until
/// it answers, and the caller asks again (`reach.zig`).
pub fn handoff(
    host: *Host,
    arena: std.mem.Allocator,
    name: []const u8,
    email: []const u8,
    live: []const u8,
) (Error || error{BeingMade})![]const u8 {
    std.debug.assert(email.len > 0);

    if (std.mem.eql(u8, name, host.current_name())) {
        return "/admin";
    }

    const entry = try open(host, arena, name, live, false);
    const located = (host.locate(arena, name) catch |err| return failed("switch", err)).?;
    const token = process.handoff_token(host.io, arena, located.db_path, email) catch |err| {
        return failed("switch", err);
    };
    const wanted: process.Wanted = .{
        .kind = located.kind,
        .name = name,
        .live = entry.live,
    };

    if (entry.address.len == 0) {
        return failed("switch", error.Unreachable);
    }

    const admin = try process.admin_address_of(arena, host.addresses, wanted, entry.address);

    return std.fmt.allocPrint(arena, "{s}{s}?code={s}", .{
        admin,
        process.redeem_path,
        token,
    }) catch error.OutOfMemory;
}

/// What went wrong below the operation: the SDK's own errors as they are, anything else
/// logged and heard as `Unavailable`.
fn failed(what: []const u8, err: anyerror) Error {
    std.debug.assert(what.len > 0);

    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => error.Invalid,
        error.NotFound, error.NoProject => error.NotFound,
        error.Conflict, error.PathAlreadyExists => error.Conflict,
        else => blk: {
            std.log.warn("branches {s}: {t}", .{ what, err });
            break :blk error.Unavailable;
        },
    };
}

/// A copy just made, started: waited for on the command line; on a server, started without
/// waiting, the next request for it finding it on its way (`reach.zig`).
fn started(host: *Host, arena: std.mem.Allocator, name: []const u8, live: []const u8) !void {
    std.debug.assert(name.len > 0);
    std.debug.assert(live.len > 0);

    if (host.port == 0) {
        _ = try start_copy(host, arena, name, live);
        return;
    }

    _ = reach.reach(host, arena, name, live, false) catch |err| {
        if (err != error.Starting) {
            return err;
        }
    };
}

/// The copy's server started: waited for on the command line, or when `waits`; on a server,
/// `BeingMade` until it listens, and the command is asked again.
fn reached(
    host: *Host,
    arena: std.mem.Allocator,
    name: []const u8,
    live: []const u8,
    waits: bool,
) (Error || error{BeingMade})!void {
    std.debug.assert(name.len > 0);
    std.debug.assert(live.len > 0);

    if (host.port == 0 or waits) {
        _ = start_copy(host, arena, name, live) catch |err| return failed("open", err);
        return;
    }

    _ = reach.reach(host, arena, name, live, false) catch |err| {
        return if (err == error.Starting) error.BeingMade else failed("open", err);
    };
}

/// The copy's server gone before its folder is: waited for on the command line; on a server,
/// asked to stop once and `BeingMade` until it has (`process.stop_wait_ms` at most), and the
/// command is asked again.
fn stopped_for_delete(
    host: *Host,
    arena: std.mem.Allocator,
    name: []const u8,
    db_path: []const u8,
) (Error || error{BeingMade})!void {
    std.debug.assert(name.len > 0);
    std.debug.assert(db_path.len > 0);

    if (host.port == 0) {
        _ = process.stop(host.io, arena, db_path) catch |err| return failed("delete", err);
        return;
    }

    const runs = process.running(host.io, arena, db_path) catch |err| return failed("delete", err);
    const table = &host.starting;
    const on_its_way = starting.of(table, name);

    if (runs == null) {
        starting.clear(table, name);
        return;
    }

    const now_ms = @max(std.Io.Timestamp.now(host.io, .awake).toMilliseconds(), 1);

    if (on_its_way != null and on_its_way.?.stopping) {
        if (now_ms - on_its_way.?.since_ms < process.stop_wait_ms) {
            return error.BeingMade;
        }

        starting.clear(table, name);
        return failed("delete", error.ServerDidNotStop);
    }

    _ = process.ask_stop(host.io, arena, db_path) catch |err| return failed("delete", err);
    starting.mark(table, name, now_ms, true);

    return error.BeingMade;
}
