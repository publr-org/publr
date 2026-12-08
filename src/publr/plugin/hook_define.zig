//! Hooks, events and other plugins' things, as plugins write them:
//! `publr.before(Sign, refuse_links)`,
//! `publr.event.define(.{ .name = "out_of_stock", .payload = Payload })`,
//! `publr.remote.operation("inventory.reserve", In, Out)`. A hook names what it hooks by
//! type: an operation (its own, core's or a remote) or an event. A plugin's own things get its
//! name in front when it is bound.
const queue = @import("../../sdk/plugin/queue.zig");
const remote_fields = @import("../../sdk/plugin/remote_fields.zig");
const std = @import("std");
const public_operation = @import("../operation.zig");
const sdk = @import("../../sdk.zig");
const Error = @import("../operation.zig").Error;
const hooks = @import("../../sdk/hooks.zig");
const PluginCtx = @import("../../sdk/plugin/context.zig").PluginCtx;
const HostApi = @import("../../sdk/plugin/context.zig").HostApi;
const record_typed = @import("../../operations/record/typed.zig");
const record_define = @import("record_define.zig");
const modify_define = @import("modify_define.zig");
const mods = @import("../../sdk/mods.zig");
const error_events = @import("../../sdk/error_events.zig");

const Stage = hooks.Stage;

/// `publr.before(Operation, run)`: changes or refuses the operation's input, inside its write.
/// Operations only: an event already happened (a sign-in or a transition, which may still be
/// refused, are the exceptions core names).
pub fn before(comptime Target: type, comptime run: anytype) type {
    return hook(.before, Target, run);
}

/// `publr.after(Target, run)`: inside the write, after the operation ran or the event was
/// emitted; its error refuses, rolling the write back.
pub fn after(comptime Target: type, comptime run: anytype) type {
    return hook(.after, Target, run);
}

/// `publr.on(Target, run)`: from the queue once the write committed, never in the caller's
/// request; gets the operation's answer or the event's payload as it was.
pub fn on(comptime Target: type, comptime run: anytype) type {
    return hook(.on, Target, run);
}

/// `publr.hook.about("shop.product", publr.after(publr.operations.record.List, run))`: a
/// `before` or `after` hook on an operation that names a content type (`type` in its input)
/// hears only the calls about that type. Core checks before it runs the hook: an installed
/// plugin is never started for a list or a write of another type. A call that names no type
/// (a list of every type, a save by id) is still heard.
pub fn about(comptime type_name: []const u8, comptime Definition: type) type {
    comptime {
        if (!is_hook(Definition)) {
            @compileError("`publr.hook.about` takes a `publr.before` or a `publr.after`");
        }

        if (Definition.hook_stage != .before and Definition.hook_stage != .after) {
            @compileError("`publr.hook.about` narrows a `before` or an `after` hook on an " ++
                "operation: an `on` hook and a modifier hear by their names");
        }

        if (type_name.len == 0 or type_name.len > 128) {
            @compileError("`publr.hook.about` takes a content type's handle");
        }

        return struct {
            pub const publr_hook_definition = true;
            pub const hook_stage = Definition.hook_stage;
            pub const target = Definition.target;
            pub const given_run = Definition.given_run;
            pub const hook_about = type_name;
        };
    }
}

/// The content type a hook is about (`publr.hook.about`); empty for a hook on every call.
fn about_of(comptime Definition: type) []const u8 {
    comptime {
        std.debug.assert(is_hook(Definition));

        return if (@hasDecl(Definition, "hook_about")) Definition.hook_about else "";
    }
}

/// A modifier: `publr.modify("variant.title", title)` changes the value applied under that
/// name (`*` for one part: `*.title`), wherever its owner applies it.
pub fn modify(comptime name: []const u8, comptime run: anytype) type {
    comptime {
        modify_define.check_name(name);

        const Target = struct {
            pub const pattern = name;
            pub const Value = modify_define.ValueOf(run);
        };

        return hook(.modify, Target, run);
    }
}

