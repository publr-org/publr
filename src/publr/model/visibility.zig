//! Who sees a field's value, among those who may read its record: the ready-made rules a
//! field's `.visibility` takes. Publr works them out itself, so lists stay fast; a rule of the
//! plugin's own (`rule`) is asked once per record shown.
//!
//!     .fields = .{ .diagnosis = .{ .visibility = publr.visibility.role("clinic.doctor") } }
//!
//! The declaring plugin and administrators always see the field (an administrator could
//! give themselves any role); only `plugin_only` keeps administrators out. Who does not
//! see it sees it locked; `unlisted` hides that it exists.
const std = @import("std");
const Visibility = @import("../field_options.zig").Visibility;

/// Seen by people holding the role (and the plugin).
pub fn role(comptime name: []const u8) Visibility {
    comptime {
        std.debug.assert(name.len > 0);

        return .{
            .roles = &.{name},
        };
    }
}

/// Seen by people holding any of the roles (and the plugin).
pub fn roles(comptime names: []const []const u8) Visibility {
    comptime {
        std.debug.assert(names.len > 0);

        return .{
            .roles = names,
        };
    }
}

/// Seen by the plugin alone.
pub const plugin_only: Visibility = .{
    .plugin_only = true,
};

/// Decided per record by one of the plugin's own operations, named without the plugin's
/// name: it is given `{ record, reader }` (`Asked`) and answers `{ visible }` (`Answer`).
pub fn rule(comptime operation: []const u8) Visibility {
    comptime {
        if (operation.len == 0 or std.mem.indexOfScalar(u8, operation, '.') != null) {
            @compileError("publr.visibility.rule names one of the plugin's own operations, " ++
                "without its name: `own_doctor`");
        }

        return .{
            .rule = operation,
        };
    }
}

/// The same rule, but who does not see the field does not see that it exists.
pub fn unlisted(comptime given: Visibility) Visibility {
    comptime {
        std.debug.assert(given.roles.len > 0 or given.plugin_only or given.rule.len > 0);

        var hidden = given;

        hidden.unlisted = true;

        return hidden;
    }
}

/// What a rule's operation is asked: the record, and who reads it.
pub const Asked = struct {
    record: []const u8,
    reader: Reader,
};

pub const Reader = struct {
    /// Empty for a visitor not signed in.
    user: []const u8 = "",
    roles: []const []const u8 = &.{},
};

/// A rule's answer.
pub const Answer = struct {
    visible: bool = false,
};
