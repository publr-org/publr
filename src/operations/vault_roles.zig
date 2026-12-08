//! Roles holding end-to-end vaults (`vault.role_keys`, `vault.set_role_key`,
//! `vault.let_in_role`). A vault naming roles (`.visibility = publr.visibility.role(...)`)
//! has its key wrapped for each role's public key too; a role's private key is wrapped for
//! each person holding the role (administrators with them), so anyone holding it opens every
//! vault the role holds, past and future. The first holder's browser makes the role's key;
//! a holder's browser gives a copy to the others. Publr keeps what browsers send and opens
//! none of it.
const std = @import("std");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const model = @import("../model.zig");
const public = @import("../publr/operations/vault.zig");
const people = @import("vault_people.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const Vault = @import("../publr/model/vault.zig").Vault;

/// Most roles every vault on a site names together.
const roles_max: u32 = 64;
const wraps_max: u32 = store.vault_members.members_max;
/// A vault key's fingerprint, hex: the first 16 bytes of its SHA-256.
const holder_len: u32 = 32;

pub const RoleKeys = struct {
    pub const shape = public.RoleKeys;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const open = shape.open;
    pub const example_signed_in = shape.example_signed_in;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(roles_max > 0);

        const user = try people.person(ctx);
        const named = if (in.vault.len > 0)
            (try people.check_vault(ctx, in.vault, "-")).roles()
        else
            try all_roles(ctx);
        var keys: std.ArrayList(public.RoleKey) = .empty;
        var waiting: std.ArrayList(public.Waiting) = .empty;

        for (named) |role_name| {
            const key = try store.role_keys.key_of(ctx.db, ctx.arena, role_name);
            const wrapped = try store.role_keys.wrapped_for(
                ctx.db,
                ctx.arena,
                role_name,
                user,
                in.key,
            );

            const holding = holds(ctx, role_name);

            // A copy goes only to someone holding the role now.
            try keys.append(ctx.arena, .{
                .role = role_name,
                .public_key = if (key) |found| found.public_key else "",
                .wrapped = if (holding) wrapped orelse "" else "",
                .holds = holding,
                .orphaned = key != null and try store.role_keys.copies(ctx.db, role_name) == 0,
                .rotate = holding and try store.role_keys.stale(ctx.db, role_name) > 0,
                .rotating = holding and key != null and key.?.next_public_key.len > 0,
            });

            // Only one holding a copy can give it on.
            if (wrapped == null or !holding) {
                continue;
            }

            for (try store.role_keys.waiting(ctx.db, ctx.arena, role_name)) |next| {
                try waiting.append(ctx.arena, .{
                    .role = role_name,
                    .user = next.user_id,
                    .key = next.key_id,
                    .public_key = next.public_key,
                });
            }
        }

        return .{
            .roles = keys.items,
            .waiting = waiting.items,
        };
    }
};

pub const SetRoleKey = struct {
    pub const shape = public.SetRoleKey;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const open = shape.open;
    pub const example_signed_in = shape.example_signed_in;
    pub const secret = shape.secret;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const user = try people.person(ctx);

        const given = people.sized(in.role) and people.sized(in.public_key) and
            people.sized(in.wrapped);

        if (!given) {
            return error.Invalid;
        }

        if (!listed(try all_roles(ctx), in.role)) {
            return error.NotFound;
        }

        if (!holds(ctx, in.role)) {
            return error.Denied;
        }

        // Wrapped for the maker's own key: one they have.
        _ = try store.person_keys.one(ctx.db, ctx.arena, user, in.key) orelse {
            return error.Invalid;
        };

        const key: store.role_keys.RoleKey = .{
            .role = in.role,
            .public_key = in.public_key,
            .made_by = user,
            .made_at = ctx.now_ms,
        };

        // A role has one key; a new one only when nobody holds a copy of the old (every
        // holder's own key changed): vaults sealed for it since use the new one.
        if (!try store.role_keys.make(ctx.db, key)) {
            if (try store.role_keys.copies(ctx.db, in.role) > 0) {
                return error.Conflict;
            }

            try store.role_keys.replace(ctx.db, key);
        }

        try store.role_keys.hold(ctx.db, .{
            .role = in.role,
            .user_id = user,
            .key_id = in.key,
            .wrapped = in.wrapped,
            .by = user,
            .at = ctx.now_ms,
        });

        return .{
            .made = true,
        };
    }
};

