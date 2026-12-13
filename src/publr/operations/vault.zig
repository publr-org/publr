//! End-to-end vaults' people: each person's key pair, and who holds each vault a plugin
//! opened (a chat's conversation). Publr keeps only public keys and keys locked or wrapped
//! on people's own devices: it never opens any of them.
const operation = @import("../operation.zig");

pub const namespace: operation.Namespace = .{
    .name = "vault",
    .label = "Vaults",
    .area = .system,
    .summary = "Your key for end-to-end vaults, and who holds each one",
    .details =
    \\An end-to-end vault opens only on its members' own devices: the browser seals what goes
    \\in and opens what comes out. Each person has a key pair, made in their browser: the
    \\public half is kept in clear so others can let them in, the private half stays in
    \\their browser (or, where a browser can, locked with their passkey). A vault a plugin
    \\opens for something (a chat's conversation) has a key of its own, wrapped for each
    \\member's public key; only a member lets someone else in, from their device, since
    \\only they can unwrap it.
    ,
};

/// One key wrapped for one person's key, or for one role.
pub const Wrap = struct {
    /// The member's account; empty for a role
    user: []const u8 = "",
    /// Which of their keys (one per browser) it is wrapped for, by id; empty for a role
    key: []const u8 = "",
    /// The role, one the vault names; empty for a person
    role: []const u8 = "",
    /// The vault's key wrapped for their public key, or the role's, base64
    wrapped: []const u8,
};

/// One of a person's public keys (they have one per browser).
pub const PublicKey = struct {
    /// Their account
    user: []const u8,
    /// The key's id: the first 16 bytes of the public key's SHA-256, hex
    key: []const u8,
    /// The public key, base64
    public_key: []const u8,
};

/// One member of a vault.
pub const Member = struct {
    /// Their account
    user: []const u8,
    /// When they were let in, in milliseconds
    added_at: i64,
};

pub const MyKey = struct {
    pub const name = "vault.my_key";
    pub const description = "Read your own keys for end-to-end vaults";
    pub const details =
        \\Any signed-in account, for itself: its public keys, one per browser it uses (each
        \\address a browser keeps apart counts, so the admin and the site are two). The private
        \\half of each stays in its browser. Empty when it has made none.
    ;
    pub const kind: operation.Kind = .read;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {};
    pub const Out = struct {
        keys: []const PublicKey = &.{},
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .keys = &.{.{
            .user = "0190a1b2c3d40001a1b2c3d4",
            .key = "5f1c0a9e2b7d4c3a8e6f1b2c3d4e5f60",
            .public_key = "BEx3…",
        }},
    };
    pub const field_docs: operation.Docs(In) = .{};
    pub const output_docs: operation.Docs(Out) = .{
        .keys = "Your keys, oldest first",
    };
};

pub const SetMyKey = struct {
    pub const name = "vault.set_my_key";
    pub const description = "Keep the key your browser made for end-to-end vaults";
    pub const details =
        \\Any signed-in account, for itself: the key pair a browser made, kept beside the keys
        \\of its other browsers; the private half stays in that browser (`this-browser`). The
        \\vaults the person holds are opened for the new key by the next member's browser that
        \\opens them, theirs included. Past 32 browsers, the oldest key is forgotten.
    ;
    pub const kind: operation.Kind = .write;
    pub const open = true;
    pub const example_signed_in = true;
    pub const secret = .{ "public_key", "locked", "credential" };
    pub const In = struct {
        public_key: []const u8,
        locked: []const u8 = "this-browser",
        credential: []const u8 = "this-browser",
        salt: []const u8 = "this-browser",
    };
    pub const Out = struct {
        key: []const u8,
    };
    pub const example: In = .{
        .public_key = "BEx3…",
    };
    pub const example_out: Out = .{
        .key = "5f1c0a9e2b7d4c3a8e6f1b2c3d4e5f60",
    };
    pub const field_docs: operation.Docs(In) = .{
        .public_key = "The public key, base64 (an uncompressed P-256 point)",
        .locked = "Where the private key is: `this-browser`",
        .credential = "`this-browser`",
        .salt = "`this-browser`",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .key = "The key's id: the first 16 bytes of the public key's SHA-256, hex",
    };
};

pub const PublicKeys = struct {
    pub const name = "vault.public_keys";
    pub const description = "Read people's public keys, to let them into a vault";
    pub const details =
        \\Any signed-in account: every key of each person, one per browser they use. People who
        \\have made no key are left out: they cannot be let in until they do.
    ;
    pub const kind: operation.Kind = .read;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        users: []const []const u8,
    };
    pub const Out = struct {
        keys: []const PublicKey,
    };
    pub const example: In = .{
        .users = &.{"0190a1b2c3d40001a1b2c3d4"},
    };
    pub const example_out: Out = .{
        .keys = &.{.{
            .user = "0190a1b2c3d40001a1b2c3d4",
            .key = "5f1c0a9e2b7d4c3a8e6f1b2c3d4e5f60",
            .public_key = "BEx3…",
        }},
    };
    pub const field_docs: operation.Docs(In) = .{
        .users = "The accounts, at most 200",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .keys = "Each one's public key",
    };
};

