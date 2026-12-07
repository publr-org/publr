//! The bars over the admin and over a record's form: core's own (View as, a session's, a
//! record's sealing) and plugins' (`publr.plugin.Bar`), in one list per place, drawn by one
//! component (`Bars`) that takes turns between them when there are several. Core's go first;
//! then compiled-in plugins', then installed ones', each shown to whoever may call its read.
const std = @import("std");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const admin_slots = @import("../../publr/plugin/admin_slots.zig");
const store = @import("../../store.zig");

const Session = admin.Session;
const Shown = admin_slots.Shown;
const Error = admin.Error;
pub const Item = admin.views.Bars.ItemsItem;
const Link = admin.views.Bars.LinksItem;

pub const shown_max: u32 = 8;

/// A record a `.record` bar is about.
pub const About = struct {
    def: store.definitions.Def,
    /// Empty for a record not yet made.
    record_id: []const u8,
};

/// The bars over the whole admin, for the signed-in person.
pub fn of_admin(session: *Session) Error![]const Item {
    std.debug.assert(session.signed_in());

    var items: std.ArrayList(Item) = .empty;

    if (try view_as_shown(session)) |shown| {
        try add(session, &items, shown);
    }

    if (try session_shown(session)) |shown| {
        try add(session, &items, shown);
    }

    try plugins_add(session, &items, .admin, "{}");

    return items.items;
}

/// The bars over a record's form.
pub fn of_record(session: *Session, about: About) Error![]const Item {
    std.debug.assert(about.def.handle.len > 0);

    var items: std.ArrayList(Item) = .empty;

    if (try sealing_shown(session, about)) |shown| {
        const sealing = @import("../../operations/document/sealing.zig");

        try add(session, &items, shown);

        // The site's key never opens what its sender encrypted: there is nothing to reveal.
        if (!sealing.end_to_end(about.def)) {
            try reveal_on(session, &items.items[items.items.len - 1], about);
        }
    }

    const input = std.json.Stringify.valueAlloc(session.arena, .{
        .record = about.record_id,
        .type = about.def.handle,
    }, .{}) catch return error.OutOfMemory;

    try plugins_add(session, &items, .record, input);

    return items.items;
}

fn add(session: *Session, items: *std.ArrayList(Item), shown: Shown) Error!void {
    std.debug.assert(items.items.len <= shown_max);

    if (shown.text.len == 0 or items.items.len == shown_max) {
        return;
    }

    const links = session.arena.alloc(Link, shown.links.len) catch return error.OutOfMemory;

    for (shown.links, links) |given, *link| {
        link.* = .{
            .label = given.label,
            .href = given.href,
        };
    }

    items.append(session.arena, .{
        .title = shown.title,
        .text = shown.text,
        .strong = shown.strong,
        .icon = shown.icon,
        .links = links,
        .post_label = if (shown.post) |post| post.label else "",
        .post_href = if (shown.post) |post| post.href else "",
        .post_script = "",
        .post_passkeys = "",
    }) catch return error.OutOfMemory;
}

/// Plugins' bars of `place`, each read as the person; one that fails is logged and left out.
fn plugins_add(
    session: *Session,
    items: *std.ArrayList(Item),
    comptime place: admin_slots.BarPlace,
    input: []const u8,
) Error!void {
    std.debug.assert(input.len > 0);

    inline for (registry.bars) |owned| {
        if (owned.bar.place == place) {
            if (try asked(session, owned.bar.operation.name, input)) |shown| {
                try add(session, items, shown);
            }
        }
    }

    const sandboxed = session.ctx.sandboxed_plugins orelse return;

    for (sandboxed.manifests()) |manifest| {
        for (manifest.bars) |bar| {
            const own = std.mem.startsWith(u8, bar.operation, manifest.name) and
                bar.operation.len > manifest.name.len and
                bar.operation[manifest.name.len] == '.';

            if (own and std.mem.eql(u8, bar.place, @tagName(place))) {
                if (try asked(session, bar.operation, input)) |shown| {
                    try add(session, items, shown);
                }
            }
        }
    }
}

fn asked(session: *Session, operation: []const u8, input: []const u8) Error!?Shown {
    std.debug.assert(operation.len > 0);

    var reading = session.ctx;

    if (!registry.SDK.may_named(&reading, operation)) {
        return null;
    }

    const output = registry.SDK.call_json(&reading, operation, input) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        std.log.warn("bar {s}: {t}", .{ operation, err });
        return null;
    };

    return std.json.parseFromSliceLeaky(Shown, session.arena, output, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| {
        std.log.warn("bar {s}: answered {t}", .{ operation, err });
        return null;
    };
}

