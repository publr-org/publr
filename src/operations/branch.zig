//! Branches: the site's copies, listed, made, renamed, started, stopped, deleted and switched
//! to, signed in. The work on disk and the copies' servers are `server/branches/`; these are
//! the calls. Where the process manages no copies (the browser build) every one refuses:
//! branches are unavailable here.
const std = @import("std");
const sdk = @import("../sdk.zig");
const store = @import("../store.zig");
const public = @import("../publr/operations/branch.zig");
const state = @import("../server/branches/state.zig");
const actions = @import("../server/branches/actions.zig");
const place = @import("../server/branches/place.zig");
const host_module = @import("../server/branches/host.zig");
const process = @import("../server/branches/process.zig");
const pulled = @import("../server/merge/pulled.zig");
const aliased = @import("branch_alias.zig");
const aliases_file = @import("../server/branches/aliases.zig");
const HostApi = @import("../sdk/plugin/context.zig").HostApi;

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const Host = host_module.Host;

pub const Entry = public.Entry;
pub const Kind = public.Kind;
pub const Role = public.Role;
pub const Kinds = public.Kinds;
pub const Located = public.Located;

pub const namespace = public.namespace;

/// Where a branch is reviewed: its merge review, in the branch (`adapters/admin/merge.zig`).
/// The live admin passes it on there, signed in, so answers name it on the live admin.
pub const review_path = "/admin/merge/{s}/approve";

pub const unavailable_here = public.unavailable_here;

/// The file a folder that is a copy of another site keeps, naming that site.
pub const clone_link = ".publr/clone.json";
const clone_link_bytes_max: u32 = 64 << 10;

/// The copies this process manages; refused as unavailable where it manages none.
pub fn host(ctx: *Ctx) Error!*Host {
    std.debug.assert(ctx.now_ms >= 0);

    return state.of_ctx(ctx) orelse return ctx.fail(unavailable_here);
}

/// The live copy: the one visitors get at the site's address, the one `master` names
/// (production unless an environment was made live), as plugins leave it (`branch.live`).
/// Never stopped or deleted, the copy that signs people in to the others, and the one a
/// device never writes. Which copy this computer's address shows (`address`) never moves it.
pub fn live_of(ctx: *Ctx) Error![]const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    const master = if (state.of_ctx(ctx)) |keeper|
        (try aliased.read(keeper, ctx.arena)).master_target()
    else
        place.production;
    const named = try modded(ctx, public.live_mod, []const u8, &.{master});

    if (named[0].len == 0) {
        return place.production;
    }

    return named[0];
}

/// The kinds of copy on offer here: branches always, environments where a plugin offers
/// them (`branch.kinds`).
pub fn kinds_of(ctx: *Ctx) Error!Kinds {
    std.debug.assert(ctx.now_ms >= 0);

    const kinds = try modded(ctx, public.kinds_mod, Kinds, &.{Kinds{}});

    return kinds[0];
}

/// Copies as people see them: each branch with where it is reviewed (its merge review), and
/// what plugins add to each (`branch.entries`: other names for it, another review).
pub fn shown(ctx: *Ctx, entries: []Entry) Error![]Entry {
    std.debug.assert(entries.len <= 4096);

    if (entries.len == 0) {
        return entries;
    }

    // A whole address where the live admin's is known, for a person to open from anywhere.
    const keeper = state.of_ctx(ctx);
    const admin = if (keeper) |one| process.live_admin(one.addresses) else null;
    const origin = std.mem.trimEnd(u8, admin orelse "", "/");
    const names = if (keeper) |one| try aliased.read(one, ctx.arena) else null;

    for (entries) |*entry| {
        if (entry.kind == .branch and entry.review.len == 0) {
            const path = try std.fmt.allocPrint(ctx.arena, review_path, .{entry.name});

            entry.review = try std.mem.concat(ctx.arena, u8, &.{ origin, path });
        }

        if (names) |aliases| {
            entry.aliases = try aliases.naming(ctx.arena, entry.name);
        }
    }

    const changed = try modded(ctx, public.entries_mod, Entry, entries);

    std.debug.assert(changed.len == entries.len);

    @memcpy(entries, changed);

    return entries;
}

