//! Settings sets: one set of values each, live once saved. A set is kept as a type of the
//! `settings` kind holding one record, so the admin's form, references, media, rebuilds,
//! branches and the trash serve it as they serve records; what reaches it is this API, never
//! the content operations' (`record.*`, `getEntry`).
const std = @import("std");
const sdk = @import("../sdk.zig");
const registry = @import("../server/registry.zig");
const model = @import("../model.zig");
const public = @import("../publr/operations/settings.zig");
const types = @import("content_type.zig");
const records = @import("record.zig");
const settings_denied = @import("document/access.zig").settings_denied;
const store = @import("../store.zig");
const definition = records.domain.definition;

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const Def = public.Def;

pub const namespace = public.namespace;

/// The status a set's record is kept in: live.
const live_status = "published";

pub const Define = struct {
    pub const shape = public.Define;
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

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const set = in.definition;

        try check_owned(ctx, set.name);

        const held = try types.find_raw(ctx, set.name);

        if (held) |row| {
            if (row.def.kind != .settings) {
                return ctx.fail(.{
                    .name = "NotSettings",
                    .status = 409,
                    .message = "A content type already has this name",
                });
            }
        }

        const kept_as = type_of(ctx, set, if (held) |row| row.def else null);
        const saved_caller = as_system(ctx);
        defer ctx.caller = saved_caller;

        if (held == null) {
            _ = try definition.create(ctx, kept_as);

            return .{
                .name = set.name,
                .created = true,
            };
        }

        _ = try definition.update(ctx, set.name, kept_as, true);

        return .{
            .name = set.name,
            .created = false,
        };
    }
};

pub const Get = struct {
    pub const shape = public.Get;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        const row = try settings_type(ctx, in.name);

        if (!row.def.public) {
            try check_owned(ctx, in.name);

            if (ctx.caller != .plugin and settings_denied(ctx)) {
                return error.NotFound;
            }
        }

        const saved_caller = as_system(ctx);
        defer ctx.caller = saved_caller;

        const held = try kept(ctx, in.name);

        return .{
            .name = in.name,
            .values = if (held) |found| found.document else .{
                .text = "{}",
            },
        };
    }
};

pub const Save = struct {
    pub const shape = public.Save;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        try check_owned(ctx, in.name);
        _ = try settings_type(ctx, in.name);

        const saved_caller = as_system(ctx);
        defer ctx.caller = saved_caller;

        const held = try kept(ctx, in.name) orelse {
            const created = try registry.SDK.dispatch(ctx, records.Create, .{
                .type = in.name,
                .document = in.values,
            });
            const moved = try registry.SDK.dispatch(ctx, records.Transition, .{
                .id = created.id,
                .transition = "publish",
            });

            return .{
                .name = in.name,
                .version = moved.version,
            };
        };
        const saved = try registry.SDK.dispatch(ctx, records.Save, .{
            .id = held.record.id,
            .document = in.values,
        });

        if (!std.mem.eql(u8, held.record.status, live_status)) {
            const moved = try registry.SDK.dispatch(ctx, records.Transition, .{
                .id = held.record.id,
                .transition = "publish",
            });

            return .{
                .name = in.name,
                .version = moved.version,
            };
        }

        if (saved.changed) {
            const published = try registry.SDK.dispatch(ctx, records.Publish, .{
                .id = held.record.id,
            });

            return .{
                .name = in.name,
                .version = published.version,
            };
        }

        return .{
            .name = in.name,
            .version = saved.version,
        };
    }
};

pub const List = struct {
    pub const shape = public.List;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;

    pub fn run(ctx: *Ctx, _: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        var sets: std.ArrayList(public.Summary) = .empty;
        var offset: u32 = 0;

        while (true) {
            const listed = try definition.list(ctx, granted, .{
                .offset = offset,
                .limit = sdk.operation.page_limit_max,
            });

            for (listed.summaries) |summary| {
                if (summary.kind != .settings) {
                    continue;
                }

                try sets.append(ctx.arena, .{
                    .name = summary.handle,
                    .label = summary.name,
                    .public = summary.public,
                    .owner = summary.owner,
                    .fields = summary.fields,
                });
            }

            offset += @intCast(listed.summaries.len);

            if (listed.summaries.len < sdk.operation.page_limit_max or offset >= listed.total) {
                break;
            }
        }

        return .{
            .sets = sets.items,
        };
    }
};

