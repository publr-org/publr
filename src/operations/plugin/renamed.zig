//! A plugin that renamed one of its names says so (`.renamed`), and what the site kept
//! under the old name moves to the new one as the plugin starts: a compiled-in plugin's at
//! boot, an installed plugin's when it is enabled or updated. Each old name moves once (the
//! `renamed` table remembers it), so a plugin that takes the old name later keeps its own.
//! An old name another plugin there now owns (it is under that plugin's name, or a role it
//! declared) is never moved: its data is that plugin's.
//!
//! What moves, by kind: a role's row, grants, holders and the Private types it reaches; a
//! type of user's accounts and what an administrator chose for it; a secret's kept value,
//! sealed again for its new name; a sign-in provider's linked accounts; a provider's place
//! in its contract's order and what content and internal records name it; a dimension's
//! values in content, terms, accounts and their history, and the types' fields varying by
//! it.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");
const owned_name = @import("../../model/owned_name.zig");
const dimension = @import("../../model/dimension.zig");
const provider = @import("../../model/provider.zig");
const registry = @import("../../server/registry.zig");
const claims = @import("../custom_fields/claims.zig");
const secret = @import("../secret.zig");

const Ctx = sdk.Ctx;
const Error = sdk.Error;
const Renamed = owned_name.Renamed;
const Value = std.json.Value;

/// Moves what the site kept under each of `plugin`'s old names to its new one; a provider's
/// in each contract `providers` registers its new name into.
pub fn apply(
    ctx: *Ctx,
    plugin: []const u8,
    renamed: []const Renamed,
    providers: []const provider.Registered,
) Error!void {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(renamed.len <= owned_name.renamed_max);

    for (renamed) |entry| {
        if (entry.kind != .provider) {
            try one(ctx, plugin, entry, "");
            continue;
        }

        for (providers) |registered| {
            if (std.mem.eql(u8, registered.name, entry.to)) {
                try one(ctx, plugin, entry, registered.contract);
            }
        }
    }
}

fn one(ctx: *Ctx, plugin: []const u8, entry: Renamed, scope: []const u8) Error!void {
    std.debug.assert(entry.from.len > 0 and entry.to.len > 0);
    std.debug.assert(!std.mem.eql(u8, entry.from, entry.to));

    const kind = @tagName(entry.kind);

    if (try store.renamed.done(ctx.db, kind, scope, entry.from)) {
        return;
    }

    if (try owner_elsewhere(ctx, plugin, entry)) |other| {
        std.log.warn("plugin {s}: {s} {s} was not moved to {s}: the name is plugin {s}'s", .{
            plugin,
            kind,
            entry.from,
            entry.to,
            other,
        });

        return;
    }

    var transaction = try ctx.db.transaction();
    errdefer transaction.rollback();

    const moved = switch (entry.kind) {
        .role => try move_role(ctx, plugin, entry),
        .user_type => moved: {
            try store.renamed.move_user_type(ctx.db, entry.from, entry.to);
            break :moved true;
        },
        .secret => try secret.rename(ctx, entry.from, entry.to) != .waiting,
        .sign_in_provider => moved: {
            try store.renamed.move_identities(ctx.db, entry.from, entry.to);
            break :moved true;
        },
        .provider => moved: {
            try move_provider(ctx, scope, entry);
            break :moved true;
        },
        .dimension => moved: {
            try move_dimension(ctx, entry);
            break :moved true;
        },
    };

    if (moved) {
        try store.renamed.record(ctx.db, .{
            .kind = kind,
            .scope = scope,
            .old = entry.from,
            .new = entry.to,
            .plugin = plugin,
        }, ctx.now_ms);
    }

    try transaction.commit();
}