/// One copy as people see it (`shown`).
pub fn shown_one(ctx: *Ctx, entry: Entry) Error!Entry {
    std.debug.assert(entry.name.len > 0);

    var one = [_]Entry{entry};

    _ = try shown(ctx, &one);

    return one[0];
}

/// The slim bar over this copy's admin and pages, as plugins leave it (`branch.bar`): core
/// shows it in a branch that is not live. Null where it is not shown, and where the process
/// manages no copies.
pub fn bar_of(ctx: *Ctx) Error!?public.Bar {
    std.debug.assert(ctx.now_ms >= 0);

    const keeper = state.of_ctx(ctx) orelse return null;
    const arena = ctx.arena;
    const live = try live_of(ctx);
    const name = keeper.current_name();
    const found = keeper.locate(arena, name) catch return error.Unavailable;
    const entry = keeper.entry_of(arena, name, found orelse return null, live) catch
        return error.Unavailable;
    const live_admin = process.live_admin(keeper.addresses) orelse "";
    const site = process.project_address(arena) orelse keeper.addresses.site;
    // Where this computer's address shows this branch, the way back steps past it.
    const shown_here = (try aliased.read(keeper, arena)).target_of(aliases_file.address);
    const past = if (shown_here != null and std.mem.eql(u8, shown_here.?, name))
        aliases_file.past_query
    else
        "";
    const core: public.Bar = .{
        .shown = entry.kind == .branch and !entry.live,
        .copy = entry.name,
        .title = entry.title,
        .kind = entry.kind,
        .live = entry.live,
        .made_by = entry.made_by,
        .review = if (entry.kind == .branch)
            try std.fmt.allocPrint(arena, review_path, .{entry.name})
        else
            "",
        .back_admin = if (live_admin.len > 0)
            try std.mem.concat(arena, u8, &.{
                std.mem.trimEnd(u8, live_admin, "/"),
                "/admin",
                past,
            })
        else
            "",
        .back_site = if (past.len > 0 and site.len > 0)
            try std.mem.concat(arena, u8, &.{ std.mem.trimEnd(u8, site, "/"), "/", past })
        else
            site,
    };
    const changed = try modded(ctx, public.bar_mod, public.Bar, &.{core});

    std.debug.assert(changed.len == 1);

    return if (changed[0].shown) changed[0] else null;
}

fn modded(
    ctx: *Ctx,
    comptime name: []const u8,
    comptime Value: type,
    values: []const Value,
) Error![]const Value {
    std.debug.assert(values.len > 0);

    // Core's own mods, applied as core whoever called: a plugin listing the copies hears
    // every plugin's modifiers too.
    // Nested too: the branches hook asks for the live copy before the caller's own operation
    // has begun, and a site's policy narrowing what a device may call (Cloud's `customers`)
    // must not refuse core asking itself.
    const calling = ctx.plugin;
    const within = ctx.within;

    ctx.plugin = "";
    defer ctx.plugin = calling;

    if (within.len == 0) {
        ctx.within = name;
    }

    defer ctx.within = within;

    var api: HostApi = .{
        .inner = ctx,
    };

    return api.mod_all(name, Value, values);
}

pub const List = struct {
    pub const shape = public.List;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, _: In, _: *const Grant) Error!Out {
        const keeper = try host(ctx);
        const live = try live_of(ctx);
        const found = try ctx.arena.dupe(Entry, try actions.list(keeper, ctx.arena, live));

        std.debug.assert(found.len > 0);
        std.debug.assert(std.mem.eql(u8, found[0].name, place.production));

        return .{
            .copies = try shown(ctx, found),
        };
    }
};

