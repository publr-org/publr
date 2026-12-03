//! A plugin's secrets, as `.secrets` declares them: a struct of `publr.Secret` fields, each
//! field's name the secret's, its `///` the label people see and where to find it. Not a
//! permission: declaring is the request. The plugin uses exactly what it declares; a
//! `{secret:NAME}` its code writes without declaring it fails the build.
const std = @import("std");
const plugin_define = @import("bound.zig");
const secrets = @import("../../model/secrets.zig");
const permission = @import("../../model/permission.zig");
const connections = @import("../../model/connections.zig");

pub const Declared = secrets.Declared;

/// Each secret the plugin declares, with its label and help from its `///`.
pub fn declared_of(comptime Plugin: type) []const Declared {
    comptime {
        if (!plugin_define.has(Plugin, "secrets")) {
            return &.{};
        }

        const Secrets = Plugin.options.secrets;
        const plugin = Plugin.manifest.name;
        var list: []const Declared = &.{};

        std.debug.assert(plugin.len > 0);

        if (@TypeOf(Secrets) != type or @typeInfo(Secrets) != .@"struct") {
            @compileError("plugin " ++ plugin ++ ": `.secrets` is a struct of publr.Secret " ++
                "fields");
        }

        if (std.meta.fieldNames(Secrets).len > secrets.declared_max) {
            @compileError("plugin " ++ plugin ++ ": more than 32 secrets");
        }

        for (std.meta.fieldNames(Secrets)) |field_name| {
            list = list ++ [_]Declared{declared_one(Plugin, Secrets, field_name)};
        }

        const done = list;

        return done;
    }
}

fn declared_one(
    comptime Plugin: type,
    comptime Secrets: type,
    comptime name: []const u8,
) Declared {
    comptime {
        const plugin = Plugin.manifest.name;
        const Field = @FieldType(Secrets, name);
        const key = @typeName(Secrets) ++ "." ++ name;
        const connected = @typeInfo(Field) == .@"struct" and @hasDecl(Field, "connection");
        const is_secret = @typeInfo(Field) == .@"struct" and
            std.meta.fieldNames(Field).len == 0 and
            (connected or std.mem.endsWith(u8, @typeName(Field), "Secret"));

        std.debug.assert(plugin.len > 0);

        if (!is_secret) {
            @compileError("plugin " ++ plugin ++ ": secret " ++ name ++ " is a " ++
                "publr.Secret or a publr.Connected");
        }

        if (!secrets.valid_name(name)) {
            @compileError("plugin " ++ plugin ++ ": secret " ++ name ++ " is named " ++
                "like an environment variable: capitals, digits and underscores");
        }

        const label = plugin_define.first(Plugin.docs, key) orelse "";

        if (label.len == 0) {
            @compileError("plugin " ++ plugin ++ ": secret " ++ name ++ " needs a " ++
                "`///` comment: its label, then where to find it");
        }

        if (connected) {
            if (connections.problem(Field.connection)) |problem| {
                @compileError("plugin " ++ plugin ++ ": secret " ++ name ++ ": " ++ problem);
            }
        }

        return .{
            .name = name,
            .label = label,
            .help = plugin_define.rest(Plugin.docs, key) orelse "",
            .connection = if (connected) Field.connection else null,
        };
    }
}

/// Fails the build when the plugin's code writes a `{secret:NAME}` it did not declare, or
/// declares secrets without asking for a key that sends them (`http.fetch`, `mail.send`).
pub fn check(comptime Plugin: type) void {
    comptime {
        const plugin = Plugin.manifest.name;
        const declared = declared_of(Plugin);
        var names: []const []const u8 = &.{};

        std.debug.assert(plugin.len > 0);

        for (declared) |secret| {
            names = names ++ [_][]const u8{secret.name};
        }

        if (@hasDecl(Plugin.docs, "secrets_written")) {
            if (secrets.undeclared(names, &Plugin.docs.secrets_written)) |name| {
                @compileError("plugin " ++ plugin ++ ": `{secret:" ++ name ++ "}` is not " ++
                    "declared in `.secrets`");
            }
        }

        if (connections.declared_problem(declared)) |problem| {
            @compileError("plugin " ++ plugin ++ ": " ++ problem);
        }

        if (declared.len > 0 and !asks_sending(Plugin)) {
            @compileError("plugin " ++ plugin ++ ": secrets are sent by `http.fetch` or " ++
                "`mail.send`; ask for one in `.permissions`");
        }

        for (declared) |secret| {
            const connection = secret.connection orelse continue;
            const domains = fetch_domains(Plugin);

            if (connections.unlisted_host(connection, domains)) |host| {
                @compileError("plugin " ++ plugin ++ ": secret " ++ secret.name ++ ": its " ++
                    "token requests go to " ++ host ++ ", which `http.fetch`'s `.domains` " ++
                    "leave out; add it there");
            }
        }
    }
}

/// The domains the plugin's `http.fetch` asks for; none when it asks for none.
fn fetch_domains(comptime Plugin: type) []const []const u8 {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        if (!plugin_define.has(Plugin, "permissions")) {
            return &.{};
        }

        for (plugin_define.get(Plugin, "permissions")) |ask| {
            const Ask = @TypeOf(ask);

            if (!std.mem.eql(u8, ask.key, "http.fetch") or !@hasField(Ask, "domains")) {
                continue;
            }

            const domains: []const []const u8 = ask.domains;

            return domains;
        }

        return &.{};
    }
}

fn asks_sending(comptime Plugin: type) bool {
    comptime {
        std.debug.assert(Plugin.manifest.name.len > 0);

        if (!plugin_define.has(Plugin, "permissions")) {
            return false;
        }

        for (plugin_define.get(Plugin, "permissions")) |ask| {
            const entry = permission.find(ask.key) orelse continue;

            if (entry.sends_secrets) {
                return true;
            }
        }

        return false;
    }
}

const TestSecrets = struct {
    SUPPLIER_API_KEY: @import("../../publr/root.zig").Secret,
};

const TestPlugin = struct {
    pub const manifest = .{
        .name = "supplier",
        .version = "0.1.0",
    };
    pub const options = .{
        .secrets = TestSecrets,
        .permissions = .{.{
            .key = "http.fetch",
            .domains = &.{"api.supplier.com"},
            .reason = "Reads prices",
        }},
    };
    pub const source = struct {};
    pub const docs = plugin_define.Words(.{.{
        @typeName(TestSecrets) ++ ".SUPPLIER_API_KEY",
        "Supplier API key\n\nIn the supplier's dashboard under Settings › API › Keys.",
    }});
    pub const secrets_written = [_][]const u8{"SUPPLIER_API_KEY"};
};

test "declared secrets carry their label and where to find them" {
    const declared = comptime declared_of(TestPlugin);

    comptime check(TestPlugin);
    try std.testing.expectEqual(@as(usize, 1), declared.len);
    try std.testing.expectEqualStrings("SUPPLIER_API_KEY", declared[0].name);
    try std.testing.expectEqualStrings("Supplier API key", declared[0].label);
    try std.testing.expectEqualStrings(
        "In the supplier's dashboard under Settings › API › Keys.",
        declared[0].help,
    );
    try std.testing.expect(secrets.undeclared(&.{"SUPPLIER_API_KEY"}, &.{"OTHER_KEY"}) != null);
}