/// Core's: the admin viewed as someone, and Stop.
fn view_as_shown(session: *Session) Error!?Shown {
    std.debug.assert(session.signed_in());

    if (session.viewing_as.len == 0) {
        return null;
    }

    return .{
        .icon = "eye",
        .text = try session.translated("Viewing as {label}", .{
            .values = &.{.{
                .name = "label",
                .value = session.viewing_as,
            }},
        }),
        .strong = try session.translated("Read only", .{}),
        .post = .{
            .label = try session.translated("Stop", .{}),
            .href = "/admin/view-as/stop",
        },
    };
}

/// Core's: inside a copy that is not live, whose session it is, by default, or what a plugin
/// has it say (`branch.bar`), with its review and the way back to the live site.
fn session_shown(session: *Session) Error!?Shown {
    std.debug.assert(session.signed_in());

    var asking = session.ctx;
    const bar = @import("../../operations/branch.zig").bar_of(&asking) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        std.log.warn("branches: session bar: {t}", .{err});
        return null;
    } orelse return null;
    const who = @import("build/tools.zig").named(bar.made_by);
    var links: std.ArrayList(admin_slots.Action) = .empty;

    if (bar.review.len > 0) {
        links.append(session.arena, .{
            .label = try session.translated("Review", .{}),
            .href = bar.review,
        }) catch return error.OutOfMemory;
    }

    if (bar.back_admin.len > 0) {
        links.append(session.arena, .{
            .label = try session.translated("Back to live site", .{}),
            .href = bar.back_admin,
        }) catch return error.OutOfMemory;
    }

    const said = if (bar.says.len > 0)
        bar.says
    else if (bar.made_by.len == 0)
        try session.translated("You're looking at a session", .{})
    else
        try session.translated("You're looking at {who}'s session", .{
            .values = &.{.{
                .name = "who",
                .value = who.label,
            }},
        });

    return .{
        .icon = "eye",
        .text = said,
        .strong = if (bar.says.len > 0) "" else try session.translated("Not live", .{}),
        .links = links.items,
    };
}

/// Core's: what of the record is kept sealed in a vault.
fn sealing_shown(session: *Session, about: About) Error!?Shown {
    std.debug.assert(about.def.handle.len > 0);

    const sealing = @import("../../operations/document/sealing.zig");
    const notice = sealing.notice_of(&session.ctx, about.def, about.record_id) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    };

    if (notice.len == 0) {
        return null;
    }

    return .{
        .icon = "lock",
        .title = try session.translated(sealing.notice_title(about.def), .{}),
        .text = notice,
    };
}

/// While `secret.key` is encrypted and no passkey has opened it since the server started,
/// the sealing bar's button: Reveal sensitive data, asking a passkey, then back to the
/// record. Site-wide: once open, every record reads until the server stops.
fn reveal_on(session: *Session, item: *Item, about: About) Error!void {
    std.debug.assert(about.def.handle.len > 0);

    const secret = @import("../../operations/secret.zig");
    const encryption = @import("../../operations/encryption.zig");
    const secrets_pages = @import("encryption_key.zig");

    // Never while viewing as someone; each button only for whoever may run its operation.
    if (session.ctx.read_only) {
        return;
    }

    const state = secret.key_source(&session.ctx) catch return;
    const back = if (about.record_id.len > 0)
        try std.fmt.allocPrint(session.arena, "/admin/content/{s}", .{about.record_id})
    else
        "/admin/content";
    const base = secrets_pages.key_back;

    // Decrypted: Encrypt, back to the state before Reveal.
    if (std.mem.eql(u8, state, "opened")) {
        if (registry.SDK.may(&session.ctx, encryption.Encrypt)) {
            item.post_label = try session.translated("Encrypt", .{});
            item.post_href = try std.fmt.allocPrint(session.arena, "{s}/encrypt?return={s}", .{
                base,
                back,
            });
        }

        return;
    }

    const encrypted = std.mem.eql(u8, state, "sealed");

    if (!encrypted or !registry.SDK.may(&session.ctx, encryption.Decrypt)) {
        return;
    }

    const dir = (secret.key_dir(&session.ctx) catch null) orelse return;
    const slots = secret.site_key.slots(&session.ctx, dir) catch return;

    item.post_label = try session.translated("Reveal sensitive data", .{});
    item.post_href = try std.fmt.allocPrint(session.arena, "{s}/decrypt?return={s}", .{
        base,
        back,
    });
    item.post_script = try secrets_pages.script_url(session.arena);
    item.post_passkeys = try secrets_pages.slots_json(session.arena, slots);
}