pub const Create = struct {
    pub const shape = public.Create;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        if (in.kind == .branch and in.role != .none) {
            return error.Invalid;
        }

        if (in.kind == .environment and !(try kinds_of(ctx)).environment) {
            return ctx.fail(public.not_offered);
        }

        const keeper = try host(ctx);

        if (try copy_of(keeper, ctx.arena)) |site| {
            return ctx.fail(.{
                .name = public.in_a_copy.name,
                .status = public.in_a_copy.status,
                .message = try in_a_copy_message(ctx.arena, site),
            });
        }

        const shorts = try actions.short_for(keeper, ctx.arena, in.from);

        if (if (in.kind == .branch) shorts.branch else shorts.environment) |short| {
            const said = try short.values(ctx.arena);

            return ctx.fail(.{
                .name = public.no_room.name,
                .status = public.no_room.status,
                .message = try std.fmt.allocPrint(
                    ctx.arena,
                    "Not enough space for another copy: it needs about {s} MB and {s} MB " ++
                        "is free",
                    .{ said.needed, said.free },
                ),
            });
        }

        const made = actions.create(keeper, ctx.arena, .{
            .kind = in.kind,
            .title = std.mem.trim(u8, in.name, " "),
            .from = in.from,
            .role = in.role,
            .made_by = device_name(ctx),
        }, try live_of(ctx)) catch |err| return switch (err) {
            error.Conflict => ctx.fail(public.taken),
            error.Invalid => ctx.fail(public.wrong_base),
            else => err,
        };

        // On this computer the site's own address shows the work from now on.
        try aliased.show_at_address(ctx, made);

        return shown_one(ctx, made);
    }
};

/// The device making the call, as its person approved it; empty for anyone else.
fn device_name(ctx: *const Ctx) []const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    return switch (ctx.caller) {
        .token => |token| token.name,
        else => "",
    };
}

/// The site the folder `host` runs in is a copy of (`.publr/clone.json`); null when it is
/// a site of its own.
pub fn copy_of(keeper: *const Host, arena: std.mem.Allocator) Error!?[]const u8 {
    std.debug.assert(keeper.root_len > 0);

    const path = try std.fs.path.join(arena, &.{ keeper.root_dir(), clone_link });
    const limit: std.Io.Limit = .limited(clone_link_bytes_max);
    const text = std.Io.Dir.cwd().readFileAlloc(keeper.io, path, arena, limit) catch |err| {
        return switch (err) {
            error.FileNotFound => null,
            error.OutOfMemory => error.OutOfMemory,
            // Present but unreadable: still a copy, of a site it cannot name.
            else => "another site",
        };
    };
    const Link = struct {
        site: []const u8 = "",
    };
    // JSON at the edge: the copy's clone link file on disk.
    const link = std.json.parseFromSliceLeaky(Link, arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return "another site";

    return if (link.site.len > 0) link.site else "another site";
}

/// What a person reads when a copy is asked for a branch.
pub fn in_a_copy_message(arena: std.mem.Allocator, site: []const u8) Error![]const u8 {
    std.debug.assert(site.len > 0);

    return std.fmt.allocPrint(
        arena,
        "This folder is a copy of {s}; its work goes up as one branch with `publr push`.",
        .{site},
    ) catch error.OutOfMemory;
}

pub const Update = struct {
    pub const shape = public.Update;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const keeper = try host(ctx);
        const title = std.mem.trim(u8, in.title, " ");
        const role = in.role orelse .none;
        const live = try live_of(ctx);
        const changed = actions.update(keeper, ctx.arena, in.name, title, role, live) catch |err| {
            return switch (err) {
                error.Invalid => ctx.fail(public.wrong_title),
                else => err,
            };
        };

        return shown_one(ctx, changed);
    }
};

pub const Delete = struct {
    pub const shape = public.Delete;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const keeper = try host(ctx);
        const copy = try aliased.resolved(ctx, in.name);

        // A copy an alias of its own names stays; the address showing a branch does not
        // keep it, and shows the live site again once it is gone.
        if (try aliased.kept_for(ctx, copy)) {
            return ctx.fail(public.kept);
        }

        actions.delete(keeper, ctx.arena, copy, try live_of(ctx)) catch |err| switch (err) {
            error.Conflict, error.Invalid => return ctx.fail(public.kept),
            error.BeingMade => return ctx.fail(public.on_its_way),
            else => |other| return other,
        };

        try aliased.release(ctx, copy);

        return .{
            .deleted = true,
        };
    }
};

