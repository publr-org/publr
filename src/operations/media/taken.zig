//! A visitor's file, checked against its field's rule and kept as a private file of the
//! plugin's own media type before the operation it came with runs.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const public = @import("../../publr/operations/media/taken.zig");
const model = @import("../../model.zig");
const registry = @import("../../server/registry.zig");
const files_module = @import("../../lib/files.zig");
const library = @import("library.zig");
const upload = @import("upload.zig");
const uploads = @import("../../sdk/uploads.zig");
const sealed_file = @import("../../model/sealed_file.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const media = model.media;

comptime {
    // A visitor's file may be as large as the site keeps one (the browser build keeps less).
    const native = !@import("builtin").cpu.arch.isWasm();

    std.debug.assert(!native or model.upload.bytes_max == files_module.bytes_max);
}

pub const operations = [_]type{Take};

pub const Take = struct {
    pub const shape = public.Take;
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
        const files = try library.files_of(ctx);
        defer files.remove(.incoming, in.upload);

        const def = try type_of(ctx, in.operation, rule);

        if (def.vault != null and def.vault.?.encrypted == .end_to_end) {
            return sealed(ctx, files, def, rule, in.upload);
        }

        const found = media.kind_of(in.filename);
        const known = media.valid_filename(in.filename) and found != null;

        if (!known or !model.upload.accepts(rule, found.?.mime_type)) {
            return refuse(ctx, in.field, "This kind of file is not taken here.");
        }

        if (!library.takes(def, found.?.family)) {
            return refuse(ctx, in.field, "This kind of file is not taken here.");
        }

        // The field's size, and never past what the site keeps of a file (the browser build's
        // is smaller).
        const most = @min(rule.max_size, files_module.bytes_max);
        const limit: u32 = @intCast(most + 1);
        const bytes = files.read(library.file_allocator, .incoming, in.upload, limit) catch |err| {
            return if (err == error.TooLarge) too_large(ctx, rule) else library.fail(err);
        };
        defer library.file_allocator.free(bytes);

        if (bytes.len > most) {
            return too_large(ctx, rule);
        }

        if (bytes.len == 0 or !media.matches(found.?, bytes)) {
            return refuse(ctx, in.field, "The file is not what its name says it is.");
        }

        const item = try upload.keep(ctx, files, def, in.filename, bytes, .{
            .private = true,
        });

        return .{
            .id = item.id,
            .filename = item.filename,
            .mime_type = item.mime_type,
            .size = item.size,
        };
    }
};

/// A file sealed in its sender's browser (its type's vault is end to end): only its layout
/// and size are checked, nothing else of it can be.
fn sealed(
    ctx: *Ctx,
    files: files_module.Files,
    def: model.content_type.Def,
    rule: model.upload.Rule,
    token: []const u8,
) Error!Take.Out {
    std.debug.assert(def.vault != null);
    std.debug.assert(rule.max_size > 0);

    const kept_max = @min(rule.max_size, files_module.bytes_max);
    const most = sealed_file.sealed_size(kept_max, sealed_file.meta_max);
    const limit: u32 = @intCast(most + 1);
    const bytes = files.read(library.file_allocator, .incoming, token, limit) catch |err| {
        return if (err == error.TooLarge) too_large(ctx, rule) else library.fail(err);
    };
    defer library.file_allocator.free(bytes);

    const head = sealed_file.head_of(bytes) orelse {
        return refuse(ctx, rule.field, "This file is sealed in your browser before it is " ++
            "sent: send it from its page with JavaScript on.");
    };

    if (head.size > rule.max_size) {
        return too_large(ctx, rule);
    }

    if (head.size == 0) {
        return refuse(ctx, rule.field, "The file is empty.");
    }

    const item = try upload.keep_sealed(ctx, files, def, bytes);

    return .{
        .id = item.id,
        .filename = item.filename,
        .mime_type = item.mime_type,
        .size = head.size,
    };
}

/// The field's media type: one the operation's own plugin declares.
fn type_of(
    ctx: *Ctx,
    operation_name: []const u8,
    rule: model.upload.Rule,
) Error!model.content_type.Def {
    std.debug.assert(operation_name.len > 0);
    std.debug.assert(rule.type.len > 0);

    const dot = std.mem.indexOfScalar(u8, operation_name, '.') orelse return error.Invalid;
    const def = (try library.media_type(ctx, rule.type)).def;

    if (!std.mem.eql(u8, def.owner, operation_name[0..dot])) {
        return error.Denied;
    }

    return def;
}

fn refuse(ctx: *Ctx, field: []const u8, message: []const u8) Error {
    std.debug.assert(field.len > 0);
    std.debug.assert(message.len > 0);

    return ctx.refuse(try uploads.problem(ctx, field, message));
}

fn too_large(ctx: *Ctx, rule: model.upload.Rule) Error {
    std.debug.assert(rule.max_size > 0);
    std.debug.assert(rule.field.len > 0);

    const whole_mib = rule.max_size >= 1 << 20;
    const amount = if (whole_mib) rule.max_size >> 20 else @max(rule.max_size >> 10, 1);
    const unit = if (whole_mib) "MB" else "KB";
    const message = try std.fmt.allocPrint(
        ctx.arena,
        "The file is larger than {d} {s}; send a smaller one.",
        .{ amount, unit },
    );

    return refuse(ctx, rule.field, message);
}