pub const Remove = struct {
    pub const shape = public.Remove;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        try check_owned(ctx, in.name);
        _ = try settings_type(ctx, in.name);

        const saved_caller = as_system(ctx);
        defer ctx.caller = saved_caller;

        const deleted = try definition.delete(ctx, in.name, true);

        return .{
            .name = in.name,
            .trash = deleted.trash,
        };
    }
};

pub const operations = [_]type{ Define, Get, Save, List, Remove };

/// The set `name`'s type: not found when there is none or it is content.
fn settings_type(ctx: *Ctx, name: []const u8) Error!store.definitions.Row {
    std.debug.assert(ctx.now_ms >= 0);

    if (name.len == 0 or name.len > 128) {
        return error.Invalid;
    }

    const row = try types.find_raw(ctx, name) orelse return error.NotFound;

    if (row.def.kind != .settings) {
        return error.NotFound;
    }

    return row;
}

/// A plugin reaches only its own sets: named after it (`pages`) or under it (`pages.theme`).
/// Everyone else was decided by their grants already.
fn check_owned(ctx: *Ctx, name: []const u8) Error!void {
    std.debug.assert(ctx.now_ms >= 0);

    if (name.len == 0 or name.len > 128) {
        return error.Invalid;
    }

    const plugin = switch (ctx.caller) {
        .plugin => |plugin| plugin.name,
        else => return,
    };

    if (owned_by(plugin, name)) {
        return;
    }

    return ctx.fail(.{
        .name = "NotYourSettings",
        .status = 403,
        .message = "A plugin reaches only settings named after it",
    });
}

pub fn owned_by(plugin: []const u8, name: []const u8) bool {
    std.debug.assert(plugin.len > 0);

    if (std.mem.eql(u8, plugin, name)) {
        return true;
    }

    return name.len > plugin.len + 1 and std.mem.startsWith(u8, name, plugin) and
        name[plugin.len] == '.';
}

/// The record operations under a set are run as the system: the set's own checks were made.
/// A person's call stays theirs, so history names them.
fn as_system(ctx: *Ctx) sdk.Caller {
    std.debug.assert(ctx.now_ms >= 0);

    const saved = ctx.caller;

    if (saved == .plugin) {
        ctx.caller = .system;
    }

    return saved;
}

const Kept = struct {
    record: @import("../publr/model/document.zig").Record,
    document: sdk.operation.Json,
};

/// The set's record and its values; null before the first save.
fn kept(ctx: *Ctx, name: []const u8) Error!?Kept {
    std.debug.assert(name.len > 0 and name.len <= 128);

    const listed = try registry.SDK.dispatch(ctx, records.List, .{
        .type = name,
        .limit = 1,
        .documents = true,
    });

    if (listed.records.len == 0) {
        return null;
    }

    return .{
        .record = listed.records[0],
        .document = listed.documents[0],
    };
}

/// The type a set is kept as. A plugin's set names the plugin as its owner.
fn type_of(ctx: *const Ctx, set: Def, held: ?model.content_type.Def) model.content_type.Def {
    std.debug.assert(set.name.len > 0 and set.name.len <= 128);

    var def: model.content_type.Def = held orelse .{
        .handle = set.name,
        .name = set.label,
        .title_field = "",
        .fields = &.{},
    };

    def.handle = set.name;
    def.name = set.label;
    def.description = set.description;
    def.kind = .settings;
    def.public = set.public;
    def.fields = set.fields;
    def.owner = switch (ctx.caller) {
        .plugin => |plugin| plugin.name,
        else => if (held) |found| found.owner else "",
    };

    return def;
}

test "a plugin owns the sets named after it" {
    try std.testing.expect(owned_by("pages", "pages"));
    try std.testing.expect(owned_by("pages", "pages.theme"));
    try std.testing.expect(!owned_by("pages", "pagesx"));
    try std.testing.expect(!owned_by("pages", "pages."));
    try std.testing.expect(!owned_by("pages", "site"));
}
