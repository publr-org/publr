//! A name a plugin registers where the whole site shares names (a role, a type of user, a
//! secret, a dimension, a provider, an address, a mod) carries the plugin's name: the name
//! itself, or the plugin's name, a separator and more (`shop`, `shop_customer`, `shop.price`,
//! `shop/products`). A secret takes the plugin's name in capitals (`BILLING_STRIPE_KEY`). Of
//! every plugin whose name a name is under, the longest owns it: `shop_extra_tag` is plugin
//! `shop_extra`'s, so plugin `shop` may not use it once `shop_extra` is there.
//!
//! A plugin that renames one of its names says so (`.renamed`), and core moves what the site
//! kept under the old name to the new one, once (`operations/plugin/renamed.zig`).
const std = @import("std");

/// What a name names, each kind a space of its own.
pub const Kind = enum {
    role,
    user_type,
    secret,
    dimension,
    dimension_param,
    field_option,
    read_option,
    sign_in_provider,
    provider,
    url,
    query,
    cookie,
    redirect,
    mod,
    event,

    /// What goes between the plugin's name and the rest.
    pub fn separator(kind: Kind) u8 {
        std.debug.assert(@backingInt(kind) <= @backingInt(Kind.event));

        return switch (kind) {
            .mod, .event => '.',
            .url, .redirect => '/',
            else => '_',
        };
    }

    /// The kind in words, for a message.
    pub fn words(kind: Kind) []const u8 {
        std.debug.assert(@backingInt(kind) <= @backingInt(Kind.event));

        return switch (kind) {
            .role => "role",
            .user_type => "user type",
            .secret => "secret",
            .dimension => "dimension",
            .dimension_param => "dimension's `.param`",
            .field_option => "dimension's field option",
            .read_option => "dimension's read option",
            .sign_in_provider => "sign-in provider",
            .provider => "provider",
            .url => "`.url`",
            .query => "query parameter",
            .cookie => "cookie",
            .redirect => "redirect `.prefix`",
            .mod => "mod",
            .event => "event",
        };
    }
};

/// The kinds a plugin may rename with `.renamed`: those core keeps data under.
pub const Moved = @import("../publr/model/renamed.zig").Kind;

/// What a moved kind is among all kinds.
pub fn kind_of(moved: Moved) Kind {
    std.debug.assert(@backingInt(moved) <= @backingInt(Moved.provider));

    return switch (moved) {
        .role => .role,
        .user_type => .user_type,
        .secret => .secret,
        .dimension => .dimension,
        .sign_in_provider => .sign_in_provider,
        .provider => .provider,
    };
}

/// One of a plugin's names it renamed, in `.renamed`: what the site kept under `from` moves
/// to `to`, a name the plugin declares now, the first time the plugin runs with it.
pub const Renamed = @import("../publr/model/renamed.zig").Renamed;

pub const renamed_max: u32 = 64;
pub const name_len_max: u32 = 96;

/// Whether `name` is under `plugin` as `kind` names are: `shop`, `shop_customer`;
/// `SHOP`, `SHOP_KEY` for a secret; `shop.price` for a mod (never `shop` alone); `/shop/`
/// and below for a redirect.
pub fn under(plugin: []const u8, kind: Kind, name: []const u8) bool {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(plugin.len <= 64);

    return switch (kind) {
        .redirect => name.len > plugin.len + 1 and name[0] == '/' and
            std.mem.startsWith(u8, name[1..], plugin) and name[plugin.len + 1] == '/',
        .mod, .event => name.len > plugin.len + 1 and std.mem.startsWith(u8, name, plugin) and
            name[plugin.len] == '.',
        .secret => under_with(plugin, name, '_', true),
        else => under_with(plugin, name, kind.separator(), false),
    };
}

fn under_with(plugin: []const u8, name: []const u8, separator: u8, upper: bool) bool {
    std.debug.assert(plugin.len > 0);

    if (name.len < plugin.len) {
        return false;
    }

    for (plugin, name[0..plugin.len]) |want, got| {
        const expected = if (upper) std.ascii.toUpper(want) else want;

        if (got != expected) {
            return false;
        }
    }

    if (name.len == plugin.len) {
        return true;
    }

    return name.len > plugin.len + 1 and name[plugin.len] == separator;
}

/// The form `kind`'s names take under `plugin`, for a message: `shop` or `shop_...`.
pub fn form(
    arena: std.mem.Allocator,
    plugin: []const u8,
    kind: Kind,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(plugin.len > 0);

    var upper: [64]u8 = undefined;
    const shown = if (kind == .secret)
        std.ascii.upperString(upper[0..plugin.len], plugin)
    else
        plugin;

    return switch (kind) {
        .redirect => std.fmt.allocPrint(arena, "`/{s}/...`", .{shown}),
        .mod, .event => std.fmt.allocPrint(arena, "`{s}.<name>`", .{shown}),
        else => std.fmt.allocPrint(arena, "`{s}` or `{s}{c}...`", .{
            shown,
            shown,
            kind.separator(),
        }),
    };
}

/// `form` at compile time.
pub fn form_comptime(comptime plugin: []const u8, comptime kind: Kind) []const u8 {
    comptime {
        var buffer: [256]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const made = form(fixed.allocator(), plugin, kind) catch unreachable;
        const done: [made.len]u8 = made[0..made.len].*;

        return &done;
    }
}

