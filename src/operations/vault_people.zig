//! End-to-end vaults' people (`vault.*`): each person's key pair and who holds each vault a
//! plugin opened. Publr keeps what browsers send, checked for size only: a public key, a
//! locked private key, a key wrapped for someone. It never opens any of them.
const std = @import("std");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const public = @import("../publr/operations/vault.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const namespace = public.namespace;

/// The longest public key, locked key, passkey id, salt or wrapped key taken, base64.
const text_len_max: u32 = 2048;
const people_max: u32 = store.vault_members.members_max;

const roles = @import("vault_roles.zig");

pub const operations = [_]type{
    MyKey,
    SetMyKey,
    PublicKeys,
    Members,
    LetIn,
    RemoveMember,
    List,
    roles.RoleKeys,
    roles.SetRoleKey,
    roles.LetInRole,
    roles.RoleVaults,
    roles.RotateRole,
    ForgetMyKey,
};

pub const MyKey = struct {
    pub const shape = public.MyKey;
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
        std.debug.assert(@sizeOf(In) == 0);
        _ = in;

        const kept = try store.person_keys.of(ctx.db, ctx.arena, try person(ctx));

        return .{
            .keys = try public_keys_of(ctx, kept),
        };
    }
};

pub const SetMyKey = struct {
    pub const shape = public.SetMyKey;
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

        const user = try person(ctx);
        const given = [_][]const u8{ in.public_key, in.locked, in.credential, in.salt };

        for (given) |text| {
            if (!sized(text)) {
                return error.Invalid;
            }
        }

        const key = try key_id_of(ctx, in.public_key);
        const kept = try store.person_keys.of(ctx.db, ctx.arena, user);

        // Past the most browsers one person keeps keys for, the oldest is forgotten, with
        // every vault's and role's key wrapped for it.
        if (kept.len >= store.person_keys.keys_max and !has_key(kept, key)) {
            const oldest = kept[0].key_id;

            _ = try store.vault_members.drop_key(ctx.db, user, oldest);
            _ = try store.role_keys.drop_key(ctx.db, user, oldest);
            try store.person_keys.forget(ctx.db, user, oldest);
        }

        try store.person_keys.put(ctx.db, .{
            .user_id = user,
            .key_id = key,
            .public_key = in.public_key,
            .locked = in.locked,
            .credential = in.credential,
            .salt = in.salt,
            .created_at = ctx.now_ms,
        });

        return .{
            .key = key,
        };
    }
};

pub const ForgetMyKey = struct {
    pub const shape = public.ForgetMyKey;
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

        const user = try person(ctx);

        if (!sized(in.key) or in.key.len > key_len) {
            return error.Invalid;
        }

        _ = try store.person_keys.one(ctx.db, ctx.arena, user, in.key) orelse {
            return .{
                .forgotten = false,
            };
        };

        // What was wrapped for the browser goes with its key: nothing opens for it again.
        _ = try store.vault_members.drop_key(ctx.db, user, in.key);
        _ = try store.role_keys.drop_key(ctx.db, user, in.key);
        try store.person_keys.forget(ctx.db, user, in.key);

        return .{
            .forgotten = true,
        };
    }
};

pub const PublicKeys = struct {
    pub const shape = public.PublicKeys;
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
        std.debug.assert(people_max > 0);

        _ = try person(ctx);

        if (in.users.len > people_max) {
            return error.Invalid;
        }

        var keys: std.ArrayList(public.PublicKey) = .empty;

        for (in.users) |user| {
            if (!sized(user)) {
                return error.Invalid;
            }

            const kept = try store.person_keys.of(ctx.db, ctx.arena, user);

            try keys.appendSlice(ctx.arena, try public_keys_of(ctx, kept));
        }

        return .{
            .keys = keys.items,
        };
    }
};

pub const Members = struct {
    pub const shape = public.Members;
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

        const user = try person(ctx);

        _ = try check_vault(ctx, in.vault, in.instance);

        if (in.key.len > key_len) {
            return error.Invalid;
        }

        const members = try store.vault_members.of(ctx.db, ctx.arena, in.vault, in.instance);
        const member = mine(members, user, "") != null;
        const own = mine(members, user, in.key);
        // Held through a role they hold a copy of the key of, or by none of their keys.
        const by_role = if (own == null)
            try roles.held_by_role(ctx, user, in.key, in.vault, in.instance)
        else
            null;

        if (!member and by_role == null) {
            return error.NotFound;
        }

        return .{
            .members = try listed_people(ctx, members),
            .wrapped = if (own) |found| found.wrapped else "",
            .role = if (by_role) |found| found.role else "",
            .role_wrapped = if (by_role) |found| found.wrapped else "",
            .waiting = try waiting_keys(ctx, members),
        };
    }
};

