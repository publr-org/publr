//! Many documents moved to one status at once: every one a list's conditions keep. They are
//! read a part at a time, each checked as a move of its own is (a registered move, a status
//! the type takes, the grant), the caller's hooks and the hooks on each one's transition
//! events run over the part as a move of its own runs them, and the part is moved by one
//! statement. A document that may not move, or that a hook refuses, is reported and the
//! rest go on. Pending changes going live are applied one by
//! one: each keeps its old live copy as a revision.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const Match = store.documents.Match;
const Record = store.documents.Record;
const bulk = @import("../../sdk/bulk.zig");
const Refusals = bulk.Refusals;

/// Documents read and moved at a time: what one part's working memory holds.
pub const part_max: u32 = 100;
/// Failures reported by name; past it, only counted.
pub const failed_kept_max: u32 = 100;
/// Parts one move goes through at most: a million documents.
pub const parts_max: u32 = 10_000;

pub const Failed = @import("../../publr/model/record.zig").Failed;

pub const Outcome = struct {
    moved: u32 = 0,
    not_moved: u32 = 0,
    failed: []const Failed = &.{},
};

/// What the caller's hooks make of each document about to move, and of each
/// moved: a refusal by position, for the ones not refused yet.
pub const Hooks = struct {
    before: *const Hook,
    after: *const Hook,
};

pub const Hook = fn (
    ctx: *Ctx,
    ids: []const []const u8,
    name: []const u8,
    to: []const u8,
    refused: Refusals,
) Error!void;

