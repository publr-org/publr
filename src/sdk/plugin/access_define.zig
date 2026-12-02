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
