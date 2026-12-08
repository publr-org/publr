//! The scripts plugins may put on the site's pages, and the administrator's approval of each
//! (`sdk/site_scripts.zig` keeps them).
const std = @import("std");
const sdk = @import("../sdk.zig");
const site_scripts = @import("../sdk/site_scripts.zig");
const model = @import("../model/site_script.zig");
const public = @import("../publr/operations/site_script.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const namespace = public.namespace;
pub const Shown = public.Shown;

pub const operations = [_]type{ List, Approve, Revoke };

const plugin_len_max: u32 = 64;

fn check(plugin: []const u8, script: []const u8) Error!void {
    std.debug.assert(model.name_len_max > 0);

    if (plugin.len == 0 or plugin.len > plugin_len_max) {
        return error.Invalid;
    }

    if (script.len == 0 or script.len > model.name_len_max) {
        return error.Invalid;
    }
}

pub const List = struct {
    pub const shape = public.List;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const output_docs = shape.output_docs;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        if (in.plugin.len == 0 or in.plugin.len > plugin_len_max) {
            return error.Invalid;
        }

        const declared = site_scripts.declared_of(ctx, in.plugin);
        var shown: std.ArrayList(Shown) = .empty;

        std.debug.assert(declared.len <= model.scripts_max);

        for (declared) |script| {
            const well_made = model.problem(script) == null;

            try shown.append(ctx.arena, .{
                .name = script.name,
                .reason = script.reason,
                .src = script.src,
                .file_bytes = @intCast(@min(script.body.len, std.math.maxInt(u32))),
                .approved = well_made and try site_scripts.is_approved(ctx, in.plugin, script),
            });
        }

        return .{
            .scripts = shown.items,
        };
    }
};

pub const Approve = struct {
    pub const shape = public.Approve;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const output_docs = shape.output_docs;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        try check(in.plugin, in.script);
        try site_scripts.approve(ctx, in.plugin, in.script);

        return .{
            .approved = true,
        };
    }
};

pub const Revoke = struct {
    pub const shape = public.Revoke;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const output_docs = shape.output_docs;
    pub const field_docs = shape.field_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        try check(in.plugin, in.script);
        try site_scripts.revoke(ctx, in.plugin, in.script);

        return .{
            .approved = false,
        };
    }
};
