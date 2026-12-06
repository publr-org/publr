//! `preset.list` and `preset.apply`: the kinds of app a project starts with or adds
//! (`server/presets.zig`). Applying one writes its app through `apps.write`, so it is
//! changed as any app file is (a drafts device is refused, the trash keeps nothing it did
//! not have); `serve` loads the folder on its own. Its plugins come from the marketplace,
//! which no request waits on: they are installed by the `install` job.
const std = @import("std");
const sdk = @import("../sdk.zig");
const public = @import("../publr/operations/preset.zig");
const presets = @import("../server/presets.zig");
const model_app = @import("../model/app.zig");
const apps = @import("apps.zig");
const jobs = @import("job.zig");
const market = @import("plugin/market.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const namespace = public.namespace;

pub const operations = [_]type{ List, Apply };

/// An `app.zon` read back, at most.
const zon_bytes_max: u32 = 64 << 10;
/// The apps looked at for a name or a place already taken, at most.
const apps_seen_max: u32 = 256;

pub const List = struct {
    pub const shape = public.List;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const find_words = shape.find_words;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const needs_no_site = shape.needs_no_site;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, _: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(presets.all.len > 0);

        const entries = ctx.arena.alloc(public.Entry, presets.all.len) catch {
            return error.OutOfMemory;
        };

        for (&presets.all, entries) |*preset, *entry| {
            entry.* = .{
                .name = preset.name,
                .label = preset.label,
                .description = preset.description,
                .app = preset.app,
                .plugins = preset.plugins,
                .steps = preset.steps,
                .questions = preset.questions,
            };
        }

        return .{
            .presets = entries,
        };
    }
};

pub const Apply = struct {
    pub const shape = public.Apply;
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

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const preset = presets.find(in.preset) orelse return ctx.refuse(&.{.{
            .field = "preset",
            .message = "No preset of that name: `publr preset list` names them.",
        }});
        const own_name = in.app.len == 0;
        const app = if (own_name) preset.app else in.app;

        if (!model_app.valid_name(app)) {
            return ctx.refuse(&.{.{
                .field = "app",
                .message = "An app's name is lower-case letters, digits and `_`, " ++
                    "starting with a letter, at most 32.",
            }});
        }

        if (in.ask.len > ask_len_max) {
            return ctx.refuse(&.{.{
                .field = "ask",
                .message = std.fmt.comptimePrint("At most {d} bytes.", .{ask_len_max}),
            }});
        }

        const path = if (own_name)
            preset.mount
        else
            std.fmt.allocPrint(ctx.arena, "/{s}", .{app}) catch return error.OutOfMemory;
        const mount: model_app.Mount = .{
            .path = path,
        };

        if (!model_app.valid_mount(mount)) {
            return ctx.refuse(&.{.{
                .field = "app",
                .message = "That name is one Publr keeps for itself: pick another.",
            }});
        }

        try refuse_taken(ctx, app, mount);
        try write_app(ctx, preset, app, mount);

        const asked: []const u8 = if (preset.plugins.len == 0) "" else try jobs.ask(
            ctx,
            "install",
            market.Installing{
                .names = preset.plugins,
            },
        );
        const message = presets.message_of(ctx.arena, preset, in.ask) catch {
            return error.OutOfMemory;
        };

        return .{
            .app = app,
            .path = path,
            .plugins = preset.plugins,
            .asked = asked,
            .steps = preset.steps,
            .message = message,
        };
    }
};

/// The person's words for the agent, at most.
const ask_len_max: u32 = 4000;

