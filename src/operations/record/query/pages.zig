//! `record query` on the command line, over as many records as the query matches: a query
//! whose answer is a list of records is cut into slices the store reads alone
//! (`*[filter][start...end]`, `… | order(key)[start...end]`), run a page at a time in memory
//! given back after each, and written out as one answer, the same as a whole run's.

const std = @import("std");
const sdk = @import("../../../sdk.zig");
const groq = @import("../../../lib/groq.zig");
const query_module = @import("../query.zig");
const reading = @import("pages/read.zig");

const tree = groq.tree;
const Ctx = sdk.Ctx;
pub const Query = query_module.Query;

/// Records one page reads.
pub const page_records: u32 = 25;
/// Each page's working memory, taken once from the call's and given back after each page.
pub const page_bytes: u32 = 8 << 20;
/// Keys an order may have and still be read from the store's window (the engine's own).
const order_keys_max: u32 = 4;

pub const Error = sdk.Error || error{WriteFailed};

/// `parsed` with `[start...end]` taken of the list it answers, right where the store reads
/// it; null when the answer is not such a list: one value, a count, a list already sliced, an
/// order the store cannot read in, or steps after it that change how many items it has.
pub fn cut(
    arena: std.mem.Allocator,
    parsed: *const tree.Query,
    start: u32,
    end: u32,
) error{OutOfMemory}!?tree.Query {
    std.debug.assert(start < end);
    std.debug.assert(parsed.root < parsed.nodes.len);

    if (parsed.deferred) {
        return null;
    }

    const slice: tree.Step = .{
        .slice = .{
            .start = start,
            .end = end,
            .exclusive = true,
        },
    };

    switch (parsed.node(parsed.root)) {
        .everything => return try wrapped(arena, parsed, slice),
        .pipe => |pipe| {
            return if (ordered_in_store(parsed, pipe)) try wrapped(arena, parsed, slice) else null;
        },
        .traversal => |held| {
            const lead: u32 = switch (parsed.node(held.base)) {
                .everything => @intFromBool(held.steps.len > 0 and held.steps[0] == .filter),
                .pipe => |pipe| if (ordered_in_store(parsed, pipe)) 0 else return null,
                else => return null,
            };

            for (held.steps[lead..]) |step| {
                if (!keeps_count(step)) {
                    return null;
                }
            }

            const steps = try arena.alloc(tree.Step, held.steps.len + 1);

            @memcpy(steps[0..lead], held.steps[0..lead]);
            steps[lead] = slice;
            @memcpy(steps[lead + 1 ..], held.steps[lead..]);

            const nodes = try arena.dupe(tree.Node, parsed.nodes);

            nodes[parsed.root] = .{
                .traversal = .{
                    .base = held.base,
                    .steps = steps,
                },
            };

            return .{
                .nodes = nodes,
                .root = parsed.root,
            };
        },
        else => return null,
    }
}

/// The whole query, `slice` taken of it: a node more, the new root.
fn wrapped(
    arena: std.mem.Allocator,
    parsed: *const tree.Query,
    slice: tree.Step,
) error{OutOfMemory}!tree.Query {
    std.debug.assert(slice == .slice);
    std.debug.assert(parsed.nodes.len < std.math.maxInt(u32));

    const nodes = try arena.alloc(tree.Node, parsed.nodes.len + 1);
    const steps = try arena.alloc(tree.Step, 1);

    steps[0] = slice;
    @memcpy(nodes[0..parsed.nodes.len], parsed.nodes);
    nodes[parsed.nodes.len] = .{
        .traversal = .{
            .base = parsed.root,
            .steps = steps,
        },
    };

    return .{
        .nodes = nodes,
        .root = @intCast(parsed.nodes.len),
    };
}

/// `*[filter] | order(key, ...)` or `* | order(...)` by the records' own fields: the store
/// reads its pages in that order.
fn ordered_in_store(parsed: *const tree.Query, pipe: anytype) bool {
    std.debug.assert(pipe.base < parsed.nodes.len);
    std.debug.assert(order_keys_max > 0);

    const arguments = pipe.call.arguments;

    if (!std.mem.eql(u8, pipe.call.name, "order")) {
        return false;
    }

    if (arguments.len == 0 or arguments.len > order_keys_max) {
        return false;
    }

    for (arguments) |argument| {
        const key = switch (parsed.node(argument)) {
            .asc, .desc => |held| held,
            else => argument,
        };

        if (parsed.node(key) != .this_attribute) {
            return false;
        }
    }

    return switch (parsed.node(pipe.base)) {
        .everything => true,
        .traversal => |held| parsed.node(held.base) == .everything and held.steps.len == 1 and
            held.steps[0] == .filter,
        else => false,
    };
}

