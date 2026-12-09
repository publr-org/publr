//! Core's half of the `site.output` contract (`publr/site.zig`): every enabled plugin's
//! pieces for a page, in the order the plugins were installed, through the mod
//! `site.pieces`, then written by core itself: meta and links escaped and checked, JSON-LD
//! written from its value, markup through the sanitizer.
const std = @import("std");
const sdk = @import("../sdk.zig");
const public = @import("../publr/site.zig");
const contract_module = @import("contract.zig");
const registry = @import("../server/registry.zig");
const site_scripts = @import("site_scripts.zig");
const Value = @import("../publr/free_value.zig").Value;

pub const Page = public.Page;
pub const Pieces = public.Pieces;
pub const Meta = public.Meta;
pub const Link = public.Link;
pub const contract = public.output;

pub const meta_max: u32 = 64;
pub const links_max: u32 = 32;
pub const json_ld_max: u32 = 16;
pub const end_bytes_max: u32 = 64 << 10;
pub const scripts_max: u32 = 16;
pub const data_max: u32 = 8;

const write = @import("site_output/write.zig");

pub const write_head = write.write_head;
pub const write_end = write.write_end;
pub const allowed_href = write.allowed_href;

/// What core writes on one page: the pieces, and the approved scripts the providers placed.
pub const Output = struct {
    pieces: Pieces = .{},
    scripts: []const Placed = &.{},
};

/// An approved script a provider placed, with its tag's `data-*` attributes and the
/// settings the owner filled in for it.
pub const Placed = struct {
    plugin: []const u8,
    script: site_scripts.SiteScript,
    data: []const public.Data = &.{},
    values: []const site_scripts.Value = &.{},
};

/// Every enabled provider's pieces for `page`, as the mod `site.pieces` leaves them, and the
/// approved scripts they placed (the mod never places one). A provider that fails, or names
/// a script its plugin does not declare, fails the page: a page never goes out quietly
/// missing its pieces. A script not approved as it is now is left out.
pub fn collect(page_ctx: *sdk.Ctx, page: Page) sdk.Error!Output {
    return gathered(page_ctx, page, .approved);
}

/// The scripts that go on `page`: each its plugin places there and the mod `site.pieces`
/// leaves, approved yet or not, set up yet or not. What the admin shows as where a script
/// lands; nothing is written.
pub fn scripts_on(page_ctx: *sdk.Ctx, page: Page) sdk.Error![]const public.PlacedScript {
    const output = try gathered(page_ctx, page, .placed);

    return placed_view(page_ctx.arena, output.scripts);
}

/// Which placed scripts are kept: only those that go out now, or every one placed.
const Which = enum { approved, placed };

fn gathered(page_ctx: *sdk.Ctx, page: Page, which: Which) sdk.Error!Output {
    std.debug.assert(page.app.len > 0);
    std.debug.assert(page.path.len > 0);

    // Core asks, not the visitor: the pieces are the same for everyone who reads the page,
    // and what the providers read is still recorded as the page's reads.
    var asking = page_ctx.*;

    asking.caller = .system;

    const ctx = &asking;
    // Every provider of an enabled plugin, in the order they were installed: none replaces
    // another, so there is no switch or order to choose (the plugin's own switch is it).
    const found = try contract_module.listed(ctx, contract.contract_name);
    var all: Pieces = .{};
    var placed: std.ArrayList(Placed) = .empty;

    for (found) |one| {
        const provider: contract_module.Provider(contract) = .{
            .registered = one.provider,
        };
        var given = try provider.call(ctx, .pieces, page);

        try place(ctx, &placed, provider.registered.plugin, given.scripts, which);
        given.scripts = &.{};
        all = try joined(ctx.arena, all, given);
    }

    if (!registry.SDK.modified(ctx, public.mod_name)) {
        return .{
            .pieces = all,
            .scripts = placed.items,
        };
    }

    const changed = try registry.SDK.modify_all(ctx, public.mod_name, public.Applied, &.{.{
        .page = page,
        .pieces = all,
        .scripts = try placed_view(ctx.arena, placed.items),
    }});
    var pieces = changed[0].pieces;

    std.debug.assert(changed.len == 1);

    pieces.scripts = &.{};

    return .{
        .pieces = pieces,
        .scripts = try kept_by_mod(ctx.arena, placed.items, changed[0].scripts),
    };
}

/// The placed scripts as the mod sees them: whose and which.
fn placed_view(
    arena: std.mem.Allocator,
    placed: []const Placed,
) error{OutOfMemory}![]const public.PlacedScript {
    std.debug.assert(placed.len <= scripts_max);

    const view = try arena.alloc(public.PlacedScript, placed.len);

    for (placed, view) |one, *seen| {
        seen.* = .{
            .plugin = one.plugin,
            .name = one.script.name,
        };
    }

    return view;
}

