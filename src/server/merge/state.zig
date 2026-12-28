//! What merging keeps while the process runs: which copy it is (asked of `branch` once),
//! the databases another copy's database opens through, a second connection to its own
//! database that sees only what is committed (a unit as it was before the write running),
//! and what to reload once a write that changed apps or plugins commits. The browser build
//! keeps nothing.
const std = @import("std");
const builtin = @import("builtin");
const publr = @import("../../publr/root.zig");
const reach = @import("reach.zig");
const branches = @import("../../operations/branch.zig");
const units = @import("units.zig");
const context = @import("../../sdk/plugin/context.zig");

const Ctx = publr.Ctx;

pub const State = struct {
    ready: bool = false,
    io: std.Io = undefined,
    arena: std.mem.Allocator = undefined,
    /// Where the second connection is held while it is open.
    gpa: std.mem.Allocator = undefined,
    databases: publr.Host.Databases = undefined,
    db_path: [:0]const u8 = "",
    reader: publr.Host.Database = undefined,
    reader_open: bool = false,
    /// The copy this process is, its folder, its database's folder, where it keeps file
    /// contents; empty until first asked.
    name: []const u8 = "",
    folder: []const u8 = "",
    data: []const u8 = "",
    blobs: []const u8 = "",
    /// Writing units: set while `merge.write` puts them in place.
    applying: bool = false,
    apps_dirty: bool = false,
    plugins_dirty: bool = false,
    server: ?publr.Host.Server = null,

    pub fn init(state: *State, process: publr.Host.Process) anyerror!void {
        std.debug.assert(process.db_path.len > 0);

        state.* = .{};

        if (comptime builtin.os.tag == .wasi) {
            return;
        }

        state.* = .{
            .io = process.io,
            .arena = process.arena,
            .gpa = process.gpa,
            .databases = process.databases(),
            .db_path = process.db_path,
            .ready = true,
        };
    }

    pub fn deinit(state: *State) void {
        if (!state.ready) {
            return;
        }

        state.close_reader();
        state.ready = false;

        std.debug.assert(!state.reader_open);
    }

    /// The second connection closed between operations: the process holds no connection
    /// but its own when it ends.
    pub fn close_reader(state: *State) void {
        if (state.reader_open) {
            state.reader.close(state.gpa);
            state.reader_open = false;
        }

        std.debug.assert(!state.reader_open);
    }

    /// Which copy this is, asked of `branch` the first time, as Publr itself.
    pub fn resolve(state: *State, ctx: *Ctx) !void {
        std.debug.assert(state.ready);

        if (state.name.len > 0) {
            return;
        }

        const own = try reach.as_core(ctx);
        const located = try own.call(branches.Locate, .{});

        state.folder = try state.arena.dupe(u8, located.folder);
        state.data = try state.arena.dupe(u8, data_of(located.db_path));
        state.blobs = try blobs_of(state.arena, located.db_path);
        state.name = try state.arena.dupe(u8, located.entry.name);

        std.debug.assert(state.name.len > 0);
    }

    /// This copy as the operation's own connection sees it.
    pub fn here(state: *const State, ctx: *Ctx) units.Copy {
        std.debug.assert(state.name.len > 0);

        const database = publr.Host.database(ctx);

        return .{
            .database = database,
            .ctx = ctx,
            .folder = state.folder,
            .data = state.data,
            .blobs = state.blobs,
        };
    }

    /// This copy as last committed: what a unit was before the operation running changed it,
    /// read through `ctx` on the second connection.
    pub fn committed(state: *State, ctx: *Ctx) !units.Copy {
        std.debug.assert(state.name.len > 0);

        if (!state.reader_open) {
            state.reader = try state.databases.open(state.gpa, state.db_path);
            state.reader_open = true;
        }

        return .{
            .database = state.reader,
            .ctx = try reach.on(ctx, state.reader),
            .folder = state.folder,
            .data = state.data,
            .blobs = state.blobs,
        };
    }
};

/// The folder a copy's database is in, where its plugins' modules and media files are too.
pub fn data_of(db_path: []const u8) []const u8 {
    std.debug.assert(db_path.len > 0);

    return std.fs.path.dirname(db_path) orelse ".";
}

/// Where a copy whose database is `db_path` keeps the contents of the files its units name,
/// by hash: `data/merge/files` beside its database.
pub fn blobs_of(arena: std.mem.Allocator, db_path: []const u8) ![]const u8 {
    std.debug.assert(db_path.len > 0);

    return std.fs.path.join(arena, &.{ data_of(db_path), "merge", "files" });
}

/// What merging keeps in this process; null where it keeps nothing (the browser build, a
/// context made without the process's states).
pub fn of(ctx: *const Ctx) ?*State {
    const held = context.host_of(ctx).inner.plugin_states orelse return null;
    const state = @import("../plugin_states.zig").merge_of(held);

    return if (state.ready) state else null;
}
