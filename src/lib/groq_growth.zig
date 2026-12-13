//! Whether a query costs more as the site grows, told from its text before it runs: what a
//! plugin's prepared queries are held to when it is checked and installed. A query that
//! reads records it does not name one by one, by a field's value or by a slice reads every
//! one there is.

const std = @import("std");
const groq = @import("groq.zig");

const tree = groq.tree;
const Index = tree.Index;

/// For the few that must: the plugin says why, where the query is.
const otherwise = ". A query that has to says why: `.{ .grows = \"a shop has few carriers\" }`";
const whole = "it reads every record its filter lets through, more as the site grows: take " ++
    "some with a slice after it, `[0...50]`, or name the ones wanted by a field, " ++
    "`product == $id`" ++ otherwise;
const worked_out = "it orders by something worked out for each record, so every one is read: " ++
    "order by a field, `order(price desc)`" ++ otherwise;
const counted = "it counts by reading every record: count by a type and fields' values only, " ++
    "`count(*[_type == \"order\" && state == \"open\"])`" ++ otherwise;

/// Why the query reads more as the site grows, and what to write instead; null when it reads
/// no more than it asks for. A text that does not parse is for `groq.problem_of` to say.
pub fn problem_of(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    std.debug.assert(text.len > 0);

    var problem: groq.Problem = .{};
    const query = groq.parse(arena, text, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return null,
    };
    // What is said of each `*`: nothing yet, that it is fine, or what is wrong.
    const said = try arena.alloc(Said, query.nodes.len);

    @memset(said, .nothing);

    for (query.nodes) |node| {
        switch (node) {
            .call => |call| if (std.mem.eql(u8, call.name, "count") and
                call.arguments.len == 1)
            {
                count(&query, call.arguments[0], said);
            },
            .pipe => |pipe| if (std.mem.eql(u8, pipe.call.name, "order")) {
                if (from(&query, pipe.base)) |read| {
                    if (read.narrowed) {
                        said[read.everything] = .fine;
                    }
                }
            },
            .traversal => |held| taken(&query, held.base, held.steps, said),
            else => {},
        }
    }

    for (query.nodes, said) |node, each| {
        if (node != .everything) {
            continue;
        }

        switch (each) {
            .fine => {},
            .nothing => return whole,
            .wrong => |why| return why,
        }
    }

    return null;
}

const Said = union(enum) {
    nothing,
    fine,
    wrong: []const u8,
};

/// `*` or `*[filter]`, and whether the filter names its records by a field's value.
const Read = struct {
    everything: Index,
    filter: ?Index,
    narrowed: bool,
};

fn from(query: *const tree.Query, index: Index) ?Read {
    std.debug.assert(index < query.nodes.len);

    switch (query.node(index)) {
        .group => |inner| return from(query, inner),
        .everything => return .{
            .everything = index,
            .filter = null,
            .narrowed = false,
        },
        .traversal => |held| {
            const filtered = query.node(held.base) == .everything and held.steps.len == 1 and
                held.steps[0] == .filter;

            return if (filtered) .{
                .everything = held.base,
                .filter = held.steps[0].filter,
                .narrowed = narrowed(query, held.steps[0].filter, 0),
            } else null;
        },
        else => return null,
    }
}

/// A traversal from `*`, or from `* | order(…)`: fine when its filter names its records or
/// a slice takes some of them first.
fn taken(
    query: *const tree.Query,
    base: Index,
    steps: []const tree.Step,
    said: []Said,
) void {
    std.debug.assert(said.len == query.nodes.len);

    switch (query.node(base)) {
        .everything => {
            const filtered = steps.len > 0 and steps[0] == .filter;
            const rest = if (filtered) steps[1..] else steps;

            if ((filtered and narrowed(query, steps[0].filter, 0)) or cuts(rest)) {
                said[base] = .fine;
            }
        },
        .pipe => |pipe| {
            const read = from(query, pipe.base) orelse return;

            if (read.narrowed or !cuts(steps) or !std.mem.eql(u8, pipe.call.name, "order")) {
                return;
            }

            for (pipe.call.arguments) |argument| {
                const by = switch (query.node(argument)) {
                    .asc, .desc => |held| held,
                    else => argument,
                };

                if (query.node(by) != .this_attribute) {
                    said[read.everything] = .{
                        .wrong = worked_out,
                    };
                    return;
                }
            }

            said[read.everything] = .fine;
        },
        else => {},
    }
}

/// `count(*[filter])` reads a kept number, or an index, when the filter only names values.
fn count(query: *const tree.Query, argument: Index, said: []Said) void {
    std.debug.assert(said.len == query.nodes.len);

    const read = from(query, argument) orelse return;
    const filter = read.filter orelse {
        said[read.everything] = .fine;
        return;
    };

    said[read.everything] = if (read.narrowed or values_only(query, filter, 0)) .fine else .{
        .wrong = counted,
    };
}

/// Whether the steps begin by taking some of what they are given: a slice, one element, or
/// brackets around parameters, which are one or the other.
fn cuts(steps: []const tree.Step) bool {
    std.debug.assert(steps.len < 1 << 16);

    if (steps.len == 0) {
        return false;
    }

    return switch (steps[0]) {
        .slice => |slice| slice.start >= 0 and slice.end >= 0,
        .element => |index| index >= 0,
        .bracket => true,
        else => false,
    };
}

