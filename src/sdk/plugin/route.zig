//! HTTP routes a compiled-in plugin answers: each under a prefix the plugin owns,
//! `/admin/<own>`, `/api/<own>` or `/auth/<own>`, where `<own>` is its name or one of its
//! namespaces, so no two plugins, and no plugin and the core, answer the same path.
const std = @import("std");
const plugin_define = @import("bound.zig");

pub const routes_max: u32 = 16;
pub const areas = [_][]const u8{ "/admin/", "/api/", "/auth/" };

const public = @import("../../publr/extend/route.zig");

pub const Method = public.Method;
pub const Handler = public.Handler;
pub const Stream = public.Stream;
pub const Route = public.Route;
pub const Request = public.Request;
pub const Response = public.Response;
pub const Context = public.Context;
pub const Error = public.Error;

/// A route with the plugin that declares it and the prefix it owns (`/api/sampler`).
pub const Declared = struct {
    owner: []const u8,
    prefix: []const u8,
    route: Route,
};

/// The routes a plugin declares, each checked: under a prefix it owns, at most
/// `routes_max`, none twice.
pub fn routes_of(comptime Plugin: type, comptime owned: []const []const u8) []const Declared {
    comptime {
        const name = Plugin.manifest.name;

        std.debug.assert(owned.len > 0);

        if (!plugin_define.has(Plugin, "routes")) {
            return &.{};
        }

        const routes: []const Route = plugin_define.get(Plugin, "routes");

        if (routes.len == 0 or routes.len > routes_max) {
            @compileError("plugin " ++ name ++ ": `routes` holds 1 to 16 routes");
        }

        var list: []const Declared = &.{};

        for (routes) |route| {
            const prefix = prefix_of(route.path) orelse @compileError("plugin " ++ name ++
                ": route " ++ route.path ++ " is not under /admin/, /api/ or /auth/");

            if (!owns(owned, prefix)) {
                @compileError("plugin " ++ name ++ ": route " ++ route.path ++
                    " is under " ++ prefix ++ ", which is neither its name nor a namespace");
            }

            if ((route.handler == null) == (route.stream == null)) {
                @compileError("plugin " ++ name ++ ": route " ++ route.path ++
                    " takes a `handler` or a `stream`, one of the two");
            }

            if (route.stream != null and route.method != .post) {
                @compileError("plugin " ++ name ++ ": route " ++ route.path ++
                    " streams its body, so it is a POST");
            }

            list = list ++ &[_]Declared{.{
                .owner = name,
                .prefix = prefix,
                .route = route,
            }};
        }

        return list;
    }
}

/// No two routes answer the same method and path.
pub fn assert_distinct(comptime declared: []const Declared) void {
    comptime {
        std.debug.assert(declared.len <= routes_max * 64);

        for (declared, 0..) |one, index| {
            for (declared[index + 1 ..]) |other| {
                const same = one.route.method == other.route.method and
                    std.mem.eql(u8, one.route.path, other.route.path);

                if (same) {
                    @compileError("plugins " ++ one.owner ++ " and " ++ other.owner ++
                        " both declare the route " ++ one.route.path);
                }
            }
        }
    }
}

pub const operator_commands_max: u32 = 8;

pub const OperatorCommand = public.OperatorCommand;

/// An operator command at its path.
pub const DeclaredCommand = struct {
    owner: []const u8,
    path: []const u8,
    handler: Handler,
};

/// The operator commands a plugin declares, each at `/_publr/<plugin>/<name>`.
pub fn operator_commands_of(comptime Plugin: type) []const DeclaredCommand {
    comptime {
        const name = Plugin.manifest.name;

        std.debug.assert(name.len > 0);

        if (!plugin_define.has(Plugin, "operator_commands")) {
            return &.{};
        }

        const commands: []const OperatorCommand = plugin_define.get(Plugin, "operator_commands");

        if (commands.len == 0 or commands.len > operator_commands_max) {
            @compileError("plugin " ++ name ++ ": `operator_commands` holds 1 to 8 commands");
        }

        var list: []const DeclaredCommand = &.{};

        for (commands, 0..) |command, index| {
            if (!plain_name(command.name)) {
                @compileError("plugin " ++ name ++ ": operator command " ++ command.name ++
                    " is lowercase letters, digits and `_`");
            }

            for (commands[index + 1 ..]) |other| {
                if (std.mem.eql(u8, command.name, other.name)) {
                    @compileError("plugin " ++ name ++ ": two operator commands " ++
                        command.name);
                }
            }

            list = list ++ &[_]DeclaredCommand{.{
                .owner = name,
                .path = "/_publr/" ++ name ++ "/" ++ command.name,
                .handler = command.handler,
            }};
        }

        return list;
    }
}

pub const Forward = public.Forward;

/// A path prefix another server on this machine answers, with the plugin that names it.
pub const DeclaredForward = struct {
    owner: []const u8,
    forward: Forward,
};