pub const Members = struct {
    pub const name = "vault.members";
    pub const description = "Read who holds a vault, and your key to it";
    pub const details =
        \\Members only: who holds the vault a plugin opened for `instance`, the vault's key
        \\wrapped for your browser's key (`key`), and its members' keys it is not wrapped for
        \\yet, for your browser to let in. Anyone else: `NotFound`.
    ;
    pub const kind: operation.Kind = .read;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        vault: []const u8,
        instance: []const u8,
        key: []const u8 = "",
    };
    pub const Out = struct {
        members: []const Member,
        wrapped: []const u8 = "",
        role: []const u8 = "",
        role_wrapped: []const u8 = "",
        waiting: []const PublicKey = &.{},
    };
    pub const example: In = .{
        .vault = "chat.conversations",
        .instance = "0190a1b2c3d40002a1b2c3d4",
    };
    pub const example_out: Out = .{
        .members = &.{.{
            .user = "0190a1b2c3d40001a1b2c3d4",
            .added_at = 1767225600000,
        }},
        .wrapped = "BBq9…",
    };
    pub const field_docs: operation.Docs(In) = .{
        .vault = "The vault, `<plugin>.<name>`, end to end",
        .instance = "What the plugin opened it for (a conversation's id)",
        .key = "Your browser's key, by id; empty for whichever of yours it is wrapped for",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .waiting = "Members' keys it is not wrapped for yet, for your browser to let in",
        .members = "Who holds it, first let in first",
        .wrapped = "Its key wrapped for your public key, base64; empty when you hold it " ++
            "by a role",
        .role = "The role you hold it by, when you are no member yourself",
        .role_wrapped = "Its key wrapped for that role's public key, base64",
    };
};

pub const LetIn = struct {
    pub const name = "vault.let_in";
    pub const description = "Let people into a vault, its key wrapped for each of them";
    pub const details =
        \\A member lets others in: their browser unwrapped the vault's key and wrapped it for
        \\each one's public key, and for each role the vault names (`role` in place of
        \\`user`). The first one in makes the vault, with themselves among those let in, and
        \\gives `holder`, the fingerprint of its key, which finds the vault from what it
        \\sealed. Anyone else, or a vault that is not end to end: refused.
    ;
    pub const kind: operation.Kind = .write;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        vault: []const u8,
        instance: []const u8,
        wraps: []const Wrap,
        holder: []const u8 = "",
    };
    pub const Out = struct {
        members: u32,
    };
    pub const example: In = .{
        .vault = "chat.conversations",
        .instance = "0190a1b2c3d40002a1b2c3d4",
        .wraps = &.{.{
            .user = "0190a1b2c3d40001a1b2c3d4",
            .key = "5f1c0a9e2b7d4c3a8e6f1b2c3d4e5f60",
            .wrapped = "BBq9…",
        }},
    };
    pub const example_out: Out = .{
        .members = 2,
    };
    pub const field_docs: operation.Docs(In) = .{
        .vault = "The vault, `<plugin>.<name>`, end to end",
        .instance = "What the plugin opened it for (a conversation's id)",
        .wraps = "Each one let in, with the key wrapped for them; at most 200",
        .holder = "The vault key's fingerprint (the first 16 bytes of its SHA-256), hex",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .members = "How many hold it now",
    };
};

