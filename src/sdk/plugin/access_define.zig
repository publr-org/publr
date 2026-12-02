//! `.access_statuses` and `.access_transitions` on `publr.plugin.define`: the statuses a
//! plugin adds to access rows (`.{ .status = "grace", .label = "Grace period", .live = true }`,
//! stored as `<plugin>.grace`) and the moves between them and core's. Checked as it compiles.
const std = @import("std");
const access = @import("../../model/access.zig");
const plugin_define = @import("bound.zig");

pub fn statuses_of(comptime Plugin: type) []const access.Status {
    comptime {
        const plugin = Plugin.manifest.name;
        var list: []const access.Status = &.{};

        if (!plugin_define.has(Plugin, "access_statuses")) {
            return &.{};
        }

        for (Plugin.options.access_statuses) |declared| {
            const id = plugin ++ "." ++ declared.status;

            if (declared.status.len == 0 or id.len > access.status_len_max) {
                @compileError("plugin " ++ plugin ++ ": access status `" ++ declared.status ++
                    "` needs a name, and with the plugin's at most 64");
            }

            list = list ++ &[_]access.Status{.{
                .id = id,
                .label = declared.label,
                .live = declared.live,
                .owner = plugin,
            }};
        }

        const done = list;

        return done;
    }
}

pub fn transitions_of(comptime Plugin: type) []const access.Transition {
    comptime {
        const plugin = Plugin.manifest.name;
        const own = statuses_of(Plugin);
        var list: []const access.Transition = &.{};

        std.debug.assert(plugin.len > 0);

        if (!plugin_define.has(Plugin, "access_transitions")) {
            return &.{};
        }

        for (Plugin.options.access_transitions) |move| {
            list = list ++ &[_]access.Transition{.{
                .from = named(plugin, own, move.from),
                .to = named(plugin, own, move.to),
                .label = move.label,
            }};
        }

        const done = list;

        return done;
    }
}

/// A status a move names: core's as it is, the plugin's own under its name.
fn named(
    comptime plugin: []const u8,
    comptime own: []const access.Status,
    comptime status: []const u8,
) []const u8 {
    comptime {
        if (access.find_status(&access.core_statuses, status) != null) {
            return status;
        }

        const id = plugin ++ "." ++ status;

        if (access.find_status(own, id) == null) {
            @compileError("plugin " ++ plugin ++ ": an access move names `" ++ status ++
                "`, neither core's status nor one of `.access_statuses`");
        }

        return id;
    }
}

test "a plugin's access statuses go under its name, and its moves name them or core's" {
    const Courses = struct {
        pub const manifest = .{
            .name = "courses",
        };
        pub const options = .{
            .access_statuses = .{.{
                .status = "grace",
                .label = "Grace period",
                .live = true,
            }},
            .access_transitions = .{
                .{
                    .from = "active",
                    .to = "grace",
                    .label = "Payment failed",
                },
                .{
                    .from = "grace",
                    .to = "suspended",
                    .label = "Grace over",
                },
            },
        };
    };
    const statuses = comptime statuses_of(Courses);
    const moves = comptime transitions_of(Courses);

    try std.testing.expectEqual(@as(usize, 1), statuses.len);
    try std.testing.expectEqualStrings("courses.grace", statuses[0].id);
    try std.testing.expect(statuses[0].live);
    try std.testing.expectEqualStrings("courses.grace", moves[0].to);
    try std.testing.expectEqualStrings("suspended", moves[1].to);
}

/// `.access_keys = "keys"`: the plugin's own operation saying which keys a reader holds
/// (`publr.access.Asked` in, `publr.access.Keys` out); empty without one.
pub fn keys_of(comptime Plugin: type) []const u8 {
    comptime {
        if (!plugin_define.has(Plugin, "access_keys")) {
            return "";
        }

        const operation: []const u8 = Plugin.options.access_keys;

        if (operation.len == 0 or std.mem.indexOfScalar(u8, operation, '.') != null) {
            @compileError("plugin " ++ Plugin.manifest.name ++ ": `.access_keys` names one " ++
                "of its own operations, without its name: `keys`");
        }

        return operation;
    }
}

/// `.access_rules = .{ .{ .name = "vip", .kind = .dynamic, .operation = "vip" } }`: the
/// rules rows and type defaults name as `rule:<plugin>.<name>`, each answered by one of the
/// plugin's operations (`publr.access.Asked` in, `publr.access.Opened` out).
pub fn rules_of(comptime Plugin: type) []const access.DeclaredRule {
    comptime {
        const plugin = Plugin.manifest.name;
        var list: []const access.DeclaredRule = &.{};

        if (!plugin_define.has(Plugin, "access_rules")) {
            return &.{};
        }

        for (Plugin.options.access_rules) |declared| {
            const name = plugin ++ "." ++ declared.name;
            const calls_out = @hasField(@TypeOf(declared), "calls_out") and declared.calls_out;

            if (declared.name.len == 0 or name.len + access.rule_prefix.len > access.who_len_max) {
                @compileError("plugin " ++ plugin ++ ": access rule `" ++ declared.name ++
                    "` needs a name, and with the plugin's at most 155");
            }

            list = list ++ &[_]access.DeclaredRule{.{
                .name = name,
                .kind = declared.kind,
                .calls_out = calls_out,
                .operation = declared.operation,
            }};
        }

        const done = list;

        return done;
    }
}

test "a plugin's rules go under its name; its keys operation is its own" {
    const Crm = struct {
        pub const manifest = .{
            .name = "crm",
        };
        pub const options = .{
            .access_keys = "keys",
            .access_rules = .{
                .{
                    .name = "vip",
                    .kind = access.RuleKind.dynamic,
                    .operation = "vip",
                },
                .{
                    .name = "launched",
                    .kind = access.RuleKind.static,
                    .calls_out = true,
                    .operation = "launched",
                },
            },
        };
    };
    const rules = comptime rules_of(Crm);

    try std.testing.expectEqualStrings("keys", comptime keys_of(Crm));
    try std.testing.expectEqual(@as(usize, 2), rules.len);
    try std.testing.expectEqualStrings("crm.vip", rules[0].name);
    try std.testing.expect(!rules[0].calls_out);
    try std.testing.expect(rules[1].calls_out);
    try std.testing.expectEqual(access.RuleKind.static, rules[1].kind);
}