/// Why `name` cannot be `plugin`'s `kind` name, in words, or null.
pub fn problem(
    arena: std.mem.Allocator,
    plugin: []const u8,
    kind: Kind,
    name: []const u8,
) error{OutOfMemory}!?[]const u8 {
    std.debug.assert(plugin.len > 0);

    if (under(plugin, kind, name)) {
        return null;
    }

    return try std.fmt.allocPrint(arena, "its {s} `{s}` is named under the plugin: {s}", .{
        kind.words(),
        name,
        try form(arena, plugin, kind),
    });
}

/// Fails the build when `name` is not under `plugin` as `kind` names are.
pub fn check(comptime plugin: []const u8, comptime kind: Kind, comptime name: []const u8) void {
    comptime {
        std.debug.assert(plugin.len > 0);

        if (!under(plugin, kind, name)) {
            @compileError("plugin " ++ plugin ++ ": " ++ kind.words() ++ " `" ++ name ++
                "` is named under its plugin: " ++ form_comptime(plugin, kind));
        }
    }
}

/// The part of `name` a plugin's name could be: lower case, up to its end. A secret's in
/// lower case, a redirect's without its leading `/`.
pub fn plugin_part(kind: Kind, name: []const u8, buffer: *[64]u8) []const u8 {
    std.debug.assert(buffer.len == 64);

    const bare = if (kind == .redirect and name.len > 0 and name[0] == '/') name[1..] else name;
    const len = @min(bare.len, buffer.len);

    for (bare[0..len], buffer[0..len]) |char, *slot| {
        slot.* = std.ascii.toLower(char);
    }

    return buffer[0..len];
}

/// Of the plugins `is_plugin` knows, the one with a name longer than `owner`'s that `name`
/// is under too, the longest: then the name is that plugin's, never `owner`'s. Null when
/// it is `owner`'s.
pub fn claimed_by(
    owner: []const u8,
    kind: Kind,
    name: []const u8,
    buffer: *[64]u8,
    context: anytype,
    comptime is_plugin: fn (@TypeOf(context), []const u8) bool,
) ?[]const u8 {
    std.debug.assert(owner.len > 0);
    std.debug.assert(under(owner, kind, name));

    const part = plugin_part(kind, name, buffer);
    const separator = kind.separator();
    var end = part.len;

    while (end > owner.len) : (end -= 1) {
        const at_name = end == part.len or part[end] == separator;

        if (at_name and is_plugin(context, part[0..end])) {
            return part[0..end];
        }
    }

    return null;
}

test "a name is the plugin's, or its name, a separator and more" {
    try std.testing.expect(under("shop", .role, "shop"));
    try std.testing.expect(under("shop", .role, "shop_customer"));
    try std.testing.expect(!under("shop", .role, "shop_"));
    try std.testing.expect(!under("shop", .role, "shopper"));
    try std.testing.expect(!under("shop", .role, "customer"));
    try std.testing.expect(under("billing_stripe", .secret, "BILLING_STRIPE_KEY"));
    try std.testing.expect(under("billing_stripe", .secret, "BILLING_STRIPE"));
    try std.testing.expect(!under("billing_stripe", .secret, "STRIPE_KEY"));
    try std.testing.expect(!under("shop", .secret, "shop_key"));
    try std.testing.expect(under("shop", .mod, "shop.price"));
    try std.testing.expect(!under("shop", .mod, "shop"));
    try std.testing.expect(!under("shop", .mod, "shop_price"));
    try std.testing.expect(under("blog", .url, "blog"));
    try std.testing.expect(under("blog", .url, "blog/posts"));
    try std.testing.expect(!under("blog", .url, "posts"));
    try std.testing.expect(under("till", .redirect, "/till/"));
    try std.testing.expect(!under("till", .redirect, "/tills/"));
    try std.testing.expect(!under("till", .redirect, "/ref/"));
}

test "a message says what the name must look like, the plugin's name filled in" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const said = (try problem(arena, "billing_stripe", .secret, "STRIPE_KEY")).?;

    try std.testing.expectEqualStrings(
        "its secret `STRIPE_KEY` is named under the plugin: `BILLING_STRIPE` or " ++
            "`BILLING_STRIPE_...`",
        said,
    );
    try std.testing.expect(try problem(arena, "shop", .role, "shop_customer") == null);
    const role_form = comptime form_comptime("shop", .role);

    try std.testing.expectEqualStrings("`shop` or `shop_...`", role_form);
}

test "a longer plugin's name claims what is under it" {
    const Known = struct {
        fn is(names: []const []const u8, name: []const u8) bool {
            std.debug.assert(name.len > 0);

            for (names) |known| {
                if (std.mem.eql(u8, known, name)) {
                    return true;
                }
            }

            return false;
        }
    };
    const plugins: []const []const u8 = &.{ "shop", "shop_extra" };
    var buffer: [64]u8 = undefined;

    const claimed = claimed_by("shop", .role, "shop_extra_tag", &buffer, plugins, Known.is);

    try std.testing.expectEqualStrings("shop_extra", claimed.?);
    try std.testing.expect(claimed_by("shop", .role, "shop_other", &buffer, plugins, Known.is) ==
        null);
    try std.testing.expectEqualStrings(
        "shop_extra",
        claimed_by("shop", .secret, "SHOP_EXTRA", &buffer, plugins, Known.is).?,
    );
}