pub const Open = struct {
    pub const shape = public.Open;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const keeper = try host(ctx);
        const copy = try aliased.resolved(ctx, in.name);
        const live = try live_of(ctx);
        const opened = actions.open(keeper, ctx.arena, copy, live, false) catch |err| switch (err) {
            error.BeingMade => return ctx.fail(public.on_its_way),
            else => |other| return other,
        };

        return shown_one(ctx, opened);
    }
};

pub const Stop = struct {
    pub const shape = public.Stop;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const keeper = try host(ctx);

        return .{
            .stopped = try actions.stop(
                keeper,
                ctx.arena,
                try aliased.resolved(ctx, in.name),
                try live_of(ctx),
            ),
        };
    }
};

pub const Switch = struct {
    pub const shape = public.Switch;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        // A person, in the browser or through a device acting for them (`publr branch
        // switch` prints the link for them to open).
        const user_id = ctx.caller.user_id() orelse return error.Denied;
        const keeper = try host(ctx);
        const found = try store.users.find_by_id(ctx.db, ctx.arena, user_id) orelse {
            return error.Denied;
        };
        const email = found.user.email;

        std.debug.assert(email.len > 0);

        const live = try live_of(ctx);
        const copy = try aliased.resolved(ctx, in.name);
        const path = if (local_path(in.path)) in.path else "/admin";

        // Back to the live copy from a copy whose requests the live server passes on: it
        // waits for this answer, so it is never asked for a link. The person reached this
        // copy through it, signed in there, and the page opens there as it is.
        const back_to_live = process.live_forwards(keeper.addresses) and
            std.mem.eql(u8, copy, live) and !std.mem.eql(u8, live, keeper.current_name());

        if (back_to_live) {
            return .{
                .url = try std.mem.concat(ctx.arena, u8, &.{
                    std.mem.trimEnd(u8, keeper.addresses.admin, "/"),
                    path,
                }),
            };
        }

        // A copy at rest is starting: asked again in a moment (`server/asked_again.zig`).
        const url = actions.handoff(keeper, ctx.arena, copy, email, live) catch |err| switch (err) {
            error.BeingMade => return ctx.fail(public.on_its_way),
            else => |other| return other,
        };

        // The copy answering hands back `/admin`: the page is simply this one.
        if (std.mem.eql(u8, url, "/admin")) {
            return .{
                .url = path,
            };
        }

        return .{
            .url = try std.fmt.allocPrint(ctx.arena, "{s}&next={s}", .{
                url,
                try escaped(ctx.arena, path),
            }),
        };
    }
};

/// A path on this site: one leading slash, not `//` or `/\\` (another host), no control
/// characters.
pub fn local_path(path: []const u8) bool {
    std.debug.assert(path.len <= 1 << 16);

    if (path.len == 0 or path[0] != '/') {
        return false;
    }

    if (path.len > 1 and (path[1] == '/' or path[1] == '\\')) {
        return false;
    }

    for (path) |char| {
        if (char < 0x20 or char == 0x7f) {
            return false;
        }
    }

    return true;
}

/// A path as one query value: everything but unreserved characters and `/` escaped.
pub fn escaped(arena: std.mem.Allocator, path: []const u8) Error![]const u8 {
    std.debug.assert(path.len > 0);

    var out: std.ArrayList(u8) = .empty;

    for (path) |char| {
        const plain = std.ascii.isAlphanumeric(char) or char == '/' or char == '-' or
            char == '_' or char == '.' or char == '~';

        if (plain) {
            try out.append(arena, char);
        } else {
            try out.print(arena, "%{X:0>2}", .{char});
        }
    }

    return out.items;
}

pub const Locate = struct {
    pub const shape = public.Locate;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        // No copy's slug is that long: there is nothing to find.
        if (in.name.len > 255) {
            return error.NotFound;
        }

        std.debug.assert(in.name.len <= 255);

        const keeper = try host(ctx);
        const live = try live_of(ctx);
        const copy = try aliased.resolved(ctx, in.name);
        var found = located(keeper, ctx.arena, copy, live) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound => return error.NotFound,
            else => {
                std.log.warn("branch locate: {t}", .{err});
                return error.Unavailable;
            },
        };

        found.entry = try shown_one(ctx, found.entry);

        return found;
    }
};