/// A batch modifier: `publr.modify_all("orders.charge", price_all)` with `fn (ctx:
/// *publr.Ctx, charges: []Charge) publr.Error!void`. `run` is called once with every value
/// applied (up to 200 a call) and changes them where they lie, so what it reads or asks
/// another plugin it reads or asks once for all of them. Its error refuses the apply.
pub fn modify_all(comptime name: []const u8, comptime run: anytype) type {
    comptime {
        modify_define.check_name(name);

        const Target = struct {
            pub const pattern = name;
            pub const Value = modify_define.ValuesOf(run);
            pub const whole = true;
        };

        return hook(.modify, Target, run);
    }
}

/// The batch modifier a record's computed field brings (`record_computed.zig`): the one
/// name core alone applies, `computed.<record>.<field>`, which `modify` refuses to others.
pub fn owned_modify_all(
    comptime name: []const u8,
    comptime Taken: type,
    comptime run: anytype,
) type {
    comptime {
        std.debug.assert(record_computed.reserved(name));
        std.debug.assert(sdk.mods.valid(name, false));

        const Target = struct {
            pub const pattern = name;
            pub const Value = Taken;
            pub const whole = true;
        };

        return hook(.modify, Target, run);
    }
}

const record_computed = @import("record_computed.zig");

/// `publr.hook.request(run)`: sees a page request before it is drawn; `run` takes
/// `(ctx: *publr.Ctx, request: *publr.PageRequest)` and returns `publr.Error!void`. The plugin
/// holds `request.dimension` for what it chooses to count.
pub fn request(comptime run: anytype) type {
    comptime {
        const PageRequest = @import("../page_request.zig");

        if (@typeInfo(@TypeOf(run)) != .@"fn") {
            @compileError("a request hook takes a named function: `publr.hook.request(run)`");
        }

        return struct {
            pub const publr_request_hook = true;
            /// The plugin's own function: what an installed plugin runs inside the sandbox.
            pub const given_run = run;

            pub fn wrapped(
                ctx: *sdk.Ctx,
                page: *PageRequest.PageRequest,
            ) Error!void {
                var plugin_ctx: HostApi = .{
                    .inner = ctx,
                };

                return run(plugin_ctx.ctx(), page);
            }
        };
    }
}

/// A plugin with a request hook asks for `request.dimension` and declares a dimension of its
/// own: a hook only chooses its plugin's dimensions, so without both it could do nothing.
pub fn check_request_hooks(comptime name: []const u8, comptime options: anytype) void {
    comptime {
        const Options = @TypeOf(options);
        var hooked = false;
        var asked = false;

        if (!@hasField(Options, "hooks")) {
            return;
        }

        for (options.hooks) |Hook| {
            hooked = hooked or is_request_hook(Hook);
        }

        if (!hooked) {
            return;
        }

        if (@hasField(Options, "permissions")) {
            for (options.permissions) |asking| {
                asked = asked or std.mem.eql(u8, asking.key, "request.dimension");
            }
        }

        if (!asked) {
            @compileError("plugin " ++ name ++ ": a request hook asks for `request.dimension` " ++
                "in `.permissions`, with the reason it chooses");
        }

        if (!@hasField(Options, "dimensions") or options.dimensions.len == 0) {
            @compileError("plugin " ++ name ++ ": a request hook chooses only its plugin's own " ++
                "dimensions; declare one in `.dimensions`. Who may open a page is a path gate " ++
                "(`.request.gates`), where visitors go a redirect (`.request.redirects`)");
        }
    }
}

/// Whether `Type` is a `publr.hook.request`.
pub fn is_request_hook(comptime Type: type) bool {
    return @typeInfo(Type) == .@"struct" and @hasDecl(Type, "publr_request_hook");
}