/// The plugin there now, other than `plugin`, whose name the old name is under: the old
/// name is that plugin's. Null when there is none.
fn owner_elsewhere(ctx: *Ctx, plugin: []const u8, entry: Renamed) Error!?[]const u8 {
    std.debug.assert(plugin.len > 0);

    const kind = owned_name.kind_of(entry.kind);
    var buffer: [64]u8 = undefined;
    const part = owned_name.plugin_part(kind, entry.from, &buffer);
    var end = part.len;

    while (end > 0) : (end -= 1) {
        const at_name = end == part.len or part[end] == kind.separator();

        if (!at_name or !try claims.is_plugin(ctx, part[0..end])) {
            continue;
        }

        if (std.mem.eql(u8, part[0..end], plugin)) {
            return null;
        }

        return try ctx.arena.dupe(u8, part[0..end]);
    }

    return null;
}

/// A role moves when the plugin declared it; one the site made, or another plugin
/// declared, stays. No role of the old name: nothing to move.
fn move_role(ctx: *Ctx, plugin: []const u8, entry: Renamed) Error!bool {
    std.debug.assert(entry.kind == .role);

    const owner = try store.renamed.role_owner(ctx.db, ctx.arena, entry.from) orelse {
        return true;
    };

    if (!std.mem.eql(u8, owner, plugin)) {
        std.log.warn("plugin {s}: role {s} was not moved to {s}: {s} declared it", .{
            plugin,
            entry.from,
            entry.to,
            if (owner.len == 0) "the site" else owner,
        });

        return false;
    }

    try store.renamed.move_role(ctx.db, entry.from, entry.to, ctx.now_ms);

    return true;
}

/// The provider's place in `contract`'s order and what is switched off, and every content
/// type's and internal record's provider field of `contract` naming it.
fn move_provider(ctx: *Ctx, contract: []const u8, entry: Renamed) Error!void {
    std.debug.assert(contract.len > 0);
    std.debug.assert(entry.kind == .provider);

    const contracts = @import("../../sdk/contract.zig");
    const key = try contracts.setting_key(ctx.arena, contract);

    if (try store.settings.get(ctx.db, ctx.arena, key) != null) {
        const choice = try contracts.choice_of(ctx, contract);
        const changed: contracts.Choice = .{
            .order = try replaced(ctx.arena, choice.order, entry),
            .off = try replaced(ctx.arena, choice.off, entry),
        };
        const text = std.json.Stringify.valueAlloc(ctx.arena, changed, .{}) catch {
            return error.OutOfMemory;
        };

        try store.settings.set(ctx.db, key, text, ctx.now_ms);
    }

    for (try store.renamed.provider_fields(ctx.db, ctx.arena, contract)) |found| {
        try store.renamed.move_provider_values(ctx.db, found, entry.from, entry.to);
    }

    for (try registry.internal_collections(ctx, ctx.arena)) |owned| {
        for (owned.collection.rules) |rule| {
            const picks = std.mem.eql(u8, rule.kind, "provider") and
                std.mem.eql(u8, rule.options.provider.contract, contract);

            if (picks) {
                try store.renamed.move_internal_provider(
                    ctx.db,
                    owned.owner,
                    owned.collection.kind,
                    rule.name,
                    entry.from,
                    entry.to,
                );
            }
        }
    }
}

/// `names` with the old name made the new one, once: one already there stays.
fn replaced(
    arena: std.mem.Allocator,
    names: []const []const u8,
    entry: Renamed,
) error{OutOfMemory}![]const []const u8 {
    std.debug.assert(names.len <= 1 << 16);

    var list: std.ArrayList([]const u8) = .empty;
    var has_new = false;

    for (names) |name| {
        has_new = has_new or std.mem.eql(u8, name, entry.to);
    }

    for (names) |name| {
        if (!std.mem.eql(u8, name, entry.from)) {
            try list.append(arena, name);
        } else if (!has_new) {
            try list.append(arena, entry.to);
        }
    }

    return list.items;
}

/// The documents and definitions a dimension's name is kept in: `(table, column)`.
const documents = [_][2][]const u8{
    .{ "snapshots", "document" },
    .{ "scheduled_changes", "changes" },
    .{ "content_types", "definition" },
    .{ "taxonomies", "definition" },
    .{ "field_groups", "definition" },
};

