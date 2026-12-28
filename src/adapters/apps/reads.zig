//! What a template reads beyond its route's records: `get(type, id)`, `findOne` and
//! `find(type, { field: value })` (one field, by equality), `query(groq, params)` (GROQ,
//! through `record.query`), and `call(name, input)`, which runs a plugin's `app.*` read for
//! the visitor, and `media(id)`, the file a media field names.

const std = @import("std");
const registry = @import("../../server/registry.zig");
const record_operations = @import("../../operations/record.zig");
const identity_module = @import("../rest/identity.zig");
const context_module = @import("context.zig");
const changes = @import("../../operations/project/changes.zig");
const media_view = @import("../../operations/media/view.zig");
const job_calls = @import("job_calls.zig");
const Json = @import("../../publr/operation.zig").Json;
const tree_writer = @import("../../publr/json_tree_writer.zig");
const Ctx = @import("../../sdk/context.zig").Ctx;

const Context = context_module.Context;
const Entry = Context.Entry;

/// The live record `id` when it is of `type_id`, or null.
pub fn get_record(ctx: *const Context, type_id: []const u8, id: []const u8) !?Entry {
    std.debug.assert(type_id.len > 0);

    try ctx.refuse_settings(type_id);

    if (id.len == 0) {
        return null;
    }

    const found = ctx.load(id) catch |err| switch (err) {
        error.EntryNotFound => return null,
        else => return err,
    };

    return if (std.mem.eql(u8, found.type, type_id)) found else null;
}

/// Live records of `type_id`, newest first; with a `field`, only those whose field holds
/// `value`. One query for the page and its documents.
pub fn find_records(
    ctx: *const Context,
    type_id: []const u8,
    field: []const u8,
    value: []const u8,
    limit: u32,
    offset: u32,
) ![]const Entry {
    std.debug.assert(type_id.len > 0);
    std.debug.assert(limit <= record_operations.list_max);

    try ctx.refuse_settings(type_id);

    if (ctx.deps) |deps| {
        deps.record_type(type_id);
    }

    var sdk_ctx = ctx.sdk_context();
    const listed = registry.SDK.dispatch(&sdk_ctx, record_operations.List, .{
        .type = type_id,
        .filter_field = if (field.len > 0) field else null,
        .filter_value = if (field.len > 0) value else null,
        .order = .created_desc,
        .limit = @max(limit, 1),
        .offset = offset,
        .documents = true,
    }) catch |err| switch (err) {
        error.NotFound => return &.{},
        else => return err,
    };
    const entries = try ctx.arena.alloc(Entry, listed.records.len);

    for (listed.records, listed.documents, entries) |row, text, *out| {
        out.* = try ctx.adopt(row, text);
    }

    return entries;
}

/// `query(groq, params)`: a GROQ query as the page's reader, its answer as a tree, the
/// parameters as the page's script handed them over. A static page depends on every record
/// (and every term, when it may read some) then: any change rebuilds it. A query the engine
/// refuses fails the render, saying why.
pub fn run_query(ctx: *const Context, groq: []const u8, params: std.json.Value) !std.json.Value {
    std.debug.assert(groq.len > 0);
    std.debug.assert(params != .number_string);

    if (ctx.deps) |deps| {
        deps.record_key(changes.all_records_key);
    }

    var sdk_ctx = ctx.sdk_context();
    const answered = registry.SDK.dispatch(&sdk_ctx, record_operations.Query, .{
        .query = groq,
        .params = try Json.from_tree(ctx.arena, params),
    }) catch |err| {
        const message = if (sdk_ctx.failure) |failure| failure.message else @errorName(err);

        std.log.warn("query refused: {s}", .{message});

        return error.QueryRefused;
    };

    return answered.result.tree(ctx.arena);
}

/// `media(id)`: the file a media field names, as a tree (its address, alt text, size), or
/// null when there is none the visitor may see.
pub fn media(ctx: *const Context, id: []const u8) !?std.json.Value {
    std.debug.assert(id.len <= std.math.maxInt(u32));
    std.debug.assert(ctx.app.spec.name.len > 0);

    if (id.len == 0 or id.len > 64) {
        return null;
    }

    if (ctx.deps) |deps| {
        deps.record_key(id);
    }

    var sdk_ctx = ctx.sdk_context();

    // Asked once a render, however many files the page shows.
    sdk_ctx.media_base = try ctx.media_origin();
    const viewed = registry.SDK.dispatch(&sdk_ctx, media_view.View, .{
        .id = id,
    }) catch |err| switch (err) {
        error.NotFound, error.Invalid => return null,
        else => return err,
    };

    return try tree_writer.of(sdk_ctx.arena, viewed);
}

