//! Publr's marketplace from a project: which of its plugins what someone wants needs
//! (`plugin.find`, decided by the marketplace on its side), and installing one with what it
//! requires (`plugin.install`). The catalog is the one `catalog.zig` reads. Both reach
//! another server, so both answer at once and run as core's queued work (`job.zig`).

const std = @import("std");
const public = @import("../../publr/operations/plugin/market.zig");
const builtin = @import("builtin");
const sdk = @import("../../sdk.zig");
const store = @import("../../store.zig");
const catalog = @import("../ai/catalog.zig");
const lifecycle = @import("lifecycle.zig");
const missing = @import("missing.zig");
const entry_of = catalog.entry_of;
const timed = @import("../http_timed.zig");
const jobs = @import("../job.zig");
const setup = @import("../ai/setup.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const operations = [_]type{ Find, Install };

/// Where the marketplace decides, under its address.
const select_path = "/_actions/app.marketplace.select";
const selected_path = "/_actions/app.marketplace.selected";
const request_len_max: u32 = 4000;
const answer_bytes_max: u32 = 256 << 10;
/// How deep requirements go: a plugin that requires one that requires one…
const requires_depth_max: u32 = 8;

pub const Pick = public.Pick;

pub const Find = struct {
    pub const shape = public.Find;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const Found = shape.Found;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());

        const characters = std.unicode.utf8CountCodepoints(in.request) catch in.request.len;

        if (characters > request_len_max) {
            return ctx.refuse(&.{.{
                .field = "request",
                .message = std.fmt.comptimePrint("A request is at most {d} characters.", .{
                    request_len_max,
                }),
            }});
        }

        if (std.mem.trim(u8, in.request, " \n\t").len == 0) {
            return error.Invalid;
        }

        return .{
            .asked = try jobs.ask(ctx, "find", Finding{
                .request = in.request,
            }),
        };
    }
};

pub const Finding = struct {
    asked: []const u8 = "",
    request: []const u8,
};

/// The `find` job: the plugins the marketplace picks, or, from a folder, every plugin there
/// that builds something; kept for whoever asked.
pub fn find_job(ctx: *Ctx, in: Finding) Error!void {
    std.debug.assert(ctx.job.len > 0);
    std.debug.assert(in.asked.len > 0);

    const installed = try installed_names(ctx);
    const source = catalog.source();

    if (web(source)) {
        // The marketplace keeps the request and decides in its own time: its picks are
        // asked for a moment later (`find_wait`).
        const kept = selection(ctx, source, in.request, installed) catch |err| {
            if (err == error.OutOfMemory) {
                return error.OutOfMemory;
            }

            return answer_listed(ctx, in.asked);
        };

        return jobs.enqueue_at(ctx, "find_wait", Waiting{
            .asked = in.asked,
            .selection = kept,
        }, ctx.now_ms + look_ms);
    }

    return answer_listed(ctx, in.asked);
}

/// Every catalog plugin that builds something and is not installed: a folder's answer, and
/// the web's when the marketplace cannot be asked, so the caller still has a list to choose
/// from.
fn answer_listed(ctx: *Ctx, asked: []const u8) Error!void {
    std.debug.assert(ctx.job.len > 0);
    std.debug.assert(asked.len > 0);

    const installed = try installed_names(ctx);
    const found = listed(ctx, installed) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        return jobs.fail(ctx, asked, jobs.problem_of(ctx, err));
    };

    return jobs.answer(ctx, asked, Find.Found{
        .plugins = found,
    });
}

pub const Install = struct {
    pub const shape = public.Install;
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
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (in.name.len == 0 or in.name.len > 64) {
            return error.Invalid;
        }

        return .{
            .asked = try jobs.ask(ctx, "install", Installing{
                .names = &.{in.name},
                .version = in.version,
            }),
        };
    }
};

/// What the `install` job installs, `plugin.install`'s and `ai.set_up`'s.
pub const Installing = struct {
    asked: []const u8 = "",
    names: []const []const u8,
    /// Model providers: each granted too what a provider needs to answer (`ai.set_up`).
    providers: bool = false,
    /// The one version of the first name to install; empty for the newest this Publr runs.
    version: []const u8 = "",
};

pub const Installed = struct {
    names: []const []const u8,
};

/// The `install` job: each module downloaded first, then all added and started in one
/// write, so a slow server never holds the database; how it went kept for whoever asked.
pub fn install_job(ctx: *Ctx, in: Installing) Error!void {
    std.debug.assert(ctx.job.len > 0);
    std.debug.assert(in.asked.len > 0);

    const names = installed_all(ctx, in) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        return jobs.fail(ctx, in.asked, jobs.problem_of(ctx, err));
    };

    return jobs.answer(ctx, in.asked, Installed{
        .names = names,
    });
}

