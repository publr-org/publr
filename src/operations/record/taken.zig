//! A record a visitor's browser sealed (`publr.Sealed`), checked against its field's rule and
//! kept as a record of the plugin's own type, title in clear, before the operation it came
//! with runs.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const public = @import("../../publr/operations/record/taken.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const registry = @import("../../server/registry.zig");
const library = @import("../media/library.zig");
const uploads = @import("../../sdk/uploads.zig");
const upload = @import("../media/upload.zig");
const content_types = @import("../content_type.zig");
const sealing = @import("../document/sealing.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const sealed_record = model.sealed_record;

pub const TakeSealed = struct {
    pub const shape = public.TakeSealed;
    pub const name = shape.name;
    pub const operator_only = shape.operator_only;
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
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (ctx.caller != .system) {
            return error.Denied;
        }

        if (in.operation.len == 0 or in.field.len == 0 or !upload.valid_token(in.upload)) {
            return error.Invalid;
        }

        const rules = uploads.rules_of(registry.SDK, ctx, in.operation);
        const rule = model.upload.rule_of(rules, in.field) orelse return error.Invalid;

        if (!rule.sealed) {
            return error.Invalid;
        }

        const files = try library.files_of(ctx);
        defer files.remove(.incoming, in.upload);

        const row = try type_of(ctx, in.operation, rule);
        const limit: u32 = @intCast(rule.max_size + 1);
        const bytes = files.read(library.file_allocator, .incoming, in.upload, limit) catch |err| {
            return if (err == error.TooLarge) too_large(ctx, rule) else library.fail(err);
        };
        defer library.file_allocator.free(bytes);

        if (bytes.len > rule.max_size) {
            return too_large(ctx, rule);
        }

        const holder = sealed_record.holder_of(bytes) orelse {
            return refuse(ctx, rule.field, "This is sealed in your browser before it is " ++
                "sent: send it from its page with JavaScript on.");
        };

        return kept(ctx, row, in.title, .{
            .sealed = try sealed_record.text_of(ctx.arena, bytes),
            .holder = try ctx.arena.dupe(u8, &std.fmt.bytesToHex(holder, .lower)),
        });
    }
};

/// The record made: its title (the type's name when none came) and its sealed rows.
fn kept(
    ctx: *Ctx,
    row: store.content_types.Row,
    title: []const u8,
    rows: store.sealed_records.Kept,
) Error!TakeSealed.Out {
    std.debug.assert(sealing.end_to_end(row.def));
    std.debug.assert(rows.sealed.len > 0);

    const def = row.def;
    const record = @import("../record.zig");
    const named = if (title.len > 0) title else def.name;
    var document: std.json.ObjectMap = .empty;

    try document.put(ctx.arena, def.title_field, .{
        .string = named,
    });

    const text = std.json.Stringify.valueAlloc(ctx.arena, std.json.Value{
        .object = document,
    }, .{}) catch return error.OutOfMemory;
    const created = try registry.SDK.dispatch(ctx, record.Create, .{
        .type = def.handle,
        .document = .{
            .text = text,
        },
    });

    for (try store.values.slots_of(ctx.db, ctx.arena, created.id)) |slot| {
        try store.sealed_records.put(ctx.db, created.id, slot, row.id, rows);
    }

    _ = try registry.SDK.dispatch(ctx, record.Publish, .{
        .id = created.id,
    });

    return .{
        .id = created.id,
        .title = named,
    };
}

/// The field's record type: one the operation's own plugin declares, in a vault that is end
/// to end.
fn type_of(
    ctx: *Ctx,
    operation_name: []const u8,
    rule: model.upload.Rule,
) Error!store.content_types.Row {
    std.debug.assert(operation_name.len > 0);
    std.debug.assert(rule.type.len > 0);

    const dot = std.mem.indexOfScalar(u8, operation_name, '.') orelse return error.Invalid;
    const row = try content_types.find_raw(ctx, rule.type) orelse return error.NotFound;

    if (!std.mem.eql(u8, row.def.owner, operation_name[0..dot])) {
        return error.Denied;
    }

    if (!sealing.end_to_end(row.def)) {
        return error.Invalid;
    }

    return row;
}

fn refuse(ctx: *Ctx, field: []const u8, message: []const u8) Error {
    std.debug.assert(field.len > 0);
    std.debug.assert(message.len > 0);

    return ctx.refuse(try uploads.problem(ctx, field, message));
}

fn too_large(ctx: *Ctx, rule: model.upload.Rule) Error {
    std.debug.assert(rule.max_size > 0);
    std.debug.assert(rule.sealed);

    const amount = @max(rule.max_size >> 10, 1);
    const message = try std.fmt.allocPrint(
        ctx.arena,
        "This is longer than {d} KB; send less.",
        .{amount},
    );

    return refuse(ctx, rule.field, message);
}
