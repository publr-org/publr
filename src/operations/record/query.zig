//! `record.query`: a GROQ query (GROQ-1.revision5) over the content. The engine evaluates
//! it; the records it reads come through `record.list` as the caller may read them
//! (`query_dataset.zig`), narrowed by what the query's filters say.

const std = @import("std");
const shapes = @import("../../publr/operations/record/query.zig");
const sdk = @import("../../sdk.zig");
const registry = @import("../../server/registry.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const access = @import("../document/access.zig");
const query_dataset = @import("query_dataset.zig");
const reads_module = @import("query_dataset/reads.zig");
const internal_operations = @import("../internal.zig");
const changes = @import("../project/changes.zig");
const term_operations = @import("../term.zig");

const groq = @import("../../lib/groq.zig");
const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const answer_bytes_max: u32 = 2 << 20;
/// About how many evaluation steps run in a millisecond: what turns a CPU limit into a
/// work budget.
pub const steps_per_ms: u64 = 20_000;
/// The work a query may do for a page or a person: about a second.
pub const work_steps_default: u64 = 1000 * steps_per_ms;

pub const Problem = shapes.Problem;

pub const Query = struct {
    pub const shape = shapes.Query;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Perspective = shape.Perspective;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        const params_len = in.params.bytes.len;

        if (in.query.len == 0 or in.query.len > 16 << 10 or params_len > 64 << 10) {
            return error.Invalid;
        }

        // Only this call is a page its caller weighs; a query it makes in turn is not.
        const paged = ctx.answer_paged;

        ctx.answer_paged = false;

        // A query can reach any record: a page drawn for the built site depends on them all.
        ctx.depends_on(changes.all_records_key);

        const arena = ctx.arena;
        const params = try params_of(arena, in.params);
        var source = try source_of(ctx, granted, in.perspective);

        source.trashed = in.trashed and source.live == null;
        var problem: groq.Problem = .{};
        const now: groq.values.Datetime = .{
            .seconds = @divFloor(ctx.now_ms, 1000),
            .nanoseconds = @intCast(@mod(ctx.now_ms, 1000) * 1_000_000),
        };
        const options: groq.Options = .{
            .params = params,
            .now = now,
            .strings_are_references = true,
            .work_steps = work_budget(ctx),
        };
        // A prepared query comes parsed; any other is parsed here, once.
        const parsed = kept_parse_of(ctx, in.query) orelse blk: {
            const made = groq.parse(arena, in.query, &problem) catch |err| {
                return refused(ctx, err, problem, source.refused_type);
            };
            const kept = arena.create(groq.tree.Query) catch return error.OutOfMemory;

            kept.* = made;

            break :blk kept;
        };
        // Its virtual fields are worked out only where it reads them.
        const reads = try reads_module.of(arena, parsed);

        source.expand = reads.expands();
        source.expand_fields = reads.expand_fields();
        source.fields = if (reads.whole) null else reads.names;

        const answered = groq.run(arena, parsed, source.dataset(), &problem, options);
        const answer = answered catch |err| return refused(ctx, err, problem, source.refused_type);
        // The answer as the value Publr hands on: written as JSON only by whoever sends it
        // out (REST, the CLI), never here.
        const free = @import("query_dataset/free_values.zig");
        const made = try free.written(arena, answer.value);

        if (made.bytes.len > answer_bytes_max and !paged) {
            return ctx.fail(.{
                .name = "TooLarge",
                .status = 413,
                .message = "the answer is too large: take fewer with a slice, `[0...50]`",
            });
        }

        const problems = try problems_of(arena, answer.problems);

        return .{
            .result = .{
                .bytes = made.bytes,
            },
            .problems = problems,
        };
    }
};

fn kept_parse_of(ctx: *const Ctx, text: []const u8) ?*const groq.tree.Query {
    const prepared = kept_of(ctx, text) orelse return null;

    return &prepared.query;
}

/// The parse `publr.query.prepare` kept for this very text, if it handed one over.
fn kept_of(ctx: *const Ctx, text: []const u8) ?*const groq.Prepared {
    std.debug.assert(text.len > 0);

    const prepared = ctx.prepared orelse return null;

    std.debug.assert(prepared.text.len > 0);

    return if (std.mem.eql(u8, prepared.text, text)) prepared else null;
}

