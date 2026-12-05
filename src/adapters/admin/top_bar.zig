//! The top bar's items: the entries plugins add (`items.zig`), drawn by the admin, then which
//! app the admin shows where the project has apps, with which copy of the site this is and
//! what plugins join to it (`app_picker_segment`); where it has none, those stand alone.
const std = @import("std");
const plugin_define = @import("../../sdk/plugin/bound.zig");
const admin = @import("../admin.zig");
const registry = @import("../../server/registry.zig");
const items = @import("items.zig");

const Session = admin.Session;
const Node = admin.render.Node;
const items_max: u32 = 16;

/// What the top bar shows this viewer; null when nothing. An item that fails to render is
/// left out and logged: the page stays up.
pub fn of(session: *const Session) ?Node {
    std.debug.assert(session.signed_in());
    comptime std.debug.assert(3 + registry.app_picker_segment.len <= items_max);

    var shown: [items_max]Node = undefined;
    var count: u32 = 0;

    for (entries_of(session)) |node| {
        if (count + 3 + registry.app_picker_segment.len >= items_max) {
            break;
        }

        shown[count] = node;
        count += 1;
    }

    const picker = session.project.apps.len > 0;
    const apps = admin.app_scope.panel(session);
    var segments: [items_max]Node = undefined;
    const joined = segments_of(session, picker, apps, &segments);

    if (picker) {
        const after = if (joined.len > 0)
            admin.render.all(session.arena, joined) catch null
        else
            null;

        if (admin.app_scope.switcher(session, after, if (after == null) apps else null)) |node| {
            shown[count] = node;
            count += 1;
        }
    } else {
        for (joined) |segment| {
            shown[count] = segment;
            count += 1;
        }
    }

    if (count == 0) {
        return null;
    }

    const kept = session.arena.dupe(Node, shown[0..count]) catch return null;

    return admin.render.all(session.arena, kept) catch null;
}

const Entry = admin.views.TopBarEntry;

/// The plugins' entries, each drawn by the admin; an entry that fails is left out and
/// logged. Counts are plugins' reads, so they run on a copy of the session of their own.
fn entries_of(session: *const Session) []const Node {
    std.debug.assert(session.signed_in());

    const listed = items.of(session) catch return &.{};
    const reading = session.arena.create(Session) catch return &.{};
    var nodes: std.ArrayList(Node) = .empty;

    reading.* = session.*;

    for (listed) |entry| {
        const icon = std.meta.stringToEnum(@FieldType(Entry.Props, "icon"), entry.icon);
        const node = admin.render.view(session.arena, Entry, .{
            .href = entry.href,
            // In the viewer's language, as the sidebars say a plugin's labels.
            .label = session.declared_by(entry.plugin, entry.label) catch entry.label,
            .icon = icon orelse .package,
            .count = items.count_of(reading, entry),
        }) catch continue;

        nodes.append(session.arena, node) catch return nodes.items;
    }

    return nodes.items;
}

/// What plugins join to the app picker (`attached`), or show alone where there is none; a
/// segment that fails to render is left out and logged. The first segment drawn is given
/// the phone's list of apps (`apps`), since on a phone it stands for the whole picker.
fn segments_of(session: *const Session, attached: bool, apps: ?Node, into: []Node) []const Node {
    std.debug.assert(session.signed_in());
    std.debug.assert(into.len >= registry.app_picker_segment.len + 1);
    std.debug.assert(apps == null or attached);

    var count: u32 = 0;

    // Core's own first: which copy of the site this is, and switching to another.
    if (copy_switcher(session, attached, apps)) |node| {
        into[count] = node;
        count += 1;
    }

    inline for (registry.app_picker_segment) |Plugin| {
        const given = if (count == 0) apps else null;
        const segment = segment_of(Plugin, session, attached, given) catch |err| blk: {
            std.log.warn("plugin {s}: app picker segment: {t}", .{ Plugin.manifest.name, err });
            break :blk null;
        };

        if (segment) |node| {
            into[count] = node;
            count += 1;
        }
    }

    return session.arena.dupe(Node, into[0..count]) catch &.{};
}

/// One plugin's segment: its view drawn with its props, and what the picker knows filled in.
fn segment_of(
    comptime Plugin: type,
    session: *const Session,
    attached: bool,
    apps: ?Node,
) !?Node {
    const Segment = plugin_define.get(Plugin, "app_picker_segment");
    const Props = Segment.Drawn.Props;
    var inner = session.ctx;
    var asking: @import("../../sdk/plugin/context.zig").HostApi = .{
        .inner = &inner,
    };

    std.debug.assert(session.signed_in());

    var props = try Segment.props_of(asking.ctx(), attached) orelse return null;

    if (comptime @hasField(Props, "attached")) {
        props.attached = attached;
    }

    if (comptime @hasField(Props, "apps")) {
        props.apps = apps;
    }

    if (comptime @hasField(Props, "csrf")) {
        props.csrf = session.csrf_token();
    }

    return try admin.render.view(session.arena, Segment.Drawn, props);
}

/// Which copy of the site this is, for whoever may switch between copies; null for everyone
/// else, where the site keeps no copies, and when it fails to render (logged).
fn copy_switcher(session: *const Session, attached: bool, apps: ?Node) ?Node {
    std.debug.assert(session.signed_in());

    var props = @import("branches.zig").switcher_props(session, attached) orelse return null;

    props.apps = apps;

    return admin.render.view(session.arena, admin.views.CopySwitcher, props) catch |err| {
        std.log.warn("branches: copy switcher: {t}", .{err});
        return null;
    };
}
