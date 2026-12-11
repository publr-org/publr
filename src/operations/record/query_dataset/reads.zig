//! What a query reads of its documents, told from its text before it runs: the attribute
//! names it reads anywhere, and whether a whole document can reach the answer. A virtual
//! field is worked out only when the query names it or a whole document can reach the
//! answer; otherwise reading its records is work no one sees.

const std = @import("std");
const groq = @import("../../../lib/groq.zig");

const tree = groq.tree;

pub const Reads = struct {
    /// A whole document can reach the answer (`*` with nothing taken from it, `@`, `^`, a
    /// bare `->`, `...`): every field is read.
    whole: bool,
    /// Every attribute name the query reads, each once.
    names: []const []const u8,

    /// The fields a read of the query works out, by name; empty when it works out all.
    pub fn expand_fields(reads: Reads) []const []const u8 {
        std.debug.assert(reads.whole or reads.names.len < 1 << 16);

        return if (reads.whole) &.{} else reads.names;
    }

    /// Whether the read works out any virtual field at all: when the query names none, a
    /// read lists none of their records.
    pub fn expands(reads: Reads) bool {
        return reads.whole or reads.names.len > 0;
    }
};

pub fn of(arena: std.mem.Allocator, query: *const tree.Query) error{OutOfMemory}!Reads {
    std.debug.assert(query.root < query.nodes.len);

    var names: std.ArrayList([]const u8) = .empty;
    var whole = false;

    for (query.nodes, 0..) |node, index| {
        switch (node) {
            .this, .parent, .everything => whole = whole or !taken_from(query, @intCast(index)),
            .this_attribute => |name| try add(arena, &names, name),
            .literal => |literal| if (literal == .string) {
                try add(arena, &names, literal.string);
            },
            .object => |attributes| whole = whole or try attributes_read(arena, &names, attributes),
            .traversal => |traversal| {
                whole = whole or try steps_read(arena, &names, traversal.steps);
            },
            // `references()` looks through every field of `@` without naming one.
            .call => |call| whole = whole or reads_every_field(call),
            else => {},
        }
    }

    return .{
        .whole = whole,
        .names = names.items,
    };
}

/// Whether the documents the node at `index` gives (`*`, `@`, `^`) have something taken
/// from each before they reach the answer: an attribute, a projection or a named `->`, or
/// only their number. They are followed up through what leaves them documents: filters,
/// slices and elements, a pipe (`| order(title)`), parentheses. Anything else hands on
/// whole ones.
fn taken_from(query: *const tree.Query, index: tree.Index) bool {
    std.debug.assert(index < query.nodes.len);
    std.debug.assert(query.nodes[index] == .everything or query.nodes[index] == .this or
        query.nodes[index] == .parent);

    var at = index;

    // Each node has one node above it: the climb ends within the query's nodes.
    for (0..query.nodes.len) |_| {
        const above = above_of(query, at) orelse return false;

        switch (query.nodes[above]) {
            .traversal => |traversal| switch (steps_take(traversal.steps)) {
                .taken => return true,
                .documents => at = above,
                .whole => return false,
            },
            .pipe, .group => at = above,
            .call => |call| return counts(call),
            else => return false,
        }
    }

    return false;
}

/// The traversal, pipe, parentheses or call that `index` is the base, inside or an
/// argument of; null for any other place (the answer itself, an operand, an attribute).
fn above_of(query: *const tree.Query, index: tree.Index) ?tree.Index {
    std.debug.assert(index < query.nodes.len);

    for (query.nodes, 0..) |node, above| {
        const holds = switch (node) {
            .traversal => |traversal| traversal.base == index,
            .pipe => |pipe| pipe.base == index,
            .group => |inner| inner == index,
            .call => |call| std.mem.indexOfScalar(tree.Index, call.arguments, index) != null,
            else => false,
        };

        if (holds) {
            return @intCast(above);
        }
    }

    return null;
}

const Taken = enum { taken, documents, whole };

/// What a traversal's steps do to the documents at its base: take something from each,
/// leave them documents (filters, slices, elements), or hand them on as they are.
fn steps_take(steps: []const tree.Step) Taken {
    std.debug.assert(steps.len < 1 << 16);

    for (steps) |step| {
        switch (step) {
            .attribute, .projection => return .taken,
            .dereference => |name| return if (name != null) .taken else .whole,
            .filter, .slice, .element, .array_postfix, .bracket => {},
        }
    }

    return .documents;
}

/// A call reading every field of the document it runs on, naming none.
fn reads_every_field(call: tree.Call) bool {
    std.debug.assert(call.name.len > 0);

    const global = call.namespace.len == 0 or std.mem.eql(u8, call.namespace, "global");

    return global and std.mem.eql(u8, call.name, "references");
}

/// `count(...)` reads how many documents there are, never a field of one.
fn counts(call: tree.Call) bool {
    std.debug.assert(call.name.len > 0);

    const global = call.namespace.len == 0 or std.mem.eql(u8, call.namespace, "global");

    return global and std.mem.eql(u8, call.name, "count") and call.arguments.len == 1;
}

