const std = @import("std");
const sdk = @import("../sdk.zig");
const public = @import("../publr/operations/content_type.zig");
const model = @import("../model.zig");
const record = @import("record.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const content_type = model.content_type;
const definition = record.domain.definition;
const definition_module = @import("document/definition.zig");
const hints = @import("hints.zig");
const Def = content_type.Def;

pub const namespace = public.namespace;

pub const Summary = definition_module.Summary;
pub const Problem = model.field.Problem;
pub const find = definition.find;
pub const find_raw = definition.find_raw;
pub const visible = definition.visible;
pub const visible_type = definition.visible_type;
pub const brief_of = definition.brief_of;

pub const example_definition = public.example_definition;

pub const Create = struct {
    pub const shape = public.Create;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const find_words = shape.find_words;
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

        try refuse_settings(ctx, in.definition);

        const row = try definition.create(ctx, in.definition);
        const added = try hints.added_names(ctx.arena, row.def.fields, &[_]model.field.Def{});

        return .{
            .id = row.id,
            .handle = row.def.handle,
            .hints = try hints.for_fields(ctx, added),
        };
    }
};

pub const Update = struct {
    pub const shape = public.Update;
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

        if (in.type.len > 64 << 10) {
            return error.Invalid;
        }

        try refuse_settings(ctx, in.definition);

        const before = try definition.find_raw(ctx, in.type);
        const updated = try definition.update(ctx, in.type, in.definition, in.drop_content);
        const held = if (before) |row| row.def.fields else &.{};
        const added = try hints.added_names(ctx.arena, in.definition.fields, held);

        return .{
            .id = updated.id,
            .handle = updated.handle,
            .records_rewritten = updated.rewritten,
            .values_dropped = updated.dropped,
            .hints = try hints.for_fields(ctx, added),
        };
    }
};

pub const AddField = struct {
    pub const shape = public.AddField;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const find_words = shape.find_words;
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

        if (in.type.len > 64 << 10 or in.after_field.len > 64 << 10) {
            return error.Invalid;
        }

        const row = try definition.find_raw(ctx, in.type) orelse return error.NotFound;
        const held = row.def.fields;
        const at = try place_of(ctx, held, in.field.name, in.after_field);
        const fields = try ctx.arena.alloc(model.field.Def, held.len + 1);

        @memcpy(fields[0..at], held[0..at]);
        fields[at] = in.field;
        @memcpy(fields[at + 1 ..], held[at..]);

        var changed = row.def;

        changed.fields = fields;

        const updated = try definition.update(ctx, in.type, changed, false);
        const added = try hints.added_names(ctx.arena, fields, held);

        std.debug.assert(updated.dropped == 0);

        return .{
            .id = updated.id,
            .handle = updated.handle,
            .hints = try hints.for_fields(ctx, added),
        };
    }

    /// Where the new field goes: after the field `after` names, or last. A name taken, or an
    /// `after` the type lacks, is refused beside its field.
    fn place_of(
        ctx: *Ctx,
        held: []const model.field.Def,
        new_name: []const u8,
        after: []const u8,
    ) Error!u32 {
        std.debug.assert(held.len < 1 << 16);

        var at: ?u32 = if (after.len == 0) @intCast(held.len) else null;

        for (held, 0..) |field, index| {
            if (std.mem.eql(u8, field.name, new_name)) {
                return ctx.refuse(&.{.{
                    .field = "field",
                    .message = "The type has a field of that name already: change it with " ++
                        "`content_type update`",
                }});
            }

            if (after.len > 0 and std.mem.eql(u8, field.name, after)) {
                at = @intCast(index + 1);
            }
        }

        return at orelse ctx.refuse(&.{.{
            .field = "after_field",
            .message = "The type has no field of that name",
        }});
    }
};