const depth_max: u32 = 32;

/// Whether one of the filter's `&&` clauses names a field's value (`product == $id`, `_id in
/// $ids`), or both sides of an `||` do. The type is no such name: it holds any number.
fn narrowed(query: *const tree.Query, index: Index, depth: u32) bool {
    std.debug.assert(index < query.nodes.len);

    if (depth > depth_max) {
        return false;
    }

    return switch (query.node(index)) {
        .group => |inner| narrowed(query, inner, depth + 1),
        .binary => |binary| switch (binary.operator) {
            .and_ => narrowed(query, binary.left, depth + 1) or
                narrowed(query, binary.right, depth + 1),
            .or_ => narrowed(query, binary.left, depth + 1) and
                narrowed(query, binary.right, depth + 1),
            .equal, .in_, .match => if (named(query, binary)) |name|
                !std.mem.eql(u8, name, "_type")
            else
                false,
            else => false,
        },
        else => false,
    };
}

/// Whether the filter is only fields' values, joined by `&&`; beside an `||`, a clause the
/// same for every record (`$query == "" || name match $pattern`) is as if it were not there.
fn values_only(query: *const tree.Query, index: Index, depth: u32) bool {
    std.debug.assert(index < query.nodes.len);

    if (depth > depth_max) {
        return false;
    }

    return switch (query.node(index)) {
        .group => |inner| values_only(query, inner, depth + 1),
        .binary => |binary| switch (binary.operator) {
            .and_ => values_only(query, binary.left, depth + 1) and
                values_only(query, binary.right, depth + 1),
            .or_ => (known(query, binary.left, 0) or values_only(query, binary.left, depth + 1)) and
                (known(query, binary.right, 0) or values_only(query, binary.right, depth + 1)),
            .less, .less_equal, .greater, .greater_equal => named(query, binary) != null,
            .equal, .in_, .match => named(query, binary) != null or known(query, index, 0),
            else => known(query, index, 0),
        },
        else => false,
    };
}

/// The attribute a comparison with a value known before any record is read names.
fn named(query: *const tree.Query, binary: @FieldType(tree.Node, "binary")) ?[]const u8 {
    std.debug.assert(binary.left < query.nodes.len);

    const left = query.node(binary.left);
    const right = query.node(binary.right);

    if (left == .this_attribute and known(query, binary.right, 0)) {
        return left.this_attribute;
    }

    const reversed = binary.operator == .equal and right == .this_attribute;

    if (reversed and known(query, binary.left, 0)) {
        return right.this_attribute;
    }

    return null;
}

fn known(query: *const tree.Query, index: Index, depth: u32) bool {
    std.debug.assert(index < query.nodes.len);

    if (depth > depth_max) {
        return false;
    }

    return switch (query.node(index)) {
        .literal, .param, .parent => true,
        .group, .negate, .positive => |inner| known(query, inner, depth + 1),
        .array => |elements| for (elements) |element| {
            if (!known(query, element.value, depth + 1)) {
                break false;
            }
        } else true,
        .traversal => |held| query.node(held.base) == .parent,
        .call => |call| call.arguments.len == 0,
        .binary => |binary| known(query, binary.left, depth + 1) and
            known(query, binary.right, depth + 1),
        .not_ => |inner| known(query, inner, depth + 1),
        else => false,
    };
}

test "a query that reads more as the site grows says why, one that does not says nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const fine = [_][]const u8{
        "*[_type == \"post\"][0...50]{ title }",
        "*[_type == \"post\"] | order(published_at desc)[0...$n]",
        "*[_type == \"variant\" && product == $product] | order(_createdAt)",
        "*[_id in $ids]{ title }",
        "*[_type == $type][$from...$to]{ title }",
        "*[_type == \"post\" && (slug == $slug || group == $group)]",
        "*[_type == \"post\" && slug == $slug][0]{ \"n\": *[author == ^.author] }",
        "count(*[_type == \"order\" && state == \"open\"])",
        "count(*[_type == \"order\"])",
        "count(*[_type == \"order\" && ($query == \"\" || name match $pattern)])",
        "*[_type == \"post\" && title match \"tea\"]",
        "1 + 2",
    };
    const growing = [_][]const u8{
        "*[_type == \"post\"]{ title }",
        "*",
        "*[_type == \"post\"] | order(title)",
        "*[_type == \"post\" && rating > 4]{ title }",
        "*[_type == \"post\"] | order(lower(title))[0...50]",
        "*[_type == \"post\" && (slug == $slug || rating > 4)]",
        "count(*[_type == \"post\" && defined(title)])",
        "*[_type == \"post\"][0...5]{ \"n\": count(*[^._id in tags]) }",
        "*[_type == \"post\"][-1]",
    };

    for (fine) |text| {
        errdefer std.debug.print("{s}\n", .{text});

        try std.testing.expectEqual(null, try problem_of(arena, text));
    }

    for (growing) |text| {
        errdefer std.debug.print("{s}\n", .{text});

        try std.testing.expect(try problem_of(arena, text) != null);
    }
}
