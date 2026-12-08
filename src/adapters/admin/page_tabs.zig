//! The tab bars of the pages that gather several pages under one Settings or Build entry,
//! each tab shown to whoever may call what it reads.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const activity = @import("../../operations/activity.zig");
const errors = @import("../../operations/errors.zig");
const job = @import("../../operations/job.zig");
const content_type = @import("../../operations/content_type.zig");
const access = @import("../../operations/access.zig");
const secret = @import("../../operations/secret.zig");
const provider = @import("../../operations/provider.zig");
const user_type = @import("../../operations/user_type.zig");
const approval = @import("../../operations/approval.zig");
const removal = @import("../../operations/removal.zig");
const vault_people = @import("../../operations/vault_people.zig");

const Entry = struct {
    label: []const u8,
    href: []const u8,
    /// Shown to whoever may call it; null for everyone signed in.
    gate: ?type = null,
    /// A plugin's operation by name, for a gate core does not compile in.
    gate_name: []const u8 = "",
};

pub const health = [_]Entry{
    .{
        .label = "Broken references",
        .href = "/admin/health",
        .gate = content_type.Create,
    },
    .{
        .label = "Translations",
        .href = "/admin/health/translations",
        .gate = content_type.Create,
    },
    .{
        .label = "Dynamic pages",
        .href = "/admin/health/dynamic-pages",
        .gate = content_type.Create,
    },
    .{
        .label = "Activity",
        .href = "/admin/health/activity",
        .gate = activity.List,
    },
    .{
        .label = "Errors",
        .href = "/admin/health/errors",
        .gate = errors.List,
    },
    .{
        .label = "Queued work",
        .href = "/admin/health/queue",
        .gate = job.List,
    },
};

pub const security = [_]Entry{
    .{
        .label = "Sign-in",
        .href = "/admin/settings/security/sign-in",
        .gate = access.SetSite,
    },
    .{
        .label = "Secrets",
        .href = "/admin/settings/security/secrets",
        .gate = secret.Set,
    },
    .{
        .label = "Encryption",
        .href = "/admin/settings/security/key",
        .gate = secret.Set,
    },
    .{
        .label = "Vaults",
        .href = "/admin/settings/security/vaults",
        .gate = vault_people.List,
    },
    .{
        .label = "Devices",
        .href = "/admin/settings/devices",
    },
};

pub const plugins = [_]Entry{
    .{
        .label = "Installed",
        .href = "/admin/settings/plugins",
    },
    .{
        .label = "Built-in",
        .href = "/admin/settings/plugins/built-in",
    },
    .{
        .label = "Translations",
        .href = "/admin/settings/plugins/translation-plugins",
    },
    .{
        .label = "Providers",
        .href = "/admin/settings/providers",
        .gate = provider.Set,
    },
};

pub const build = [_]Entry{
    .{
        .label = "Start",
        .href = "/admin/build",
    },
    .{
        .label = "Sessions",
        .href = "/admin/build/sessions",
        .gate_name = "merge.review",
    },
    .{
        .label = "Approvals",
        .href = "/admin/approvals",
        .gate = approval.List,
    },
    .{
        .label = "Removals",
        .href = "/admin/removals",
        .gate = removal.List,
    },
};

/// Users' own tab after the plugins' ones: the types of user plugins register.
pub const user_types = Entry{
    .label = "Types",
    .href = "/admin/settings/user-types",
    .gate = user_type.Set,
};

/// The tabs of `set` the viewer may open, the one at `active` lit, as the page's view
/// takes them (`label`, `href`, `active`).
pub fn of(
    comptime Tab: type,
    comptime set: []const Entry,
    session: *admin.Session,
    active: []const u8,
) admin.Error![]const Tab {
    std.debug.assert(session.signed_in());
    std.debug.assert(active.len > 0 and active[0] == '/');

    var tabs: std.ArrayList(Tab) = .empty;

    inline for (set) |entry| {
        if (shown(entry, session)) {
            try tabs.append(session.arena, .{
                .label = try session.translated(entry.label, .{}),
                .href = entry.href,
                .active = std.mem.eql(u8, entry.href, active),
            });
        }
    }

    return tabs.items;
}

/// The first tab of `set` the viewer may open: where its Settings entry leads.
pub fn first(comptime set: []const Entry, session: *const admin.Session) ?[]const u8 {
    std.debug.assert(session.signed_in());
    std.debug.assert(set.len > 0);

    inline for (set) |entry| {
        if (shown(entry, session)) {
            return entry.href;
        }
    }

    return null;
}

/// Whether the viewer may open `entry`.
pub fn shown(comptime entry: Entry, session: *const admin.Session) bool {
    std.debug.assert(entry.href.len > 0);
    std.debug.assert(entry.gate == null or entry.gate_name.len == 0);

    if (entry.gate) |Gate| {
        return registry.SDK.may(&session.ctx, Gate);
    }

    if (entry.gate_name.len > 0) {
        return registry.SDK.may_named(&session.ctx, entry.gate_name);
    }

    return true;
}
