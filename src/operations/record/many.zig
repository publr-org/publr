//! Many records moved at once: the ones named, or every one a list's conditions keep.

const std = @import("std");
const public = @import("../../publr/operations/record/many.zig");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");
const model = @import("../../model.zig");
const registry = @import("../../server/registry.zig");
const record_operations = @import("../record.zig");
const crud_module = @import("../document/crud.zig");
const many_module = @import("../document/many.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const Transition = record_operations.Transition;
const Refusals = @import("../../sdk/bulk.zig").Refusals;
const Json = @import("../../publr/operation.zig").Json;
const part_max = many_module.part_max;

pub const TransitionMany = struct {
    pub const shape = public.TransitionMany;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Failed = shape.Failed;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const named = in.ids.len > 0;

        if (in.transition.len == 0 or named == in.matching) {
            return error.Invalid;
        }

        const one_by_one = std.mem.eql(u8, in.transition, "destroy") or
            std.mem.eql(u8, in.transition, "restore");
        const to = if (one_by_one) model.flow.trashed else try target_of(ctx, in);

        const input: crud_module.ListInput = .{
            .definition = if (named) null else in.type,
            .definitions = if (named) &.{} else in.types,
            .filters = if (named) &.{} else try filters_of(ctx, in, one_by_one),
            .search = if (named) null else in.search,
            .ids = in.ids,
            .exclude_statuses = if (one_by_one) &.{} else &.{to},
            .limit = store.records.list_max,
        };
        const domain = record_operations.domain;
        const query = try domain.crud.matching_query(ctx, granted, input) orelse return .{
            .moved = 0,
            .not_moved = 0,
            .failed = &.{},
        };

        if (one_by_one) {
            return each_in_trash(ctx, query, in.transition);
        }

        const hooks: ?many_module.Hooks = if (registry.SDK.bulk.hooked(ctx, Transition)) .{
            .before = &before,
            .after = &after,
        } else null;
        const outcome = try domain.many.move(ctx, granted, query, in.transition, to, hooks);

        return .{
            .moved = outcome.moved,
            .not_moved = outcome.not_moved,
            .failed = outcome.failed,
        };
    }

    /// The conditions as given; for `restore` and `destroy`, kept to the trash, the only
    /// place they start from (the last status clause decides).
    fn filters_of(ctx: *Ctx, in: In, in_trash: bool) Error![]const []const u8 {
        std.debug.assert(in.transition.len > 0);

        if (!in_trash) {
            return in.filters;
        }

        if (in.filters.len >= model.filter.filters_max) {
            return error.Invalid;
        }

        const filters = ctx.arena.alloc([]const u8, in.filters.len + 1) catch {
            return error.OutOfMemory;
        };

        @memcpy(filters[0..in.filters.len], in.filters);
        filters[in.filters.len] = "status:is:trashed";

        return filters;
    }

    /// Each record the query keeps restored or destroyed on its own, its hooks and all; one
    /// not in the trash, or whose destroy waits for a person, is not moved.
    fn each_in_trash(
        ctx: *Ctx,
        query: store.documents.Query,
        transition_name: []const u8,
    ) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);
        std.debug.assert(transition_name.len > 0);

        const destroying = std.mem.eql(u8, transition_name, "destroy");

        // Read whole before any is moved: a hook's own bulk move gathers again.
        _ = try store.records.gather(ctx.db, ctx.arena, query);

        var rows: std.ArrayList(store.records.Match) = .empty;
        var position: i64 = 0;

        while (true) {
            const part = try store.records.gathered(ctx.db, ctx.arena, position, part_max);

            rows.appendSlice(ctx.arena, part) catch return error.OutOfMemory;

            if (part.len < part_max) {
                break;
            }

            position = part[part.len - 1].position;
        }

        try store.records.release(ctx.db);

        var failed: std.ArrayList(Failed) = .empty;
        var out: Out = .{
            .moved = 0,
            .not_moved = 0,
            .failed = &.{},
        };

        for (rows.items) |row| {
            // A refusal with words of its own (settings holding a record already) says them.
            var refused: []const u8 = "Not in the trash";
            const moved = registry.SDK.dispatch(ctx, Transition, .{
                .id = row.id,
                .transition = transition_name,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => blk: {
                    if (ctx.failure) |failure| {
                        refused = failure.message;
                    }

                    ctx.failure = null;
                    break :blk null;
                },
            };

            const status = if (moved) |out_of| out_of.status else model.flow.trashed;
            const gone = if (destroying)
                std.mem.eql(u8, status, "destroyed")
            else
                !std.mem.eql(u8, status, model.flow.trashed);

            if (gone) {
                out.moved += 1;
                continue;
            }

            out.not_moved += 1;

            if (failed.items.len == many_module.failed_kept_max) {
                continue;
            }

            failed.append(ctx.arena, .{
                .id = row.id,
                .title = row.title orelse "",
                .why = if (moved == null) refused else "Waits for a person",
            }) catch return error.OutOfMemory;
        }

        out.failed = failed.items;

        return out;
    }

    /// Where the transition leads in the types it reaches: one status, or the call is
    /// invalid (no type has it, or two lead it apart).
    fn target_of(ctx: *Ctx, in: In) Error![]const u8 {
        std.debug.assert(in.transition.len > 0);
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (std.mem.eql(u8, in.transition, "trash")) {
            return model.flow.trashed;
        }

        var found: ?[]const u8 = null;
        const handles = try handles_of(ctx, in);

        for (handles) |handle| {
            const type_row = try record_operations.domain.definition.find(ctx, handle) orelse {
                continue;
            };
            const flow = type_row.def.flow;
            const to = target_in(flow, in.transition) orelse continue;

            if (found != null and !std.mem.eql(u8, found.?, to)) {
                return error.Invalid;
            }

            found = to;
        }

        return found orelse error.Invalid;
    }

    fn target_in(flow: model.flow.Flow, transition_name: []const u8) ?[]const u8 {
        std.debug.assert(transition_name.len > 0);

        for (model.flow.listed(flow)) |listed| {
            if (std.mem.eql(u8, listed.name, transition_name)) {
                return listed.to;
            }
        }

        return null;
    }

    /// The types the call reaches: named, the named records', or every regular type's.
    fn handles_of(ctx: *Ctx, in: In) Error![]const []const u8 {
        std.debug.assert(in.ids.len > 0 or in.matching);

        if (in.type) |handle| {
            return ctx.arena.dupe([]const u8, &.{handle}) catch error.OutOfMemory;
        }

        if (in.types.len > 0) {
            return in.types;
        }

        if (in.ids.len > 0) {
            return store.records.types_of(ctx.db, ctx.arena, in.ids);
        }

        var handles: std.ArrayList([]const u8) = .empty;
        const every: store.content_types.BriefKey = .{};
        const limit = store.content_types.list_max;
        const briefs = try store.content_types.briefs_after(ctx.db, ctx.arena, every, limit);

        for (briefs) |brief| {
            handles.append(ctx.arena, brief.handle) catch return error.OutOfMemory;
        }

        return handles.items;
    }

    /// The hooks on `record transition`, over a part of the records about to move.
    fn before(
        ctx: *Ctx,
        ids: []const []const u8,
        transition_name: []const u8,
        to: []const u8,
        refused: Refusals,
    ) Error!void {
        std.debug.assert(ids.len == refused.len);
        std.debug.assert(to.len > 0);

        const inputs = try inputs_of(ctx, ids, transition_name);

        try registry.SDK.bulk.before_each(ctx, Transition, inputs, refused);
    }

    /// The hooks on `record transition`, over a part moved, each with what it became.
    fn after(
        ctx: *Ctx,
        ids: []const []const u8,
        transition_name: []const u8,
        to: []const u8,
        refused: Refusals,
    ) Error!void {
        std.debug.assert(ids.len == refused.len);
        std.debug.assert(to.len > 0);

        const inputs = try inputs_of(ctx, ids, transition_name);
        const outputs = try outputs_of(ctx, ids, to, refused);

        try registry.SDK.bulk.after_each(ctx, Transition, inputs, outputs, refused);
    }

    /// What each record became, read once for all of them: where it stands, nothing it
    /// holds. One refused did not move.
    fn outputs_of(
        ctx: *Ctx,
        ids: []const []const u8,
        to: []const u8,
        refused: Refusals,
    ) Error![]Transition.Out {
        std.debug.assert(ids.len == refused.len);
        std.debug.assert(ids.len <= part_max);

        const outputs = ctx.arena.alloc(Transition.Out, ids.len) catch return error.OutOfMemory;
        const briefs = try store.records.briefs(ctx.db, ctx.arena, ids);

        for (ids, refused, outputs) |id, reason, *output| {
            output.* = .{
                .status = to,
                .changed = false,
                .version = 0,
            };

            if (reason != null) {
                continue;
            }

            for (briefs) |brief| {
                if (std.mem.eql(u8, brief.id, id)) {
                    output.* = .{
                        .status = brief.status,
                        .changed = brief.changed,
                        .version = brief.version,
                    };
                    break;
                }
            }
        }

        return outputs;
    }

    fn inputs_of(
        ctx: *Ctx,
        ids: []const []const u8,
        transition_name: []const u8,
    ) Error![]Transition.In {
        std.debug.assert(ids.len > 0);
        std.debug.assert(transition_name.len > 0);

        const inputs = ctx.arena.alloc(Transition.In, ids.len) catch return error.OutOfMemory;

        for (ids, inputs) |id, *input| {
            input.* = .{
                .id = id,
                .transition = transition_name,
            };
        }

        return inputs;
    }
};