pub fn Of(comptime Domain: type) type {
    return struct {
        const documents = Domain.documents;
        const values = Domain.values;
        const definitions = Domain.definition;
        const lifecycle = Domain.lifecycle;
        const document = Domain.document;
        const check_status = Domain.access.check_status;

        /// Every document `query` keeps moved to `to`; the ones in `to` already are left out
        /// by the caller's query.
        /// Every record `query` keeps, moved by the transition `name` into `to` (where that
        /// transition leads); one whose status it does not leave is refused.
        pub fn move(
            ctx: *Ctx,
            granted: *const Grant,
            query: store.documents.Query,
            name: []const u8,
            to: []const u8,
            hooks: ?Hooks,
        ) Error!Outcome {
            std.debug.assert(ctx.db.transaction_depth >= 1);
            std.debug.assert(to.len > 0);

            if (to.len > model.status.id_len_max) {
                return error.Invalid;
            }

            if (try @import("../status.zig").find(ctx, to) == null) {
                return error.Invalid;
            }

            // Each part reads its types again: decoded once for the whole move, when the
            // caller has no cache of its own (the CLI, a test).
            var cache: sdk.DefinitionCache = .{};
            const cached = ctx.definitions == null;

            if (cached) {
                _ = try ctx.scratch();
                cache.begin(ctx.arena);
                ctx.definitions = &cache;
            }

            defer if (cached) {
                ctx.definitions = null;
                cache.end();
            };

            var outcome: Outcome = .{};
            var failed: std.ArrayList(Failed) = .empty;
            var position: i64 = 0;
            var parts: u32 = 0;

            _ = try documents.gather(ctx.db, ctx.arena, query);
            defer documents.release(ctx.db) catch |err| {
                std.log.warn("move: the gathered documents not released: {t}", .{err});
            };

            while (parts < parts_max) : (parts += 1) {
                const read = try move_part(ctx, granted, .{
                    .after = position,
                    .name = name,
                    .to = to,
                    .hooks = hooks,
                }, &outcome, &failed);

                if (read.count == 0) {
                    break;
                }

                std.debug.assert(read.last > position);
                position = read.last;

                if (read.count < part_max) {
                    break;
                }
            }

            outcome.failed = failed.items;

            return outcome;
        }

        const Read = struct {
            count: u32,
            last: i64,
        };

        /// One part, its working memory the request's scratch, given back once it is moved:
        /// only failures stay in the arena. Answers how many it read and the last id.
        const Part = struct {
            after: i64,
            name: []const u8,
            to: []const u8,
            hooks: ?Hooks,
        };

        fn move_part(
            ctx: *Ctx,
            granted: *const Grant,
            part: Part,
            outcome: *Outcome,
            failed: *std.ArrayList(Failed),
        ) Error!Read {
            std.debug.assert(ctx.db.transaction_depth >= 1);
            std.debug.assert(part.after >= 0);

            const kept = ctx.arena;
            const scratch = try ctx.scratch();
            const begun = scratch.mark();

            ctx.arena = scratch.allocator();
            defer {
                ctx.arena = kept;
                scratch.rewind(begun);
            }

            const rows = try documents.gathered(ctx.db, ctx.arena, part.after, part_max);

            if (rows.len == 0) {
                return .{
                    .count = 0,
                    .last = part.after,
                };
            }

            const refused = try checked(ctx, granted, rows, part.name, part.to);

            if (part.hooks) |given| {
                try given.before(ctx, try ids_of(ctx.arena, rows), part.name, part.to, refused);
            }

            const heard = try heard_of(ctx, rows, part.to, refused);

            try hooks_on_each(ctx, .before, heard, refused);
            try write_part(ctx, rows, heard, part, refused);
            try note_failures(kept, rows, refused, outcome, failed);

            return .{
                .count = @intCast(rows.len),
                .last = rows[rows.len - 1].position,
            };
        }

        /// Why each row may not move, as `transition` would refuse it; null for the others.
        fn checked(
            ctx: *Ctx,
            granted: *const Grant,
            rows: []const Match,
            name: []const u8,
            to: []const u8,
        ) Error!Refusals {
            std.debug.assert(rows.len > 0 and rows.len <= part_max);
            std.debug.assert(to.len > 0);

            const refused = ctx.arena.alloc(?[]const u8, rows.len) catch return error.OutOfMemory;
            const scratch = try ctx.scratch();

            // The part works in the scratch: what one document takes to check, its whole
            // content when it goes live, is given back before the next.
            std.debug.assert(scratch.holds(ctx.arena));

            for (rows, refused) |row, *reason| {
                const begun = scratch.mark();
                defer scratch.rewind(begun);

                reason.* = try refusal_of(ctx, granted, row, name, to);
            }

            return refused;
        }

        fn refusal_of(
            ctx: *Ctx,
            granted: *const Grant,
            row: Match,
            name: []const u8,
            to: []const u8,
        ) Error!?[]const u8 {
            std.debug.assert(row.id.len > 0);
            std.debug.assert(!std.mem.eql(u8, row.status, to));

            if (!granted.record_filter.accepts(ctx, row.created_by)) {
                return "You may not change it";
            }

            const type_row = try definitions.find(ctx, row.type_id) orelse {
                return "Its type is gone";
            };

            const target = model.flow.named(type_row.def.flow, name, row.status);

            if (target == null or !std.mem.eql(u8, target.?.to, to)) {
                return "Not a transition its status allows";
            }

            if (!lifecycle.admits(ctx, target.?)) {
                return "You may not make this transition";
            }

            const flow = type_row.def.flow;
            const publishing = lifecycle.requests.needs_publish(flow, row.status, to);

            if (publishing and !lifecycle.requests.may_publish(ctx, type_row.def.handle)) {
                return "Needs someone who may publish";
            }

            check_status(type_row.def, to) catch {
                return "Its type does not take that status";
            };

            if (model.flow.is_live(type_row.def.flow, to)) {
                return try live_refusal(ctx, row, type_row.def);
            }

            return null;
        }

        /// Going live: a reference to a document not live is refused, as on its own.
        fn live_refusal(ctx: *Ctx, row: Match, def: store.definitions.Def) Error!?[]const u8 {
            std.debug.assert(row.id.len > 0);
            std.debug.assert(def.handle.len > 0);

            const targets = model.field.contains_kind(def.fields, "reference") or
                model.field.contains_kind(def.fields, "user");

            if (!targets) {
                return null;
            }

            const slot = if (row.changed) values.pending else values.live;

            lifecycle.check_references(ctx, record_of(row), slot) catch |err| {
                if (err == error.OutOfMemory) {
                    return err;
                }

                // What it says of the document goes with the memory it was read in.
                ctx.failure = null;
                ctx.problems = &.{};

                return "It points to something not published";
            };

            return null;
        }

        /// Each row's transition events (`post.transitioned`, and a plugin type's named one,
        /// `shop.order_ship`), as a move of its own raises them; null for one refused.
        fn heard_of(
            ctx: *Ctx,
            rows: []const Match,
            to: []const u8,
            refused: Refusals,
        ) Error![]const ?lifecycle.Heard {
            std.debug.assert(rows.len == refused.len);
            std.debug.assert(to.len > 0);

            const heard = ctx.arena.alloc(?lifecycle.Heard, rows.len) catch {
                return error.OutOfMemory;
            };

            for (rows, refused, heard) |row, reason, *each| {
                each.* = null;

                if (reason == null) {
                    // A row not refused has its type: `refusal_of` read it.
                    const type_row = try definitions.find(ctx, row.type_id) orelse unreachable;

                    const def = type_row.def;

                    each.* = try lifecycle.transition_heard(ctx, def, row.id, row.status, to);
                }
            }

            return heard;
        }

        /// The `before` or `after` hooks on each record's transition events, as a move of
        /// its own runs them: one a hook refuses is refused, the rest go on. Records that
        /// emit the same event are heard together: an installed plugin's hook is entered
        /// once for all of them (`sdk/bulk.zig`).
        fn hooks_on_each(
            ctx: *Ctx,
            comptime stage: sdk.hooks.Stage,
            heard: []const ?lifecycle.Heard,
            refused: Refusals,
        ) Error!void {
            std.debug.assert(heard.len == refused.len);

            // Every transition of the type first, then the transition's own hook point.
            inline for (.{ false, true }) |own| {
                const done = ctx.arena.alloc(bool, heard.len) catch return error.OutOfMemory;
                const payloads = ctx.arena.alloc(?sdk.sandboxed_plugins.Passed, heard.len) catch {
                    return error.OutOfMemory;
                };

                @memset(done, false);

                for (heard, 0..) |found, first| {
                    const one = found orelse continue;
                    const name = if (own) one.named else one.name;

                    if (done[first] or name.len == 0) {
                        continue;
                    }

                    @memset(payloads, null);

                    for (heard[first..], first..) |other, place| {
                        const same = other orelse continue;
                        const other_name = if (own) same.named else same.name;

                        if (!done[place] and std.mem.eql(u8, other_name, name)) {
                            payloads[place] = same.payload;
                            done[place] = true;
                        }
                    }

                    try registry.SDK.bulk.on_each(ctx, stage, name, payloads, refused);
                }
            }
        }

        /// The rows not refused moved by one statement; pending changes going live applied
        /// first, each on its own; the `after` hooks over the moved, and a part whose hook
        /// refuses one moved again without it; then each move's events.
        fn write_part(
            ctx: *Ctx,
            rows: []const Match,
            heard: []const ?lifecycle.Heard,
            part: Part,
            refused: Refusals,
        ) Error!void {
            std.debug.assert(rows.len == refused.len);
            std.debug.assert(rows.len > 0);

            const to = part.to;
            var attempts: u32 = 0;

            while (attempts <= part_max) : (attempts += 1) {
                var savepoint = try ctx.db.transaction();
                errdefer savepoint.rollback();

                const before = count_null(refused);

                try write_once(ctx, rows, to, refused);
                try hooks_on_each(ctx, .after, heard, refused);

                if (part.hooks) |given| {
                    try given.after(ctx, try ids_of(ctx.arena, rows), part.name, to, refused);
                }

                if (count_null(refused) == before) {
                    emit_each(ctx, heard, refused);
                    try savepoint.commit();
                    return;
                }

                savepoint.rollback();
            }

            unreachable;
        }

        fn write_once(
            ctx: *Ctx,
            rows: []const Match,
            to: []const u8,
            refused: Refusals,
        ) Error!void {
            std.debug.assert(rows.len == refused.len);
            std.debug.assert(to.len > 0);

            // Each at its full size: between two documents nothing else of the part grows.
            var moving: std.ArrayList([]const u8) = try .initCapacity(ctx.arena, rows.len);
            var applied: std.ArrayList([]const u8) = try .initCapacity(ctx.arena, rows.len);
            const scratch = try ctx.scratch();

            std.debug.assert(scratch.holds(ctx.arena));

            for (rows, refused) |row, reason| {
                if (reason != null) {
                    continue;
                }

                // A row not refused has its type: `refusal_of` read it.
                const type_row = try definitions.find(ctx, row.type_id) orelse unreachable;
                const flow = type_row.def.flow;

                moving.appendAssumeCapacity(row.id);

                if (model.flow.is_live(flow, to) and row.changed) {
                    const begun = scratch.mark();
                    defer scratch.rewind(begun);

                    if (try lifecycle.apply_pending(ctx, record_of(row))) {
                        applied.appendAssumeCapacity(row.id);
                    }
                }

                lifecycle.mark_live_change(ctx, flow, row.status, to);
            }

            if (moving.items.len == 0) {
                return;
            }

            const moved = try documents.set_status_many(
                ctx.db,
                moving.items,
                applied.items,
                to,
                ctx.now_ms,
                ctx.author(),
            );

            std.debug.assert(moved == moving.items.len);
        }

        /// Each moved record's transition events, for the `on` hooks.
        fn emit_each(ctx: *Ctx, heard: []const ?lifecycle.Heard, refused: Refusals) void {
            std.debug.assert(heard.len == refused.len);
            std.debug.assert(ctx.parent != null);

            for (heard, refused) |found, reason| {
                const one = found orelse continue;

                if (reason == null) {
                    ctx.emit_passed(one.name, one.payload, one.key, false);

                    if (one.named.len > 0) {
                        ctx.emit_passed(one.named, one.payload, one.key, false);
                    }
                }
            }
        }

        fn note_failures(
            kept: std.mem.Allocator,
            rows: []const Match,
            refused: Refusals,
            outcome: *Outcome,
            failed: *std.ArrayList(Failed),
        ) Error!void {
            std.debug.assert(rows.len == refused.len);
            std.debug.assert(failed.items.len <= failed_kept_max);

            for (rows, refused) |row, reason| {
                const why = reason orelse {
                    outcome.moved += 1;
                    continue;
                };

                outcome.not_moved += 1;

                if (failed.items.len < failed_kept_max) {
                    failed.append(kept, .{
                        .id = kept.dupe(u8, row.id) catch return error.OutOfMemory,
                        .title = kept.dupe(u8, row.title orelse "") catch return error.OutOfMemory,
                        .why = kept.dupe(u8, why) catch return error.OutOfMemory,
                    }) catch return error.OutOfMemory;
                }
            }
        }
    };
}

/// What a move reads of a document, as the record the single moves take.
fn record_of(row: Match) Record {
    std.debug.assert(row.id.len > 0);
    std.debug.assert(row.type_id.len > 0);

    return .{
        .id = row.id,
        .type_id = row.type_id,
        .type = "",
        .status = row.status,
        .changed = row.changed,
        .version = 0,
        .title = row.title orelse "",
        .slug = null,
        .created_by = row.created_by,
        .updated_by = null,
        .created_at = 0,
        .updated_at = 0,
    };
}

fn ids_of(arena: std.mem.Allocator, rows: []const Match) Error![]const []const u8 {
    std.debug.assert(rows.len > 0);
    std.debug.assert(rows.len <= part_max);

    const ids = arena.alloc([]const u8, rows.len) catch return error.OutOfMemory;

    for (rows, ids) |row, *id| {
        id.* = row.id;
    }

    return ids;
}

fn count_null(refused: Refusals) u32 {
    std.debug.assert(refused.len <= part_max);

    var count: u32 = 0;

    for (refused) |reason| {
        if (reason == null) {
            count += 1;
        }
    }

    std.debug.assert(count <= refused.len);

    return count;
}
