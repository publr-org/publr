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
pub const Value = public.Value;

pub const operations = [_]type{ List, Approve, Revoke, Set, Pages };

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
            try shown.append(ctx.arena, try shown_of(ctx, in.plugin, script));
        }

        return .{
            .scripts = shown.items,
        };
    }
};

/// A script as the administrator reads it: approved or not, its settings filled in or not.
fn shown_of(ctx: *Ctx, plugin: []const u8, script: model.SiteScript) Error!Shown {
    std.debug.assert(plugin.len > 0);

    const well_made = model.problem(script) == null;
    const values = if (well_made) try site_scripts.values_of(ctx, plugin, script) else &.{};
    const settings = try ctx.arena.alloc(public.SettingShown, script.settings.len);

    for (script.settings, settings) |setting, *one| {
        var value: []const u8 = "";

        for (values) |kept| {
            if (std.mem.eql(u8, kept.name, setting.name)) {
                value = kept.value;
            }
        }

        one.* = .{
            .name = setting.name,
            .label = setting.label,
            .help = setting.help,
            .required = setting.required,
            .value = value,
        };
    }

    return .{
        .name = script.name,
        .reason = script.reason,
        .src = script.src,
        .address = if (well_made and script.src.len > 0)
            try model.filled_src(ctx.arena, script, values)
        else
            "",
        .file_bytes = @intCast(@min(script.body.len, std.math.maxInt(u32))),
        .approved = well_made and try site_scripts.is_approved(ctx, plugin, script),
        .ready = model.ready(script, values),
        .settings = settings,
    };
}

/// How many of the site's pages one call asks about at most, before it says where to go on.
const pages_scanned_max: u32 = 500;

const Listing = @FieldType(sdk.context.AppsFolder, "pages");

/// Every page of the site, built yet or not, asked in order which scripts go on it, from
/// the one after `in.after` (a count of pages asked); `next` the count to go on from.
fn every_page(
    ctx: *Ctx,
    context: *anyopaque,
    listing: @typeInfo(Listing).optional.child,
    in: Pages.In,
) Error!Pages.Out {
    std.debug.assert(in.limit > 0);
    std.debug.assert(in.plugin.len > 0);

    const all = listing(context, ctx.arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Failed,
    };
    var start: u32 = 0;

    if (in.after.len > 0) {
        // Dropped error: `after` is a count this operation gave; anything else is the caller's.
        start = std.fmt.parseInt(u32, in.after, 10) catch return error.Invalid;
    }

    const site_output = @import("../sdk/site_output.zig");
    var pages: std.ArrayList(public.Placed) = .empty;
    var at: u32 = @min(start, @as(u32, @intCast(all.len)));
    var asked: u32 = 0;

    while (at < all.len and pages.items.len < in.limit and asked < pages_scanned_max) {
        const one = all[at];

        at += 1;
        asked += 1;

        const on = try site_output.scripts_on(ctx, one.page);

        for (on) |placed| {
            const same = std.mem.eql(u8, placed.plugin, in.plugin) and
                std.mem.eql(u8, placed.name, in.script);

            if (same) {
                try pages.append(ctx.arena, .{
                    .app = one.page.app,
                    .path = one.address,
                });

                break;
            }
        }
    }

    return .{
        .pages = pages.items,
        .next = if (at < all.len) try std.fmt.allocPrint(ctx.arena, "{d}", .{at}) else "",
    };
}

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

pub const Set = struct {
    pub const shape = public.Set;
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

        // What is kept: every value given, the rest as they were.
        const script = site_scripts.find(ctx, in.plugin, in.script) orelse
            return error.NotFound;
        var merged: std.ArrayList(model.Value) = .empty;

        for (try site_scripts.values_of(ctx, in.plugin, script)) |kept| {
            if (given_of(in.values, kept.name) == null) {
                try merged.append(ctx.arena, kept);
            }
        }

        for (in.values) |one| {
            if (one.value.len > 0) {
                try merged.append(ctx.arena, .{
                    .name = one.name,
                    .value = one.value,
                });
            }
        }

        try site_scripts.set_values(ctx, in.plugin, in.script, merged.items);

        return .{
            .ready = model.ready(script, merged.items),
        };
    }
};

fn given_of(values: []const public.Value, name: []const u8) ?public.Value {
    std.debug.assert(values.len <= 64);

    for (values) |one| {
        if (std.mem.eql(u8, one.name, name)) {
            return one;
        }
    }

    return null;
}

pub const Pages = struct {
    pub const shape = public.Pages;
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

        if (in.limit == 0 or in.limit > sdk.operation.page_limit_max) {
            return error.Invalid;
        }

        // Not added, or waiting for its settings: on no page.
        if (try site_scripts.approved(ctx, in.plugin, in.script) == null) {
            return .{
                .pages = &.{},
                .next = "",
            };
        }

        if (ctx.apps) |apps| {
            if (apps.pages) |listing| {
                return every_page(ctx, apps.context, listing, in);
            }
        }

        // No apps served here: the pages built ahead that carry it, as the index knows them.
        const deps = @import("../lib/deps.zig");
        var index: deps.Index = .{
            .db = ctx.db,
            .options = .{
                .quiet_ms = deps.quiet_ms,
            },
        };
        const key = try site_scripts.page_key(ctx.arena, in.plugin, in.script);
        const found = index.affected_page(ctx.arena, &.{key}, in.after, in.limit);

        const page = found catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Failed,
        };
        var pages: std.ArrayList(public.Placed) = .empty;

        for (page.artifacts) |artifact| {
            const colon = std.mem.indexOfScalar(u8, artifact, ':') orelse continue;

            // A page, not an island's fragment.
            if (colon + 1 < artifact.len and artifact[colon + 1] == '/') {
                try pages.append(ctx.arena, .{
                    .app = artifact[0..colon],
                    .path = artifact[colon + 1 ..],
                });
            }
        }

        return .{
            .pages = pages.items,
            .next = page.next,
        };
    }
};
