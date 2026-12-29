//! What a branch's kept diff names, carried into the copy it merges into before accepting:
//! the diff was merged in the branch (`kept.zig`), so the states its rows name, and the bytes
//! those states name (an app's files, a record's media), are kept there. Each is copied here
//! once, unless this copy has it already.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const shapes = @import("../../publr/operations/merge.zig");
const compare = @import("compare.zig");
const units = @import("units.zig");
const states = @import("states.zig");
const unit_operations = @import("unit_operations.zig");
const merge_state = @import("state.zig");
const branches = @import("../../operations/branch.zig");

const Ctx = publr.Ctx;
const Error = publr.Error;
const Change = shapes.Change;
const Copy = units.Copy;

/// The states `changes` name, and their bytes, carried here from `branch`: what each becomes
/// and what it was here, and for a conflict its base and the branch's too. Each change in a
/// step of its own.
pub fn from_branch(ctx: *Ctx, branch: []const u8, changes: []const Change) Error!void {
    std.debug.assert(branch.len > 0);

    const here = try unit_operations.here_of(ctx);
    var there = compare.open(here, branch) catch |err| return unit_operations.failed("accept", err);
    defer there.close();

    // An opened copy reads and keeps bytes in this process's store: the branch kept its own
    // beside its database.
    const located = try ctx.call(branches.Locate, .{
        .name = branch,
    });
    var from = there.copy;

    from.blobs = try merge_state.blobs_of(ctx.arena(), located.db_path);

    for (changes) |change| {
        var step = ctx.scope();
        defer step.end();

        carry_change(publr.Host.io(ctx), ctx.arena(), from, here.copy(), change) catch |err| {
            return unit_operations.failed("accept", err);
        };
    }
}

fn carry_change(
    io: std.Io,
    arena: std.mem.Allocator,
    from: Copy,
    to: Copy,
    change: Change,
) !void {
    std.debug.assert(change.unit.len > 0);

    const unit = units.Unit.parse(change.unit) orelse return error.InvalidState;
    const hashes = [_][]const u8{ change.merged, change.ours, change.base, change.theirs };
    const named = if (change.conflicts.len > 0) hashes[0..] else hashes[0..2];

    for (named) |hash| {
        const state = try carry_state(arena, from.database, to.database, hash);

        try carry_bytes(io, arena, from, to, unit, state);
    }
}

/// One state kept in `from` copied to `to`, unless `to` has it already; the state.
fn carry_state(
    arena: std.mem.Allocator,
    from: publr.Host.Database,
    to: publr.Host.Database,
    hash: []const u8,
) ![]const u8 {
    std.debug.assert(hash.len <= 1 << 10);

    if (hash.len == 0) {
        return "";
    }

    if (states.state_of(to, arena, hash)) |state| {
        return state;
    } else |err| switch (err) {
        error.MissingState => {},
        else => return err,
    }

    const state = try states.state_of(from, arena, hash);

    try states.keep(to, hash, state);

    return state;
}

/// The bytes a state names (an app's or plugin's files, a record's media files), kept by
/// hash in `from`, given to `to` where it has none.
fn carry_bytes(
    io: std.Io,
    arena: std.mem.Allocator,
    from: Copy,
    to: Copy,
    unit: units.Unit,
    state: []const u8,
) !void {
    std.debug.assert(from.blobs.len > 0 and to.blobs.len > 0);

    if (state.len == 0 or std.mem.eql(u8, from.blobs, to.blobs)) {
        return;
    }

    if (!unit.has_files() and unit.kind != .record) {
        return;
    }

    // JSON at the edge: the unit's canonical state, as merge keeps it in `merge_states`.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, state, .{});

    if (unit.has_files()) {
        for (try units.entries_in(arena, parsed)) |entry| {
            try carry_blob(io, arena, from.blobs, to.blobs, entry.hash);
        }
    }

    if (unit.kind == .record) {
        for (try units.media_files(arena, units.rows_in(parsed, "media"))) |file| {
            try carry_blob(io, arena, from.blobs, to.blobs, file.hash);
        }
    }
}

fn carry_blob(
    io: std.Io,
    arena: std.mem.Allocator,
    from: []const u8,
    to: []const u8,
    hash: []const u8,
) !void {
    std.debug.assert(hash.len > 0);

    const cwd = std.Io.Dir.cwd();
    const target = try std.fs.path.join(arena, &.{ to, hash });

    // Dropped error: no file there is the one to give it.
    if (cwd.access(io, target, .{})) |_| {
        return;
    } else |_| {}

    const kept = try std.fs.path.join(arena, &.{ from, hash });

    // Dropped error: bytes the branch never kept (a file still on its way) are not there.
    cwd.access(io, kept, .{}) catch return;

    try cwd.createDirPath(io, to);
    try units.link_or_copy(io, arena, kept, target);
}
