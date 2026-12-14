//! An event's way to its `on` hooks. Every `on` hook, compiled in or installed, hears it
//! from the queue: a job per hook (`job_queue`), queued in the write's transaction and run
//! once the write has committed, by the worker beside the server, retried as any job. What
//! must happen inside the write is an `after` hook on the event or on the operation.
const std = @import("std");
const sdk = @import("../sdk.zig");
const job_queue = @import("../store/job_queue.zig");
const hook_runs = @import("hook_runs.zig");

const Ctx = sdk.Ctx;
const Event = sdk.Event;
const Emitted = Event.Emitted;
const Passed = sdk.sandboxed_plugins.Passed;
const events_raised = @import("events_raised.zig");
const Raised = events_raised.Raised;

pub fn Events(comptime SDK: type, comptime registry: sdk.Registry) type {
    return struct {
        const tables = @import("registry_tables.zig").Tables(registry);

        /// Whether a compiled-in hook is an `on` hook on an event, heard from the queue.
        pub fn queued(comptime Middleware: type) bool {
            return Middleware.stage == .on and @hasDecl(Middleware, "event");
        }

        /// Kept for the `on` hooks, in the write's transaction: one job per hook that hears
        /// it (`on:<event>`, `#2` for a plugin's second), its payload the job's input, run
        /// from the queue once the write commits. A hook that could not be queued fails the
        /// write, as a site change not raised does: it would never hear it. The payload is
        /// written as JSON here only, as the queue keeps it.
        pub fn queue(ctx: *Ctx, raised: Raised) void {
            std.debug.assert(raised.name.len > 0);
            std.debug.assert(raised.operation_id != 0);

            if (unheard(ctx)) {
                return;
            }

            queue_stored(ctx, raised) catch |err| {
                ctx.dependency_failure = true;
                std.log.warn("events: {s} not queued: {t}", .{ raised.name, err });
            };
        }

        /// What a read raises while the site is held is not kept for anyone: the read answers.
        /// Everything else raised then is part of a write, which is refused.
        fn unheard(ctx: *const Ctx) bool {
            return ctx.reading and @import("../lib/db.zig").held(ctx.db);
        }

        /// The payload written as JSON once, as every hook's job keeps it. One over a job's
        /// input limit stays the value it is, cut to what each installed hook names where
        /// it lies (`queue_passed`).
        fn queue_stored(ctx: *Ctx, raised: Raised) QueueError!void {
            std.debug.assert(raised.payload.bytes().len > 0);

            const stored = try events_raised.stored_json(ctx.arena, raised.payload);
            const kept: Passed = if (stored.len > job_queue.input_bytes_max)
                raised.payload
            else
                .{
                    .json = stored,
                };

            return queue_hooks(ctx, .{
                .operation_id = raised.operation_id,
                .name = raised.name,
                .subject = "",
            }, kept);
        }

        /// `queue` for an installed operation's answer as its plugin handed it over: each
        /// installed hook waits with the fields its own type names, read where the answer
        /// lies; the whole answer is written as JSON only for a compiled-in hook.
        pub fn queue_passed(ctx: *Ctx, name: []const u8, answer: Passed) void {
            std.debug.assert(name.len > 0);
            std.debug.assert(ctx.parent != null);

            if (unheard(ctx)) {
                return;
            }

            queue_hooks(ctx, .{
                .operation_id = ctx.parent.?,
                .name = name,
                .subject = "",
            }, answer) catch |err| {
                ctx.dependency_failure = true;
                std.log.warn("events: {s} not queued: {t}", .{ name, err });
            };
        }

        const QueueError = job_queue.Error || sdk.Error;

        fn queue_hooks(ctx: *Ctx, emitted: Emitted, payload: Passed) QueueError!void {
            std.debug.assert(emitted.name.len > 0);

            const event: Event = .{
                .emitted = emitted,
            };
            var whole: ?[]const u8 = if (payload == .json) payload.json else null;

            inline for (comptime tables.hooks_where(queued)) |index| {
                const Middleware = registry.hooks[index];

                if (sdk.hears(Middleware, event)) {
                    const ordinal = ordinal_of(index, event);

                    if (whole == null) {
                        whole = try events_raised.stored_json(ctx.arena, payload);
                    }

                    try queue_one(ctx, comptime owner_at(index), ordinal, emitted.name, whole.?);
                }
            }

            const sandboxed = ctx.sandboxed_plugins orelse return;
            const hooks = sandboxed.on_hooks(ctx.arena, emitted.name) catch
                return error.OutOfMemory;

            for (hooks) |hook| {
                const name = emitted.name;
                const taken = sandboxed.on_input(ctx.arena, hook, name, payload) catch |err| {
                    if (err == error.OutOfMemory) {
                        return error.OutOfMemory;
                    }

                    try not_run(ctx, hook.plugin, hook.ordinal, emitted.name, not_read);
                    continue;
                };

                try queue_one(ctx, hook.plugin, hook.ordinal, emitted.name, taken);
            }
        }

        /// One hook's run, due now. A payload over a job's input limit cannot wait in the
        /// queue: the run is kept failed at once, saying so.
        fn queue_one(
            ctx: *Ctx,
            plugin: []const u8,
            ordinal: u32,
            name: []const u8,
            subject: []const u8,
        ) job_queue.Error!void {
            std.debug.assert(plugin.len > 0);
            std.debug.assert(subject.len > 0);

            if (subject.len > job_queue.input_bytes_max) {
                return not_run(ctx, plugin, ordinal, name, too_large);
            }

            return job_queue.push(ctx.db, .{
                .plugin = plugin,
                .name = try hook_runs.name_of(ctx.arena, name, ordinal),
                .input = subject,
                .due_at_ms = ctx.now_ms,
                .now_ms = ctx.now_ms,
                .language = ctx.language_queued(),
            });
        }

        /// A hook that cannot hear the event: its run is kept failed, saying why, where
        /// its plugin's runs are listed, and the server's log says it too. Never left out
        /// without a word.
        fn not_run(
            ctx: *Ctx,
            plugin: []const u8,
            ordinal: u32,
            name: []const u8,
            why: []const u8,
        ) job_queue.Error!void {
            std.debug.assert(plugin.len > 0);
            std.debug.assert(why.len > 0);

            std.log.warn("events: {s}'s hook on {s} is not run: {s}", .{ plugin, name, why });

            return job_queue.push_failed(ctx.db, .{
                .plugin = plugin,
                .name = try hook_runs.name_of(ctx.arena, name, ordinal),
                .input = "null",
                .due_at_ms = ctx.now_ms,
                .now_ms = ctx.now_ms,
                .language = ctx.language_queued(),
            }, why);
        }

        const too_large = "Not run: what it takes of the event is over 64 KiB. A hook that " ++
            "names only the fields it reads waits with those alone";
        const not_read = "Not run: the event does not read as the type the hook takes";

        /// Whether an `on` hook, compiled in or installed, names the event.
        pub fn heard_outside(ctx: *const Ctx, name: []const u8) bool {
            std.debug.assert(name.len > 0);
            std.debug.assert(registry.hooks.len <= sdk.hooks.hooks_max);

            // What a call on another copy of the site raises is not this site's to hear.
            if (ctx.elsewhere) {
                return false;
            }

            inline for (comptime tables.hooks_where(queued)) |index| {
                if (std.mem.eql(u8, registry.hooks[index].event, name)) {
                    return true;
                }
            }

            const sandboxed = ctx.sandboxed_plugins orelse return false;

            return sandboxed.hooked(.event, name);
        }

        /// What the hooks logged on one event, on their plugins' Log as `event:<name>`.
        pub fn keep_lines(
            ctx: *Ctx,
            name: []const u8,
            lines: *sdk.trail.Lines,
        ) error{OutOfMemory}!void {
            std.debug.assert(name.len > 0);
            std.debug.assert(ctx.lines == null or ctx.lines.? == lines);

            const log = registry.log orelse return;

            if (lines.items.items.len == 0) {
                return;
            }

            const call = try std.fmt.allocPrint(ctx.arena, "event:{s}", .{name});

            SDK.raise_failed(ctx, log.lines(ctx, call, lines.kept()));
        }

        /// One queued hook's run (`on:<event>` in `job_queue`), by the jobs' worker: its own
        /// words for why it failed, empty when it ran.
        pub fn run_hook(
            ctx: *Ctx,
            plugin: []const u8,
            job: []const u8,
            input: []const u8,
        ) []const u8 {
            std.debug.assert(plugin.len > 0);
            std.debug.assert(hook_runs.is_hook(job));

            const target = hook_runs.target_of(job) orelse return hook_runs.gone;
            const emitted: Emitted = .{
                .operation_id = ctx.allocate_operation_id(),
                .name = target.event,
                .subject = input,
            };
            const event: Event = .{
                .emitted = emitted,
            };

            inline for (comptime tables.hooks_where(queued)) |index| {
                const Middleware = registry.hooks[index];
                const owner = comptime owner_at(index);

                if (std.mem.eql(u8, owner, plugin) and sdk.hears(Middleware, event)) {
                    if (ordinal_of(index, event) == target.ordinal) {
                        return run_compiled(ctx, index, owner, job, event) catch
                            "OutOfMemory";
                    }
                }
            }

            const sandboxed = ctx.sandboxed_plugins orelse return hook_runs.gone;
            const hook: sdk.sandboxed_plugins.OnHook = .{
                .plugin = plugin,
                .ordinal = target.ordinal,
            };

            return run_installed(ctx, sandboxed, hook, job, emitted);
        }

        fn run_compiled(
            ctx: *Ctx,
            comptime index: u32,
            comptime plugin: []const u8,
            job: []const u8,
            event: Event,
        ) error{OutOfMemory}![]const u8 {
            comptime std.debug.assert(registry.hooks[index].stage == .on);
            std.debug.assert(job.len > 0);

            const authoring = ctx.job;

            // The run is the author of what it changes (`job:<plugin>.on:<event>`).
            ctx.job = try std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ plugin, job });
            defer ctx.job = authoring;

            ctx.failure = null;

            return SDK.run_listener(ctx, index, event);
        }

        fn run_installed(
            ctx: *Ctx,
            sandboxed: *const sdk.sandboxed_plugins.SandboxedPlugins,
            hook: sdk.sandboxed_plugins.OnHook,
            job: []const u8,
            emitted: Emitted,
        ) []const u8 {
            std.debug.assert(hook.plugin.len > 0);
            std.debug.assert(job.len > 0);

            const authoring = ctx.job;

            ctx.job = std.fmt.allocPrint(ctx.arena, "{s}.{s}", .{ hook.plugin, job }) catch
                return "OutOfMemory";
            defer ctx.job = authoring;

            ctx.failure = null;

            sandboxed.on(ctx, hook, emitted.name, emitted.subject) catch |err| {
                const said = if (ctx.failure) |failure| failure.message else "";

                std.log.warn("plugin {s}: hook on {s}: {t}", .{ hook.plugin, emitted.name, err });

                if (err == error.NotFound) {
                    return hook_runs.gone;
                }

                return if (said.len > 0) said else @errorName(err);
            };

            return "";
        }

        /// The plugin a compiled-in hook belongs to; `core` for core's own.
        fn owner_at(comptime index: u32) []const u8 {
            comptime {
                const owners = registry.hook_owners;

                std.debug.assert(index < registry.hooks.len);

                if (owners.len == 0 or owners[index].len == 0) {
                    return "core";
                }

                return owners[index];
            }
        }

        /// Which of its plugin's hooks on the event the one at `index` is: how many of the
        /// same plugin's come before it.
        fn ordinal_of(comptime index: u32, event: Event) u32 {
            comptime std.debug.assert(index < registry.hooks.len);
            std.debug.assert(event == .emitted);

            var ordinal: u32 = 0;
            const first = comptime first_of_owner(index);

            inline for (registry.hooks[first..index], first..) |Earlier, earlier_index| {
                const listens = comptime queued(Earlier);
                const same = comptime std.mem.eql(u8, owner_at(earlier_index), owner_at(index));

                if (listens and same and sdk.hears(Earlier, event)) {
                    ordinal += 1;
                }
            }

            return ordinal;
        }

        /// Where the run of hooks holding the one at `index` begins: a plugin's hooks are listed
        /// together.
        fn first_of_owner(comptime index: u32) u32 {
            comptime {
                @setEvalBranchQuota(1000 + index * 64);

                std.debug.assert(index < registry.hooks.len);

                var first = index;

                while (first > 0 and std.mem.eql(u8, owner_at(first - 1), owner_at(index))) {
                    first -= 1;
                }

                std.debug.assert(first <= index);

                return first;
            }
        }
    };
}
