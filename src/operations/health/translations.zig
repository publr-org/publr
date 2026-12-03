//! Site Health's translations: the messages a language does not translate yet in one domain,
//! as a template to fill. Each domain's words are its own translation plugin's, so no two
//! translations of a message can disagree.
const std = @import("std");
const public = @import("../../publr/operations/health/translations.zig");
const sdk = @import("../../sdk.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

/// A place in a list the running server holds in memory, in the order it holds it: what a
/// page of it answers in `next` (`200`), read back from `after`.
pub fn position_of(after: []const u8) Error!u32 {
    if (after.len == 0) {
        return 0;
    }

    if (after.len > 10) {
        return error.Invalid;
    }

    std.debug.assert(after.len > 0 and after.len <= 10);

    return std.fmt.parseInt(u32, after, 10) catch error.Invalid;
}

pub const MissingTranslations = struct {
    pub const shape = public.MissingTranslations;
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

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.now_ms >= 0);

        const view = ctx.translations orelse return error.NotFound;

        for (view.coverage(view.context)) |coverage| {
            const same = std.mem.eql(u8, coverage.locale, in.locale) and
                std.mem.eql(u8, coverage.domain, in.domain);

            if (same) {
                return .{
                    .template = try template_of(ctx, coverage),
                    .missing = @intCast(coverage.missing.len),
                };
            }
        }

        return error.NotFound;
    }
};

/// The missing messages as a gettext template, its header naming the language and domain.
fn template_of(ctx: *Ctx, coverage: sdk.context.Coverage) Error![]const u8 {
    std.debug.assert(coverage.locale.len > 0);

    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    const writer = &out.writer;

    writer.print("# {s}: the messages of {s} not translated into {s} yet.\n" ++
        "msgid \"\"\nmsgstr \"\"\n\"Language: {s}\\n\"\n" ++
        "\"Content-Type: text/plain; charset=UTF-8\\n\"\n\n", .{
        coverage.label,
        coverage.domain,
        coverage.locale,
        coverage.locale,
    }) catch return error.OutOfMemory;

    for (coverage.missing) |message| {
        if (message.context.len > 0) {
            try quoted(writer, "msgctxt", message.context);
        }

        try quoted(writer, "msgid", message.id);
        writer.writeAll("msgstr \"\"\n\n") catch return error.OutOfMemory;
    }

    return out.written();
}

fn quoted(writer: *std.Io.Writer, keyword: []const u8, text: []const u8) Error!void {
    std.debug.assert(keyword.len > 0);

    writer.print("{s} \"", .{keyword}) catch return error.OutOfMemory;

    for (text) |char| {
        const written = switch (char) {
            '"' => writer.writeAll("\\\""),
            '\\' => writer.writeAll("\\\\"),
            '\n' => writer.writeAll("\\n"),
            else => writer.writeByte(char),
        };

        written catch return error.OutOfMemory;
    }

    writer.writeAll("\"\n") catch return error.OutOfMemory;
}