pub const LetInRole = struct {
    pub const shape = public.LetInRole;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const open = shape.open;
    pub const example_signed_in = shape.example_signed_in;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const user = try people.person(ctx);

        if (!people.sized(in.role) or in.wraps.len == 0 or in.wraps.len > wraps_max) {
            return error.Invalid;
        }

        // Only one holding a copy gives it on.
        _ = try store.role_keys.wrapped_for(ctx.db, ctx.arena, in.role, user, "") orelse {
            return error.Denied;
        };

        for (in.wraps) |wrap| {
            const given = people.sized(wrap.user) and people.sized(wrap.wrapped) and
                people.sized(wrap.key);

            if (!given) {
                return error.Invalid;
            }

            // A copy goes to someone holding the role, wrapped for the key they made.
            if (!try account_holds(ctx, wrap.user, in.role)) {
                return error.Denied;
            }

            _ = try store.person_keys.one(ctx.db, ctx.arena, wrap.user, wrap.key) orelse {
                return error.Invalid;
            };

            try store.role_keys.hold(ctx.db, .{
                .role = in.role,
                .user_id = wrap.user,
                .key_id = wrap.key,
                .wrapped = wrap.wrapped,
                .by = user,
                .at = ctx.now_ms,
            });
        }

        return .{
            .given = @intCast(in.wraps.len),
        };
    }
};

/// A vault's key wrapped for a role, as `vault.let_in` is given it: a role the vault names,
/// which has a key, with the vault key's fingerprint.
pub fn let_in_role(
    ctx: *Ctx,
    vault: Vault,
    in: public.LetIn.In,
    wrap: public.Wrap,
    by: []const u8,
) Error!void {
    std.debug.assert(wrap.role.len > 0);
    std.debug.assert(by.len > 0);

    if (!people.sized(wrap.wrapped) or in.holder.len != holder_len or !hex(in.holder)) {
        return error.Invalid;
    }

    if (!listed(vault.roles(), wrap.role)) {
        return error.Invalid;
    }

    _ = try store.role_keys.key_of(ctx.db, ctx.arena, wrap.role) orelse return error.Invalid;

    try store.role_keys.put_vault_role(ctx.db, .{
        .vault = in.vault,
        .instance = in.instance,
        .role = wrap.role,
        .wrapped = wrap.wrapped,
        .holder = in.holder,
        .added_by = by,
        .added_at = ctx.now_ms,
    });
}

/// The role `user` holds a vault by: one of its roles they hold, and a copy of whose key
/// they have for `key` (any of theirs when empty). Null when they hold it by none.
pub fn held_by_role(
    ctx: *Ctx,
    user: []const u8,
    key: []const u8,
    vault: []const u8,
    instance: []const u8,
) Error!?store.role_keys.VaultRole {
    std.debug.assert(user.len > 0);
    std.debug.assert(vault.len > 0);

    for (try store.role_keys.vault_roles(ctx.db, ctx.arena, vault, instance)) |found| {
        if (!holds(ctx, found.role)) {
            continue;
        }

        if (try store.role_keys.wrapped_for(ctx.db, ctx.arena, found.role, user, key) != null) {
            return found;
        }
    }

    return null;
}

/// The roles a vault's key is wrapped for, by name.
pub fn roles_of(ctx: *Ctx, vault: []const u8, instance: []const u8) Error![]const []const u8 {
    std.debug.assert(vault.len > 0);
    std.debug.assert(instance.len > 0);

    const found = try store.role_keys.vault_roles(ctx.db, ctx.arena, vault, instance);
    const names = try ctx.arena.alloc([]const u8, found.len);

    for (found, names) |row, *named| {
        named.* = row.role;
    }

    return names;
}

/// A role's label as people read it (`Recruiter`); its name when it has none.
pub fn label_of(ctx: *const Ctx, role_name: []const u8) Error![]const u8 {
    std.debug.assert(role_name.len > 0);

    const found = try store.roles.get(ctx.db, ctx.arena, role_name) orelse return role_name;

    return found.label;
}

/// Whether any end-to-end vault on the site names a role.
pub fn any(ctx: *const Ctx) Error!bool {
    std.debug.assert(ctx.now_ms >= 0);

    return (try all_roles(ctx)).len > 0;
}

/// Every role an end-to-end vault on the site names, once each.
fn all_roles(ctx: *const Ctx) Error![]const []const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    return store.role_keys.named(ctx.db, ctx.arena);
}

/// Whether the caller holds `role_name`; administrators hold every role's key.
pub fn holds(ctx: *const Ctx, role_name: []const u8) bool {
    std.debug.assert(role_name.len > 0);

    const held = ctx.caller.roles() orelse return false;

    return listed(held, role_name) or listed(held, model.role.admin);
}

/// Whether the account `user` holds `role_name`, or is an administrator.
fn account_holds(ctx: *Ctx, user: []const u8, role_name: []const u8) Error!bool {
    std.debug.assert(user.len > 0);
    std.debug.assert(role_name.len > 0);

    const held = try store.user_roles.of(ctx.db, ctx.arena, user);

    return listed(held, role_name) or listed(held, model.role.admin);
}

fn listed(names: []const []const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);
    std.debug.assert(names.len <= 1024);

    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) {
            return true;
        }
    }

    return false;
}

fn hex(text: []const u8) bool {
    std.debug.assert(text.len <= holder_len);

    for (text) |byte| {
        if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) {
            return false;
        }
    }

    return true;
}