fn installed_all(ctx: *Ctx, in: Installing) Error![]const []const u8 {
    std.debug.assert(in.names.len > 0);

    if (in.version.len > 0) {
        try same_version(ctx, in.names[0], in.version);
    }

    const file = try catalog.read(ctx);
    var order: std.ArrayList([]const u8) = .empty;

    for (in.names) |wanted| {
        if (entry_of(file, wanted) == null) {
            return ctx.fail(not_in_catalog);
        }

        try visit(ctx, file, wanted, &order, 0);
    }

    var entries: std.ArrayList(catalog.Entry) = .empty;

    for (order.items) |plugin| {
        const listed_entry = entry_of(file, plugin).?;
        const pinned = in.version.len > 0 and std.mem.eql(u8, plugin, in.names[0]);
        const wanted = if (pinned) in.version else "";
        var entry = if (listed_entry.needs_publr.len > 0)
            listed_entry
        else
            try catalog.chosen(ctx, listed_entry, wanted);

        // No version runs here: the refusal names the one asked for, or none.
        if (listed_entry.needs_publr.len > 0) {
            entry.version = wanted;
        }

        if (pinned and entry.module.len == 0 and entry.needs_publr.len == 0) {
            return ctx.fail(no_such_version);
        }

        entries.append(ctx.arena, entry) catch return error.OutOfMemory;
    }

    // Their translations into the site's languages come with them, where the marketplace
    // has them.
    const translated = try @import("translations.zig").wanted_with(ctx, order.items);

    entries.appendSlice(ctx.arena, translated) catch return error.OutOfMemory;

    const names = try add_and_enable(ctx, entries.items);

    if (in.providers) {
        for (order.items) |plugin| {
            try setup.grant_provider(ctx, plugin);
        }
    }

    return names;
}

/// Each entry's module downloaded first, then all added in one write, so a slow server never
/// holds the database, and enabled in order; one here already is only enabled, its module
/// fetched again when it is missing. Answers every name.
pub fn add_and_enable(ctx: *Ctx, entries: []const catalog.Entry) Error![]const []const u8 {
    std.debug.assert(entries.len <= 1024);

    if (entries.len == 0) {
        return &.{};
    }

    const checked = ctx.arena.alloc(?lifecycle.Checked, entries.len) catch {
        return error.OutOfMemory;
    };
    const names = ctx.arena.alloc([]const u8, entries.len) catch return error.OutOfMemory;

    for (entries, checked, names) |entry, *one, *name| {
        const there = try store.sandboxed_plugins.get(ctx.db, ctx.arena, entry.name);

        one.* = if (there) |row| try brought_back(ctx, entry, row) else try catalog.stage(
            ctx,
            entry,
        );
        name.* = entry.name;
    }

    var transaction = try ctx.db.transaction();
    errdefer transaction.rollback();

    for (checked) |one| {
        if (one) |module| {
            _ = try lifecycle.add(ctx, module);
        }
    }

    try transaction.commit();

    // Started through their operations, so what changes is heard as anyone's change is.
    const SDK = @import("../../server/registry.zig").SDK;

    _ = try SDK.dispatch(ctx, @import("../plugin.zig").Enable, .{
        .names = names,
    });

    return names;
}

/// The module of a plugin that is here, fetched again when it is missing: the version
/// installed, never another; null when it is not missing. Fails, saying what to do, when the
/// marketplace has not that very module.
fn brought_back(
    ctx: *Ctx,
    entry: catalog.Entry,
    row: store.sandboxed_plugins.Row,
) Error!?lifecycle.Checked {
    std.debug.assert(std.mem.eql(u8, entry.name, row.name));

    if (!try missing.is(ctx, row.hash)) {
        return null;
    }

    const installed = try catalog.chosen(ctx, entry, row.version);

    if (installed.module.len > 0 or installed.needs_publr.len > 0) {
        const checked = try catalog.stage(ctx, installed);

        if (std.mem.eql(u8, checked.staged.hash, row.hash)) {
            return checked;
        }
    }

    return ctx.fail(.{
        .name = "ModuleMissing",
        .status = 409,
        .message = try std.fmt.allocPrint(ctx.arena, "{s} {s}'s module is missing, and the " ++
            "marketplace does not have that module: build it from its source with " ++
            "`publr plugin build --name {s}`", .{ row.name, row.version, row.name }),
    });
}

