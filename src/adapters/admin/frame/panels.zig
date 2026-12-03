//! Plugins' boxes on edit forms: compiled-in plugins' from the build, installed ones' from
//! their manifests, in the same shape. A panel shows on records of its type to whoever may
//! call the read that draws it; an installed plugin's panel drawn by an operation not its
//! own is never found.
const std = @import("std");
const admin = @import("../../admin.zig");
const registry = @import("../../../server/registry.zig");
const model = @import("../../../model/sandboxed_plugin.zig");

const Session = admin.Session;

pub const panels_max: u32 = 32;

pub const Panel = struct {
    plugin: []const u8,
    type: []const u8,
    label: []const u8,
    operation: []const u8,
    /// The field it is the help of; empty for a box beside the form.
    field: []const u8 = "",
    /// A provider's piece (`provider_panels.zig`): the provider field a record must hold
    /// `provider` in to show it; empty for a panel on every record of the type.
    chosen_by: []const u8 = "",
    provider: []const u8 = "",
};

pub const shows = provider_panels.shows;
const provider_panels = @import("provider_panels.zig");

/// Every panel the viewer may see on a record of `handle`, compiled-in plugins' first.
pub fn for_type(session: *const Session, handle: []const u8) admin.Error![]const Panel {
    std.debug.assert(session.signed_in());
    std.debug.assert(handle.len > 0);

    var shown: std.ArrayList(Panel) = .empty;

    inline for (registry.panels) |owned| {
        const fits = std.mem.eql(u8, owned.panel.type, handle);

        if (fits and registry.SDK.may(&session.ctx, owned.panel.operation)) {
            try shown.append(session.arena, .{
                .plugin = owned.plugin,
                .type = owned.panel.type,
                .label = try session.declared_by(owned.plugin, owned.panel.label),
                .operation = owned.panel.operation.name,
                .field = owned.panel.field,
            });
        }
    }

    try provider_panels.of_type(session, handle, &shown, panels_max);

    const sandboxed = session.ctx.sandboxed_plugins orelse return shown.items;

    for (sandboxed.manifests()) |manifest| {
        for (manifest.panels) |panel| {
            if (shown.items.len == panels_max) {
                break;
            }

            const fits = std.mem.eql(u8, panel.type, handle);
            const may = registry.SDK.may_named(&session.ctx, panel.operation);

            if (fits and sound(manifest, panel) and may) {
                try shown.append(session.arena, .{
                    .plugin = manifest.name,
                    .type = panel.type,
                    .label = try session.declared_by(manifest.name, panel.label),
                    .operation = panel.operation,
                    .field = panel.field,
                });
            }
        }
    }

    return shown.items;
}

/// The plugin as people read it, in the viewer's language: what "From …" names on its
/// panels.
pub fn from_of(session: *const Session, plugin: []const u8) admin.Error![]const u8 {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(session.signed_in());

    const summary = labels.summary_of(&session.ctx, plugin);
    const label = @import("../../../model.zig").plugin_label.of(plugin, summary);

    return if (label.ptr == plugin.ptr) plugin else session.declared_by(plugin, label);
}

const labels = @import("../../../operations/plugin/labels.zig");

/// The panel `plugin` draws with `operation` on records of `handle`, when the viewer may
/// see it.
pub fn find(
    session: *const Session,
    plugin: []const u8,
    operation: []const u8,
    handle: []const u8,
) admin.Error!?Panel {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(operation.len > 0);

    for (try for_type(session, handle)) |panel| {
        const same = std.mem.eql(u8, panel.plugin, plugin) and
            std.mem.eql(u8, panel.operation, operation);

        if (same) {
            return panel;
        }
    }

    return null;
}

/// An installed plugin's panel names a type and a label and is drawn by one of its reads.
fn sound(manifest: model.Manifest, panel: model.Panel) bool {
    std.debug.assert(manifest.name.len > 0);

    if (panel.type.len == 0 or panel.label.len == 0) {
        return false;
    }

    for (manifest.operations) |operation| {
        if (std.mem.eql(u8, operation.name, panel.operation)) {
            return operation.kind == .read;
        }
    }

    return false;
}

test {
    _ = provider_panels;
}

test "an installed plugin's panel is drawn by one of its own reads" {
    const manifest: model.Manifest = .{
        .name = "stock",
        .version = "0.1.0",
        .summary = "Stock",
        .operations = &.{
            .{
                .name = "stock.panel",
                .kind = .read,
                .description = "Draws",
            },
            .{
                .name = "stock.set",
                .kind = .write,
                .description = "Sets",
            },
        },
    };
    const good: model.Panel = .{
        .type = "product",
        .label = "Stock",
        .operation = "stock.panel",
    };
    var writes = good;
    var foreign = good;

    writes.operation = "stock.set";
    foreign.operation = "record.get";

    try std.testing.expect(sound(manifest, good));
    try std.testing.expect(!sound(manifest, writes));
    try std.testing.expect(!sound(manifest, foreign));
}