pub const RemoveMember = struct {
    pub const name = "vault.remove_member";
    pub const description = "Take someone out of a vault, or leave it";
    pub const details =
        \\A member takes another out, or themselves. What they opened before, they may have
        \\kept; from now on they get no key to it.
    ;
    pub const kind: operation.Kind = .write;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        vault: []const u8,
        instance: []const u8,
        user: []const u8,
    };
    pub const Out = struct {
        removed: bool,
    };
    pub const example: In = .{
        .vault = "chat.conversations",
        .instance = "0190a1b2c3d40002a1b2c3d4",
        .user = "0190a1b2c3d40001a1b2c3d4",
    };
    pub const example_out: Out = .{
        .removed = true,
    };
    pub const field_docs: operation.Docs(In) = .{
        .vault = "The vault, `<plugin>.<name>`, end to end",
        .instance = "What the plugin opened it for (a conversation's id)",
        .user = "The member to take out",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .removed = "Whether they held it",
    };
};

/// Someone holding a vault, by name.
pub const Holder = struct {
    /// Their account
    user: []const u8,
    /// Their name
    name: []const u8,
    /// When they were let in, in milliseconds
    added_at: i64,
    /// Who let them in, by name; their own when they opened it
    added_by: []const u8,
};

/// One vault opened for something, as an administrator sees it: who holds it, never what it
/// seals.
pub const Listed = struct {
    /// The kind of vault, `<plugin>.<name>`
    vault: []const u8,
    /// What it was opened for
    instance: []const u8,
    /// The record it was opened for, when it is one: its id, type and title
    record: []const u8 = "",
    record_type: []const u8 = "",
    record_title: []const u8 = "",
    /// Who holds it, first let in first
    holders: []const Holder,
    /// The roles holding it besides
    roles: []const []const u8 = &.{},
};

pub const List = struct {
    pub const name = "vault.list";
    pub const description = "List the end-to-end vaults and who holds each";
    pub const details =
        \\Administrators: every vault a plugin opened for something (a chat), the record it was
        \\opened for, and who holds its key, since when and let in by whom. Never what is
        \\sealed in it: nobody here can open that. `instance` narrows it to one vault.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        offset: u32 = 0,
        limit: u32 = 50,
        instance: []const u8 = "",
    };
    pub const Out = struct {
        vaults: []const Listed,
        total: u32,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .vaults = &.{.{
            .vault = "chat.conversations",
            .instance = "0190a1b2c3d40002a1b2c3d4",
            .record = "0190a1b2c3d40002a1b2c3d4",
            .record_type = "chat.chat",
            .record_title = "Ann and Ben",
            .holders = &.{.{
                .user = "0190a1b2c3d40001a1b2c3d4",
                .name = "Ann",
                .added_at = 1767225600000,
                .added_by = "Ann",
            }},
        }},
        .total = 1,
    };
    pub const field_docs: operation.Docs(In) = .{
        .offset = "How many vaults to skip",
        .limit = "How many to list, at most 200",
        .instance = "Only the vault opened for this; empty for every vault",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .vaults = "Each vault, by kind and then by what it was opened for",
        .total = "How many vaults have members",
    };
};

/// A role's key, as someone who may hold it sees it.
pub const RoleKey = struct {
    /// The role
    role: []const u8,
    /// Its public key, base64; empty until someone holding it makes one
    public_key: []const u8 = "",
    /// Its private key wrapped for your public key, base64; empty when you hold no copy
    wrapped: []const u8 = "",
    /// Whether you hold the role (administrators hold every one)
    holds: bool = false,
    /// Whether nobody holds a copy of its key any more: the next holder makes a new one
    orphaned: bool = false,
    /// Whether someone holding a copy no longer holds the role: a holder's browser gives the
    /// role a new key and seals its vaults again (`vault.rotate_role`)
    rotate: bool = false,
    /// Whether a new key is on its way, some vaults sealed for it: a holder's browser seals
    /// the rest (`vault.role_vaults`, `vault.rotate_role`)
    rotating: bool = false,
};

/// One key of someone holding a role that has no copy of its key yet.
pub const Waiting = struct {
    /// The role
    role: []const u8,
    /// Their account
    user: []const u8,
    /// Which of their keys, by id
    key: []const u8,
    /// Their public key, base64
    public_key: []const u8,
};