pub const RoleVaults = struct {
    pub const shape = public.RoleVaults;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const open = shape.open;
    pub const example_signed_in = shape.example_signed_in;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(store.role_keys.rotated_max > 0);

        const user = try people.person(ctx);

        if (!people.sized(in.role) or in.limit == 0 or in.limit > store.role_keys.rotated_max) {
            return error.Invalid;
        }

        try check_holder(ctx, in.role, user);

        const key = try store.role_keys.key_of(ctx.db, ctx.arena, in.role) orelse {
            return error.NotFound;
        };
        const rows = try store.role_keys.role_vaults(ctx.db, ctx.arena, in.role, in.limit);
        const vaults = try ctx.arena.alloc(public.RoleVault, rows.len);

        for (rows, vaults) |row, *item| {
            item.* = .{
                .vault = row.vault,
                .instance = row.instance,
                .wrapped = row.wrapped,
            };
        }

        const keys = try store.role_keys.holder_keys(ctx.db, ctx.arena, in.role);
        const holders = try ctx.arena.alloc(public.PublicKey, keys.len);

        for (keys, holders) |one, *item| {
            item.* = .{
                .user = one.user_id,
                .key = one.key_id,
                .public_key = one.public_key,
            };
        }

        return .{
            .vaults = vaults,
            .holders = holders,
            .left = try store.role_keys.role_vault_count(ctx.db, in.role),
            .next_public_key = key.next_public_key,
        };
    }
};

pub const RotateRole = struct {
    pub const shape = public.RotateRole;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const open = shape.open;
    pub const example_signed_in = shape.example_signed_in;
    pub const secret = shape.secret;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const user = try people.person(ctx);
        const sized = people.sized(in.role) and people.sized(in.public_key) and
            in.copies.len <= store.role_keys.waiting_max and
            in.vaults.len <= store.role_keys.rotated_max;

        if (!sized) {
            return error.Invalid;
        }

        try check_holder(ctx, in.role, user);

        const key = try store.role_keys.key_of(ctx.db, ctx.arena, in.role) orelse {
            return error.NotFound;
        };

        // The first step names the new key and gives its copies; every later one carries on
        // with that key, whoever's browser takes it.
        if (key.next_public_key.len == 0) {
            if (in.copies.len == 0) {
                return error.Invalid;
            }

            try store.role_keys.start_next(ctx.db, in.role, in.public_key);
            try next_copies(ctx, in.role, in.copies, user);
        } else if (!std.mem.eql(u8, key.next_public_key, in.public_key)) {
            return error.Conflict;
        } else if (in.copies.len > 0) {
            try next_copies(ctx, in.role, in.copies, user);
        }

        for (in.vaults) |sealed| {
            const given = people.sized(sealed.vault) and people.sized(sealed.instance) and
                people.sized(sealed.wrapped);

            if (!given) {
                return error.Invalid;
            }

            const known = try store.role_keys.seal_next(
                ctx.db,
                sealed.vault,
                sealed.instance,
                in.role,
                sealed.wrapped,
            );

            if (!known) {
                return error.Invalid;
            }
        }

        const left = try store.role_keys.role_vault_count(ctx.db, in.role);

        // The last vault sealed: the new key takes over in this same write.
        if (left == 0) {
            try store.role_keys.finish_next(ctx.db, in.role);
        }

        return .{
            .sealed = @intCast(in.vaults.len),
            .left = left,
            .done = left == 0,
        };
    }
};

/// The next key's copies, each for a key of someone holding the role now.
fn next_copies(
    ctx: *Ctx,
    role_name: []const u8,
    copies: []const public.Wrap,
    by: []const u8,
) Error!void {
    std.debug.assert(role_name.len > 0);
    std.debug.assert(by.len > 0);

    for (copies) |copy| {
        const given = people.sized(copy.user) and people.sized(copy.key) and
            people.sized(copy.wrapped);

        if (!given or !try account_holds(ctx, copy.user, role_name)) {
            return error.Invalid;
        }

        _ = try store.person_keys.one(ctx.db, ctx.arena, copy.user, copy.key) orelse {
            return error.Invalid;
        };

        try store.role_keys.hold_next(ctx.db, .{
            .role = role_name,
            .user_id = copy.user,
            .key_id = copy.key,
            .wrapped = copy.wrapped,
            .by = by,
            .at = ctx.now_ms,
        });
    }
}

/// Someone holding the role now and a copy of its key, or refused.
fn check_holder(ctx: *Ctx, role_name: []const u8, user: []const u8) Error!void {
    std.debug.assert(role_name.len > 0);
    std.debug.assert(user.len > 0);

    if (!holds(ctx, role_name)) {
        return error.Denied;
    }

    _ = try store.role_keys.wrapped_for(ctx.db, ctx.arena, role_name, user, "") orelse {
        return error.Denied;
    };
}
