//! The apps of a folder read and compiled before they are served: their files read, checked
//! together (`check_specs`) and each compiled (`App.init`: templates, styles, scripts), with
//! memory of their own and nothing shared: never the database, the project or the apps being
//! served. `serve` does it on a thread of its own (`Preparing`), the apps before serving
//! meanwhile; the loop then only tries the dynamic pages against the database and swaps the
//! new apps in, in one step (`AppsHost`). Each app is compiled once per load.
const std = @import("std");
const builtin = @import("builtin");
const report = @import("../lib/report.zig");
const copied = @import("../lib/copied.zig");
const apps_adapter = @import("../adapters/apps.zig");
const Index = @import("../lib/deps.zig").Index;
const apps_watch = @import("apps_watch.zig");

const App = apps_adapter.App;
const Sources = apps_adapter.provider_slots.Sources;
const Entry = @import("../model/app.zig").addresses.Entry;

/// What a load compiles with, all of it owned by the caller until the load is done.
pub const Inputs = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Kept by every app compiled, for the loop's own use later; never touched here.
    index: *Index,
    /// The apps folder, resolved.
    dir: []const u8,
    /// What `<ProviderSlot>` draws from, copied whole (`copied.zig`).
    slots: Sources,
    options: apps_adapter.Options,
    now_ms: i64,
};

/// A folder's apps read and compiled, owned until swapped in or let go.
pub const Prepared = struct {
    source: apps_adapter.folder.Apps,
    apps: []App,
    /// The folder's stamp as it was before it was read (`apps_watch`): a change made while
    /// it was read loads again.
    stamp: u64 = 0,

    pub fn deinit(prepared: *Prepared, gpa: std.mem.Allocator) void {
        std.debug.assert(prepared.apps.len <= prepared.source.specs.len);

        for (prepared.apps) |*app| {
            app.deinit();
        }

        if (prepared.apps.len > 0) {
            gpa.free(prepared.apps);
        }

        prepared.source.deinit();
        prepared.* = undefined;
    }
};

/// The folder's apps read, checked and compiled; why not, in `reason`.
pub fn prepare(inputs: Inputs, reason: *report.Reason) !Prepared {
    std.debug.assert(inputs.dir.len > 0);
    std.debug.assert(inputs.now_ms >= 0);

    const gpa = inputs.gpa;
    const stamp = apps_watch.stamp_of(inputs.io, inputs.dir) orelse 0;
    const folder = apps_adapter.folder;
    var source = try folder.project_apps(gpa, inputs.io, inputs.dir, reason, inputs.slots);
    errdefer source.deinit();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    if (try apps_adapter.check_specs(gpa, arena_state.allocator(), source.specs, null)) |problem| {
        reason.set("{s}", .{problem});
        return error.AppsRefused;
    }

    const apps = try gpa.alloc(App, source.specs.len);
    errdefer gpa.free(apps);

    var compiled: u32 = 0;
    errdefer for (apps[0..compiled]) |*app| app.deinit();

    var options = inputs.options;

    options.diagnostic = reason;

    for (source.specs, apps) |*spec, *app| {
        try app.init(spec, gpa, inputs.io, inputs.index, inputs.now_ms, options);
        compiled += 1;
    }

    return .{
        .source = source,
        .apps = apps,
        .stamp = stamp,
    };
}

/// A load on a thread of its own: the loop looks at `done` on its turns.
pub const Preparing = struct {
    /// What the inputs point into: the slots' copy, the addresses, the options' text.
    arena_state: std.heap.ArenaAllocator,
    inputs: Inputs,
    thread: std.Thread = undefined,
    reason: report.Reason = .{},
    prepared: ?Prepared = null,
    failure: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    /// `inputs` copied into memory of its own (the slots whole), and the thread started.
    pub fn start(inputs: Inputs) !*Preparing {
        std.debug.assert(inputs.dir.len > 0);

        // The browser build has no threads, and never compiles beside its loop (`AppsHost`).
        if (comptime builtin.single_threaded) {
            return error.Unsupported;
        }

        const gpa = inputs.gpa;
        const preparing = try gpa.create(Preparing);
        errdefer gpa.destroy(preparing);

        preparing.* = .{
            .arena_state = .init(gpa),
            .inputs = inputs,
        };
        errdefer preparing.arena_state.deinit();

        const arena = preparing.arena_state.allocator();

        preparing.inputs.dir = try arena.dupe(u8, inputs.dir);
        preparing.inputs.slots = try copied.copy(arena, Sources, inputs.slots);
        preparing.inputs.options = try owned_options(arena, inputs.options);
        preparing.thread = try std.Thread.spawn(.{}, run, .{preparing});

        return preparing;
    }

    fn run(preparing: *Preparing) void {
        std.debug.assert(!preparing.done.load(.acquire));
        std.debug.assert(preparing.prepared == null);

        if (prepare(preparing.inputs, &preparing.reason)) |prepared| {
            preparing.prepared = prepared;
        } else |err| {
            preparing.failure = err;
        }

        preparing.done.store(true, .release);
    }

    /// The thread waited for (done already, or the server stopping), and what it made
    /// handed over: the apps, or the failure. `addresses` of the options stay with it until
    /// `destroy`.
    pub fn finish(preparing: *Preparing) anyerror!Prepared {
        std.debug.assert(preparing.inputs.dir.len > 0);

        if (comptime builtin.single_threaded) {
            return error.Unsupported;
        }

        preparing.thread.join();

        if (preparing.failure) |err| {
            return err;
        }

        const prepared = preparing.prepared.?;

        preparing.prepared = null;

        return prepared;
    }

    pub fn destroy(preparing: *Preparing) void {
        std.debug.assert(preparing.prepared == null);

        const gpa = preparing.inputs.gpa;

        preparing.arena_state.deinit();
        gpa.destroy(preparing);
    }
};

/// The options with the text they reach in `arena`: the thread outlives the loop's frame.
fn owned_options(
    arena: std.mem.Allocator,
    options: apps_adapter.Options,
) !apps_adapter.Options {
    std.debug.assert(options.undrawn == null);
    std.debug.assert(options.apps_dir.len > 0);

    var owned = options;

    owned.output_dir = try arena.dupe(u8, options.output_dir);
    owned.base_url = try arena.dupe(u8, options.base_url);
    owned.apps_dir = try arena.dupe(u8, options.apps_dir);
    owned.addresses = try copied.copy(arena, []const Entry, options.addresses);
    owned.diagnostic = null;

    return owned;
}