pub const Room = struct {
    pub const shape = public.Room;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        const keeper = try host(ctx);
        const shorts = try actions.short_for(keeper, ctx.arena, in.from);

        std.debug.assert(keeper.data_dir_len > 0);

        return .{
            .branch = lack_of(shorts.branch),
            .environment = lack_of(shorts.environment),
        };
    }

    fn lack_of(short: ?actions.space.Short) public.Lack {
        const lacking = short orelse return .{};
        const mb: u64 = 1_000_000;

        std.debug.assert(lacking.needed > lacking.free);

        return .{
            .needed_mb = std.math.divCeil(u64, lacking.needed, mb) catch unreachable,
            .free_mb = lacking.free / mb,
        };
    }
};

fn located(
    keeper: *Host,
    arena: std.mem.Allocator,
    wanted: []const u8,
    live: []const u8,
) !Located {
    std.debug.assert(keeper.data_dir_len > 0);

    const name = if (wanted.len == 0) keeper.current_name() else wanted;

    // In a copy of a site elsewhere, the site as last pulled waits here to merge.
    if (std.mem.eql(u8, name, pulled.name)) {
        if (try copy_of(keeper, arena)) |site| {
            const current = keeper.current_name();

            if (try pulled.located(keeper.io, arena, keeper.root_dir(), site, current)) |found| {
                return found;
            }
        }
    }

    const found = try keeper.locate(arena, name) orelse return error.NotFound;
    const entry = try keeper.entry_of(arena, name, found, live);
    const base = try std.fs.path.join(arena, &.{ found.folder, place.base_dir });
    const based = try std.fs.path.join(arena, &.{ base, place.db_path });
    const cwd = std.Io.Dir.cwd();

    std.debug.assert(entry.name.len > 0);

    return .{
        .entry = entry,
        .folder = try cwd.realPathFileAlloc(keeper.io, found.folder, arena),
        .db_path = try cwd.realPathFileAlloc(keeper.io, found.db_path, arena),
        .base = if (found.kind == .branch and place.exists(keeper.io, based))
            try cwd.realPathFileAlloc(keeper.io, base, arena)
        else
            "",
    };
}

pub const Exchange = struct {
    pub const shape = public.Exchange;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.now_ms >= 0);

        if (in.value.len == 0) {
            return error.BadCredentials;
        }

        return .{
            .provider = provider_name,
            .subject = in.value,
            .email = in.value,
            .verified = true,
        };
    }
};

/// Core's sign-in provider for going from one copy to another: no button, only the one-time
/// link another copy asks this one for (`identity.sign_in_link`) leads in.
pub const provider_name = "branch";

pub const sign_in_provider: @import("../model/sign_in.zig").Declared = .{
    .name = provider_name,
    .label = "Branches",
    .icon = "M6 3v12M18 3v6M6 15a6 6 0 0 0 12-6",
    .plugin = provider_name,
    .exchange = Exchange.name,
};

pub const operations = [_]type{
    List,
    Create,
    Update,
    Delete,
    Open,
    Stop,
    Switch,
    Locate,
    Room,
    Exchange,
    aliased.Alias,
    aliased.Unalias,
};

test "a local path is one slash deep, with nothing that ends a line" {
    try std.testing.expect(local_path("/admin/content"));
    try std.testing.expect(!local_path("//evil.example"));
    try std.testing.expect(!local_path("/\\evil.example"));
    try std.testing.expect(!local_path("admin"));
    try std.testing.expect(!local_path("/a\nb"));
}

test "where no copies are managed, every call refuses: branches are unavailable here" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    const registry = @import("../server/registry.zig");
    var system = harness.ctx(.system);

    try std.testing.expectError(error.Failed, registry.SDK.dispatch(&system, List, .{}));
    try std.testing.expectEqualStrings(unavailable_here.name, system.failure.?.name);
}