/// The query's parameters, read from their value straight into GROQ's: no JSON between.
fn params_of(arena: std.mem.Allocator, params: sdk.operation.Json) Error!groq.values.Object {
    std.debug.assert(params.bytes.len > 0);

    const free = @import("query_dataset/free_values.zig");
    const converted = free.read(arena, .{
        .bytes = params.bytes,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;

    if (converted != .object) {
        return error.Invalid;
    }

    return converted.object;
}

/// A plugin's query runs within its CPU limit; a page's or a person's within the default.
fn work_budget(ctx: *const Ctx) u64 {
    std.debug.assert(steps_per_ms > 0);

    if (ctx.plugin.len == 0) {
        return work_steps_default;
    }

    const cpu_ms: u64 = model.sandboxed_plugin.limits_default.cpu_ms;

    return cpu_ms * steps_per_ms;
}

fn refused(ctx: *Ctx, err: groq.Error, problem: groq.Problem, refused_type: []const u8) Error {
    std.debug.assert(problem.message.len <= 4096);

    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => ctx.fail(.{
            .name = "InvalidQuery",
            .status = 400,
            .message = std.fmt.allocPrint(ctx.arena, "{s} (at {d})", .{
                problem.message,
                problem.at,
            }) catch return error.OutOfMemory,
        }),
        error.TooDeep => ctx.fail(.{
            .name = "InvalidQuery",
            .status = 400,
            .message = "the query nests too deep",
        }),
        error.TooMuchWork => ctx.fail(.{
            .name = "TooMuchWork",
            .status = 422,
            .message = "the query asks for more work than a call may do: " ++
                "narrow its filters or take fewer with a slice, `[0...50]`",
        }),
        error.OutOfReach => blk: {
            std.log.debug("record.query: `{s}` is out of reach", .{refused_type});
            break :blk error.Denied;
        },
        error.DatasetFailed => error.Failed,
    };
}

fn problems_of(
    arena: std.mem.Allocator,
    found: []const groq.evaluation.Problem,
) Error![]const Problem {
    const problems = arena.alloc(Problem, found.len) catch return error.OutOfMemory;

    for (found, problems) |each, *problem| {
        const why = if (std.mem.eql(u8, each.reason, "owner"))
            "it is someone else's, and your access reaches only your own"
        else if (std.mem.eql(u8, each.reason, "type"))
            "its type is out of your reach"
        else
            "it is not published, or in a status your access does not read";

        problem.* = .{
            .id = each.id,
            .reason = each.reason,
            .message = std.fmt.allocPrint(arena, "a reference to {s} was made null: {s}", .{
                each.id,
                why,
            }) catch return error.OutOfMemory,
        };
    }

    return problems;
}

const types_chunk: u32 = 100;

/// What the caller may read: the readable types and internal collections, the statuses by
/// perspective, the fields the grant hides.
fn source_of(
    ctx: *Ctx,
    granted: *const Grant,
    perspective: Query.Perspective,
) Error!query_dataset.Source {
    std.debug.assert(granted.allows());

    const arena = ctx.arena;
    var readable: std.ArrayList(query_dataset.Type) = .empty;
    var out_of_reach: std.ArrayList([]const u8) = .empty;
    const filter = granted.record_filter;
    const visitor = ctx.caller == .anonymous;
    const public_only = visitor or filter.flags.public_types_only;
    const scratch = try ctx.scratch();
    var key_name: [256]u8 = undefined;
    var key_name_len: u32 = 0;
    var key_id: [256]u8 = undefined;
    var key_id_len: u32 = 0;

    // The types a chunk at a time, their briefs only: what is kept is each one's handle.
    while (true) {
        const begun = scratch.mark();
        defer scratch.rewind(begun);

        const briefs = store.content_types.briefs_after(ctx.db, scratch.allocator(), .{
            .name = key_name[0..key_name_len],
            .id = key_id[0..key_id_len],
        }, types_chunk) catch return error.Failed;

        for (briefs) |brief| {
            const shared = model.content_type.shared_of(.{
                .handle = brief.handle,
                .name = brief.name,
                .app = brief.app,
                .shared = brief.shared,
                .fields = &.{},
            });
            const in_reach = granted.allows_type(brief.handle) and
                granted.allows_owner(brief.owner) and
                granted.allows_placement(brief.app, shared);
            // A reader's records are each open or not by access: a record type is no gate.
            const by_access = granted.reader != null and brief.kind == .record;
            const visible = by_access or !public_only or brief.public or !(visitor or
                granted.public_only_on(brief.handle));
            const handle = try arena.dupe(u8, brief.handle);
            // A compiled-in plugin's code reads its own types whoever it runs for, as its
            // other record operations do.
            const own = registry.SDK.owns_type(ctx.plugin, brief.handle);

            if (own or (in_reach and visible and kind_readable(ctx, brief.kind, brief.public))) {
                readable.append(arena, .{
                    .handle = handle,
                    .live_only = !own and granted.live_only_on(brief.handle, brief.public),
                    .own = own,
                }) catch return error.OutOfMemory;
            } else {
                out_of_reach.append(arena, handle) catch return error.OutOfMemory;
            }
        }

        if (briefs.len < types_chunk) {
            break;
        }

        const last = briefs[briefs.len - 1];

        std.debug.assert(last.name.len <= key_name.len and last.id.len <= key_id.len);

        @memcpy(key_name[0..last.name.len], last.name);
        key_name_len = @intCast(last.name.len);
        @memcpy(key_id[0..last.id.len], last.id);
        key_id_len = @intCast(last.id.len);
    }

    // Each type by its own grant: one read live only leaves the others' drafts readable.
    const live_only = visitor or perspective == .published;
    const live = try live_statuses(ctx, granted);

    const internal = try internal_of(ctx, &out_of_reach);
    const taxonomies = try taxonomies_of(ctx, &out_of_reach);

    return .{
        .ctx = ctx,
        .granted = granted,
        .types = readable.items,
        .taxonomies = taxonomies,
        .internal = internal,
        .out_of_reach = out_of_reach.items,
        .live = if (live_only) live else null,
        .live_statuses = live,
        .owner = if (filter.flags.own_only) try own_user(ctx) else null,
        .users = @import("query_dataset/users.zig").reach_of(ctx),
    };
}

/// The internal record collections a running plugin reads: its own, and another plugin's its
/// `records.read` reaches (named, or `.internal`); the others are out of reach. Nobody else
/// reads internal records.
fn internal_of(
    ctx: *Ctx,
    out_of_reach: *std.ArrayList([]const u8),
) Error![]const query_dataset.Internal {
    std.debug.assert(ctx.now_ms >= 0);

    const arena = ctx.arena;
    const owned = try registry.internal_collections(ctx, arena);
    var readable: std.ArrayList(query_dataset.Internal) = .empty;

    for (owned) |each| {
        const collection = each.collection;
        const handle = std.fmt.allocPrint(arena, "{s}.{s}", .{
            each.owner,
            collection.kind,
        }) catch return error.OutOfMemory;
        const own = ctx.plugin.len > 0 and std.mem.eql(u8, each.owner, ctx.plugin);
        const reached = ctx.plugin.len > 0 and
            (own or try internal_operations.reaches_other(ctx, each.owner, collection.kind, false));

        // What a query reads of a collection it reaches is noted where it is read
        // (`internal.get`, `internal.find`): a record by id, the records holding an indexed
        // value, else the collection. One it does not read is no dependency.
        if (reached) {
            readable.append(arena, .{
                .handle = handle,
                .owner = each.owner,
                .collection = collection,
            }) catch return error.OutOfMemory;
        } else {
            out_of_reach.append(arena, handle) catch return error.OutOfMemory;
        }
    }

    return readable.items;
}

/// The taxonomies whose terms the caller reads, as `term.list` lets them (a public one's
/// live terms for a visitor, a Private one's for the roles it names, an internal one never
/// from the site's side); the others are out of reach. Each by its handle, its terms
/// documents of that `_type`.
fn taxonomies_of(
    ctx: *Ctx,
    out_of_reach: *std.ArrayList([]const u8),
) Error![]const query_dataset.Type {
    std.debug.assert(ctx.now_ms >= 0);

    const arena = ctx.arena;
    const briefs = store.taxonomies.list_briefs(ctx.db, arena) catch return error.Failed;
    const term_grant = registry.SDK.authorize_request(ctx, .{
        .operation_name = term_operations.List.name,
        .kind = term_operations.List.kind,
    }) catch |err| switch (err) {
        error.Denied => null,
        else => return err,
    };
    const site_side = @import("../record.zig").site_side(ctx);
    var readable: std.ArrayList(query_dataset.Type) = .empty;

    std.debug.assert(briefs.len <= store.taxonomies.list_max);

    for (briefs) |brief| {
        const visible = if (term_grant) |*held|
            term_operations.domain.definition.visible_type(held, brief) and
                !(brief.internal and site_side)
        else
            false;

        if (visible) {
            readable.append(arena, .{
                .handle = brief.handle,
                .live_only = term_grant.?.live_only_on(brief.handle, brief.public),
            }) catch return error.OutOfMemory;
        } else {
            out_of_reach.append(arena, brief.handle) catch return error.OutOfMemory;
        }
    }

    // A query reading terms rebuilds with any term that changes, as with records.
    if (readable.items.len > 0) {
        ctx.depends_on(changes.all_terms_key);
    }

    return readable.items;
}

/// The caller whose own records a grant limits a query to; only a signed-in user has any.
fn own_user(ctx: *const Ctx) Error![]const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    return ctx.caller.user_id() orelse error.Denied;
}

/// Records and settings singletons, as when a list names its type; a settings type only for
/// a caller whose roles reach settings, or every caller when it is public. Components hold
/// no records.
fn kind_readable(ctx: *const Ctx, kind: model.content_type.Kind, public: bool) bool {
    std.debug.assert(ctx.now_ms >= 0);

    return switch (kind) {
        .record => true,
        .settings => public or !access.settings_denied(ctx),
        else => false,
    };
}

fn live_statuses(ctx: *Ctx, granted: *const Grant) Error![]const []const u8 {
    std.debug.assert(granted.allows());

    const known = try @import("../status.zig").known(ctx);
    var list: std.ArrayList([]const u8) = .empty;

    for (known) |status| {
        if (status.live) {
            list.append(ctx.arena, status.id) catch return error.OutOfMemory;
        }
    }

    return list.items;
}

test {
    _ = @import("query_tests.zig");
    _ = @import("query/pages_tests.zig");
    _ = @import("../flat_tests.zig");
}
