const std = @import("std");
const public = @import("../publr/model/permission.zig");

/// `call:` and the longest operation name.
pub const key_len_max: u32 = "call:".len + @import("../publr/operation.zig").name_len_max;
pub const sentence_len_max: u32 = 120;
pub const operations_max: u32 = 32;

/// How much a permission can do: low and medium are granted when a plugin is installed,
/// high waits for an administrator.
pub const Tier = public.Tier;

/// What a key's request may name to narrow it: content types, taxonomies, or domains.
pub const Narrowing = enum { none, records, taxonomies, domains, plugins };

pub const Flag = public.Flag;

pub const flag_tiers = [_]Tier{ .medium, .high, .high, .medium };

/// What an administrator sees and grants: a key, a sentence, the tier it starts at, the
/// operations it stands for, what narrows it and the flags it takes.
pub const Permission = struct {
    key: []const u8,
    sentence: []const u8,
    tier: Tier,
    operations: []const []const u8 = &.{},
    narrowing: Narrowing = .none,
    flags: []const Flag = &.{},
    /// The tier when it names nothing: every type, not some.
    wide_tier: ?Tier = null,
    /// Its operations that need `.publish` on: they put things live or take them off.
    publishing: []const []const u8 = &.{},
    /// Its operations that need `.drafts` on: version history holds unpublished text.
    history: []const []const u8 = &.{},
    /// The events it lets a plugin emit beside its own, by prefix: `messaging.` for every
    /// message (`publr.messaging.Email`).
    events: []const []const u8 = &.{},
    /// Its operations carry the plugin's secrets out (`{secret:NAME}`): a plugin declaring
    /// secrets asks for one such key, and they are set under its request.
    sends_secrets: bool = false,
};

/// One permission as asked for or as granted: the key, the flags as booleans, the content
/// types or taxonomies it names (empty: every one), and for `http.fetch` the domains it may
/// reach (empty: none).
pub const Held = struct {
    key: []const u8,
    records: []const []const u8 = &.{},
    taxonomies: []const []const u8 = &.{},
    domains: []const []const u8 = &.{},
    /// `ledger.read`'s: the plugins whose accounts it reads.
    plugins: []const []const u8 = &.{},
    drafts: bool = false,
    private: bool = false,
    internal: bool = false,
    publish: bool = false,

    pub fn flag(held: *const Held, which: Flag) bool {
        std.debug.assert(held.key.len > 0);

        return switch (which) {
            .drafts => held.drafts,
            .private => held.private,
            .internal => held.internal,
            .publish => held.publish,
        };
    }

    pub fn set(held: *Held, which: Flag, on: bool) void {
        std.debug.assert(held.key.len > 0);

        switch (which) {
            .drafts => held.drafts = on,
            .private => held.private = on,
            .internal => held.internal = on,
            .publish => held.publish = on,
        }
    }

    /// The types or taxonomies it names, by what its key narrows.
    pub fn names(held: *const Held) []const []const u8 {
        std.debug.assert(held.key.len > 0);

        return if (held.records.len > 0) held.records else held.taxonomies;
    }
};

/// The tier of `held` under `entry`: the key's, raised by every flag on and by naming
/// nothing where that reaches every type.
pub fn tier_of_held(entry: *const Permission, held: *const Held) Tier {
    std.debug.assert(entry.key.len > 0);
    std.debug.assert(std.mem.eql(u8, entry.key, held.key));

    var tier = entry.tier;

    if (entry.wide_tier) |wide| {
        if (held.names().len == 0 and @backingInt(wide) > @backingInt(tier)) {
            tier = wide;
        }
    }

    for (entry.flags) |which| {
        const raised = flag_tiers[@backingInt(which)];

        if (held.flag(which) and @backingInt(raised) > @backingInt(tier)) {
            tier = raised;
        }
    }

    return tier;
}

