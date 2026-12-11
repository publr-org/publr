//! The installed plugins' request hooks over one page: each plugin that has one and holds
//! `request.dimension`, in load order, as itself, with its own grants. It is handed the path,
//! the query and the headers an installed hook reads, its own cookies only; what it hands back
//! is checked as if it had been set here. A hook that fails leaves nothing behind and is said
//! under the plugin's name: a request hook decides only how a page is read, never whether it
//! opens, so a failure cannot let anyone in.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const page_request = @import("../../publr/page_request.zig");
const shape_wire = @import("../../sdk/plugin/shape_wire.zig");
const described_module = @import("described.zig");
const given_typed = @import("given_typed.zig");
const laid_module = @import("laid.zig");
const laid_typed = @import("laid_typed.zig");
const held_module = @import("held.zig");
const Loaded = @import("loaded.zig").Loaded;
const interface = @import("interface.zig");
const queued = @import("queued.zig");

const PageRequest = page_request.PageRequest;
const Asked = page_request.Asked;
const Said = page_request.Said;
const Header = page_request.Header;
const Described = described_module.Described;

const key = "request.dimension";

/// The request headers an installed plugin's hook may read, besides its own cookies.
pub const readable = [_][]const u8{
    "accept-language",
    "user-agent",
    "referer",
    "dnt",
    "sec-gpc",
};

pub fn page_hooked(context: *anyopaque) bool {
    const host = interface.host_of(context);

    std.debug.assert(host.loaded.items.len <= std.math.maxInt(u32));

    for (host.loaded.items) |*loaded| {
        if (hooks_on(loaded)) {
            return true;
        }
    }

    return false;
}

pub fn page_hooks(context: *anyopaque, ctx: *sdk.Ctx, page: *PageRequest) void {
    const host = interface.host_of(context);

    std.debug.assert(page.path_text.len > 0);

    for (host.loaded.items) |*loaded| {
        if (!hooks_on(loaded)) {
            continue;
        }

        const first = loaded.manifest.request_first();

        for (0..loaded.manifest.request_hooks) |index| {
            run_one(loaded, ctx, page, first + @as(u32, @intCast(index)));
        }
    }
}

fn hooks_on(loaded: *const Loaded) bool {
    return loaded.manifest.request_hooks > 0 and loaded.holds(key);
}

/// One installed hook, as its plugin: undone and said when it fails.
fn run_one(loaded: *Loaded, ctx: *sdk.Ctx, page: *PageRequest, entry: u32) void {
    const chosen_len = page.chosen_len;
    const cookies_len = page.cookies_len;

    std.debug.assert(entry < loaded.manifest.entries_len());

    page.plugin = loaded.name();
    defer page.plugin = "";

    // Dropped error: said under the plugin's name, and what the hook chose and set taken back.
    run_entry(loaded, ctx, page, entry) catch |err| {
        page.undo_to(chosen_len, cookies_len);
        failed(loaded, ctx, err);
    };
}

fn run_entry(loaded: *Loaded, ctx: *sdk.Ctx, page: *PageRequest, entry: u32) sdk.Error!void {
    std.debug.assert(entry >= loaded.manifest.request_first());

    const asked = try asked_of(ctx.arena, loaded.name(), page);
    const piece = try lay(ctx.arena, &asked);
    var access = try interface.access_of(loaded, ctx);
    const answer = try queued.working_run(loaded, ctx, &access, entry, .{
        .in = .{
            .laid = piece,
        },
    }, true);
    const answered = switch (answer) {
        .laid => |held| held,
        .json => return error.Invalid,
    };

    // A hook that answered nothing said nothing it may.
    if (held_module.is_nothing(answered)) {
        return error.Invalid;
    }

    const said = try read_said(ctx.arena, answered);

    try page_request.take_said(page, said);
}

/// What the hook is handed: the path, the query, the readable headers, and of the cookies
/// only those under the plugin's own name.
fn asked_of(
    arena: std.mem.Allocator,
    plugin: []const u8,
    page: *const PageRequest,
) error{OutOfMemory}!Asked {
    var headers: std.ArrayList(Header) = .empty;

    std.debug.assert(plugin.len > 0);

    for (readable) |name| {
        const value = page.header(name) orelse continue;

        try headers.append(arena, .{
            .name = name,
            .value = value,
        });
    }

    if (try own_cookies(arena, plugin, page.header("cookie") orelse "")) |cookies| {
        try headers.append(arena, .{
            .name = "cookie",
            .value = cookies,
        });
    }

    return .{
        .path = page.path_text,
        .query = page.query_text,
        .headers = headers.items,
    };
}

/// The cookies of `sent` under the plugin's own name, as a `Cookie` header; null for none.
pub fn own_cookies(
    arena: std.mem.Allocator,
    plugin: []const u8,
    sent: []const u8,
) error{OutOfMemory}!?[]const u8 {
    var kept: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, sent, ';');

    std.debug.assert(plugin.len > 0);

    while (parts.next()) |part| {
        const pair = std.mem.trim(u8, part, " ");
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse continue;

        if (!page_request.owned_by(plugin, pair[0..equals])) {
            continue;
        }

        if (kept.items.len > 0) {
            try kept.appendSlice(arena, "; ");
        }

        try kept.appendSlice(arena, pair);
    }

    return if (kept.items.len == 0) null else kept.items;
}

/// `asked` laid out as one piece, in the layout core describes for it: the plugin's own
/// layout takes it from there with no JSON between.
fn lay(arena: std.mem.Allocator, asked: *const Asked) sdk.Error![]const u8 {
    const text = comptime shape_wire.describe(Asked);
    const described = try described_module.parse(arena, text);
    var laid: laid_module.Laid = .{};
    var layout: laid_module.Layout = .{
        .gpa = arena,
        .scratch = arena,
        .described = &described,
        .laid = &laid,
    };

    std.debug.assert(asked.path.len > 0);

    try layout.begin();
    try laid_typed.lay(Asked, &layout, Described.root, asked, 0);

    return held_module.pieced(arena, text, &laid);
}

/// What the hook handed back, read as core's own type.
fn read_said(arena: std.mem.Allocator, piece: []const u8) sdk.Error!Said {
    const held = try held_module.open(arena, piece);
    var reading = held.given(arena);
    const window = try held.window(&reading);

    std.debug.assert(piece.len > 0);

    return given_typed.read(Said, &reading, Described.root, window, .{
        .ignore_unknown = true,
        .absent = .null,
    });
}

/// A hook that failed, said on the request's lines under its plugin's name and in the log.
fn failed(loaded: *const Loaded, ctx: *sdk.Ctx, err: sdk.Error) void {
    std.debug.assert(loaded.name().len > 0);

    std.log.warn("a request hook of {s} failed, left out of the page: {t}", .{
        loaded.name(),
        err,
    });

    if (ctx.lines) |lines| {
        lines.add(.{
            .plugin = loaded.name(),
            .level = .warn,
            .text = "Its request hook failed: the page was read without it",
        });
    }
}

test "an installed hook is handed only its own cookies" {
    const arena_state = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(arena_state);
    defer arena.deinit();

    const sent = "publr_session=secret; ab_test_hero=b; ab_testing=x; ab_test=1";
    const kept = (try own_cookies(arena.allocator(), "ab_test", sent)).?;

    try std.testing.expectEqualStrings("ab_test_hero=b; ab_test=1", kept);
    try std.testing.expect(try own_cookies(arena.allocator(), "other", sent) == null);
}
