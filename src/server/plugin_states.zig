//! Every compiled-in plugin's `State`, and the copies of the site core manages (branches),
//! made once when the server opens the project, freed when it closes; what a context, a
//! route or a hook reaches them through.
const std = @import("std");
const registry = @import("registry.zig");
const sdk = @import("../sdk.zig");
const state = @import("../sdk/plugin/state.zig");
const plugin_define = @import("../sdk/plugin/bound.zig");

const stateful = registry.stateful_plugins;
const Branches = @import("branches/state.zig").State;
const Merge = @import("merge/state.zig").State;

fn state_types() [stateful.len]type {
    var types: [stateful.len]type = undefined;

    std.debug.assert(types.len == stateful.len);

    for (stateful, &types) |Plugin, *State| {
        State.* = plugin_define.get(Plugin, "State");
    }

    return types;
}

pub const States = struct {
    /// The copies of the site this process manages (`branches/state.zig`).
    branches: Branches = .{},
    /// What merging keeps while the process runs (`merge/state.zig`).
    merge: Merge = .{},
    values: @Tuple(&state_types()),

    /// The copies first, then each state made in plugin order; one that fails unmakes
    /// those made before it.
    pub fn init(states: *States, process: state.Process) !void {
        std.debug.assert(process.db_path.len > 0);

        try states.branches.init(process);
        try states.merge.init(process);
        errdefer states.merge.deinit();

        var made: u32 = 0;

        errdefer states.deinit_first(made);

        inline for (stateful, 0..) |Plugin, index| {
            const value = &states.values[index];

            if (@hasDecl(plugin_define.get(Plugin, "State"), "init")) {
                try value.init(process);
            } else {
                value.* = .{};
            }

            made += 1;
        }

        std.debug.assert(made == stateful.len);
    }

    pub fn deinit(states: *States) void {
        std.debug.assert(stateful.len == states.values.len);

        states.deinit_first(stateful.len);
        states.merge.deinit();
    }

    fn deinit_first(states: *States, count: u32) void {
        std.debug.assert(count <= stateful.len);

        inline for (stateful, 0..) |Plugin, index| {
            if (index < count and @hasDecl(plugin_define.get(Plugin, "State"), "deinit")) {
                states.values[index].deinit();
            }
        }
    }
};

/// A plugin's state, through what a context carries.
pub fn of(ctx: *const sdk.Ctx, comptime Plugin: type) *StateOf(Plugin) {
    std.debug.assert(ctx.now_ms >= 0);

    return from(ctx.plugin_states orelse @panic("no plugin states in this context"), Plugin);
}

/// A plugin's state, through the opaque pointer a project or a context carries.
pub fn from(states: *anyopaque, comptime Plugin: type) *StateOf(Plugin) {
    const index = comptime index_of(Plugin);
    const typed: *States = @ptrCast(@alignCast(states));

    return &typed.values[index];
}

fn index_of(comptime Plugin: type) u32 {
    comptime {
        for (stateful, 0..) |Candidate, index| {
            const bound_from = @hasDecl(Candidate, "source") and Candidate.source == Plugin;

            if (Candidate == Plugin or bound_from) {
                return index;
            }
        }

        @compileError("plugin " ++ @typeName(Plugin) ++ " keeps no `State`");
    }
}

/// A plugin's `State`, whether it is passed as its module or as the type it is bound to.
pub fn StateOf(comptime Plugin: type) type {
    return plugin_define.get(stateful[index_of(Plugin)], "State");
}

/// What merging keeps, through the opaque pointer a project or a context carries.
pub fn merge_of(states: *anyopaque) *Merge {
    const typed: *States = @ptrCast(@alignCast(states));

    return &typed.merge;
}

/// The copies of the site this process manages, through the opaque pointer a project or a
/// context carries.
pub fn branches_of(states: *anyopaque) *Branches {
    const typed: *States = @ptrCast(@alignCast(states));

    return &typed.branches;
}
