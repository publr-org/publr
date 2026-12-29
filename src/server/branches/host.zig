//! The site's copies, as the server manages them for `branch.*`. Production is the site's
//! own folder; a branch, made to build and check one thing, or an environment, a copy kept for
//! good where a plugin offers them, is a folder of the same shape under `data/`, with its own
//! database, apps, plugins and server. Whichever copy this server is, it manages all of them.
//! Every command runs inside one with `publr --env <name>`; the actions are in
//! `host/actions.zig`.
const std = @import("std");
const Databases = @import("../../publr/extend/database.zig").Databases;
const place = @import("place.zig");
const meta = @import("meta.zig");
const process = @import("process.zig");
const actions = @import("actions.zig");
const starting = @import("starting.zig");

pub const Entry = @import("../../publr/operations/branch.zig").Entry;

const path_len_max: u32 = 4096;

pub const Host = struct {
    io: std.Io,
    /// Other copies' databases, opened by path.
    databases: Databases,
    /// The data folder of production, which holds `environments/` and `branches/`.
    data_dir: [path_len_max]u8 = undefined,
    data_dir_len: u32 = 0,
    /// Production's folder, absolute: the site's own.
    root: [path_len_max]u8 = undefined,
    root_len: u32 = 0,
    /// Production's database, absolute.
    production_db: [path_len_max]u8 = undefined,
    production_db_len: u32 = 0,
    /// Which copy this process is: `production`, or the environment's or branch's name.
    current: [place.name_len_max]u8 = undefined,
    current_len: u32 = 0,
    /// The port this process serves on, once it does; 0 for the CLI.
    port: u16 = 0,
    /// Where the site and its admin are reached, once a server knows (`process.Addresses`):
    /// every copy is reached under them, at `/<branches|environments>/<name>`.
    addresses: process.Addresses = .{},
    /// Copies whose servers this one started for a request, not answering yet.
    starting: starting.Table = @splat(.{}),

    /// Where this process stands: in a copy's folder (`data/<kind>/<name>`, where `serve`
    /// and `--env` run) or in the site's own, whose database is `db_path`.
    pub fn init(
        host: *Host,
        io: std.Io,
        arena: std.mem.Allocator,
        databases: Databases,
        db_path: []const u8,
    ) !void {
        std.debug.assert(db_path.len > 0);

        const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
        const parent = std.fs.path.dirname(cwd) orelse cwd;
        const kind_dir = std.fs.path.basename(parent);
        const name = std.fs.path.basename(cwd);
        const inside = place.valid_name(name) and place.kind_of_dir(kind_dir) != null;

        host.* = .{
            .io = io,
            .databases = databases,
        };

        if (inside) {
            const data_dir = std.fs.path.dirname(parent).?;

            const production_db = try std.fs.path.join(arena, &.{ data_dir, "publr.db" });

            set(&host.data_dir, &host.data_dir_len, data_dir);
            set(&host.root, &host.root_len, production_folder(io, data_dir));
            set(&host.current, &host.current_len, name);
            set(&host.production_db, &host.production_db_len, production_db);
        } else {
            const full = try std.Io.Dir.cwd().realPathFileAlloc(io, db_path, arena);

            set(&host.production_db, &host.production_db_len, full);
            set(&host.data_dir, &host.data_dir_len, std.fs.path.dirname(full).?);
            set(&host.root, &host.root_len, cwd);
            set(&host.current, &host.current_len, place.production);
        }

        // A copy this site's server started knows where the site is from it.
        host.addresses = process.inherited();

        std.debug.assert(host.data_dir_len > 0);
    }

    /// Which copy this process is.
    pub fn current_name(host: *const Host) []const u8 {
        std.debug.assert(host.current_len > 0);

        return host.current[0..host.current_len];
    }

    pub fn data(host: *const Host) []const u8 {
        std.debug.assert(host.data_dir_len > 0);

        return host.data_dir[0..host.data_dir_len];
    }

    /// Production's folder.
    pub fn root_dir(host: *const Host) []const u8 {
        std.debug.assert(host.root_len > 0);

        return host.root[0..host.root_len];
    }

    /// The folder and database of a copy by name; null when there is none.
    pub fn locate(host: *const Host, arena: std.mem.Allocator, name: []const u8) !?Located {
        std.debug.assert(host.production_db_len > 0);

        if (std.mem.eql(u8, name, place.production)) {
            const production_db = host.production_db[0..host.production_db_len];
            const root = host.root[0..host.root_len];

            return .{
                .production = true,
                .kind = .environment,
                .folder = root,
                .db_path = production_db,
            };
        }

        if (!place.valid_name(name)) {
            return null;
        }

        for ([_]place.Kind{ .branch, .environment }) |kind| {
            const folder = try place.folder(arena, host.data(), kind, name);

            if (try place.is_copy(host.io, arena, folder)) {
                const db_path = try std.fs.path.join(arena, &.{ folder, place.db_path });

                return .{
                    .kind = kind,
                    .folder = folder,
                    .db_path = db_path,
                };
            }
        }

        return null;
    }

    /// A copy as listed: its record, whether it is `live` (the copy the site's own address
    /// serves), and its address.
    pub fn entry_of(
        host: *Host,
        arena: std.mem.Allocator,
        name: []const u8,
        found: Located,
        live: []const u8,
    ) !Entry {
        std.debug.assert(name.len > 0);
        std.debug.assert(live.len > 0);

        const record = try meta.read(host.io, arena, found.folder, fallback_of(name, found));
        var entry: Entry = .{
            .name = name,
            .title = record.title,
            .kind = if (record.kind == .branch) .branch else .environment,
            .role = switch (record.role) {
                .staging => .staging,
                .development => .development,
                .none => .none,
            },
            .live = std.mem.eql(u8, name, live),
            .root = found.production,
            .from = record.from,
            .created_at_ms = record.created_at_ms,
            .made_by = record.made_by,
            .current = std.mem.eql(u8, name, host.current_name()),
        };
        const port = if (entry.current and host.port > 0)
            host.port
        else
            try process.running(host.io, arena, found.db_path);

        entry.running = port != null;
        entry.address = try process.address_of(arena, host.addresses, .{
            .kind = found.kind,
            .name = name,
            .port = port,
            .live = entry.live,
        });

        return entry;
    }
};

