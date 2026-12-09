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
            .this, .parent => whole = true,
            .everything => whole = whole or !taken_from(query, @intCast(index)),
            .this_attribute => |name| try add(arena, &names, name),
            .literal => |literal| if (literal == .string) {
                try add(arena, &names, literal.string);
            },
            .object => |attributes| whole = whole or try attributes_read(arena, &names, attributes),
            .traversal => |traversal| {
                whole = whole or try steps_read(arena, &names, traversal.steps);
            },
            else => {},
        }
    }

    return .{
        .whole = whole,
        .names = names.items,
    };
}

/// Whether the `*` at `index` is the base of a traversal that takes something from each
/// document (an attribute, a projection, a named `->`), so no whole one leaves it.
fn taken_from(query: *const tree.Query, index: tree.Index) bool {
    std.debug.assert(index < query.nodes.len);
    std.debug.assert(query.nodes[index] == .everything);

    for (query.nodes) |node| {
        if (node != .traversal or node.traversal.base != index) {
            continue;
        }

        for (node.traversal.steps) |step| {
            switch (step) {
                .attribute, .projection => return true,
                .dereference => |name| if (name != null) return true,
                else => {},
            }
        }
    }

    return false;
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
    try std.testing.expect((try reads_of(arena, "count(*[_type == \"product\"])")).whole);
}