pub const RoleKeys = struct {
    pub const name = "vault.role_keys";
    pub const description = "Read the keys of the roles holding end-to-end vaults";
    pub const details =
        \\Any signed-in account: each role a vault names (or those `vault` names), its public
        \\key, so a browser seals a vault's key for it, and the role's private key wrapped for
        \\you when you hold a copy. For each role you hold a copy of: who holds the role
        \\(administrators too) and has a key, but no copy yet, for your browser to let in.
    ;
    pub const kind: operation.Kind = .read;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        vault: []const u8 = "",
        key: []const u8 = "",
    };
    pub const Out = struct {
        roles: []const RoleKey,
        waiting: []const Waiting,
    };
    pub const example: In = .{
        .vault = "recruiting.applications",
    };
    pub const example_out: Out = .{
        .roles = &.{.{
            .role = "recruiting_recruiter",
            .public_key = "BEx3…",
            .wrapped = "BBq9…",
            .holds = true,
        }},
        .waiting = &.{},
    };
    pub const field_docs: operation.Docs(In) = .{
        .vault = "Only the roles this vault names, `<plugin>.<name>`; empty for every vault's",
        .key = "Your browser's key, by id: the copies wrapped for it",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .roles = "Each role and its key",
        .waiting = "Who to give a copy of a role's key next",
    };
};

pub const SetRoleKey = struct {
    pub const name = "vault.set_role_key";
    pub const description = "Make a role's key for end-to-end vaults";
    pub const details =
        \\Someone holding a role a vault names, the first time: the key pair their browser made
        \\for the role, its private key wrapped for their own public key. A role has one key:
        \\a second is a conflict, unless nobody holds a copy of the first any more; then the
        \\new one is used for every vault sealed for the role since.
    ;
    pub const kind: operation.Kind = .write;
    pub const open = true;
    pub const example_signed_in = true;
    pub const secret = .{ "public_key", "wrapped" };
    pub const In = struct {
        role: []const u8,
        public_key: []const u8,
        wrapped: []const u8,
        key: []const u8,
    };
    pub const Out = struct {
        made: bool,
    };
    pub const example: In = .{
        .role = "recruiting_recruiter",
        .public_key = "BEx3…",
        .wrapped = "BBq9…",
        .key = "5f1c0a9e2b7d4c3a8e6f1b2c3d4e5f60",
    };
    pub const example_out: Out = .{
        .made = true,
    };
    pub const field_docs: operation.Docs(In) = .{
        .role = "The role, one an end-to-end vault names",
        .public_key = "The role's public key, base64 (an uncompressed P-256 point)",
        .wrapped = "The role's private key wrapped for your browser's public key, base64",
        .key = "Your browser's key, by id",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .made = "Always true; a role whose key someone holds answers a conflict",
    };
};

pub const LetInRole = struct {
    pub const name = "vault.let_in_role";
    pub const description = "Give people holding a role a copy of its key";
    pub const details =
        \\Someone holding a copy of a role's key gives it to others holding the role
        \\(administrators too), wrapped for each one's public key: from then on they open
        \\every vault the role holds. Anyone else, or someone not holding the role: refused.
    ;
    pub const kind: operation.Kind = .write;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        role: []const u8,
        wraps: []const Wrap,
    };
    pub const Out = struct {
        given: u32,
    };
    pub const example: In = .{
        .role = "recruiting_recruiter",
        .wraps = &.{.{
            .user = "0190a1b2c3d40001a1b2c3d4",
            .key = "5f1c0a9e2b7d4c3a8e6f1b2c3d4e5f60",
            .wrapped = "BBq9…",
        }},
    };
    pub const example_out: Out = .{
        .given = 1,
    };
    pub const field_docs: operation.Docs(In) = .{
        .role = "The role",
        .wraps = "Each person given it, with the role's key wrapped for them; at most 200",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .given = "How many were given a copy",
    };
};

/// A vault's key wrapped for a role.
pub const RoleVault = struct {
    /// The vault, `<plugin>.<name>`
    vault: []const u8,
    /// What it was opened for
    instance: []const u8,
    /// Its key wrapped for the role's public key, base64
    wrapped: []const u8,
};