/// `call(name, input)`: a plugin's read made with `publr.operation.define`, installed or built
/// in, as the visitor for the app; a built-in operation that allows frontmatter calls; or a
/// plugin's job that answers (`job_calls.zig`). Its output is the entry's `data`, `state`
/// `answered`; a refusal reads `failed` with its words; a job not answered yet `pending`.
pub fn call_with(ctx: *const Context, operation: []const u8, input: std.json.Value) !Entry {
    std.debug.assert(operation.len > 0);
    std.debug.assert(input != .number_string);
    std.debug.assert(ctx.project.connection.transaction_depth == 0);

    var blank = try ctx.reference(&.{});
    const name = resolved(ctx, operation);

    // Built or prerendered: nobody to ask for. A job's answer is not known yet, so it reads
    // `pending`, as the island's first draw would; anything else is blank.
    if (ctx.request == null) {
        if (job_calls.find(ctx, name) != null) {
            blank.state = "pending";
        }

        return blank;
    }

    // A job that answers: queued for this visitor, its answer followed until it comes.
    if (job_calls.find(ctx, name)) |found| {
        return job_calls.wait(ctx, found, input);
    }

    if (!try callable(ctx, name)) {
        return error.FrontmatterCallRefused;
    }

    const request = ctx.request.?;
    var sdk_ctx = identity_module.request_context(ctx.project, request, ctx.arena, ctx.caller);

    sdk_ctx.app = ctx.app.spec.name;
    sdk_ctx.app_plugins = ctx.app.spec.plugins;
    sdk_ctx.app_reach = ctx.app.spec.name;
    sdk_ctx.visitor = ctx.visitor_id;
    sdk_ctx.address_code = ctx.place.code;

    // The page's language: the plugin's `ctx.language()` and its words follow it.
    if (ctx.place.locale.len > 0) {
        sdk_ctx.language.locale = ctx.place.locale;
    }

    // What the operation reads is what the render read: a followed island is drawn again
    // when it changes.
    sdk_ctx.reads = ctx.reads();

    var result = blank;

    // A refusal reads as `failed`, its words as `error`.
    const document = call_tree(&sdk_ctx, name, input) catch |err| {
        if (err == error.OutOfMemory) {
            return err;
        }

        result.state = "failed";
        result.failure = if (sdk_ctx.failure) |failure| failure.message else @errorName(err);

        return result;
    };

    if (document != .object) {
        return blank;
    }

    result.data = .{
        .arena = ctx.arena,
        .document = document,
    };
    result.state = "answered";

    return result;
}

/// What the operation `name` answers to `input`, as a tree. A read compiled in is
/// dispatched with its input read from the tree, an input field it does not know refused,
/// and its answer built as the tree its JSON would read back to: no JSON either way.
fn call_tree(sdk_ctx: *Ctx, name: []const u8, input: std.json.Value) !std.json.Value {
    std.debug.assert(name.len > 0);
    std.debug.assert(sdk_ctx.app.len > 0);

    return registry.SDK.call_tree(sdk_ctx, name, input);
}

/// `app.cart.view` names `cart.view`, its address and its name the same operation.
fn resolved(_: *const Context, operation: []const u8) []const u8 {
    std.debug.assert(operation.len > 0);

    if (!std.mem.startsWith(u8, operation, "app.")) {
        return operation;
    }

    const own = operation["app.".len..];

    std.debug.assert(own.len > 0);

    return own;
}

/// Whether a page may run `operation` when it renders: any read, as the visitor, its
/// authorization deciding. Never a write: a GET changes nothing.
fn callable(ctx: *const Context, operation: []const u8) !bool {
    std.debug.assert(operation.len > 0);
    std.debug.assert(ctx.app.spec.name.len > 0);

    // Unrolled once over every operation: the budget grows with the list.
    @setEvalBranchQuota(1000 + registry.SDK.operations.len * 8);

    inline for (registry.SDK.operations) |Operation| {
        if (std.mem.eql(u8, Operation.name, operation)) {
            return Operation.kind == .read;
        }
    }

    const sandboxed = ctx.project.sandboxed_plugins orelse return false;
    const found = sandboxed.find(operation) orelse return false;

    return found.kind == .read;
}