/// Granted to every plugin without asking: harmless, and needed to run at all.
pub const always = [_][]const u8{
    "heartbeat.check",      "project.status",            "status.list",
    "internal.create",      "internal.get",              "internal.save",
    "internal.find_one",    "internal.find",             "internal.delete",
    "internal.create_many", "internal.save_many",        "mod.changed",
    "internal.count",       "mod.apply",                 "ai.progress",
    "custom_fields.values", "custom_fields.save_values", "provider.list",
    "money.text",           "money.texts",               "money.main",
    "money.read",           "provider.answers",          "project.time_zone",
    "link.sign",            "link.verify",               "messaging.feedback",
    "messaging.render",     "media.write_part",          "media.make",
    "media.made",           "project.clock",             "project.random",
    "plugin.labels",        "ledger.open",               "ledger.transfer",
    "ledger.hold",          "ledger.post_hold",          "ledger.void_hold",
    "ledger.chain",         "ledger.reverse",            "ledger.convert",
    "ledger.close",         "ledger.reopen",             "ledger.balance",
    "ledger.history",       "ledger.find",               "ledger.totals",
    "ledger.get",           "ledger.accounts",           "ledger.account",
    "internal.sum",         "internal.holds_until",      "secret.digest",
    "access.rule_changed",  "settings.define",           "settings.get",
    "settings.save",        "settings.list",             "settings.remove",
    "apps.list",            "project.languages",         "work.start",
    "work.step",            "work.fail",                 "work.finish",
    "work.current",         "notification.send",         "job.queue",
    "job.dequeue",          "job.result",
};

/// The record operations a plugin reaches on its own content types without asking.
pub const own_records = [_][]const u8{
    "record.get",
    "record.list",
    "record.create",
    "record.create_many",
    "record.save",
    "record.delete",
    "record.publish",
    "record.transition",
    "record.discard_changes",
    "record.purge",
    "snapshot.list",
    "snapshot.get",
    "snapshot.take",
    "record.validate",
    "record.shown",
    "record.query",
    "record.reach",
    "record.transition_many",
    "record.decline_request",
    "record.hold_back",
};

const read_flags = [_]Flag{ .drafts, .private, .internal };
const publish_flag = [_]Flag{.publish};
const private_flag = [_]Flag{.private};

