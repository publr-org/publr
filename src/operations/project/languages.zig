//! `project.languages`: the site's languages as a plugin keeps words per language.

const std = @import("std");
const sdk = @import("../../sdk.zig");
const public = @import("../../publr/operations/project/languages.zig");
const site_dimensions = @import("../dimensions.zig");
const admin_language = @import("../user/language.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const Language = public.Language;

pub const Languages = struct {
    pub const shape = public.Languages;
    pub const name = shape.name;
    pub const open = shape.open;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, _: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.now_ms >= 0);

        const values = try site_dimensions.addressed_values(ctx);

        if (values.len == 0) {
            return .{
                .languages = try spoken(ctx),
            };
        }

        const out = try ctx.arena.alloc(Language, values.len);

        for (values, out) |value, *language| {
            language.* = .{
                .code = value.code,
                .label = value.label,
                .main = value.main,
                .address = if (value.main) "" else value.address,
            };
        }

        std.debug.assert(out.len == values.len);

        return .{
            .languages = out,
        };
    }
};

/// A site without languages of its own: the one it speaks, its admin's default.
fn spoken(ctx: *Ctx) Error![]const Language {
    std.debug.assert(ctx.now_ms >= 0);

    const chosen = try admin_language.site_speaks(ctx);
    const code = if (chosen.len == 0) "en" else chosen;
    const out = try ctx.arena.alloc(Language, 1);

    out[0] = .{
        .code = code,
        .label = code,
        .main = true,
    };

    for (try admin_language.choices(ctx)) |choice| {
        if (std.mem.eql(u8, choice.locale, code)) {
            out[0].label = choice.label;
        }
    }

    std.debug.assert(out[0].label.len > 0);

    return out;
}
