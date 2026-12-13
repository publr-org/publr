//! Broken references as Health shows them: the rows the database keeps (`health_cases`),
//! with the titles and types of the records they name. Nothing here reads the references
//! themselves, but for the records of one case.

const std = @import("std");
const public = @import("../../publr/operations/health.zig");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Stored = store.health_cases.Case;

pub const Reason = public.Reason;
pub const Holder = public.Holder;
pub const Case = public.Case;

/// The records pointing at a case it names, the first of them; `holders_total` counts all.
pub const holders_shown_max = public.holders_shown_max;
/// Small under test, so a case's records cross chunks there.
const chunk_holders: u32 = if (@import("builtin").is_test) 4 else 256;
const id_len_max = model.validate.id_len_max;
const app_len_max = model.app.name_len_max;

pub const example: Case = .{
    .target = "a1b2c3d4e5f60718293a4b5c",
    .type = "stock",
    .title = "Blue mug",
    .reason = .not_shared,
    .app = "www",
    .holders = &.{.{
        .id = "b2c3d4e5f60718293a4b5c6d",
        .type = "product",
        .title = "Mug",
    }},
    .holders_total = 1,
    .kept = false,
};

pub const Page = struct {
    cases: []const Case,
    /// The target the next page starts after; empty after the last.
    next: []const u8,
};

/// The cases after the target `after`, `limit` of them and the rest of the last one's
/// target: a target's cases stay on one page.
pub fn page(ctx: *Ctx, after: []const u8, kept: bool, limit: u32) Error!Page {
    std.debug.assert(limit > 0);
    std.debug.assert(after.len <= id_len_max);

    const arena = ctx.arena;
    const first = store.health_cases.list(ctx.db, arena, .{
        .target = after,
    }, kept, limit) catch |err| return failed(err);
    var cases: std.ArrayList(Case) = .empty;

    for (first) |stored| {
        try cases.append(arena, try titled(ctx, stored));
    }

    if (first.len < limit) {
        return .{
            .cases = cases.items,
            .next = "",
        };
    }

    const last = first[first.len - 1];
    const rest = store.health_cases.rest_of(ctx.db, arena, last, kept) catch |err| {
        return failed(err);
    };

    for (rest) |stored| {
        try cases.append(arena, try titled(ctx, stored));
    }

    const more = store.health_cases.list(ctx.db, arena, .{
        .target = last.target,
    }, kept, 1) catch |err| return failed(err);

    return .{
        .cases = cases.items,
        .next = if (more.len > 0) last.target else "",
    };
}

/// A stored case with the titles and types of its record and its first holders.
fn titled(ctx: *Ctx, stored: Stored) Error!Case {
    std.debug.assert(stored.target.len > 0);
    std.debug.assert(stored.holders > 0);

    const reason = std.meta.stringToEnum(Reason, stored.reason) orelse return error.Failed;
    const target = try named(ctx, stored.target);
    const first = store.health_cases.holders(
        ctx.db,
        ctx.arena,
        stored,
        "",
        holders_shown_max,
    ) catch |err| return failed(err);
    const holders = try ctx.arena.alloc(Holder, first.len);

    for (first, holders) |from, *to| {
        const holder = try named(ctx, from.id);

        to.* = .{
            .id = from.id,
            .type = holder.type,
            .title = holder.title,
        };
    }

    return .{
        .target = stored.target,
        .type = target.type,
        .title = target.title,
        .reason = reason,
        .app = stored.app,
        .holders = holders,
        .holders_total = @intCast(stored.holders),
        .kept = stored.kept,
    };
}

const Named = struct {
    type: []const u8 = "",
    title: []const u8 = "",
};

/// A record's type and title; both empty for one gone for good, or no record (a term).
fn named(ctx: *Ctx, id: []const u8) Error!Named {
    std.debug.assert(id.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const row = store.records.get(ctx.db, ctx.arena, id) catch |err| return failed(err);
    const found = row orelse return .{};

    return .{
        .type = found.type,
        .title = found.title,
    };
}

/// The case at `target` for `app`; null when there is none, for a target or an app no record
/// or app is named as included.
pub fn find(ctx: *Ctx, target: []const u8, app: []const u8) Error!?Stored {
    std.debug.assert(ctx.now_ms >= 0);

    if (target.len == 0 or target.len > id_len_max or app.len > app_len_max) {
        return null;
    }

    return store.health_cases.find(ctx.db, ctx.arena, target, app) catch |err| failed(err);
}

/// Each record of the case handed to `visit`, however many there are, a chunk at a time;
/// `visit` may take the record's pointers out.
pub fn each_holder(
    ctx: *Ctx,
    case: Stored,
    visitor: anytype,
    comptime visit: fn (@TypeOf(visitor), *Ctx, []const u8) Error!void,
) Error!void {
    std.debug.assert(case.target.len > 0);
    std.debug.assert(case.holders > 0);

    const scratch = try ctx.scratch();
    var buffer: [id_len_max]u8 = undefined;
    var after: []const u8 = "";

    while (true) {
        const begun = scratch.mark();
        defer scratch.rewind(begun);

        const chunk = store.health_cases.holders(
            ctx.db,
            scratch.allocator(),
            case,
            after,
            chunk_holders,
        ) catch |err| return failed(err);

        for (chunk) |holder| {
            try visit(visitor, ctx, holder.id);
        }

        if (chunk.len < chunk_holders) {
            return;
        }

        const last = chunk[chunk.len - 1].id;

        std.debug.assert(last.len <= buffer.len);
        @memcpy(buffer[0..last.len], last);
        after = buffer[0..last.len];
    }
}

/// A store's error as an operation's: out of memory stays what it is.
pub fn failed(err: anyerror) Error {
    std.debug.assert(err != error.Denied);

    return if (err == error.OutOfMemory) error.OutOfMemory else error.Failed;
}