/// Every key a plugin may ask for: the spec's table, each with what narrows it and the flags
/// it takes.
pub const core = [_]Permission{
    .{
        .key = "encryption.decrypt",
        .sentence = "Decrypt sensitive data with a passkey",
        .tier = .high,
        .operations = &.{"encryption.decrypt"},
    },
    .{
        .key = "encryption.encrypt",
        .sentence = "Encrypt sensitive data again",
        .tier = .low,
        .operations = &.{"encryption.encrypt"},
    },
    .{
        .key = "access.read",
        .sentence = "See who your content is open to",
        .tier = .low,
        .narrowing = .records,
        .operations = &.{ "access.list", "access.statuses" },
    },
    .{
        .key = "access.write",
        .sentence = "Choose who can see your content",
        .tier = .medium,
        .wide_tier = .high,
        .narrowing = .records,
        .operations = &.{
            "access.give",
            "access.transition",
            "access.remove",
            "access.reset",
            "access.list",
            "access.statuses",
        },
    },
    .{
        .key = "records.read",
        .sentence = "Read what visitors see on your site",
        .tier = .low,
        .narrowing = .records,
        .flags = &read_flags,
        .operations = &.{
            "record.get",
            "record.list",
            "record.referrers",
            "record.shown",
            "record.query",
            "record.reach",
            "project.impact",
            "snapshot.list",
            "snapshot.get",
        },
        .history = &.{ "snapshot.list", "snapshot.get" },
    },
    .{
        .key = "records.write",
        .sentence = "Create and change content",
        .tier = .medium,
        .wide_tier = .high,
        .narrowing = .records,
        .flags = &publish_flag,
        .operations = &.{
            "record.create",
            "record.create_many",
            "record.save",
            "record.delete",
            "record.discard_changes",
            "record.transition",
            "record.transition_at",
            "record.unschedule",
            "record.run_scheduled",
            "record.reschedule",
            "record.save_version",
            "record.save_into_scheduled",
            "record.publish_version",
            "record.decline_request",
            "snapshot.take",
            "snapshot.restore",
            "record.publish",
            "record.transition_many",
            "record.hold_back",
        },
        .publishing = &.{
            "record.publish",
            "record.create_many",
            "record.transition_many",
            "record.run_scheduled",
            "record.publish_version",
        },
    },
    .{
        .key = "records.destroy",
        .sentence = "Delete content for good, with its history",
        .tier = .high,
        .narrowing = .records,
        .operations = &.{
            "record.purge",
            "term.purge",
            "snapshot.prune",
        },
    },
    .{
        .key = "project.put",
        .sentence = "Read and put anything exactly as another copy of your site keeps it, " ++
            "with its ids",
        .tier = .high,
        .operations = &.{ "project.put", "project.get" },
    },
    .{
        .key = "terms.read",
        .sentence = "Read terms, tags, and folders",
        .tier = .low,
        .narrowing = .taxonomies,
        .flags = &read_flags,
        .operations = &.{
            "taxonomy.get",
            "taxonomy.list",
            "term.get",
            "term.list",
            "term.tree",
        },
    },
    .{
        .key = "terms.write",
        .sentence = "Create and change terms",
        .tier = .medium,
        .narrowing = .taxonomies,
        .flags = &publish_flag,
        .operations = &.{
            "term.create",
            "term.save",
            "term.delete",
            "term.discard_changes",
            "term.transition",
            "term.publish",
        },
        .publishing = &.{"term.publish"},
    },
    .{
        .key = "schema.read",
        .sentence = "Read content type definitions",
        .tier = .low,
        .operations = &.{
            "content_type.get",
            "content_type.list",
            "custom_fields.list",
            "custom_fields.get",
            "content_type.validate",
            "record.validate",
            "taxonomy.validate",
            "term.validate",
            "custom_fields.validate",
            "user.validate",
        },
    },
    .{
        .key = "schema.write",
        .sentence = "Change content type definitions",
        .tier = .high,
        .operations = &.{
            "content_type.create",
            "content_type.update",
            "content_type.add_field",
            "content_type.delete",
            "taxonomy.create",
            "taxonomy.update",
            "taxonomy.delete",
            "custom_fields.create",
            "custom_fields.update",
            "custom_fields.delete",
        },
    },
    .{
        .key = "users.names",
        .sentence = "See the names of people on your site",
        .tier = .low,
        .operations = &.{
            "user.options",
        },
    },
    .{
        .key = "users.read",
        .sentence = "Access user accounts and email addresses",
        .tier = .high,
        .operations = &.{
            "user.list",
            "user.get",
        },
    },
    .{
        .key = "users.write",
        .sentence = "Create and change user accounts",
        .tier = .high,
        .operations = &.{
            "user.create",
            "user.update",
            "user.delete",
            "user.add_type",
            "user.remove_type",
        },
    },
    .{
        .key = "users.own",
        .sentence = "Read, create and change accounts of its own user types, and give " ++
            "or take its types on any account",
        .tier = .medium,
        .operations = &.{
            "user.list",
            "user.get",
            "user.create",
            "user.update",
            "user.delete",
            "user.add_type",
            "user.remove_type",
        },
    },
    .{
        .key = "site.read",
        .sentence = "Read the site's name, description, and address",
        .tier = .low,
    },
    .{
        .key = "settings.write",
        .sentence = "Change the site's settings",
        .tier = .high,
        .operations = &.{
            "settings.edit",
        },
    },
    .{
        .key = "http.fetch",
        .sentence = "Send requests to the domains it names",
        .tier = .high,
        .narrowing = .domains,
        .operations = &.{ "http.fetch", "http.stream", "http.read" },
        .sends_secrets = true,
    },
    .{
        .key = "mail.send",
        .sentence = "Send email through the mail servers it is given",
        .tier = .high,
        .operations = &.{"mail.send"},
        .sends_secrets = true,
    },
    .{
        .key = "media.read",
        .sentence = "See the files in the media library",
        .tier = .low,
        .flags = &private_flag,
        .operations = &.{
            "media.list",
            "media.get",
            "media.file",
            "media.view",
            "media.read",
        },
    },
    .{
        .key = "media.write",
        .sentence = "Put files into the media library",
        .tier = .medium,
        .operations = &.{
            "media.upload",
            "media.add",
            "media.import",
            "media.import_many",
            "media.update",
            "media.move",
            "media.tag",
        },
    },
    .{
        .key = "request.read",
        .sentence = "Read the query parameters and cookies it names, where visitors came " ++
            "from and landed, and their address",
        .tier = .medium,
        .operations = &.{"request.read"},
    },
    .{
        .key = "request.redirect",
        .sentence = "Send visitors on from the site's addresses under the prefixes it names",
        .tier = .medium,
    },
    .{
        .key = "request.gate",
        .sentence = "Decide who may open the site's pages under the prefixes it names",
        .tier = .high,
    },
    .{
        .key = "request.dimension",
        .sentence = "Choose which of its own versions of the site's pages each visitor reads, " ++
            "kept in a cookie",
        .tier = .medium,
    },
    .{
        .key = "messaging.send",
        .sentence = "Send emails, text messages and notifications",
        .tier = .medium,
        .events = &.{ "messaging.email", "messaging.sms", "messaging.push" },
    },
    .{
        .key = "ledger.read",
        .sentence = "Read the ledger accounts of the plugins it names",
        .tier = .medium,
        .narrowing = .plugins,
    },
};