pub const LetIn = struct {
    pub const shape = public.LetIn;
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

        const user = try person(ctx);
        const vault = try check_vault(ctx, in.vault, in.instance);

        if (in.wraps.len == 0 or in.wraps.len > people_max) {
            return error.Invalid;
        }

        const members = try store.vault_members.of(ctx.db, ctx.arena, in.vault, in.instance);
        const opening = members.len == 0;

        // Only a member lets anyone in (one holding it by a role too); the first one in
        // opens it, themselves included.
        if (opening and !wraps_include(in.wraps, user)) {
            return error.Invalid;
        }

        const holds = !opening and (mine(members, user, "") != null or
            try roles.held_by_role(ctx, user, "", in.vault, in.instance) != null);

        if (!opening and !holds) {
            return error.Denied;
        }

        for (in.wraps) |wrap| {
            if (wrap.role.len > 0) {
                try roles.let_in_role(ctx, vault, in, wrap, user);
                continue;
            }

            if (!sized(wrap.user) or !sized(wrap.wrapped) or !sized(wrap.key)) {
                return error.Invalid;
            }

            // A key is wrapped for one of their public keys: one they have.
            _ = try store.person_keys.one(ctx.db, ctx.arena, wrap.user, wrap.key) orelse {
                return error.Invalid;
            };

            try store.vault_members.put(ctx.db, in.vault, in.instance, .{
                .user_id = wrap.user,
                .key_id = wrap.key,
                .wrapped = wrap.wrapped,
                .added_by = user,
                .added_at = ctx.now_ms,
            });
        }

        const now = try store.vault_members.of(ctx.db, ctx.arena, in.vault, in.instance);

        return .{
            .members = @intCast((try listed_people(ctx, now)).len),
        };
    }
};

pub const RemoveMember = struct {
    pub const shape = public.RemoveMember;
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

        const user = try person(ctx);

        _ = try check_vault(ctx, in.vault, in.instance);

        if (!sized(in.user)) {
            return error.Invalid;
        }

        const members = try store.vault_members.of(ctx.db, ctx.arena, in.vault, in.instance);

        if (mine(members, user, "") == null) {
            return error.NotFound;
        }

        return .{
            .removed = try store.vault_members.remove(ctx.db, in.vault, in.instance, in.user),
        };
    }
};

/// The caller's account: these are each person's own.
pub fn person(ctx: *const Ctx) Error![]const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    const user = ctx.caller.user_id() orelse return error.Denied;

    std.debug.assert(user.len > 0);

    return user;
}

pub fn sized(text: []const u8) bool {
    std.debug.assert(text_len_max > 0);

    return text.len > 0 and text.len <= text_len_max;
}

/// The member's row for one of their keys (`key`), or for any when `key` is empty.
fn mine(
    members: []const store.vault_members.Member,
    user: []const u8,
    key: []const u8,
) ?store.vault_members.Member {
    std.debug.assert(user.len > 0);
    std.debug.assert(members.len <= people_max);

    for (members) |member| {
        const same_key = key.len == 0 or std.mem.eql(u8, member.key_id, key);

        if (std.mem.eql(u8, member.user_id, user) and same_key) {
            return member;
        }
    }

    return null;
}

fn wraps_include(wraps: []const public.Wrap, user: []const u8) bool {
    std.debug.assert(user.len > 0);
    std.debug.assert(wraps.len <= people_max);

    for (wraps) |wrap| {
        if (std.mem.eql(u8, wrap.user, user)) {
            return true;
        }
    }

    return false;
}

/// A vault some type's records are sealed in end to end, and an instance named sanely: the
/// vault as the type declares it.
pub fn check_vault(ctx: *Ctx, vault: []const u8, instance: []const u8) Error!Vault {
    std.debug.assert(ctx.now_ms >= 0);

    if (!sized(vault) or !sized(instance) or instance.len > 128) {
        return error.Invalid;
    }

    for (try store.content_types.list(ctx.db, ctx.arena)) |row| {
        const in = row.def.vault orelse continue;

        if (in.encrypted == .end_to_end and std.mem.eql(u8, in.name, vault)) {
            return in;
        }
    }

    return error.NotFound;
}

const Vault = @import("../publr/model/vault.zig").Vault;

