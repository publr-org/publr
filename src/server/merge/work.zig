//! The work done on a branch, as its review tells it: core's activity log of the copy
//! answering, each entry a write that changed the site (a record, a term, a type, a
//! taxonomy, a field group, a plugin, an app's files), since the branch was made. Read as
//! Publr itself: the log is no plugin's to read through grants.
const std = @import("std");
const publr = @import("../../publr/root.zig");
const reach = @import("reach.zig");
const units = @import("units.zig");
const labels = @import("labels.zig");

const Ctx = publr.Ctx;
const Error = publr.Error;
const ListActivity = publr.operations.activity.List;

/// One write that changed the site.
pub const Done = struct {
    /// Its activity entry: the newest is the branch as it is now.
    id: i64,
    /// Why: milliseconds, as the activity log keeps them
    at: i64,
    /// Who: a user id, `system`, or `plugin:<name>`
    by: []const u8,
    /// The operation (`record.publish`)
    source: []const u8,
    /// What it changed, by name: its first unit's (`post · Hello`), and how many more
    title: []const u8,
    /// Its first unit's name alone (`post · Hello`): the change a review lists for it.
    first: []const u8 = "",
};

/// Entries one read of the log takes.
const page_max: u32 = 100;

/// The newest write that changed the site since `since_ms`; null when none did.
pub fn newest(ctx: *Ctx, since_ms: i64) Error!?Done {
    std.debug.assert(since_ms >= 0);

    const found = try done_since(ctx, since_ms, 1);

    return if (found.len > 0) found[0] else null;
}

/// The newest `limit` writes that changed the site since `since_ms`, newest first.
pub fn done_since(ctx: *Ctx, since_ms: i64, limit: u32) Error![]const Done {
    std.debug.assert(limit > 0);

    const arena = ctx.arena();
    const system = try reach.as_core(ctx);
    var found: std.ArrayList(Done) = .empty;
    var before: ?i64 = null;

    while (found.items.len < limit) {
        const listed = try system.call(ListActivity, .{
            .since = since_ms,
            .before = before,
            .limit = page_max,
        });

        for (listed.entries) |entry| {
            if (found.items.len == limit) {
                break;
            }

            if (try done_of(arena, ctx, entry)) |done| {
                try found.append(arena, done);
            }
        }

        if (listed.entries.len < page_max) {
            break;
        }

        before = listed.entries[listed.entries.len - 1].id;
    }

    std.debug.assert(found.items.len <= limit);

    return found.items;
}

/// An entry as work on the site; null when it changed nothing of the site.
fn done_of(arena: std.mem.Allocator, ctx: *Ctx, entry: anytype) Error!?Done {
    std.debug.assert(ctx.now().ms >= 0);

    var first: ?units.Unit = null;
    var count: u32 = 0;

    for (entry.units) |text| {
        if (text.len == 0) {
            continue;
        }

        const unit = units.Unit.parse(text) orelse continue;

        if (first == null) {
            first = unit;
        }

        count += 1;
    }

    const unit = first orelse return null;
    // The name alone is kept: the document read for it is let go (a record can be large,
    // and a timeline names hundreds).
    var step = ctx.scope();
    defer step.end();

    const named_there = labels.of(ctx.arena(), ctx, unit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Unavailable,
    };
    const named: labels.Named = .{
        .label = try step.keep(named_there.label),
        .group = "",
    };
    const more = @max(count, @as(u32, @intCast(entry.units_total))) - 1;
    const title = if (more == 0)
        named.label
    else
        try std.fmt.allocPrint(arena, "{s} and {d} more", .{ named.label, more });

    return .{
        .id = entry.id,
        .at = entry.at,
        .by = entry.actor,
        .source = entry.operation,
        .title = title,
        .first = named.label,
    };
}