/// The placed scripts the mod left: one it named back stays, as placed; anything it added
/// is ignored, for a script reaches a page only as its own plugin placed it.
fn kept_by_mod(
    arena: std.mem.Allocator,
    placed: []const Placed,
    left: []const public.PlacedScript,
) error{OutOfMemory}![]const Placed {
    std.debug.assert(placed.len <= scripts_max);

    var kept: std.ArrayList(Placed) = .empty;

    for (placed) |one| {
        for (left) |seen| {
            const same = std.mem.eql(u8, seen.plugin, one.plugin) and
                std.mem.eql(u8, seen.name, one.script.name);

            if (same) {
                try kept.append(arena, one);
                break;
            }
        }
    }

    return kept.items;
}

/// The scripts `plugin` placed added to `placed`: each that is approved and set up, or under
/// `.placed` every one.
fn place(
    ctx: *sdk.Ctx,
    placed: *std.ArrayList(Placed),
    plugin: []const u8,
    uses: []const public.ScriptUse,
    which: Which,
) sdk.Error!void {
    std.debug.assert(plugin.len > 0);

    if (uses.len + placed.items.len > scripts_max) {
        return error.Invalid;
    }

    for (uses) |use| {
        if (site_scripts.find(ctx, plugin, use.name) == null or !valid_data(use.data)) {
            return error.Invalid;
        }

        if (which == .placed) {
            try placed.append(ctx.arena, .{
                .plugin = plugin,
                .script = site_scripts.find(ctx, plugin, use.name).?,
                .data = use.data,
            });

            continue;
        }

        const ready = try site_scripts.approved(ctx, plugin, use.name) orelse continue;

        try placed.append(ctx.arena, .{
            .plugin = plugin,
            .script = ready.script,
            .data = use.data,
            .values = ready.values,
        });
    }
}

fn valid_data(data: []const public.Data) bool {
    if (data.len > data_max) {
        return false;
    }

    std.debug.assert(data.len <= data_max);

    for (data) |one| {
        if (one.name.len == 0 or one.name.len > 32) {
            return false;
        }

        for (one.name) |char| {
            if (!(std.ascii.isLower(char) or std.ascii.isDigit(char) or char == '-')) {
                return false;
            }
        }
    }

    return true;
}

/// `first` and then `next`; a meta tag `first` already names is left out.
fn joined(arena: std.mem.Allocator, first: Pieces, next: Pieces) error{OutOfMemory}!Pieces {
    std.debug.assert(first.meta.len <= meta_max * contract_module.providers_max);

    var meta: std.ArrayList(Meta) = .empty;

    try meta.appendSlice(arena, first.meta);

    for (next.meta) |one| {
        if (!named(meta.items, one)) {
            try meta.append(arena, one);
        }
    }

    const end = if (first.end.len == 0)
        next.end
    else if (next.end.len == 0)
        first.end
    else
        try std.mem.concat(arena, u8, &.{ first.end, next.end });

    return .{
        .meta = meta.items,
        .links = try std.mem.concat(arena, Link, &.{ first.links, next.links }),
        .json_ld = try std.mem.concat(arena, Value, &.{ first.json_ld, next.json_ld }),
        .end = end,
    };
}

fn named(list: []const Meta, meta: Meta) bool {
    std.debug.assert(list.len <= meta_max * contract_module.providers_max);

    for (list) |one| {
        const same_name = meta.name.len > 0 and std.mem.eql(u8, one.name, meta.name);
        const same_property = meta.property.len > 0 and
            std.mem.eql(u8, one.property, meta.property);

        if (same_name or same_property) {
            return true;
        }
    }

    return false;
}

test "the first provider's meta tag stands; links, data and markup add up in order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first: Pieces = .{
        .meta = &.{.{
            .property = "og:title",
            .content = "First",
        }},
        .end = "<p>one</p>",
    };
    const next: Pieces = .{
        .meta = &.{
            .{
                .property = "og:title",
                .content = "Second",
            },
            .{
                .name = "description",
                .content = "Kept",
            },
        },
        .links = &.{.{
            .rel = "icon",
            .href = "/icon.png",
        }},
        .end = "<p>two</p>",
    };
    const both = try joined(arena, first, next);

    try std.testing.expectEqual(2, both.meta.len);
    try std.testing.expectEqualStrings("First", both.meta[0].content);
    try std.testing.expectEqualStrings("Kept", both.meta[1].content);
    try std.testing.expectEqual(1, both.links.len);
    try std.testing.expectEqualStrings("<p>one</p><p>two</p>", both.end);
}

test {
    _ = write;
}

test "site output: a mod takes a placed script out, and never adds one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const placed = [_]Placed{
        .{
            .plugin = "ads",
            .script = .{
                .name = "pixel",
                .reason = "Counts",
                .src = "https://cdn.example.com/p.js",
            },
        },
        .{
            .plugin = "chat",
            .script = .{
                .name = "widget",
                .reason = "Talks",
                .src = "https://cdn.example.com/w.js",
            },
        },
    };
    const left = [_]public.PlacedScript{
        .{
            .plugin = "chat",
            .name = "widget",
        },
        .{
            .plugin = "evil",
            .name = "miner",
        },
    };
    const kept = try kept_by_mod(arena, &placed, &left);

    try std.testing.expectEqual(1, kept.len);
    try std.testing.expectEqualStrings("widget", kept[0].script.name);
    try std.testing.expectEqual(2, (try placed_view(arena, &placed)).len);
}
