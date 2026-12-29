//! Which records a `[slug]` route has pages for, when its template says so:
//! `Publr.build.getEntry({ type: 'page', where: 'layout != "home"' })`. The condition is a GROQ
//! filter over the record's own fields, run by `record.query`'s engine; the build, the sitemap,
//! the pages' links in other languages and a visit all ask here, so none can disagree.

const std = @import("std");
const groq = @import("../../lib/groq.zig");
const engine = @import("../../template.zig");
const registry = @import("../../server/registry.zig");
const site_dimensions = @import("../../operations/dimensions.zig");
const record_operations = @import("../../operations/record.zig");
const query_operation = @import("../../operations/record/query.zig");
const term_operations = @import("../../operations/term.zig");
const Project = @import("../../server/project.zig").Project;
const identity_module = @import("../rest/identity.zig");
const Json = @import("../../publr/operation.zig").Json;
const query_documents = @import("../../operations/record/query_dataset/documents.zig");

/// The most records one question is about: a page of a list.
const asked_max: u32 = record_operations.list_max;

/// Why `text` cannot be a route's condition, or null when it can: it must read as GROQ, and
/// read the record alone. What another record, a parameter or the clock decides would change
/// with no save of this one, and its page would stay as it was.
pub fn problem_of(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    std.debug.assert(text.len <= 1 << 20);

    if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
        return "it is empty: write a condition, `layout != \"home\"`, or leave `where` out";
    }

    // Alone first: `true) || (true` reads only once it stands in the brackets.
    if (try groq.problem_of(arena, text)) |why| {
        return why;
    }

    if (try groq.problem_of(arena, try query_text(arena, text))) |why| {
        return why;
    }

    var problem: groq.Problem = .{};
    const parsed = groq.parse(arena, text, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return problem.message,
    };

    std.debug.assert(parsed.nodes.len > 0);

    for (parsed.nodes) |node| {
        if (reaches_beyond(node)) |what| {
            return try std.fmt.allocPrint(arena, "it reads {s}, and a route's condition reads " ++
                "the record's own fields only", .{what});
        }
    }

    return null;
}

/// What a part of a condition reads besides the record, or null.
fn reaches_beyond(node: groq.tree.Node) ?[]const u8 {
    switch (node) {
        .everything => return "other records (`*`)",
        .param => return "a parameter (`$`)",
        .call => |call| {
            if (std.mem.eql(u8, call.name, "now")) {
                return "the time (`now()`)";
            }
        },
        .traversal => |traversal| {
            std.debug.assert(traversal.steps.len > 0);

            for (traversal.steps) |step| {
                if (step == .dereference) {
                    return "another record (`->`)";
                }
            }
        },
        else => {},
    }

    return null;
}

/// The ids of the `$records` the condition keeps. `true` in front makes any condition a
/// filter, and the new line ends a comment in it before the bracket.
fn query_text(arena: std.mem.Allocator, where: []const u8) error{OutOfMemory}![]const u8 {
    std.debug.assert(where.len > 0);

    return std.fmt.allocPrint(arena, "$records[true && ({s}\n)]._id", .{where});
}

/// Those of `ids`, live records (or terms) of the type `template` reads, that its route has
/// pages for in the language `code`: all of them when it names no condition. The records are
/// read as the page reads them, each field in that language.
pub fn kept(
    project: *const Project,
    arena: std.mem.Allocator,
    template: *const engine.Template,
    code: []const u8,
    ids: []const []const u8,
) ![]const []const u8 {
    std.debug.assert(template.compiled);
    std.debug.assert(ids.len <= asked_max);

    const read = template.entry orelse return ids;
    const where = read.where orelse return ids;

    if (ids.len == 0) {
        return ids;
    }

    return passing(arena, template, where, try documents_of(
        project,
        arena,
        read.type_id,
        code,
        ids,
    ));
}

/// Whether the route of `template` has a page for `document`, a record as a query sees it.
pub fn keeps(
    arena: std.mem.Allocator,
    template: *const engine.Template,
    document: groq.Value,
) !bool {
    std.debug.assert(template.compiled);
    std.debug.assert(document == .object);

    const read = template.entry orelse return true;
    const where = read.where orelse return true;

    return (try passing(arena, template, where, &.{document})).len == 1;
}