/// Every value kept under a combination naming the dimension (`title@language=pl`) kept
/// under its new name, in the values, their history and changes waiting, and the fields
/// varying by it naming it anew.
fn move_dimension(ctx: *Ctx, entry: Renamed) Error!void {
    std.debug.assert(entry.kind == .dimension);
    std.debug.assert(dimension.valid_name(entry.to));

    inline for (store.renamed.keyed_tables, store.renamed.search_tables) |table, search| {
        for (try store.renamed.keys_naming(ctx.db, ctx.arena, table, entry.from)) |key| {
            const new = try renamed_key(ctx.arena, key, entry.from, entry.to) orelse continue;

            try store.renamed.rekey(ctx.db, table, search, key, new);
        }
    }

    inline for (documents) |place| {
        const found = try store.renamed.texts_naming(
            ctx.db,
            ctx.arena,
            place[0],
            place[1],
            entry.from,
        );

        for (found) |row| {
            const text = try renamed_json(ctx.arena, row.text, entry.from, entry.to) orelse {
                continue;
            };

            try store.renamed.set_text(ctx.db, place[0], place[1], row.id, text);
        }
    }
}

/// `key` with dimension `from` (and its family's members, `from-hero`) named `to`, its
/// combination sorted again; null when it names none of them.
pub fn renamed_key(
    arena: std.mem.Allocator,
    key: []const u8,
    from: []const u8,
    to: []const u8,
) error{OutOfMemory}!?[]const u8 {
    std.debug.assert(from.len > 0 and to.len > 0);

    const split = dimension.split(key);
    const combination = dimension.parse(split.combination) orelse return null;
    var pairs: [dimension.key_pairs_max]dimension.Pair = undefined;
    var changed = false;

    for (combination.slice(), pairs[0..combination.len]) |pair, *slot| {
        slot.* = pair;

        if (try renamed_dimension(arena, pair.dimension, from, to)) |new| {
            slot.dimension = new;
            changed = true;
        }
    }

    if (!changed) {
        return null;
    }

    const sorted = pairs[0..combination.len];

    std.mem.sort(dimension.Pair, sorted, {}, before);

    var text: std.ArrayList(u8) = .empty;

    try text.print(arena, "{s}{c}", .{ split.name, dimension.separator });

    for (sorted, 0..) |pair, index| {
        const comma: []const u8 = if (index == 0) "" else ",";

        try text.print(arena, "{s}{s}={s}", .{ comma, pair.dimension, pair.code });
    }

    return text.items;
}

fn before(_: void, first: dimension.Pair, second: dimension.Pair) bool {
    std.debug.assert(first.dimension.len > 0);

    return std.mem.lessThan(u8, first.dimension, second.dimension);
}

/// `name` as the dimension `from` renamed to `to` names it (`to-hero` for `from-hero`);
/// null for another dimension's.
fn renamed_dimension(
    arena: std.mem.Allocator,
    name: []const u8,
    from: []const u8,
    to: []const u8,
) error{OutOfMemory}!?[]const u8 {
    std.debug.assert(from.len > 0);

    if (std.mem.eql(u8, name, from)) {
        return to;
    }

    const member = name.len > from.len + 1 and std.mem.startsWith(u8, name, from) and
        name[from.len] == dimension.member_separator;

    if (!member) {
        return null;
    }

    return try std.mem.concat(arena, u8, &.{ to, name[from.len..] });
}

/// The fields' lists of dimensions (`dimensions`, `required_in`, `empty_in`, `not_in`).
const lists = [_][]const u8{ "dimensions", "required_in", "empty_in", "not_in" };