fn hook(comptime stage: Stage, comptime Target: type, comptime run: anytype) type {
    comptime {
        std.debug.assert(stage != .pre);

        if (@typeInfo(@TypeOf(run)) != .@"fn") {
            @compileError("a hook takes a named function: `publr." ++ @tagName(stage) ++
                "(Target, run)`");
        }

        if (stage != .on and is_event(Target) and error_events.on_only(Target.full_name)) {
            @compileError("`" ++ Target.full_name ++ "` is kept outside the write that " ++
                "raised it: hook it with `on`");
        }

        if (stage == .before and is_event(Target) and !refusable(Target)) {
            @compileError("`before` hooks an operation; an event already happened: hook it " ++
                "`after` or `on`");
        }

        return struct {
            pub const publr_hook_definition = true;
            pub const hook_stage = stage;
            pub const target = Target;
            pub const given_run = run;
        };
    }
}

fn is_event(comptime Target: type) bool {
    return @hasDecl(Target, "publr_event_definition");
}

/// Whether a `before` hook may refuse the event: only the ones core says (a sign-in, a
/// transition); a plugin's own event already happened.
fn refusable(comptime Target: type) bool {
    return @hasDecl(Target, "refusable") and Target.refusable;
}

pub fn is_hook(comptime Type: type) bool {
    return @typeInfo(Type) == .@"struct" and @hasDecl(Type, "publr_hook_definition");
}

/// The full name of what a hook targets: an operation or event of the plugin's own gets the
/// plugin's name in front; anything else already has its full name.
pub fn target_name(comptime Target: type, comptime plugin: []const u8) []const u8 {
    comptime {
        std.debug.assert(plugin.len > 0);

        if (@hasDecl(Target, "publr_operation_definition")) {
            return plugin ++ "." ++ Target.verb;
        }

        if (is_event(Target)) {
            return if (Target.full_name.len > 0) Target.full_name else plugin ++ "." ++ Target.verb;
        }

        return Target.name;
    }
}

/// The hook as the core runs it.
/// `words`: the `run` function's `///`, what an administrator reads when the plugin asks
/// to hook in (`reason`, empty when it has none); a hook without one is compiled in only.
pub fn Described(
    comptime Definition: type,
    comptime plugin: []const u8,
    comptime words: ?[]const u8,
) type {
    comptime {
        const Target = Definition.target;
        const given_run = Definition.given_run;
        const text = words orelse "";

        if (Definition.hook_stage == .modify) {
            return struct {
                pub const stage: Stage = .modify;
                pub const pattern = Target.pattern;
                pub const reason = text;

                /// What one value is to this modifier, and the function that changes one,
                /// or all of them at once (`whole`, a `publr.modify_all`).
                pub const Value = Target.Value;
                pub const run_one = given_run;
                pub const whole = @hasDecl(Target, "whole");

                /// Over the values of one apply that read as `Value`, changed where they lie.
                pub fn run(ctx: *PluginCtx, values: []Target.Value) Error!void {
                    if (comptime whole) {
                        return modify_define.run_all(Target.Value, given_run, ctx, values);
                    }

                    return modify_define.run_values(Target.Value, given_run, ctx, values);
                }
            };
        }

        const name = target_name(Target, plugin);

        if (is_event(Target) and Definition.hook_stage != .on) {
            return EventHook(Definition.hook_stage, Target, name, text, given_run);
        }

        return switch (Definition.hook_stage) {
            .before => struct {
                pub const stage: Stage = .before;
                pub const operation = name;
                pub const reason = text;
                pub const about = about_of(Definition);
                pub const run = given_run;
            },
            .after => struct {
                pub const stage: Stage = .after;
                pub const operation = name;
                pub const reason = text;
                pub const about = about_of(Definition);
                pub const run = given_run;
            },
            // An event's payload, or an operation's answer: what the hook gets from the queue.
            .on => struct {
                pub const stage: Stage = .on;
                pub const event = name;
                pub const Payload = if (is_event(Target)) Target.Payload else Target.Out;
                pub const reason = text;

                pub fn run(ctx: *PluginCtx, payload: Payload) Error!void {
                    return queued(given_run, ctx, payload);
                }
            },
            else => @compileError("hook stage " ++ @tagName(Definition.hook_stage)),
        };
    }
}
/// A `before` or `after` hook on an event (core's sign-in, a transition, a plugin's own): the
/// plugin's `fn (ctx, payload)` run inside the write that emitted it, its error refusing it.
/// Shaped as an operation hook named for the event, so installed plugins run it the same way.
fn EventHook(
    comptime hook_stage: Stage,
    comptime Target: type,
    comptime name: []const u8,
    comptime text: []const u8,
    comptime given_run: anytype,
) type {
    comptime {
        std.debug.assert(name.len > 0);
        std.debug.assert(hook_stage == .before or hook_stage == .after);

        const Payload_ = Target.Payload;
        const Nothing = struct {};

        if (hook_stage == .before) {
            return struct {
                pub const stage: Stage = .before;
                pub const operation = name;
                pub const event = name;
                pub const Payload = Payload_;
                pub const reason = text;

                pub fn run(ctx: *PluginCtx, in: *Payload) Error!void {
                    return given_run(ctx, in.*);
                }
            };
        }

        return struct {
            pub const stage: Stage = .after;
            pub const operation = name;
            pub const event = name;
            pub const Payload = Payload_;
            pub const reason = text;

            pub fn run(ctx: *PluginCtx, in: *Payload, _: *const Nothing) Error!void {
                return given_run(ctx, in.*);
            }
        };
    }
}