/// The ids of those of `documents` the condition `where` of `template` keeps.
fn passing(
    arena: std.mem.Allocator,
    template: *const engine.Template,
    where: []const u8,
    documents: []const groq.Value,
) ![]const []const u8 {
    std.debug.assert(where.len > 0);
    std.debug.assert(documents.len <= asked_max);

    var params: groq.values.ObjectBuilder = .{};

    try params.put(arena, "records", .{
        .array = documents,
    });

    var nothing: Nothing = .{};
    var problem: groq.Problem = .{};
    const query = try groq.parse(arena, try query_text(arena, where), &problem);
    const answered = groq.run(arena, &query, nothing.dataset(), &problem, .{
        .params = params.object(),
        .work_steps = query_operation.work_steps_default,
    }) catch |err| {
        std.log.warn("{s}: `where` not answered: {t} {s}", .{
            template.rel,
            err,
            problem.message,
        });

        return err;
    };
    const found = try arena.alloc([]const u8, answered.value.array.len);

    std.debug.assert(found.len <= documents.len);

    for (answered.value.array, found) |value, *id| {
        id.* = value.string;
    }

    return found;
}

/// The live records (or terms) `ids` as a query sees them, in the language `code`. Read as
/// the site: who may read one is decided apart, and a page closed to a visitor says so.
fn documents_of(
    project: *const Project,
    arena: std.mem.Allocator,
    handle: []const u8,
    code: []const u8,
    ids: []const []const u8,
) ![]const groq.Value {
    std.debug.assert(handle.len > 0);
    std.debug.assert(ids.len > 0);

    var ctx = identity_module.context(project, arena, .system);

    ctx.delivery = true;
    ctx.dimensions = site_dimensions.asked_in(&ctx, code).pairs;

    const listed = registry.SDK.dispatch(&ctx, record_operations.List, .{
        .type = handle,
        .ids = ids,
        .limit = asked_max,
        .documents = true,
    }) catch |err| switch (err) {
        error.NotFound => {
            const found = try registry.SDK.dispatch(&ctx, term_operations.List, .{
                .taxonomy = handle,
                .ids = ids,
                .limit = asked_max,
                .documents = true,
            });

            return seen(arena, found.terms, found.documents);
        },
        else => return err,
    };

    return seen(arena, listed.records, listed.documents);
}

fn seen(
    arena: std.mem.Allocator,
    records: []const record_operations.Record,
    documents: []const Json,
) ![]const groq.Value {
    std.debug.assert(records.len == documents.len);
    std.debug.assert(records.len <= asked_max);

    const values = try arena.alloc(groq.Value, records.len);

    for (records, documents, values) |record, document, *value| {
        value.* = try query_documents.document_of(arena, .{
            .id = record.id,
            .type = record.type,
            .created_at = record.created_at,
            .updated_at = record.updated_at,
            .status = record.status,
        }, document);
    }

    return values;
}

/// A condition reads its record and nothing else (`problem_of`): there is no other content.
const Nothing = struct {
    fn dataset(nothing: *Nothing) groq.Dataset {
        return .{
            .context = nothing,
            .vtable = &.{
                .everything = everything,
                .candidates = candidates,
                .find = find,
            },
        };
    }

    fn everything(_: *anyopaque, _: std.mem.Allocator) groq.DatasetError![]const groq.Value {
        return &.{};
    }

    fn candidates(
        _: *anyopaque,
        _: std.mem.Allocator,
        hints: []const groq.Hint,
        _: ?groq.Keep,
    ) groq.DatasetError![]const groq.Value {
        std.debug.assert(hints.len <= 64);

        return &.{};
    }

    fn find(_: *anyopaque, _: std.mem.Allocator, id: []const u8) groq.DatasetError!groq.Found {
        std.debug.assert(id.len <= 1 << 20);

        return .missing;
    }
};

/// Whether the route of `template` has a page for the live record `id` in the language `code`.
pub fn shows(
    project: *const Project,
    arena: std.mem.Allocator,
    template: *const engine.Template,
    code: []const u8,
    id: []const u8,
) !bool {
    std.debug.assert(id.len > 0);

    return (try kept(project, arena, template, code, &.{id})).len == 1;
}

/// Whether `id` is one of `ids`.
pub fn holds(ids: []const []const u8, id: []const u8) bool {
    std.debug.assert(id.len > 0);
    std.debug.assert(ids.len <= asked_max);

    for (ids) |each| {
        if (std.mem.eql(u8, each, id)) {
            return true;
        }
    }

    return false;
}

test "a route's condition reads the record's own fields, and nothing that changes without it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "layout != \"home\"",
        "hidden != true && !(\"draft\" in tags)",
        "defined(body) // only the written ones",
    }) |fine| {
        try std.testing.expect(try problem_of(arena, fine) == null);
    }

    for ([_][]const u8{
        "",
        "layout !=",
        "true) || (true",
        "nope(layout)",
        "category->hidden != true",
        "count(*[_type == \"post\"]) > 0",
        "layout != $layout",
        "publish_on < now()",
    }) |refused| {
        try std.testing.expect(try problem_of(arena, refused) != null);
    }
}