/// `text`, a JSON document or definition, with dimension `from` named `to` in every key
/// holding a combination and every list of dimensions; null when nothing named it.
pub fn renamed_json(
    arena: std.mem.Allocator,
    text: []const u8,
    from: []const u8,
    to: []const u8,
) error{OutOfMemory}!?[]const u8 {
    std.debug.assert(from.len > 0 and to.len > 0);

    var value = std.json.parseFromSliceLeaky(Value, arena, text, .{
        .parse_numbers = false,
    }) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    };
    var changed = false;

    try walk(arena, &value, from, to, &changed, 0);

    if (!changed) {
        return null;
    }

    return std.json.Stringify.valueAlloc(arena, value, .{}) catch error.OutOfMemory;
}

const depth_max: u32 = 64;

fn walk(
    arena: std.mem.Allocator,
    value: *Value,
    from: []const u8,
    to: []const u8,
    changed: *bool,
    depth: u32,
) error{OutOfMemory}!void {
    std.debug.assert(from.len > 0);

    if (depth > depth_max) {
        return;
    }

    switch (value.*) {
        .array => |*items| for (items.items) |*item| {
            try walk(arena, item, from, to, changed, depth + 1);
        },
        .object => |*object| {
            var rebuilt: std.json.ObjectMap = .empty;
            var renamed_any = false;

            for (object.keys(), object.values()) |key, *child| {
                if (listed(key) and child.* == .array) {
                    for (child.array.items) |*item| {
                        if (item.* != .string) {
                            continue;
                        }

                        if (try renamed_dimension(arena, item.string, from, to)) |new| {
                            item.* = .{
                                .string = new,
                            };
                            changed.* = true;
                        }
                    }
                } else {
                    try walk(arena, child, from, to, changed, depth + 1);
                }

                const new_key = try renamed_key(arena, key, from, to);

                renamed_any = renamed_any or new_key != null;
                try rebuilt.put(arena, new_key orelse key, child.*);
            }

            if (renamed_any) {
                object.* = rebuilt;
                changed.* = true;
            }
        },
        else => {},
    }
}

fn listed(key: []const u8) bool {
    std.debug.assert(key.len <= 1 << 16);

    for (lists) |name| {
        if (std.mem.eql(u8, name, key)) {
            return true;
        }
    }

    return false;
}

test "a renamed dimension's keys: its own and its family's, the combination sorted again" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "title@languages=pl",
        (try renamed_key(arena, "title@language=pl", "language", "languages")).?,
    );
    try std.testing.expectEqualStrings(
        "title@ab_test-hero=b,language=pl",
        (try renamed_key(arena, "title@language=pl,variation-hero=b", "variation", "ab_test")).?,
    );
    try std.testing.expect(try renamed_key(arena, "title@language=pl", "variation", "x") ==
        null);
    try std.testing.expect(try renamed_key(arena, "title", "language", "languages") == null);

    const document = try renamed_json(
        arena,
        "{\"title\":\"Hi\",\"title@language=pl\":\"Cze\\u015b\\u0107\",\"price\":12.50}",
        "language",
        "languages",
    );

    try std.testing.expectEqualStrings(
        "{\"title\":\"Hi\",\"title@languages=pl\":\"Cześć\",\"price\":12.50}",
        document.?,
    );

    const definition = try renamed_json(
        arena,
        "{\"fields\":[{\"name\":\"title\",\"dimensions\":[\"language\"]," ++
            "\"required_in\":[\"language\"]}]}",
        "language",
        "languages",
    );

    try std.testing.expectEqualStrings(
        "{\"fields\":[{\"name\":\"title\",\"dimensions\":[\"languages\"]," ++
            "\"required_in\":[\"languages\"]}]}",
        definition.?,
    );
}