pub const List = struct {
    pub const shape = public.List;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(people_max > 0);

        if (in.limit == 0 or in.limit > 200 or in.instance.len > text_len_max) {
            return error.Invalid;
        }

        const rows = if (in.instance.len > 0)
            try store.vault_members.of_instance(ctx.db, ctx.arena, in.instance)
        else
            try store.vault_members.page(ctx.db, ctx.arena, in.offset, in.limit);
        var listed: std.ArrayList(public.Listed) = .empty;
        var holders: std.ArrayList(public.Holder) = .empty;

        for (rows, 0..) |row, index| {
            try holders.append(ctx.arena, .{
                .user = row.user_id,
                .name = try name_of(ctx, row.user_id),
                .added_at = row.added_at,
                .added_by = try name_of(ctx, row.added_by),
            });

            const next = if (index + 1 < rows.len) rows[index + 1] else null;
            const same = next != null and std.mem.eql(u8, next.?.vault, row.vault) and
                std.mem.eql(u8, next.?.instance, row.instance);

            if (!same) {
                try listed.append(ctx.arena, try listed_of(ctx, row, holders.items));
                holders = .empty;
            }
        }

        return .{
            .vaults = listed.items,
            .total = if (in.instance.len > 0)
                @intCast(listed.items.len)
            else
                try store.vault_members.count(ctx.db, ctx.arena),
        };
    }
};

fn listed_of(
    ctx: *Ctx,
    row: store.vault_members.Held,
    holders: []const public.Holder,
) Error!public.Listed {
    std.debug.assert(holders.len > 0);
    std.debug.assert(row.instance.len > 0);

    const record = try store.records.get(ctx.db, ctx.arena, row.instance);

    return .{
        .vault = row.vault,
        .instance = row.instance,
        .record = if (record) |found| found.id else "",
        .record_type = if (record) |found| found.type else "",
        .record_title = if (record) |found| found.title else "",
        .holders = holders,
        .roles = try roles.roles_of(ctx, row.vault, row.instance),
    };
}

/// A person's name; their id when the account is gone.
fn name_of(ctx: *Ctx, user: []const u8) Error![]const u8 {
    std.debug.assert(user.len > 0);

    const found = try store.users.find_by_id(ctx.db, ctx.arena, user) orelse return user;

    return found.user.display_name;
}

/// A key's id, length in hex: the first 16 bytes of its SHA-256.
pub const key_len: u32 = 32;

/// The id of a public key: the first 16 bytes of the SHA-256 of its base64 text, hex, as
/// every browser works it out.
pub fn key_id_of(ctx: *Ctx, public_key: []const u8) Error![]const u8 {
    std.debug.assert(public_key.len > 0);
    std.debug.assert(key_len == 32);

    var digest: [32]u8 = undefined;

    std.crypto.hash.sha2.Sha256.hash(public_key, &digest, .{});

    const hex = std.fmt.bytesToHex(digest[0..16].*, .lower);

    return ctx.arena.dupe(u8, &hex);
}

fn has_key(kept: []const store.person_keys.Key, key: []const u8) bool {
    std.debug.assert(key.len == key_len);

    for (kept) |one| {
        if (std.mem.eql(u8, one.key_id, key)) {
            return true;
        }
    }

    return false;
}

fn public_keys_of(ctx: *Ctx, kept: []const store.person_keys.Key) Error![]const public.PublicKey {
    std.debug.assert(kept.len <= store.person_keys.keys_max);

    const out = try ctx.arena.alloc(public.PublicKey, kept.len);

    for (kept, out) |one, *item| {
        item.* = .{
            .user = one.user_id,
            .key = one.key_id,
            .public_key = one.public_key,
        };
    }

    return out;
}

/// The vault's members, each once, by when they were first let in.
fn listed_people(
    ctx: *Ctx,
    members: []const store.vault_members.Member,
) Error![]const public.Member {
    std.debug.assert(members.len <= people_max);

    var listed: std.ArrayList(public.Member) = .empty;

    for (members) |member| {
        const seen = for (listed.items) |item| {
            if (std.mem.eql(u8, item.user, member.user_id)) break true;
        } else false;

        if (!seen) {
            try listed.append(ctx.arena, .{
                .user = member.user_id,
                .added_at = member.added_at,
            });
        }
    }

    return listed.items;
}

/// The members' keys the vault is not wrapped for yet: their other browsers.
fn waiting_keys(
    ctx: *Ctx,
    members: []const store.vault_members.Member,
) Error![]const public.PublicKey {
    std.debug.assert(members.len <= people_max);

    var waiting: std.ArrayList(public.PublicKey) = .empty;

    for (try listed_people(ctx, members)) |member| {
        for (try store.person_keys.of(ctx.db, ctx.arena, member.user)) |key| {
            if (mine(members, member.user, key.key_id) == null) {
                try waiting.append(ctx.arena, .{
                    .user = key.user_id,
                    .key = key.key_id,
                    .public_key = key.public_key,
                });
            }
        }
    }

    return waiting.items;
}