pub const Get = struct {
    pub const shape = public.Get;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        if (in.type.len > 64 << 10) {
            return error.Invalid;
        }

        std.debug.assert(granted.allows());

        const row = try definition.get(ctx, granted, in.type);

        return .{
            .id = row.id,
            .definition = row.def,
            .created_at = row.created_at,
            .updated_at = row.updated_at,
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
    pub const field_docs = shape.field_docs;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);
        std.debug.assert(granted.allows());

        if (in.limit == 0 or in.limit > sdk.operation.page_limit_max) {
            return error.Invalid;
        }

        const listed = try definition.list(ctx, granted, .{
            .offset = in.offset,
            .limit = in.limit,
        });

        return .{
            .types = listed.summaries,
            .total = listed.total,
        };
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
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (in.type.len > 64 << 10) {
            return error.Invalid;
        }

        const deleted = try definition.delete(ctx, in.type, in.force);

        return .{
            .deleted = deleted.deleted,
            .handle = deleted.handle,
            .records_removed = deleted.removed,
            .trash = deleted.trash,
        };
    }
};

pub const Validate = struct {
    pub const shape = public.Validate;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        const report = try definition.validate(ctx, in.definition);

        return .{
            .valid = report.valid,
            .problems = report.problems,
        };
    }
};

pub const operations = [_]type{ Create, Update, AddField, Get, List, Delete, Validate };

/// Settings are not content: they are made with `settings.define`. Only a person editing
/// a settings section's fields in the admin (Structure › Settings) reaches one here, and
/// Publr itself applying a compiled-in plugin's `record.define(.kind = .settings)`.
fn refuse_settings(ctx: *Ctx, def: Def) Error!void {
    std.debug.assert(ctx.now_ms >= 0);

    if (def.kind != .settings or ctx.caller == .user or ctx.caller == .system) {
        return;
    }

    return ctx.fail(.{
        .name = "SettingsAreNotContent",
        .status = 400,
        .message = "Settings are not a content type: make them with `settings define`. " ++
            "A page of the site, the home page included, is a record of a page type",
    });
}

test "definition input limits are checked before preparation and domain checks" {
    const registry = @import("../server/registry.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var ctx = harness.ctx(.system);
    const field_text = "{\"name\":\"name\",\"label\":\"Name\",\"kind\":\"string\"}";
    const too_many_fields = "{\"handle\":\"bad\",\"name\":\"Bad\",\"fields\":[" ++
        repeated(64, field_text ++ ",") ++ field_text ++ "]}";
    const too_many_statuses = "{\"handle\":\"bad\",\"name\":\"Bad\",\"fields\":[],\"statuses\":[" ++
        repeated(64, "\"draft\",") ++ "\"draft\"]}";

    for ([_][]const u8{ too_many_fields, too_many_statuses }) |input_text| {
        try std.testing.expectError(error.Invalid, registry.SDK.dispatch(&ctx, Create, .{
            .definition = try content_type.read(ctx.arena, input_text),
        }));
        try std.testing.expectEqual(@as(u32, 0), ctx.db.transaction_depth);
    }
}

/// `text` written `count` times over.
inline fn repeated(comptime count: u32, comptime text: []const u8) *const [count * text.len]u8 {
    const copies: [count][text.len]u8 = @splat(text[0..text.len].*);
    return @ptrCast(&copies);
}

test "a list's menu parents and saved view outlive the memory it read them in" {
    const registry = @import("../server/registry.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var ctx = harness.ctx(.system);
    const text = "{\"handle\":\"dish\",\"name\":\"Dish\",\"fields\":[]," ++
        "\"menu\":{\"parents\":[\"shop.store\"]}," ++
        "\"view\":{\"columns\":[\"title\"],\"order\":\"title\"," ++
        "\"filters\":[{\"key\":\"status\",\"operator\":\"is\",\"value\":\"draft\"}]}}";

    _ = try registry.SDK.dispatch(&ctx, Create, .{
        .definition = try content_type.read(ctx.arena, text),
    });

    const listed = try registry.SDK.dispatch(&ctx, List, .{});
    // What the list read its chunks in is used again by the next work.
    const scratch = try ctx.scratch();

    @memset(scratch.fixed.buffer[scratch.fixed.end_index..], 0xaa);

    var found = false;

    for (listed.types) |summary| {
        if (!std.mem.eql(u8, summary.handle, "dish")) continue;

        found = true;
        try std.testing.expectEqualStrings("shop.store", summary.menu_parents[0]);
        try std.testing.expectEqualStrings("title", summary.view.columns[0]);
        try std.testing.expectEqualStrings("draft", summary.view.filters[0].value);
        try std.testing.expectEqualStrings("title", summary.view.order.?);
    }

    try std.testing.expect(found);
}
