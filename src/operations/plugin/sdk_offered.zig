//! The plugin SDK's names as a plugin's code writes them, each an `sdk:` item of the
//! surface (`plugin surface`, the release's `surface.json`): every name of the public root
//! (`sdk:Ctx`), and every member of one that is a namespace or a type (`sdk:Ctx.call`,
//! `sdk:operation.define`). Read from `publr/root.zig`, whose reach the root check holds to
//! the public files first.
const std = @import("std");
const public = @import("../../publr/root.zig");
const public_root = @import("../../sdk/public_root.zig");
const Deprecated = @import("../../publr/operation.zig").Deprecated;

/// An SDK name on its way out, beside its name as `names` lists it (`sdk:Ctx.grant`).
pub const Deprecation = struct {
    name: []const u8,
    deprecated: Deprecated,
};

/// Every SDK name on its way out: one entry each, checked against `names`.
pub const deprecated = [_]Deprecation{};

comptime {
    public_root.check();
}

pub const names = listed: {
    @setEvalBranchQuota(names_max * 64);

    var list: []const []const u8 = &.{};

    for (std.meta.declarations(public)) |decl| {
        const value = @field(public, decl);

        list = list ++ &[_][]const u8{"sdk:" ++ decl};

        if (@TypeOf(value) == type) {
            for (members(value)) |member| {
                list = list ++ &[_][]const u8{"sdk:" ++ decl ++ "." ++ member};
            }
        }
    }

    if (list.len > names_max) {
        @compileError("the SDK has more than names_max names");
    }

    const final = list[0..list.len].*;

    break :listed final;
};

/// How many names the SDK may have, root names and their members.
const names_max: u32 = 4096;

fn members(comptime Type: type) []const [:0]const u8 {
    return switch (@typeInfo(Type)) {
        inline .@"struct", .@"enum", .@"union", .@"opaque" => |container| container.decl_names,
        else => &.{},
    };
}

comptime {
    for (deprecated) |item| {
        if (!std.mem.startsWith(u8, item.name, "sdk:")) {
            @compileError(item.name ++ ": an SDK name is listed as `sdk:<name>`");
        }

        @import("../../sdk/operation.zig").check_deprecated(item.name, item.deprecated);
    }
}

test "the SDK's names are listed once each, the root's first" {
    try std.testing.expect(names.len > std.meta.declarations(public).len);

    for (names, 0..) |name, index| {
        try std.testing.expect(std.mem.startsWith(u8, name, "sdk:"));

        for (names[index + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, name, other));
        }
    }

    try std.testing.expect(listed_in("sdk:Ctx"));
    try std.testing.expect(listed_in("sdk:operation.define"));
    try std.testing.expect(!listed_in("sdk:db"));
}

fn listed_in(name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (names) |one| {
        if (std.mem.eql(u8, one, name)) {
            return true;
        }
    }

    return false;
}

/// Every tag of every enum a plugin's code is handed through the SDK, `tag:<type>.<tag>`: in
/// what the SDK's functions answer, and in the fields of what they answer. An enum a plugin
/// only sends (an option of its own definitions) is not listed: core reads every tag. A
/// plugin built before a tag existed cannot read it, so from 1.0 a new tag of an enum it
/// already had is a breaking change (`scripts/surface.zig`, `versioning.md` 10a).
pub const tags = listed: {
    // Each type reached is looked for among those seen: the budget follows the bound.
    @setEvalBranchQuota(types_max * types_max * 2);

    var seen: []const type = &.{};
    var queue: []const type = &.{};
    var list: []const []const u8 = &.{};

    // The functions of the SDK's namespaces and types, as `names` lists them; past their
    // answers, only what values are made of.
    for (std.meta.declarations(public)) |decl| {
        const value = @field(public, decl);

        if (@TypeOf(value) != type) {
            continue;
        }

        for (members(value)) |member| {
            const Member = @TypeOf(@field(value, member));

            if (@typeInfo(Member) == .@"fn") {
                queue = queue ++ .{Member};
            }
        }
    }

    while (queue.len > 0) {
        const Type = queue[queue.len - 1];

        queue = queue[0 .. queue.len - 1];

        if (in(seen, Type) or outside(Type)) {
            continue;
        }

        seen = seen ++ .{Type};

        if (seen.len > types_max) {
            @compileError("the SDK reaches more than types_max types");
        }

        switch (@typeInfo(Type)) {
            .@"enum" => |info| for (info.field_names) |tag| {
                list = list ++ .{"tag:" ++ @typeName(Type) ++ "." ++ tag};
            },
            .@"union" => |info| {
                // A tagged union's tags are its fields' names, listed under the union.
                if (info.tag_type != null) {
                    for (info.field_names) |tag| {
                        list = list ++ .{"tag:" ++ @typeName(Type) ++ "." ++ tag};
                    }
                }

                queue = queue ++ info.field_types;
            },
            .@"struct" => |info| for (info.field_types, info.field_attrs) |Field, attrs| {
                if (!attrs.@"comptime") {
                    queue = queue ++ .{Field};
                }
            },
            .pointer => |info| queue = queue ++ .{info.child},
            .optional => |info| queue = queue ++ .{info.child},
            .array => |info| queue = queue ++ .{info.child},
            .error_union => |info| queue = queue ++ .{info.payload},
            // What a function hands back, never what it is given: a plugin only sends those.
            .@"fn" => |info| {
                if (info.return_type) |Return| {
                    queue = queue ++ .{Return};
                }
            },
            else => {},
        }
    }

    const final = list[0..list.len].*;

    break :listed final;
};

/// How many types the SDK may reach, answers and what they are made of (836 on 2026-12-03
/// with every signature's parameters too, which are not walked).
const types_max: u32 = 1536;

/// Whether `Type` is not the SDK's own (Zig's, a library's): its enums are not Publr's to keep,
/// and what it is made of is not walked.
fn outside(Type: type) bool {
    const name = @typeName(Type);

    std.debug.assert(name.len > 0);

    return switch (@typeInfo(Type)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => !std.mem.startsWith(u8, name, "publr."),
        else => false,
    };
}

fn in(types: []const type, Type: type) bool {
    std.debug.assert(types.len <= types_max);

    for (types) |one| {
        if (one == Type) {
            return true;
        }
    }

    return false;
}

test "the tags of the enums a plugin meets are listed" {
    try std.testing.expect(tags.len > 0);
    try std.testing.expect(tagged("tag:publr.caller.From.plugin"));

    for (tags) |tag| {
        try std.testing.expect(std.mem.startsWith(u8, tag, "tag:"));
    }
}

fn tagged(name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (tags) |tag| {
        if (std.mem.eql(u8, tag, name)) {
            return true;
        }
    }

    return false;
}