/// The operations no permission names: sessions and passwords, who may sign people in,
/// setup, who holds what and what each role grants, one person's saved views, an app's
/// types handed to another, the project's secrets, a person's conversations with a model.
/// No grant reaches them.
pub const never = [_][]const u8{
    "user.sign_in",      "user.sign_out",      "user.set_password",  "user.password_link",
    "user.sign_up",      "user.request_reset", "sign_on.configure",  "sign_on.status",
    "sign_on.redeem",    "identity.sign_in",   "identity.configure", "identity.status",
    "identity.link",     "identity.unlink",    "identity.list",      "identity.providers",
    "project.init",      "role.list",          "view.list",          "view.get",
    "view.create",       "view.update",        "view.delete",        "project.move_app",
    "activity.list",     "errors.list",        "secret.list",        "secret.set",
    "secret.remove",     "ai.ask",             "ai.conversation",    "ai.conversations",
    "ai.stop",           "ai.begin",           "ai.step",            "ai.finish",
    "ai.draft",          "user.language",      "user.set_language",  "project.set_admin_language",
    "user.columns",      "user.set_columns",   "ai.transcribe",      "view.default",
    "view.save_default", "mod.list",           "view.reset_default", "role.get",
    "role.create",       "role.update",        "role.reset",         "project.set_time_zone",
    "job.schedule",      "role.remove",        "record.markers",     "record.help",
    "project.set_clock", "user.end_sessions",  "connection.list",    "connection.start",
    "connection.finish", "connection.remove",
} ++ [_][]const u8{
    "identity.ask",      "identity.sign_in_link", "identity.use_link",   "record.take_sealed",
    "site_script.list",  "site_script.approve",   "site_script.revoke",  "site_script.set",
    "site_script.pages", "vault.my_key",          "vault.set_my_key",    "vault.public_keys",
    "vault.members",     "vault.let_in",          "vault.remove_member", "vault.list",
    "vault.role_keys",   "vault.set_role_key",    "vault.let_in_role",   "vault.role_vaults",
    "vault.rotate_role", "vault.forget_my_key",   "work.list",           "work.get",
    "notification.now",  "notification.read",
};

/// The core permission `key` stands for, or null when it names none.
pub fn find(key: []const u8) ?*const Permission {
    std.debug.assert(key.len > 0);
    std.debug.assert(core.len > 0);

    for (&core) |*permission| {
        if (std.mem.eql(u8, permission.key, key)) {
            return permission;
        }
    }

    return null;
}

/// How a key a plugin asks for is tiered: its catalog entry's, `medium` for a call to a
/// plugin it depends on, and null for a key core has not (the
/// plugin installs without it).
pub fn tier_of(key: []const u8) ?Tier {
    std.debug.assert(key.len > 0);
    std.debug.assert(key.len <= key_len_max);

    if (called_operation(key) != null) {
        return .medium;
    }

    const permission = find(key) orelse return null;

    return permission.tier;
}