/// An `on` hook is queued work, run from the queue once the write committed: its `run`
/// takes `*publr.QueueCtx` (with `fetch`).
fn queued(comptime given: anytype, ctx: *PluginCtx, value: anytype) Error!void {
    const First = @typeInfo(@TypeOf(given)).@"fn".param_types[0].?;

    if (comptime First != *queue.QueueCtx) {
        @compileError("an `on` hook is queued work: its run takes `*publr.QueueCtx`");
    }

    var queue_ctx: queue.QueueCtx = .{
        .base = ctx,
    };

    std.debug.assert(queue_ctx.base == ctx);

    return given(&queue_ctx, value);
}

/// `publr.event.define(.{ .name = "out_of_stock", .payload = struct { ... } })`: something
/// that happens that is not a call. Emitted with `ctx.emit(OutOfStock, payload)`, listed in
/// `.events`, hooked with `publr.after` or `publr.on`; `.Payload` names its type. A plugin's
/// name has no dot (the plugin's goes in front); core's is its full name (`auth.signed_in`).
pub fn event(comptime options: anytype) type {
    comptime {
        const Options = @TypeOf(options);

        if (!@hasField(Options, "name") or !@hasField(Options, "payload")) {
            @compileError("an event is `publr.event.define(.{ .name, .payload })`");
        }

        const name: []const u8 = options.name;
        const Payload_: type = options.payload;

        if (name.len == 0 or @typeInfo(Payload_) != .@"struct") {
            @compileError("an event needs a name and a struct payload: " ++ name);
        }

        const core = std.mem.indexOfScalar(u8, name, '.') != null;
        const refusable_ = @hasField(Options, "refusable") and options.refusable;

        if (refusable_ and !core) {
            @compileError("only core names an event a `before` hook may refuse: " ++ name);
        }

        const deprecated_: ?public_operation.Deprecated = if (@hasField(Options, "deprecated"))
            deprecation_of(name, options.deprecated)
        else
            null;

        return struct {
            pub const publr_event_definition = true;
            pub const Payload = Payload_;
            pub const verb = name;
            pub const full_name = if (core) name else "";
            pub const refusable = refusable_;
            /// On its way out, as an operation is (`publr.Deprecated`).
            pub const deprecated = deprecated_;
        };
    }
}

/// An event's `.deprecated` as written, checked as an operation's is.
fn deprecation_of(comptime name: []const u8, comptime given: anytype) public_operation.Deprecated {
    comptime {
        std.debug.assert(name.len > 0);

        var found: public_operation.Deprecated = .{
            .since = given.since,
            .removed_on = given.removed_on,
            .migration = given.migration,
        };

        if (@hasField(@TypeOf(given), "instead")) {
            found.instead = given.instead;
        }

        const kept = found;

        sdk.operation.check_deprecated(name, kept);
        return kept;
    }
}

