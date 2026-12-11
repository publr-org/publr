//! Field schemas extending built-in entities. Values belong to those entities, never records.
const std = @import("std");
const sdk = @import("../sdk.zig");
const model = @import("../model.zig");
const store = @import("../store.zig");
const trash = @import("trash.zig");
const registry = @import("../server/registry.zig");
const types = @import("content_type.zig");
const public = @import("../publr/operations/custom_fields.zig");

pub const Destination = enum {
    user,
    media,

    pub fn key(destination: Destination) []const u8 {
        comptime std.debug.assert(@typeInfo(Destination).@"enum".field_names.len == 2);
        return switch (destination) {
            .user => "custom_fields.user",
            .media => "custom_fields.media",
        };
    }

    pub fn definition(destination: Destination) model.content_type.Def {
        comptime std.debug.assert(@typeInfo(Destination).@"enum".field_names.len == 2);
        return .{
            .handle = @tagName(destination),
            .name = if (destination == .user) "User fields" else "Media fields",
            .kind = .component,
            .title_field = "",
            .fields = &.{},
        };
    }
};

pub const namespace = public.namespace;
pub const operations = [_]type{
    List,
    Get,
    Update,
    Validate,
    Create,
    Delete,
    values.Values,
    values.SaveValues,
};

const values = @import("custom_fields/values.zig");

pub const Get = struct {
    pub const shape = public.Get;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;

    pub fn run(ctx: *sdk.Ctx, in: In, granted: *const sdk.Grant) sdk.Error!Out {
        std.debug.assert(granted.allows());

        const def = try stored_definition(ctx, in.group);

        return .{
            .definition = def,
        };
    }
};

/// A group's schema as stored, its destination's bound into where it is placed.
fn stored_definition(ctx: *sdk.Ctx, handle: []const u8) sdk.Error!model.content_type.Def {
    std.debug.assert(ctx.now_ms >= 0);

    try valid_handle(handle);
    var def = definition(handle);

    const stored = try store.field_groups.get(
        ctx.db,
        ctx.arena,
        .custom_fields,
        handle,
    );

    if (stored) |group| {
        if (group.name.len > 0) def.name = group.name;
        def.fields = group.fields;
        def.group = group.options;
        if (group.name.len == 0 and std.meta.stringToEnum(Destination, handle) != null) {
            def.group.location = try bound_location(
                ctx.arena,
                handle,
                group.options.location,
            );
        }
    } else {
        return error.NotFound;
    }

    return def;
}

pub const Validate = struct {
    pub const shape = public.Validate;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;

    pub fn run(ctx: *sdk.Ctx, in: In, granted: *const sdk.Grant) sdk.Error!Out {
        std.debug.assert(granted.allows());

        if (try stored_len(in.definition) > store.settings.value_len_max) {
            return error.Invalid;
        }

        const checked = try registry.SDK.dispatch(ctx, types.Validate, .{
            .definition = in.definition,
        });

        if (!checked.valid) {
            return checked;
        }

        const def = try model.content_type.with_presets(ctx.arena, in.definition);
        try valid_handle(in.group);

        const invalid = def.kind != .component or def.public or def.system or
            def.owner.len > 0 or !std.mem.eql(u8, def.handle, in.group) or def.url.len > 0 or
            !try valid_location(ctx, def.group.location);

        if (invalid) {
            const problems = try ctx.arena.alloc(model.field.Problem, 1);

            problems[0] = .{
                .path = "",
                .message = "custom fields must be a private component schema " ++
                    "for the selected destination",
            };

            return .{
                .valid = false,
                .problems = problems,
            };
        }

        return checked;
    }
};

pub const Update = struct {
    pub const shape = public.Update;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;

    pub fn run(ctx: *sdk.Ctx, in: In, granted: *const sdk.Grant) sdk.Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth > 0);
        const checked = try Validate.run(ctx, in, granted);

        if (!checked.valid) {
            return refused(ctx, checked.problems);
        }

        const def = try model.content_type.with_presets(ctx.arena, in.definition);
        var canonical = definition(in.group);
        canonical.name = def.name;
        canonical.fields = def.fields;
        canonical.group = def.group;
        const encoded = try model.content_type.encode(ctx.arena, canonical);

        if (encoded.len > store.settings.value_len_max) {
            return error.Invalid;
        }

        try store.field_groups.put(ctx.db, ctx.arena, .custom_fields, in.group, .{
            .name = canonical.name,
            .fields = canonical.fields,
            .options = canonical.group,
        });

        return .{
            .definition = canonical,
        };
    }
};

/// A group refused with the problems its check found, each under its field, so whoever made
/// the change learns what to fix.
fn refused(ctx: *sdk.Ctx, problems: []const model.field.Problem) sdk.Error {
    std.debug.assert(problems.len <= model.field.problems_max);

    if (problems.len == 0) {
        return error.Invalid;
    }

    const told = try ctx.arena.alloc(sdk.operation.Problem, problems.len);

    for (problems, told) |problem, *one| {
        one.* = .{
            .field = if (problem.path.len > 0) problem.path else "definition",
            .message = problem.message,
        };
    }

    return ctx.refuse(told);
}

fn valid_handle(handle: []const u8) sdk.Error!void {
    const reserved = std.mem.eql(u8, handle, "new") or std.mem.eql(u8, handle, "create");

    if (handle.len == 0 or handle.len > 64 or !model.field.valid_name(handle) or reserved) {
        return error.Invalid;
    }

    std.debug.assert(model.field.valid_name(handle));
}