/// The operation a `call:<plugin>.<verb>` key names: exactly
/// one operation, never a namespace. That it is a plugin's, one the caller depends on, is
/// checked where the plugin is known.
pub fn called_operation(key: []const u8) ?[]const u8 {
    const prefix = "call:";

    std.debug.assert(key_len_max > prefix.len);

    if (key.len > key_len_max or !std.mem.startsWith(u8, key, prefix)) {
        return null;
    }

    const tail = key[prefix.len..];
    const dot = std.mem.indexOfScalar(u8, tail, '.') orelse return null;

    if (dot == 0 or dot + 1 == tail.len) {
        return null;
    }

    for (tail, 0..) |char, index| {
        if (index == dot) {
            continue;
        }

        if (!std.ascii.isLower(char) and !std.ascii.isDigit(char) and char != '_') {
            return null;
        }
    }

    std.debug.assert(tail.len >= 3);

    return tail;
}

/// The key a plugin needs to emit `event`, one not its own: null when no key lets it.
pub fn key_for_event(event: []const u8) ?[]const u8 {
    std.debug.assert(event.len > 0);

    for (core) |permission| {
        for (permission.events) |prefix| {
            if (std.mem.startsWith(u8, event, prefix)) {
                return permission.key;
            }
        }
    }

    return null;
}

pub fn contains(list: []const []const u8, item: []const u8) bool {
    std.debug.assert(item.len > 0);
    std.debug.assert(list.len <= 1024);

    for (list) |candidate| {
        if (std.mem.eql(u8, candidate, item)) {
            return true;
        }
    }

    return false;
}

test "a message needs messaging.send; a plugin's own events need no key" {
    try std.testing.expectEqualStrings("messaging.send", key_for_event("messaging.email").?);
    try std.testing.expectEqualStrings("messaging.send", key_for_event("messaging.push").?);
    try std.testing.expect(key_for_event("orders.placed") == null);
}

test "every catalog key is unique, and no permission names an operation that is never granted" {
    for (core, 0..) |permission, index| {
        try std.testing.expect(permission.key.len <= key_len_max);
        try std.testing.expect(permission.sentence.len <= sentence_len_max);

        for (core[index + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, permission.key, other.key));
        }

        for (permission.operations) |name| {
            try std.testing.expect(!contains(&never, name));
        }
    }
}

test "tiers: catalog keys by their entry, unknown keys (a secret's among them) unavailable" {
    try std.testing.expectEqual(Tier.low, tier_of("records.read").?);
    try std.testing.expectEqual(Tier.high, tier_of("http.fetch").?);
    try std.testing.expect(tier_of("secret.STRIPE_KEY") == null);
    try std.testing.expect(find("secret.STRIPE_KEY") == null);
    try std.testing.expect(tier_of("newsletter.send") == null);
}

test "a call permission names exactly one plugin operation, at the medium tier" {
    try std.testing.expectEqualStrings(
        "provider.adjust",
        called_operation("call:provider.adjust").?,
    );

    const invalid = [_][]const u8{
        "call:app.provider.*",   "call:app..adjust", "call:app.provider.",
        "call:app.provider.a.b", "call:provider",    "call:provider.*",
    };

    for (invalid) |key| {
        try std.testing.expect(called_operation(key) == null);
    }

    try std.testing.expectEqual(Tier.medium, tier_of("call:provider.adjust").?);
}

test "the tier follows what is asked: flags raise it, every type raises a write" {
    const read = find("records.read").?;
    const write = find("records.write").?;

    try std.testing.expectEqual(Tier.low, tier_of_held(read, &.{
        .key = "records.read",
    }));
    try std.testing.expectEqual(Tier.medium, tier_of_held(read, &.{
        .key = "records.read",
        .drafts = true,
    }));
    try std.testing.expectEqual(Tier.high, tier_of_held(read, &.{
        .key = "records.read",
        .records = &.{"post"},
        .internal = true,
    }));
    try std.testing.expectEqual(Tier.medium, tier_of_held(write, &.{
        .key = "records.write",
        .records = &.{"post"},
        .publish = true,
    }));
    try std.testing.expectEqual(Tier.high, tier_of_held(write, &.{
        .key = "records.write",
    }));
}