/// Refused when an app of this name is in the folder, or another app answers at `mount`.
fn refuse_taken(ctx: *Ctx, app: []const u8, mount: model_app.Mount) Error!void {
    std.debug.assert(app.len > 0);

    const folder = ctx.apps orelse return error.Unavailable;
    const cwd = std.Io.Dir.cwd();
    var root = cwd.openDir(ctx.io, folder.dir, .{
        .iterate = true,
    }) catch |err| {
        // No apps folder yet: nothing is taken.
        return if (err == error.FileNotFound) {} else error.Unavailable;
    };
    defer root.close(ctx.io);

    var iterator = root.iterate();
    var seen: u32 = 0;

    while (iterator.next(ctx.io) catch return error.Unavailable) |entry| {
        if (entry.kind != .directory) {
            continue;
        }

        seen += 1;

        if (seen > apps_seen_max) {
            break;
        }

        const config = config_of(ctx, root, entry.name) orelse {
            if (std.mem.eql(u8, entry.name, app)) {
                return taken(ctx, "A folder of that name is in `apps/` already: give the " ++
                    "app another name (`app`).");
            }

            continue;
        };

        if (std.mem.eql(u8, entry.name, app) or std.mem.eql(u8, config.name, app)) {
            return taken(ctx, "An app of that name is there already: give the new one " ++
                "another name (`app`).");
        }

        if (model_app.valid_mount(config.mount) and model_app.same_place(config.mount, mount)) {
            return taken(ctx, "Another app answers there already: give the new one a " ++
                "name (`app`) and it answers at `/<app>`.");
        }
    }
}

fn taken(ctx: *Ctx, comptime message: []const u8) Error!void {
    return ctx.refuse(&.{.{
        .field = "app",
        .message = message,
    }});
}

/// An app folder's `app.zon`, or null when it has none Publr reads.
fn config_of(ctx: *Ctx, root: std.Io.Dir, folder: []const u8) ?model_app.Config {
    std.debug.assert(folder.len > 0);

    const path = std.fs.path.join(ctx.arena, &.{ folder, "app.zon" }) catch return null;
    const limit: std.Io.Limit = .limited(zon_bytes_max);
    const text = root.readFileAllocOptions(ctx.io, path, ctx.arena, limit, .of(u8), 0) catch
        return null;
    var diagnostics: std.zon.parse.Diagnostics = undefined;

    return std.zon.parse.fromSlice(model_app.Config, .{
        .gpa = ctx.arena,
        .arena = ctx.arena,
        .source = text,
        .diagnostics = &diagnostics,
    }) catch null;
}

/// The preset's files and an `app.zon` naming the app, its place, today's API and the
/// preset, each written through `apps.write`.
fn write_app(
    ctx: *Ctx,
    preset: *const presets.Preset,
    app: []const u8,
    mount: model_app.Mount,
) Error!void {
    std.debug.assert(preset.files.len > 0);
    std.debug.assert(mount == .path);

    const SDK = @import("../server/registry.zig").SDK;
    const today = try today_of(ctx);
    const zon = std.fmt.allocPrint(ctx.arena,
        \\.{{
        \\    .name = "{s}",
        \\    .label = "{s}",
        \\    .api = "{s}",
        \\    .preset = "{s}",
        \\    .mount = .{{
        \\        .path = "{s}",
        \\    }},
        \\}}
        \\
    , .{ app, preset.app_label, today, preset.name, mount.path }) catch return error.OutOfMemory;

    try write_file(ctx, SDK, app, "app.zon", zon);

    for (preset.files) |file| {
        const data = std.mem.replaceOwned(u8, ctx.arena, file.data, "__api__", today) catch {
            return error.OutOfMemory;
        };

        try write_file(ctx, SDK, app, file.path, data);
    }
}

fn write_file(
    ctx: *Ctx,
    comptime SDK: type,
    app: []const u8,
    path: []const u8,
    data: []const u8,
) Error!void {
    std.debug.assert(path.len > 0);

    const full = std.fs.path.join(ctx.arena, &.{ app, path }) catch return error.OutOfMemory;

    _ = try SDK.dispatch(ctx, apps.Write, .{
        .path = full,
        .content = data,
    });
}

/// Today as `2026-12-04`, the site's time: the day of the API an app made now is written
/// against.
fn today_of(ctx: *Ctx) Error![]const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    const epoch: std.time.epoch.EpochSeconds = .{
        .secs = @intCast(@divFloor(ctx.now_ms, 1000)),
    };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    return std.fmt.allocPrint(ctx.arena, "{d}-{d:0>2}-{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
    }) catch error.OutOfMemory;
}