/// `--version` names another version than the one here: installing never changes it, so it is
/// said rather than answered as done.
fn same_version(ctx: *Ctx, name: []const u8, wanted: []const u8) Error!void {
    std.debug.assert(name.len > 0);
    std.debug.assert(wanted.len > 0);

    const row = try store.sandboxed_plugins.get(ctx.db, ctx.arena, name) orelse return;

    if (std.mem.eql(u8, row.version, wanted)) {
        return;
    }

    return ctx.fail(.{
        .name = "OtherVersionInstalled",
        .status = 409,
        .message = try std.fmt.allocPrint(ctx.arena, "{s} {s} is installed, not {s}: " ++
            "installing does not change the version of a plugin that is here", .{
            name,
            row.version,
            wanted,
        }),
    });
}

const no_such_version: sdk.operation.Failure = .{
    .name = "NoSuchVersion",
    .status = 404,
    .message = "The marketplace never published that version of it",
};

const not_in_catalog: sdk.operation.Failure = .{
    .name = "NotInCatalog",
    .status = 404,
    .message = "No plugin of that name in the catalog",
};

/// `name` after everything it requires, each once.
fn visit(
    ctx: *Ctx,
    file: catalog.File,
    name: []const u8,
    order: *std.ArrayList([]const u8),
    depth: u32,
) Error!void {
    std.debug.assert(name.len > 0);

    if (depth > requires_depth_max) {
        return error.Invalid;
    }

    for (order.items) |done| {
        if (std.mem.eql(u8, done, name)) {
            return;
        }
    }

    const entry = entry_of(file, name) orelse return error.NotFound;

    for (entry.requires) |required| {
        try visit(ctx, file, required, order, depth + 1);
    }

    order.append(ctx.arena, entry.name) catch return error.OutOfMemory;
}

fn installed_names(ctx: *Ctx) Error![]const []const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    const rows = try store.sandboxed_plugins.list(ctx.db, ctx.arena);
    const names = ctx.arena.alloc([]const u8, rows.len) catch return error.OutOfMemory;

    for (rows, names) |row, *one| {
        one.* = row.name;
    }

    return names;
}

fn web(source: []const u8) bool {
    std.debug.assert(source.len > 0);

    return std.mem.startsWith(u8, source, "https://") or std.mem.startsWith(u8, source, "http://");
}

/// The catalog's plugins that build something, without asking anyone.
fn listed(ctx: *Ctx, installed: []const []const u8) Error![]const Pick {
    std.debug.assert(ctx.now_ms >= 0);

    const file = try catalog.read(ctx);
    var picks: std.ArrayList(Pick) = .empty;

    for (file.plugins) |entry| {
        const builds = std.mem.eql(u8, entry.kind, "feature");

        // One with no version this Publr runs is never offered: installing it would fail.
        if (!builds or entry.needs_publr.len > 0 or contains(installed, entry.name)) {
            continue;
        }

        picks.append(ctx.arena, .{
            .name = entry.name,
            .label = entry.label,
            .summary = entry.summary,
            .scope = entry.scope,
            .requires = entry.requires,
        }) catch return error.OutOfMemory;
    }

    return picks.items;
}

fn contains(names: []const []const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);

    for (names) |one| {
        if (std.mem.eql(u8, one, name)) {
            return true;
        }
    }

    return false;
}

/// What the marketplace at `source` answers `action` with, posted as a page of its own
/// would post it.
fn posted(ctx: *Ctx, source: []const u8, action: []const u8, body: []const u8) Error![]const u8 {
    std.debug.assert(source.len > 0);
    std.debug.assert(action.len > 0);

    if (builtin.os.tag == .wasi) {
        return error.Unavailable;
    }

    // Nothing a request waits on reaches another server.
    std.debug.assert(ctx.job.len > 0);

    const url = std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ source, action }) catch {
        return error.OutOfMemory;
    };

    // Never inside a write: what the run wrote so far commits first.
    try @import("../../sdk/job_write.zig").before_outside_call(ctx);

    const answered = timed.fetch(ctx.io, ctx.arena, .{
        .url = url,
        .method = .POST,
        .payload = body,
        .headers = &.{
            .{
                .name = "Content-Type",
                .value = "application/json",
            },
            .{
                .name = "Origin",
                .value = source,
            },
            .{
                .name = "Publr-Request",
                .value = "1",
            },
        },
        .body_max = answer_bytes_max,
    }, timed.timeout_ms) catch |err| {
        std.log.warn("plugin find: {t}", .{err});
        return ctx.fail(catalog.unreachable_failure);
    };

    if (answered.status != .ok) {
        std.log.warn("plugin find: {d}", .{@backingInt(answered.status)});
        return ctx.fail(catalog.unreachable_failure);
    }

    return answered.body;
}