/// Another plugin's things, described with only what this plugin uses.
pub const remote = struct {
    /// Another plugin's operation, as this plugin uses it: its name, what this plugin sends
    /// and the part of the answer it reads. Listed in the plugin's `remotes`, it is called
    /// (`ctx.call(Reserve, ...)`) and hooked like any operation; its plugin must be named in
    /// `depends_on` or `compatible_with`. Checked against the real operation when both are
    /// compiled in, and when either is installed.
    pub fn operation(
        comptime operation_name: []const u8,
        comptime Input: type,
        comptime Output: type,
    ) type {
        comptime sdk.operation.assert_name(operation_name);

        return struct {
            pub const name = operation_name;
            pub const In = Input;
            pub const Out = Output;
            pub const remote = true;
        };
    }

    /// Another plugin's record type: `publr.remote.record("products.variant", Fields)`.
    pub fn record(comptime name: []const u8, comptime Fields: type) type {
        comptime {
            if (std.mem.indexOfScalar(u8, name, '.') == null) {
                @compileError("a remote record is named `<plugin>.<type>`");
            }

            const Typed = record_define.Store(Fields, name, false);

            return struct {
                pub const remote_record = name;
                pub const fields_used = remote_fields.of(name, Fields);
                pub const Doc = Fields;
                pub const Held = Typed.Item;
                pub const Ref = record_typed.Ref(Fields, name);

                /// The one record whose unique `field` holds `value`, or null.
                pub fn find_one(
                    any_ctx: anytype,
                    comptime field: std.meta.FieldEnum(Fields),
                    value: anytype,
                ) Error!?Held {
                    return Typed.find_one(queue.base_of(any_ctx), @tagName(field), value);
                }

                /// The record, its pending changes included; not found in the trash unless
                /// `.{ .trashed = true }`; in a combination by dimensions' read options
                /// (`.{ .language = "pl" }`).
                pub fn get(
                    any_ctx: anytype,
                    id: []const u8,
                    options: anytype,
                ) Error!Held {
                    return record_define.get_typed(Typed, any_ctx, id, options);
                }

                /// Moves the record by a transition of its owner's flow, or one this plugin
                /// added to it (`.register_statuses`), by name.
                pub fn transition(
                    any_ctx: anytype,
                    held: Held,
                    comptime named: @TypeOf(.enum_literal),
                ) Error!record_define.Transitioned {
                    return record_define.transition_named(any_ctx, held.id, @tagName(named));
                }
            };
        }
    }

    /// Another plugin's event: `publr.remote.event("inventory.out_of_stock", Payload)`,
    /// hooked with `publr.after` or `publr.on`; or an operation's, whose payload is its answer.
    pub fn event(comptime name: []const u8, comptime Payload_: type) type {
        comptime {
            if (std.mem.indexOfScalar(u8, name, '.') == null) {
                @compileError("a remote event is named `<plugin>.<event>`");
            }

            std.debug.assert(@typeInfo(Payload_) == .@"struct");

            return struct {
                pub const publr_event_definition = true;
                pub const remote_event = name;
                pub const Payload = Payload_;
                pub const verb = name;
                pub const full_name = name;
            };
        }
    }
};

test "a hook on a plugin's own operation is named for the plugin" {
    const Definition = struct {
        pub const publr_operation_definition = true;
        pub const verb = "sign";
    };
    const Refuse = before(Definition, struct {
        fn run(_: *PluginCtx, _: *u8) Error!void {}
    }.run);
    const Hook = Described(Refuse, "guestbook", "Refuses links");
    const Unexplained = Described(Refuse, "guestbook", null);

    try std.testing.expectEqualStrings("guestbook.sign", Hook.operation);
    try std.testing.expectEqual(Stage.before, Hook.stage);
    try std.testing.expectEqualStrings("Refuses links", Hook.reason);
    try std.testing.expectEqualStrings("", Unexplained.reason);

    const Stock = event(.{
        .name = "out_of_stock",
        .payload = struct {
            variant: []const u8,
        },
    });

    const stock_name = comptime target_name(Stock, "inventory");

    try std.testing.expectEqualStrings("inventory.out_of_stock", stock_name);
}