const SDK = registry.SDK;

test {
    _ = @import("many_size.zig");
}

test "transition_many: named, every match in one call, refusals" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    try SDK.bootstrap(&system);
    try record_operations.fixture.post_type(&system);

    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    var id_buffers: [many_module.part_max + 5][store.records.id_len]u8 = undefined;
    var ids: [many_module.part_max + 5][]const u8 = undefined;

    // Each made in an arena given back after it: the harness's is a few MiB for the test.
    for (&id_buffers, &ids, 0..) |*buffer, *id, index| {
        var document_buffer: [64]u8 = undefined;
        const shape = "{{\"title\":\"Many {d}\",\"body\":\"x\"}}";
        const document = try std.fmt.bufPrint(&document_buffer, shape, .{index});
        const mark = harness.fixed.end_index;
        const created = try SDK.dispatch(&editor, record_operations.Create, .{
            .type = "post",
            .document = try Json.from_text(std.heap.page_allocator, document),
        });

        @memcpy(buffer, created.id[0..store.records.id_len]);
        id.* = buffer;
        harness.fixed.end_index = mark;
    }

    const named = try SDK.dispatch(&editor, TransitionMany, .{
        .transition = "archive",
        .ids = ids[0..2],
    });
    try std.testing.expectEqual(@as(u32, 2), named.moved);

    // What the hooks after a move hear of each: as it stands now, and nothing of one refused.
    var reading = harness.ctx(.system);
    var refusals = [_]?[]const u8{ null, "Kept back", null };
    const became = try TransitionMany.outputs_of(&reading, ids[0..3], "archived", &refusals);

    try std.testing.expectEqualStrings("archived", became[0].status);
    try std.testing.expectEqual(@as(i64, 2), became[0].version);
    try std.testing.expectEqual(@as(i64, 0), became[1].version);
    try std.testing.expectEqualStrings("draft", became[2].status);
    try std.testing.expectEqual(@as(i64, 1), became[2].version);

    const unknown = SDK.dispatch(&editor, TransitionMany, .{
        .transition = "nowhere",
        .matching = true,
        .type = "post",
    });
    try std.testing.expectError(error.Invalid, unknown);

    // Past one part: every draft moves in the one call.
    const published = try SDK.dispatch(&editor, TransitionMany, .{
        .transition = "publish",
        .matching = true,
        .type = "post",
        .filters = &.{"status:is:draft"},
    });
    try std.testing.expectEqual(@as(u32, many_module.part_max + 3), published.moved);
    try std.testing.expectEqual(@as(u32, 0), published.not_moved);

    const listed = try SDK.dispatch(&editor, record_operations.List, .{
        .type = "post",
        .filters = &.{"status:is:published"},
        .limit = 1,
        .count = true,
    });
    try std.testing.expectEqual(@as(?u32, many_module.part_max + 3), listed.total);

    // Archived records may not be published straight away: reported, not moved.
    const refused = try SDK.dispatch(&editor, TransitionMany, .{
        .transition = "publish",
        .ids = ids[0..2],
    });
    try std.testing.expectEqual(@as(u32, 0), refused.moved);
    try std.testing.expectEqual(@as(u32, 2), refused.not_moved);
    try std.testing.expectEqual(@as(usize, 2), refused.failed.len);

    const again = try SDK.dispatch(&editor, TransitionMany, .{
        .transition = "publish",
        .matching = true,
        .type = "post",
    });
    try std.testing.expectEqual(@as(u32, 0), again.moved);

    const both = SDK.dispatch(&editor, TransitionMany, .{
        .transition = "unpublish",
        .ids = ids[0..1],
        .matching = true,
    });
    try std.testing.expectError(error.Invalid, both);
    const neither = SDK.dispatch(&editor, TransitionMany, .{
        .transition = "unpublish",
    });
    try std.testing.expectError(error.Invalid, neither);
}