fn definition(handle: []const u8) model.content_type.Def {
    std.debug.assert(handle.len > 0);
    var def = Destination.user.definition();
    def.handle = handle;
    def.name = if (std.mem.eql(
        u8,
        handle,
        "user",
    )) "User fields" else if (std.mem.eql(
        u8,
        handle,
        "media",
    )) "Media fields" else handle;
    return def;
}

pub const List = struct {
    pub const shape = public.List;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Item = shape.Item;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;

    pub fn run(ctx: *sdk.Ctx, _: In, granted: *const sdk.Grant) sdk.Error!Out {
        std.debug.assert(granted.allows());
        const rows = try store.field_groups.list(ctx.db, ctx.arena, .custom_fields);
        const groups = try ctx.arena.alloc(Item, rows.len);

        for (rows, 0..) |row, index| {
            const def = try stored_definition(ctx, row.owner);
            groups[index] = .{
                .handle = row.owner,
                .name = def.name,
                .active = def.group.active,
            };
        }

        return .{
            .groups = groups,
        };
    }
};

pub const Create = struct {
    pub const shape = public.Create;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const find_words = shape.find_words;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;

    pub fn run(ctx: *sdk.Ctx, in: In, granted: *const sdk.Grant) sdk.Error!Out {
        std.debug.assert(granted.allows());
        try valid_handle(in.group);

        if (try store.field_groups.get(ctx.db, ctx.arena, .custom_fields, in.group) != null) {
            return error.Conflict;
        }

        const rows = try store.field_groups.list(ctx.db, ctx.arena, .custom_fields);

        if (rows.len >= 256) {
            return error.Invalid;
        }

        return Update.run(ctx, in, granted);
    }
};

pub const Delete = struct {
    pub const shape = public.Delete;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;

    pub fn run(ctx: *sdk.Ctx, in: In, granted: *const sdk.Grant) sdk.Error!Out {
        std.debug.assert(granted.allows());
        try valid_handle(in.group);
        const found = try store.field_groups.get(ctx.db, ctx.arena, .custom_fields, in.group);

        if (found == null) {
            return error.NotFound;
        }

        const key = ctx.arena.dupe([]const u8, &.{in.group}) catch {
            return error.OutOfMemory;
        };

        const trash_id = try trash.keep(ctx, .{
            .kind = "field_group",
            .key = in.group,
            .label = std.fmt.allocPrint(ctx.arena, "Field group {s}", .{in.group}) catch {
                return error.OutOfMemory;
            },
            .roots = &.{.{
                .table = "field_groups",
                .column = "owner",
                .keys = key,
            }},
        });
        try store.field_groups.delete(ctx.db, .custom_fields, in.group);
        return .{
            .deleted = true,
            .trash = trash_id,
        };
    }
};

fn valid_location(ctx: *const sdk.Ctx, groups: model.field.conditions.Set) sdk.Error!bool {
    std.debug.assert(groups.len <= model.field.conditions.groups_max);
    std.debug.assert(ctx.now_ms >= 0);

    for (groups) |group| {
        for (group.rules) |rule| {
            // A group placed on records names `content` and the types (`products.product`),
            // which need not be there yet: a plugin places on another it is compatible with.
            const accepted = if (std.mem.eql(u8, rule.field, "destination"))
                std.meta.stringToEnum(Destination, rule.value) != null or
                    std.mem.eql(u8, rule.value, "content")
            else if (std.mem.eql(u8, rule.field, "type"))
                rule.value.len > 0 and rule.value.len <= model.content_type.handle_len_max
            else if (std.mem.eql(u8, rule.field, "role"))
                try sdk.stored_roles.exists(ctx, rule.value)
            else if (std.mem.eql(u8, rule.field, "media_type"))
                model.field.options.valid_media_type(rule.value)
            else if (std.mem.eql(u8, rule.field, "user"))
                try store.users.find_by_id(ctx.db, ctx.arena, rule.value) != null
            else
                model.field_group.find_rule(try registry.all_location_rules(ctx), rule.field) !=
                    null;
            if (!accepted) return false;
        }
    }

    return true;
}

test {
    _ = @import("custom_fields/tests.zig");
    _ = @import("custom_fields/claims.zig");
}

fn bound_location(
    arena: std.mem.Allocator,
    destination: []const u8,
    location: model.field.conditions.Set,
) sdk.Error!model.field.conditions.Set {
    const conditions = model.field.conditions;
    const Rules = []const conditions.Rule;
    std.debug.assert(location.len <= conditions.groups_max);
    std.debug.assert(std.meta.stringToEnum(Destination, destination) != null);
    const groups = try arena.alloc(conditions.Group, @max(1, location.len));

    for (groups, 0..) |*group, index| {
        const existing: Rules = if (location.len == 0) &.{} else location[index].rules;

        if (existing.len == conditions.rules_max) {
            return error.Invalid;
        }

        const rules = try arena.alloc(conditions.Rule, existing.len + 1);
        rules[0] = .{
            .field = "destination",
            .value = destination,
        };
        @memcpy(rules[1..], existing);
        group.* = .{
            .rules = rules,
        };
    }

    return groups;
}

/// How long the definition is as a stored setting holds it, counted as it is written out,
/// nothing kept.
fn stored_len(given: anytype) sdk.Error!u64 {
    std.debug.assert(store.settings.value_len_max > 0);

    var buffer: [256]u8 = undefined;
    var counting: std.Io.Writer.Discarding = .init(&buffer);

    // Dropped error: a writer that discards cannot fail to write.
    // JSON at the edge: the size of the definition in its stored form, the setting's limit.
    std.json.Stringify.value(given, .{}, &counting.writer) catch unreachable;

    return counting.fullCount();
}