/// A copy's folder, database and the kind its folder says; `production` for the site's own
/// folder.
pub const Located = struct {
    kind: place.Kind,
    folder: []const u8,
    db_path: []const u8,
    production: bool = false,
};

/// A copy's record when it has none written: production's for the site's folder, else what
/// its folder says, named by its slug.
pub fn fallback_of(name: []const u8, found: Located) meta.Meta {
    std.debug.assert(name.len > 0);

    if (found.production) {
        return meta.production_meta;
    }

    return .{
        .kind = if (found.kind == .branch) .branch else .environment,
        .title = name,
        .role = if (found.kind == .branch) .none else .staging,
    };
}

/// Production's folder, from the folder its database is in: that folder itself where the
/// project runs with `--db publr.db` (its apps and `publr.zon` beside it, as a host keeps it),
/// else its parent (`data/`, as a plain `publr serve` keeps it).
fn production_folder(io: std.Io, data_dir: []const u8) []const u8 {
    std.debug.assert(data_dir.len > 0);

    var dir = std.Io.Dir.cwd().openDir(io, data_dir, .{}) catch return parent_of(data_dir);
    defer dir.close(io);

    const has_apps = if (dir.access(io, "apps", .{})) |_| true else |_| false;
    const has_zon = if (dir.access(io, "publr.zon", .{})) |_| true else |_| false;
    const own = has_apps or has_zon;

    return if (own) data_dir else parent_of(data_dir);
}

fn parent_of(path: []const u8) []const u8 {
    std.debug.assert(path.len > 0);

    return std.fs.path.dirname(path) orelse "/";
}

test "production's folder is the database's own beside its apps, else its parent" {
    const io = std.testing.io;
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    try scratch.dir.createDirPath(io, "cloud/apps/www");
    try scratch.dir.createDirPath(io, "local/data/plugins");
    try scratch.dir.writeFile(io, .{
        .sub_path = "local/publr.zon",
        .data = ".{}",
    });

    const root = try scratch.dir.realPathFileAlloc(io, ".", arena);
    const cloud = try std.fs.path.join(arena, &.{ root, "cloud" });
    const local = try std.fs.path.join(arena, &.{ root, "local" });
    const local_data = try std.fs.path.join(arena, &.{ local, "data" });

    try std.testing.expectEqualStrings(cloud, production_folder(io, cloud));
    try std.testing.expectEqualStrings(local, production_folder(io, local_data));
}

pub fn set(buffer: []u8, len: *u32, value: []const u8) void {
    std.debug.assert(value.len <= buffer.len);
    std.debug.assert(value.len > 0);

    @memcpy(buffer[0..value.len], value);
    len.* = @intCast(value.len);
}

test {
    std.testing.refAllDecls(place);
    std.testing.refAllDecls(meta);
    std.testing.refAllDecls(@import("copy.zig"));
    std.testing.refAllDecls(@import("people.zig"));
    std.testing.refAllDecls(@import("left_behind.zig"));
    std.testing.refAllDecls(actions);
    std.testing.refAllDecls(@import("placeholders.zig"));
    std.testing.refAllDecls(@import("room.zig"));
    std.testing.refAllDecls(@import("space.zig"));
}