/// A step that answers one item for each it is given: a page's items stay its records'.
fn keeps_count(step: tree.Step) bool {
    return switch (step) {
        .projection, .attribute, .dereference => true,
        .element, .slice, .filter, .array_postfix, .bracket => false,
    };
}

/// `in` answered page by page onto `out`, as the whole answer would be written; false, with
/// nothing written, when its answer is not a list of records to page through.
pub fn print(ctx: *Ctx, in: Query.In, out: *std.Io.Writer) Error!bool {
    std.debug.assert(page_records > 0);
    std.debug.assert(in.query.len > 0);

    var problem: groq.Problem = .{};
    // Dropped error: a query that does not parse is run whole, which says why it does not.
    const parsed = groq.parse(ctx.arena, in.query, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };

    if (try cut(ctx.arena, &parsed, 0, page_records) == null) {
        return false;
    }

    const memory = try ctx.arena.alloc(u8, page_bytes);
    var problems: std.ArrayList(query_module.Problem) = .empty;
    var json: std.json.Stringify = .{
        .writer = out,
        .options = .{
            .whitespace = .indent_2,
        },
    };

    try json.beginObject();
    try json.objectField("result");
    try json.beginWriteRaw();
    try out.writeByte('[');

    const read = reading.all(ctx, in, &parsed, memory, out, &problems);

    // A failure partway still ends the answer as JSON, saying where it stopped.
    if (read) |_| {} else |failed| {
        if (failed == error.WriteFailed) {
            return error.WriteFailed;
        }
    }

    try out.writeByte(']');
    json.endWriteRaw();
    try json.objectField("problems");
    try json.write(problems.items);

    if (read) |_| {} else |failed| {
        try json.objectField("failed");
        try json.write(failed_of(ctx, failed));
    }

    try json.endObject();
    try out.writeByte('\n');
    try read;

    return true;
}

/// Why the pages stopped, as the answer says it: the failure's name and message.
const Failed = struct {
    name: []const u8,
    message: []const u8,
};

fn failed_of(ctx: *const Ctx, failed: Error) Failed {
    std.debug.assert(failed != error.WriteFailed);

    const own = if (failed == error.Failed) ctx.failure else null;

    return .{
        .name = if (own) |failure| failure.name else @errorName(failed),
        .message = if (own) |failure| failure.message else "",
    };
}

/// The id of the record at `start` of the list `parsed` answers: `[start...start + 1]._id`
/// where the store reads it, whatever the query makes of each record.
pub fn cut_to_id(
    arena: std.mem.Allocator,
    parsed: *const tree.Query,
    start: u32,
) error{OutOfMemory}!?tree.Query {
    std.debug.assert(parsed.root < parsed.nodes.len);
    std.debug.assert(start < std.math.maxInt(u32));

    const sliced = try cut(arena, parsed, start, start + 1) orelse return null;
    const root = sliced.node(sliced.root).traversal;
    // The slice `cut` put in: what comes before it reads the records, what comes after
    // is left out.
    var lead: u32 = 0;

    for (root.steps, 0..) |step, index| {
        if (step == .slice) {
            lead = @intCast(index);
            break;
        }
    }

    std.debug.assert(root.steps[lead] == .slice);

    const steps = try arena.alloc(tree.Step, lead + 2);
    const nodes = try arena.dupe(tree.Node, sliced.nodes);

    @memcpy(steps[0 .. lead + 1], root.steps[0 .. lead + 1]);
    steps[lead + 1] = .{
        .attribute = "_id",
    };
    nodes[sliced.root] = .{
        .traversal = .{
            .base = root.base,
            .steps = steps,
        },
    };

    return .{
        .nodes = nodes,
        .root = sliced.root,
    };
}

pub const Problem = query_module.Problem;
