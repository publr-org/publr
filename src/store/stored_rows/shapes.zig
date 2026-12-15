//! The tables each kind of stored thing holds rows in.

const std = @import("std");

pub const Kind = enum {
    record,
    internal,
    term,
    content_type,
    taxonomy,
    field_group,
    role,
    user,
    plugin,
};

pub const Outcome = enum {
    added,
    replaced,
    removed,
    unchanged,
};

/// A table a unit holds rows in: the column naming the unit, and the scope its rows have
/// when the table is shared by several kinds (`field_groups`).
pub const Table = struct {
    name: []const u8,
    key: []const u8,
    scope: ?[]const u8 = null,
    /// Rows a put may leave out: when the rows given do not name the table at all, what it
    /// holds of the unit stays as it is (a file's `media` row, put by a caller that knows
    /// nothing of files). Named, even empty, it is replaced as any other.
    kept_unless_named: bool = false,
    /// Columns whose value follows from another of the row (a plugin's manifest from its
    /// module's hash): never read or compared, so a unit stays small; a put that does not
    /// give one takes it from a row of the table with the same source.
    follows: []const Follows = &.{},
};

/// A column whose value follows from another: the same source, the same value.
pub const Follows = struct {
    column: []const u8,
    from: []const u8,
};

/// An installed plugin's manifests: each is its module's (the module named by that hash
/// holds it), hundreds of kilobytes for a large plugin.
const plugin_manifests = [_]Follows{
    .{
        .column = "manifest",
        .from = "hash",
    },
    .{
        .column = "next_manifest",
        .from = "next_hash",
    },
    .{
        .column = "previous_manifest",
        .from = "previous_hash",
    },
};

/// Whether `column` of `table` follows from another.
pub fn follows(table: Table, column: []const u8) ?Follows {
    std.debug.assert(column.len > 0);

    for (table.follows) |one| {
        if (std.mem.eql(u8, one.column, column)) {
            return one;
        }
    }

    return null;
}

pub const Shape = struct {
    own: Table,
    /// The own table's primary key, what an upsert conflicts on.
    conflict: []const u8,
    children: []const Table = &.{},
    /// Made again from the values once the unit lands; accepted and left out.
    derived: ?Table = null,
    /// Its own row has a `handle` beside its id: a content type's, a taxonomy's.
    handled: bool = false,
};

pub fn shape_of(kind: Kind) Shape {
    const shape: Shape = switch (kind) {
        .record => .{
            .own = .{
                .name = "records",
                .key = "id",
            },
            .conflict = "id",
            .children = &.{
                .{
                    .name = "record_values",
                    .key = "record",
                },
                .{
                    .name = "record_terms",
                    .key = "record",
                },
                // A file in the media library: its facts beside its record.
                .{
                    .name = "media",
                    .key = "record",
                    .kept_unless_named = true,
                },
            },
            .derived = .{
                .name = "record_search",
                .key = "record",
            },
        },
        .term => .{
            .own = .{
                .name = "terms",
                .key = "id",
            },
            .conflict = "id",
            .children = &.{.{
                .name = "term_values",
                .key = "record",
            }},
            .derived = .{
                .name = "term_search",
                .key = "record",
            },
        },
        .internal => .{
            .own = .{
                .name = "internal_records",
                .key = "id",
            },
            .conflict = "id",
            .children = &.{.{
                .name = "internal_record_values",
                .key = "record",
            }},
        },
        .content_type => typed("content_types"),
        .taxonomy => typed("taxonomies"),
        .field_group => .{
            .own = .{
                .name = "field_groups",
                .key = "owner",
                .scope = "custom_fields",
            },
            .conflict = "scope, owner",
        },
        .role => .{
            .own = .{
                .name = "roles",
                .key = "name",
            },
            .conflict = "name",
            .children = &.{.{
                .name = "role_grants",
                .key = "role",
            }},
        },
        .user => .{
            .own = .{
                .name = "users",
                .key = "id",
            },
            .conflict = "id",
            .children = &.{
                .{
                    .name = "user_roles",
                    .key = "user_id",
                },
                .{
                    .name = "user_types",
                    .key = "user_id",
                },
                .{
                    .name = "user_values",
                    .key = "record",
                },
                .{
                    .name = "user_search",
                    .key = "record",
                },
                .{
                    .name = "identities",
                    .key = "user_id",
                },
            },
        },
        .plugin => .{
            .own = .{
                .name = "sandboxed_plugins",
                .key = "name",
                .follows = &plugin_manifests,
            },
            .conflict = "name",
        },
    };

    std.debug.assert(shape.own.name.len > 0);
    std.debug.assert(shape.children.len <= 5);

    return shape;
}

/// A type's or a taxonomy's row, and its fields: the field group its id owns.
fn typed(comptime table: []const u8) Shape {
    std.debug.assert(table.len > 0);

    return .{
        .own = .{
            .name = table,
            .key = "id",
        },
        .conflict = "id",
        .children = &.{.{
            .name = "field_groups",
            .key = "owner",
            .scope = table,
        }},
        .handled = true,
    };
}