pub const RoleVaults = struct {
    pub const name = "vault.role_vaults";
    pub const description = "Read the vaults a role holds, to give the role a new key";
    pub const details =
        \\Someone holding the role and a copy of its key, while it needs a new one (`rotate`) or
        \\one is on its way (`rotating`): the next vaults not yet sealed for the new key, each
        \\one's key wrapped for the role, for their browser to seal again; the new key's public
        \\half once one is on its way; and the keys of everyone holding the role now.
    ;
    pub const kind: operation.Kind = .read;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        role: []const u8,
        limit: u32 = 500,
    };
    pub const Out = struct {
        vaults: []const RoleVault,
        holders: []const PublicKey,
        left: u32,
        next_public_key: []const u8 = "",
    };
    pub const example: In = .{
        .role = "recruiting_recruiter",
    };
    pub const example_out: Out = .{
        .vaults = &.{.{
            .vault = "recruiting.applications",
            .instance = "0190a1b2c3d40002a1b2c3d4",
            .wrapped = "BBq9…",
        }},
        .holders = &.{.{
            .user = "0190a1b2c3d40001a1b2c3d4",
            .key = "5f1c0a9e2b7d4c3a8e6f1b2c3d4e5f60",
            .public_key = "BEx3…",
        }},
        .left = 1,
    };
    pub const field_docs: operation.Docs(In) = .{
        .role = "The role",
        .limit = "How many vaults to list, at most 500",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .vaults = "The next vaults to seal for the new key, each one's key wrapped for the role",
        .holders = "Every key of everyone holding the role now (administrators too)",
        .left = "How many vaults are not yet sealed for the new key",
        .next_public_key = "The new key's public half, once one is on its way; empty before",
    };
};

pub const RotateRole = struct {
    pub const name = "vault.rotate_role";
    pub const description = "Give a role a new key, sealing its vaults again in steps";
    pub const details =
        \\Someone holding the role and a copy of its key, once someone no longer holds the role.
        \\The first step gives the new key's public half and its private half wrapped for every
        \\key of everyone holding the role now (`copies`); every step seals up to 500 vaults
        \\for it. Until the last one is sealed, everything opens with the old key; then the new
        \\key replaces it, its copies the old ones, in the same write. Any holder's browser can
        \\carry on what another started.
    ;
    pub const kind: operation.Kind = .write;
    pub const open = true;
    pub const example_signed_in = true;
    pub const secret = .{"public_key"};
    pub const In = struct {
        role: []const u8,
        public_key: []const u8,
        copies: []const Wrap = &.{},
        vaults: []const RoleVault,
    };
    pub const Out = struct {
        sealed: u32,
        left: u32,
        done: bool,
    };
    pub const example: In = .{
        .role = "recruiting_recruiter",
        .public_key = "BEx3…",
        .copies = &.{.{
            .user = "0190a1b2c3d40001a1b2c3d4",
            .key = "5f1c0a9e2b7d4c3a8e6f1b2c3d4e5f60",
            .wrapped = "BBq9…",
        }},
        .vaults = &.{.{
            .vault = "recruiting.applications",
            .instance = "0190a1b2c3d40002a1b2c3d4",
            .wrapped = "BBq9…",
        }},
    };
    pub const example_out: Out = .{
        .sealed = 1,
        .left = 0,
        .done = true,
    };
    pub const field_docs: operation.Docs(In) = .{
        .role = "The role",
        .public_key = "The new public key, base64: the same on every step",
        .copies = "On the first step: the new private key wrapped for each key of everyone " ++
            "holding the role",
        .vaults = "Up to 500 vaults, each one's key wrapped for the new public key",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .sealed = "How many vaults this step sealed",
        .left = "How many are still to seal",
        .done = "Whether the new key replaced the old one",
    };
};

pub const ForgetMyKey = struct {
    pub const name = "vault.forget_my_key";
    pub const description = "Forget one of your browsers' keys";
    pub const details =
        \\Any signed-in account, for itself: a browser it no longer uses. Every vault's and
        \\role's key wrapped for it goes with it; what that browser opened stays readable in the
        \\person's other browsers. Used again, that browser makes a new key and is let in again.
    ;
    pub const kind: operation.Kind = .write;
    pub const open = true;
    pub const example_signed_in = true;
    pub const In = struct {
        key: []const u8,
    };
    pub const Out = struct {
        forgotten: bool,
    };
    pub const example: In = .{
        .key = "5f1c0a9e2b7d4c3a8e6f1b2c3d4e5f60",
    };
    pub const example_out: Out = .{
        .forgotten = true,
    };
    pub const field_docs: operation.Docs(In) = .{
        .key = "The key, by id (`vault my_key` lists them)",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .forgotten = "Whether it was one of yours",
    };
};