/// The names a traversal's steps read; true when a bare `->` hands on a whole document.
fn steps_read(
    arena: std.mem.Allocator,
    names: *std.ArrayList([]const u8),
    steps: []const tree.Step,
) error{OutOfMemory}!bool {
    std.debug.assert(steps.len < 1 << 16);

    var whole = false;

    for (steps, 0..) |step, index| {
        switch (step) {
            .attribute => |name| try add(arena, names, name),
            .projection => |attributes| whole = try attributes_read(arena, names, attributes) or
                whole,
            .dereference => |name| if (name) |attribute| {
                try add(arena, names, attribute);
            } else {
                const next = if (index + 1 < steps.len) steps[index + 1] else null;
                const taken = next != null and (next.? == .attribute or next.? == .projection);

                whole = whole or !taken;
            },
            else => {},
        }
    }

    return whole;
}

/// The names an object's attributes read; true for a `...` spread.
fn attributes_read(
    arena: std.mem.Allocator,
    names: *std.ArrayList([]const u8),
    attributes: []const tree.Attribute,
) error{OutOfMemory}!bool {
    std.debug.assert(attributes.len < 1 << 16);

    var whole = false;

    for (attributes) |attribute| {
        switch (attribute) {
            .spread => whole = true,
            .derived => |entry| try add(arena, names, entry.key),
            else => {},
        }
    }

    return whole;
}

fn add(
    arena: std.mem.Allocator,
    names: *std.ArrayList([]const u8),
    name: []const u8,
) error{OutOfMemory}!void {
    std.debug.assert(names.items.len < 1 << 16);

    if (name.len == 0) {
        return;
    }

    for (names.items) |known| {
        if (std.mem.eql(u8, known, name)) {
            return;
        }
    }

    try names.append(arena, name);
}

fn reads_of(arena: std.mem.Allocator, text: []const u8) !Reads {
    var problem: groq.Problem = .{};
    const query = try groq.parse(arena, text, &problem);

    return of(arena, &query);
}

fn named(reads: Reads, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (reads.names) |known| {
        if (std.mem.eql(u8, known, name)) {
            return true;
        }
    }

    return false;
}

test "a projection reads its names; whole documents only where one can leave" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const projected = try reads_of(arena, "*[_type == \"product\"]{ _id, title, \"slug\": slug }");

    try std.testing.expect(!projected.whole);
    try std.testing.expect(named(projected, "title") and named(projected, "slug"));
    try std.testing.expect(!named(projected, "variants"));

    const ids = try reads_of(arena, "*[_type == \"product\" && slug in $slugs]._id");

    try std.testing.expect(!ids.whole);

    const followed = try reads_of(arena, "*[_type == \"variant\"]{ \"slug\": product->slug }");

    try std.testing.expect(!followed.whole);
    try std.testing.expect(named(followed, "product") and named(followed, "slug"));

    const named_virtual = try reads_of(arena, "*[_type == \"product\"]{ title, variants }");

    try std.testing.expect(!named_virtual.whole and named(named_virtual, "variants"));
}

test "ordered, counted and nested reads take their names, not whole documents" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const listing = "*[_type == \"product\"] | order(title asc){ title, slug }";
    const ordered = try reads_of(arena, listing);

    try std.testing.expect(!ordered.whole and !named(ordered, "variants"));

    const paged = "(*[_type == \"product\"] | order(_createdAt desc))[0...20]{ title }";

    try std.testing.expect(!(try reads_of(arena, paged)).whole);
    try std.testing.expect(!(try reads_of(arena, "count(*[_type == \"product\"])")).whole);

    const nested = "*[_type == \"product\"]{ title, \"n\": count(*[product == ^._id]) }";
    const nested_reads = try reads_of(arena, nested);

    try std.testing.expect(!nested_reads.whole and named(nested_reads, "_id"));
}

test "whole documents: a bare star, a spread, this, a bare reference" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect((try reads_of(arena, "*[_type == \"product\"]")).whole);
    try std.testing.expect((try reads_of(arena, "*[_type == \"product\"][0]")).whole);
    try std.testing.expect((try reads_of(arena, "*[_type == \"product\"]{ ... }")).whole);
    try std.testing.expect((try reads_of(arena, "*[_type == \"product\"]{ \"me\": @ }")).whole);
    const bare = "*[_type == \"variant\"]{ \"p\": product-> }";

    try std.testing.expect((try reads_of(arena, bare)).whole);

    const ordered = "*[_type == \"product\"] | order(title asc)";

    try std.testing.expect((try reads_of(arena, ordered)).whole);
    try std.testing.expect((try reads_of(arena, "(*[_type == \"product\"])[0]")).whole);
    try std.testing.expect((try reads_of(arena, "defined(*[_type == \"product\"][0])")).whole);

    // `references()` looks through every field, naming none.
    const referring = "*[references(\"abc\")]{ _id }";

    try std.testing.expect((try reads_of(arena, referring)).whole);
}