test "what the site kept under a plugin's old names moves to its new ones, once" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    const connection = system.db;

    try store.roles.insert(connection, .{
        .name = "customer",
        .label = "Customer",
        .owner = "zq",
    }, 1);
    try store.role_grants.set(connection, "customer", &.{"zq.order"});
    try store.roles.insert(connection, .{
        .name = "member",
        .label = "Member",
    }, 1);

    const user = try store.users.insert(connection, std.testing.io, system.arena, .{
        .email = "ada@example.com",
        .display_name = "Ada",
        .password_hash = null,
        .roles = &.{ "customer", "member" },
        .now_ms = 1,
    });

    _ = try store.user_types.add(connection, user, "buyer");
    try store.identities.insert(connection, .{
        .provider = "hub",
        .provider_id = "42",
        .user_id = user,
        .email = null,
        .now_ms = 1,
    });

    const renames = [_]Renamed{
        .{
            .kind = .role,
            .from = "customer",
            .to = "zq_customer",
        },
        .{
            .kind = .role,
            .from = "member",
            .to = "zq_member",
        },
        .{
            .kind = .user_type,
            .from = "buyer",
            .to = "zq_buyer",
        },
        .{
            .kind = .sign_in_provider,
            .from = "hub",
            .to = "zq_hub",
        },
    };

    try apply(&system, "zq", &renames, &.{});

    const held = try store.user_roles.of(connection, system.arena, user);

    // The role zq declared moved; the one the site made stays.
    try std.testing.expectEqual(@as(usize, 2), held.len);
    try std.testing.expectEqualStrings("member", held[0]);
    try std.testing.expectEqualStrings("zq_customer", held[1]);
    try std.testing.expect(try store.roles.get(connection, system.arena, "customer") == null);

    const grants = try store.role_grants.of(connection, system.arena, "zq_customer");

    try std.testing.expectEqual(@as(usize, 1), grants.len);
    try std.testing.expectEqualStrings("zq.order", grants[0]);

    const types = try store.user_types.of(connection, system.arena, user);

    try std.testing.expectEqual(@as(usize, 1), types.len);
    try std.testing.expectEqualStrings("zq_buyer", types[0]);
    try std.testing.expect(try store.identities.find(connection, system.arena, "zq_hub", "42") !=
        null);

    // Moved once: a role taking the old name later keeps its holders.
    try store.roles.insert(connection, .{
        .name = "customer",
        .label = "Customer",
        .owner = "zq",
    }, 2);
    try store.user_roles.set(connection, user, &.{ "customer", "zq_customer" });
    try apply(&system, "zq", &renames, &.{});
    try std.testing.expect(try store.roles.get(connection, system.arena, "customer") != null);
}

test "a dimension's values move to its new name, in the values and their history" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);
    const connection = system.db;

    try connection.exec(
        \\INSERT INTO content_types (id, handle, name, icon, public, system, editor,
        \\  editor_config, definition, created_at, updated_at)
        \\VALUES ('t1', 'page', 'Page', '', 0, 0, 'form', '{}',
        \\  '{"fields":[{"name":"title","kind":"text","dimensions":["language"]}]}', 1, 1);
        \\INSERT INTO records (id, type_id, status, changed, version, created_at, updated_at)
        \\VALUES ('r1', 't1', 'draft', 0, 1, 1, 1);
        \\INSERT INTO record_values (record, slot, type_id, field, ordinal, kind, value)
        \\VALUES ('r1', 'live', 't1', 'title@language=pl', 0, 'text', 'Witaj');
        \\INSERT INTO snapshots (record, seq, kind, at, by, document)
        \\VALUES ('r1', 1, 'publish', 1, NULL, '{"title@language=pl":"Witaj"}');
    );

    try apply(&system, "zq", &.{.{
        .kind = .dimension,
        .from = "language",
        .to = "zq",
    }}, &.{});

    const keys = try store.renamed.keys_naming(connection, system.arena, "record_values", "zq");

    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expectEqualStrings("title@zq=pl", keys[0]);

    const history = try store.renamed.texts_naming(
        connection,
        system.arena,
        "snapshots",
        "document",
        "title@zq=pl",
    );

    try std.testing.expectEqual(@as(usize, 1), history.len);

    const types = try store.renamed.texts_naming(
        connection,
        system.arena,
        "content_types",
        "definition",
        "[\"zq\"]",
    );

    try std.testing.expectEqual(@as(usize, 1), types.len);
}