/// The marketplace's selection for `request`: its id, answered at once, the picks read
/// later with `selected` (the `find_wait` job).
fn selection(
    ctx: *Ctx,
    source: []const u8,
    request: []const u8,
    installed: []const []const u8,
) Error![]const u8 {
    std.debug.assert(request.len > 0);

    // JSON at the edge: the request sent to the plugins server.
    const body = std.json.Stringify.valueAlloc(ctx.arena, .{
        .request = request,
        .installed = installed,
    }, .{}) catch return error.OutOfMemory;
    const Kept = struct {
        id: []const u8,
    };
    const answered = try posted(ctx, source, select_path, body);
    // JSON at the edge: the plugins server's answer.
    const kept = std.json.parseFromSliceLeaky(Kept, ctx.arena, answered, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return ctx.fail(catalog.unreachable_failure);

    return kept.id;
}

const Selected = struct {
    answered: bool = false,
    plugins: []const Pick = &.{},
    problem: []const u8 = "",
};

pub const Waiting = struct {
    asked: []const u8,
    /// The marketplace's selection.
    selection: []const u8,
    /// How many times it was asked already.
    looks: u32 = 0,
};

/// How often, and how many times, `find_wait` asks the marketplace for its picks.
const look_ms: i64 = 1500;
const looks_max: u32 = 80;

/// The `find_wait` job: the marketplace's picks for a selection, once it answered; asked
/// again a moment later while it has not.
pub fn wait_job(ctx: *Ctx, in: Waiting) Error!void {
    std.debug.assert(ctx.job.len > 0);
    std.debug.assert(in.selection.len > 0);

    // JSON at the edge: the request sent to the plugins server.
    const body = std.json.Stringify.valueAlloc(ctx.arena, .{
        .id = in.selection,
    }, .{}) catch return error.OutOfMemory;
    const text = posted(ctx, catalog.source(), selected_path, body) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        return answer_listed(ctx, in.asked);
    };
    // JSON at the edge: the plugins server's answer.
    const found = std.json.parseFromSliceLeaky(Selected, ctx.arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return answer_listed(ctx, in.asked);

    if (!found.answered) {
        if (in.looks + 1 >= looks_max) {
            return answer_listed(ctx, in.asked);
        }

        var again = in;

        again.looks += 1;

        return jobs.enqueue_at(ctx, "find_wait", again, ctx.now_ms + look_ms);
    }

    if (found.problem.len > 0) {
        return jobs.fail(ctx, in.asked, found.problem);
    }

    const plugins = runnable(ctx, found.plugins) catch |err| {
        if (err == error.OutOfMemory) {
            return error.OutOfMemory;
        }

        return jobs.fail(ctx, in.asked, jobs.problem_of(ctx, err));
    };

    return jobs.answer(ctx, in.asked, Find.Found{
        .plugins = plugins,
    });
}

/// The marketplace's picks this Publr runs a version of: one it cannot run is never offered,
/// since installing it would fail.
fn runnable(ctx: *Ctx, picks: []const Pick) Error![]const Pick {
    std.debug.assert(picks.len <= 1 << 16);
    std.debug.assert(ctx.job.len > 0);

    const file = try catalog.read(ctx);
    var kept: std.ArrayList(Pick) = .empty;

    for (picks) |one| {
        const entry = entry_of(file, one.name) orelse continue;

        if (entry.needs_publr.len == 0) {
            var picked = one;

            // The catalog's words for what it is not for, whatever the marketplace answered.
            picked.scope = entry.scope;
            kept.append(ctx.arena, picked) catch return error.OutOfMemory;
        }
    }

    return kept.items;
}

test "a plugin comes after what it requires, each once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var ctx = harness.ctx(.system);
    ctx.arena = arena_state.allocator();

    const file: catalog.File = .{
        .plugins = &.{
            .{
                .name = "products",
                .label = "Products",
            },
            .{
                .name = "cart",
                .label = "Cart",
                .requires = &.{"products"},
            },
            .{
                .name = "checkout",
                .label = "Checkout",
                .requires = &.{ "cart", "products" },
            },
        },
    };
    var order: std.ArrayList([]const u8) = .empty;

    try visit(&ctx, file, "checkout", &order, 0);
    try std.testing.expectEqual(@as(usize, 3), order.items.len);
    try std.testing.expectEqualStrings("products", order.items[0]);
    try std.testing.expectEqualStrings("cart", order.items[1]);
    try std.testing.expectEqualStrings("checkout", order.items[2]);
    try std.testing.expectError(error.NotFound, visit(&ctx, file, "nope", &order, 0));
}