/// The core's own paths: no plugin hands them to another server.
const core_prefixes = [_][]const u8{ "/admin/", "/api/", "/auth/", "/media/", "/_publr/" };

/// The path prefixes a plugin hands to other servers (`host.forward`), each checked: it
/// starts and ends with `/`, names something, and is none of the core's.
pub fn forwards_of(comptime Plugin: type) []const DeclaredForward {
    comptime {
        const name = Plugin.manifest.name;

        std.debug.assert(name.len > 0);

        if (!plugin_define.has(Plugin, "forwards")) {
            return &.{};
        }

        const forwards: []const Forward = plugin_define.get(Plugin, "forwards");
        var list: []const DeclaredForward = &.{};

        for (forwards) |forward| {
            const prefix = forward.prefix;
            const shaped = prefix.len >= 3 and prefix[0] == '/' and prefix[prefix.len - 1] == '/';

            if (!shaped) {
                @compileError("plugin " ++ name ++ ": forward " ++ prefix ++
                    " is a path that starts and ends with /, as /branches/");
            }

            for (core_prefixes) |core| {
                if (std.mem.startsWith(u8, prefix, core) or std.mem.startsWith(u8, core, prefix)) {
                    @compileError("plugin " ++ name ++ ": forward " ++ prefix ++
                        " would take the core's " ++ core);
                }
            }

            list = list ++ &[_]DeclaredForward{.{
                .owner = name,
                .forward = forward,
            }};
        }

        return list;
    }
}

/// No prefix is another's, or under it: each path goes to one server.
pub fn assert_forwards_distinct(comptime declared: []const DeclaredForward) void {
    comptime {
        std.debug.assert(declared.len <= routes_max * 64);

        for (declared, 0..) |one, index| {
            for (declared[index + 1 ..]) |other| {
                const mine = one.forward.prefix;
                const theirs = other.forward.prefix;
                const overlap = std.mem.startsWith(u8, mine, theirs) or
                    std.mem.startsWith(u8, theirs, mine);

                if (overlap) {
                    @compileError("plugins " ++ one.owner ++ " and " ++ other.owner ++
                        " both forward " ++ mine ++ " and " ++ theirs);
                }
            }
        }
    }
}

fn plain_name(comptime name: []const u8) bool {
    comptime {
        std.debug.assert(operator_commands_max > 0);

        if (name.len == 0 or name.len > 32) {
            return false;
        }

        for (name) |char| {
            const plain = std.ascii.isLower(char) or std.ascii.isDigit(char) or char == '_';

            if (!plain) {
                return false;
            }
        }

        return true;
    }
}

/// `/api/sampler` of `/api/sampler/greeting`: the area and the segment after it; null
/// when the path is under no area or names nothing after it.
pub fn prefix_of(path: []const u8) ?[]const u8 {
    std.debug.assert(path.len <= 1024);

    for (areas) |area| {
        if (!std.mem.startsWith(u8, path, area)) {
            continue;
        }

        const rest = path[area.len..];
        const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;

        if (end == 0 or rest[0] == ':') {
            return null;
        }

        return path[0 .. area.len + end];
    }

    return null;
}

/// Whether a core route with this pattern falls under `prefix`, which a plugin owns.
pub fn under(pattern: []const u8, prefix: []const u8) bool {
    std.debug.assert(prefix.len > 0);

    if (!std.mem.startsWith(u8, pattern, prefix)) {
        return false;
    }

    return pattern.len == prefix.len or pattern[prefix.len] == '/';
}

fn owns(comptime owned: []const []const u8, comptime prefix: []const u8) bool {
    comptime {
        const segment = prefix[std.mem.lastIndexOfScalar(u8, prefix, '/').? + 1 ..];

        std.debug.assert(segment.len > 0);

        for (owned) |name| {
            if (std.mem.eql(u8, name, segment)) {
                return true;
            }
        }

        return false;
    }
}

test "a route's prefix is its area and the segment after it" {
    try std.testing.expectEqualStrings("/api/sampler", prefix_of("/api/sampler/greeting").?);
    try std.testing.expectEqualStrings("/admin/sampler", prefix_of("/admin/sampler").?);
    try std.testing.expectEqualStrings("/auth/sampler", prefix_of("/auth/sampler/:id").?);
    try std.testing.expect(prefix_of("/sampler") == null);
    try std.testing.expect(prefix_of("/api/") == null);
    try std.testing.expect(prefix_of("/api/:namespace/x") == null);
    try std.testing.expect(under("/api/sampler/x", "/api/sampler"));
    try std.testing.expect(under("/api/sampler", "/api/sampler"));
    try std.testing.expect(!under("/api/samplers", "/api/sampler"));
    try std.testing.expect(!under("/api/:namespace/:verb", "/api/sampler"));
}
