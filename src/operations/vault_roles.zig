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
            const wrapped = try store.role_keys.wrapped_for(ctx.db, ctx.arena, role_name, user);

            try keys.append(ctx.arena, .{
                .role = role_name,
                .public_key = if (key) |found| found.public_key else "",
                .wrapped = wrapped orelse "",
                .holds = holds(ctx, role_name),
                .orphaned = key != null and try store.role_keys.copies(ctx.db, role_name) == 0,
            });

            // Only one holding a copy can give it on.
            if (wrapped == null) {
                continue;
            }

            for (try store.role_keys.waiting(ctx.db, ctx.arena, role_name)) |next| {
                try waiting.append(ctx.arena, .{
                    .role = role_name,
                    .user = next.user_id,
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

        // Wrapped for the maker's own key: they must have one.
        _ = try store.person_keys.of(ctx.db, ctx.arena, user) orelse return error.Invalid;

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

        try store.role_keys.hold(ctx.db, in.role, user, in.wrapped, user, ctx.now_ms);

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
        _ = try store.role_keys.wrapped_for(ctx.db, ctx.arena, in.role, user) orelse {
            return error.Denied;
        };

        for (in.wraps) |wrap| {
            if (!people.sized(wrap.user) or !people.sized(wrap.wrapped)) {
                return error.Invalid;
            }

            // A copy goes to someone holding the role, wrapped for the key they made.
            if (!try account_holds(ctx, wrap.user, in.role)) {
                return error.Denied;
            }

            _ = try store.person_keys.of(ctx.db, ctx.arena, wrap.user) orelse {
                return error.Invalid;
            };

            try store.role_keys.hold(ctx.db, in.role, wrap.user, wrap.wrapped, user, ctx.now_ms);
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

/// The role `user` holds a vault by, when they are no member: one of its roles they hold,
/// and a copy of whose key they have. Null when they hold it by none.
pub fn held_by_role(
    ctx: *Ctx,
    user: []const u8,
    vault: []const u8,
    instance: []const u8,
) Error!?store.role_keys.VaultRole {
    std.debug.assert(user.len > 0);
    std.debug.assert(vault.len > 0);

    for (try store.role_keys.vault_roles(ctx.db, ctx.arena, vault, instance)) |found| {
        if (!holds(ctx, found.role)) {
            continue;
        }

        if (try store.role_keys.wrapped_for(ctx.db, ctx.arena, found.role, user) != null) {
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
