//! How a read without a staff grant meets access: the reader's who keys (with the keys
//! plugins say they hold), the live statuses and what plugins' rules opened, as the list's
//! SQL filter takes them, and one record's answer.

const std = @import("std");
const builtin = @import("builtin");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const registry = @import("../../server/registry.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const access = model.access;

/// The filter's three values, each a JSON array: the reader's who keys, the statuses that
/// are live, and what rules opened (`rule:<name> <record id>`).
pub const Filter = struct {
    keys_json: []const u8,
    live_json: []const u8,
    opened_json: []const u8,
};

/// What a read reaches: the records of some types (a list), or one record.
pub const Scope = union(enum) {
    types: []const []const u8,
    record: []const u8,
};

/// The filter for `granted` over `scope`; null for a staff read, which access never narrows.
pub fn filter_of(ctx: *Ctx, granted: *const Grant, scope: Scope) Error!?Filter {
    std.debug.assert(granted.allows());
    std.debug.assert(ctx.now_ms >= 0);

    const asked = granted.reader orelse return null;
    const reader = try with_held(ctx, asked);
    const live = try live_json(ctx);

    return .{
        .keys_json = try sdk.stringify(ctx.arena, try reader.keys(ctx.arena)),
        .live_json = live,
        .opened_json = try opened_json(ctx, reader, scope, live),
    };
}

/// The statuses that open a row, as a JSON array.
pub fn live_json(ctx: *Ctx) Error![]const u8 {
    std.debug.assert(ctx.now_ms >= 0);

    var live: std.ArrayList([]const u8) = .empty;

    for (statuses(ctx)) |status| {
        if (status.live) {
            live.append(ctx.arena, status.id) catch return error.OutOfMemory;
        }
    }

    std.debug.assert(live.items.len > 0);

    return sdk.stringify(ctx.arena, live.items);
}

/// Every status rows may take: core's, the compiled-in plugins', then each installed
/// plugin's, under its own name.
pub fn statuses(ctx: *const Ctx) []const access.Status {
    std.debug.assert(ctx.now_ms >= 0);
    std.debug.assert(access.core_statuses.len > 0);

    const fixed = &access.core_statuses ++ registry.access_statuses;
    const sandboxed = ctx.sandboxed_plugins orelse return fixed;
    var list: std.ArrayList(access.Status) = .empty;

    list.appendSlice(ctx.arena, fixed) catch return fixed;

    for (sandboxed.manifests()) |manifest| {
        for (manifest.access_statuses) |status| {
            if (own_name(manifest.name, status.id)) {
                list.append(ctx.arena, status) catch return fixed;
            }
        }
    }

    return list.items;
}

/// Whether `id` is under the plugin `plugin`'s name: `<plugin>.<status>`.
fn own_name(plugin: []const u8, id: []const u8) bool {
    std.debug.assert(plugin.len > 0);

    return id.len > plugin.len + 1 and std.mem.startsWith(u8, id, plugin) and
        id[plugin.len] == '.' and id.len <= access.status_len_max;
}

/// Every move rows may make: core's, then what plugins add.
pub fn transitions(ctx: *const Ctx) Error![]const access.Transition {
    std.debug.assert(ctx.now_ms >= 0);
    std.debug.assert(access.core_transitions.len > 0);

    const fixed = &access.core_transitions ++ registry.access_transitions;
    const sandboxed = ctx.sandboxed_plugins orelse return fixed;
    var list: std.ArrayList(access.Transition) = .empty;

    list.appendSlice(ctx.arena, fixed) catch return error.OutOfMemory;

    for (sandboxed.manifests()) |manifest| {
        list.appendSlice(ctx.arena, manifest.access_transitions) catch {
            return error.OutOfMemory;
        };
    }

    return list.items;
}

/// Every rule rows and type defaults may name: the compiled-in plugins', then each
/// installed plugin's under its own name.
pub fn rules(ctx: *const Ctx) Error![]const access.Rule {
    std.debug.assert(ctx.now_ms >= 0);

    const by_tests = builtin.is_test and testing.declared_rules.len > 0;
    const fixed = if (by_tests) testing.declared_rules else registry.access_rules;
    const sandboxed = ctx.sandboxed_plugins orelse return fixed;
    var list: std.ArrayList(access.Rule) = .empty;

    list.appendSlice(ctx.arena, fixed) catch return error.OutOfMemory;

    for (sandboxed.manifests()) |manifest| {
        for (manifest.access_rules) |declared| {
            if (!own_name(manifest.name, declared.name) or declared.operation.len == 0) {
                continue;
            }

            list.append(ctx.arena, .{
                .name = declared.name,
                .plugin = manifest.name,
                .kind = declared.kind,
                .calls_out = declared.calls_out,
                .operation = try std.mem.concat(ctx.arena, u8, &.{
                    manifest.name,
                    ".",
                    declared.operation,
                }),
            }) catch return error.OutOfMemory;
        }
    }

    return list.items;
}

pub fn find_rule(known: []const access.Rule, name: []const u8) ?access.Rule {
    std.debug.assert(name.len > 0);

    for (known) |rule| {
        if (std.mem.eql(u8, rule.name, name)) {
            return rule;
        }
    }

    return null;
}

/// Every plugin saying which keys readers hold: the compiled-in ones, then the installed.
fn keys_by(ctx: *const Ctx) Error![]const access.KeysBy {
    std.debug.assert(ctx.now_ms >= 0);

    const by_tests = builtin.is_test and testing.declared_keys.len > 0;
    const fixed = if (by_tests) testing.declared_keys else registry.access_keys;
    const sandboxed = ctx.sandboxed_plugins orelse return fixed;
    var list: std.ArrayList(access.KeysBy) = .empty;

    list.appendSlice(ctx.arena, fixed) catch return error.OutOfMemory;

    for (sandboxed.manifests()) |manifest| {
        if (manifest.access_keys.len == 0) {
            continue;
        }

        list.append(ctx.arena, .{
            .plugin = manifest.name,
            .operation = try std.mem.concat(ctx.arena, u8, &.{
                manifest.name,
                ".",
                manifest.access_keys,
            }),
        }) catch return error.OutOfMemory;
    }

    return list.items;
}

/// `reader` with the keys plugins say they hold, asked once per request. A preview viewed
/// as someone keeps the keys it names: no plugin is asked about a made-up reader.
fn with_held(ctx: *Ctx, reader: access.Reader) Error!access.Reader {
    std.debug.assert(reader.held.len <= access.held_max);

    if (ctx.view_as != null) {
        return reader;
    }

    var made = reader;
    const slot = ctx.held_keys orelse &ctx.access_held;

    if (slot.keys) |held| {
        made.held = held;

        return made;
    }

    var held: std.ArrayList([]const u8) = .empty;

    for (try keys_by(ctx)) |by| {
        try ask_keys(ctx, reader, by, &held);
    }

    slot.keys = held.items;
    made.held = held.items;

    return made;
}

fn ask_keys(
    ctx: *Ctx,
    reader: access.Reader,
    by: access.KeysBy,
    held: *std.ArrayList([]const u8),
) Error!void {
    std.debug.assert(by.operation.len > by.plugin.len);

    const input = try sdk.stringify(ctx.arena, try asked_of(ctx, reader, "", &.{}, false));
    const output = call_as_plugin(ctx, by.plugin, by.operation, input) catch |err| {
        std.log.warn("{s} said no keys: {t}", .{ by.operation, err });

        return;
    };
    const answer = std.json.parseFromSliceLeaky(access.Keys, ctx.arena, output, .{
        .ignore_unknown_fields = true,
    }) catch return;

    for (answer.keys) |name| {
        const whole = try std.mem.concat(ctx.arena, u8, &.{ by.plugin, ":", name });

        if (held.items.len >= access.held_max) {
            return;
        }

        if (access.valid_who(whole) and access.Who.parse(whole).? == .held) {
            held.append(ctx.arena, whole) catch return error.OutOfMemory;
        }
    }
}

/// What a plugin's keys or rule operation is told; a static rule hears no reader.
fn asked_of(
    ctx: *const Ctx,
    reader: access.Reader,
    rule: []const u8,
    ids: []const []const u8,
    static: bool,
) Error!access.Asked {
    std.debug.assert(ids.len <= access.rule_batch_max);

    if (static) {
        return .{
            .rule = rule,
            .ids = ids,
        };
    }

    return .{
        .rule = rule,
        .ids = ids,
        .user = reader.user_id,
        .roles = reader.roles,
        .visitor = ctx.visitor,
        .address = ctx.address,
        .referer = ctx.referer,
        .cookies = ctx.cookies,
        .app = ctx.app,
    };
}

/// A plugin's own operation, run as the system on the plugin's behalf: what it answers is
/// the same whoever's read asked it.
fn call_as_plugin(
    ctx: *Ctx,
    plugin: []const u8,
    operation: []const u8,
    input: []const u8,
) anyerror![]const u8 {
    std.debug.assert(plugin.len > 0);
    std.debug.assert(operation.len > plugin.len);

    if (builtin.is_test) {
        if (testing.answer) |answer| {
            return answer(ctx.arena, operation, input);
        }
    }

    var system = ctx.*;

    system.caller = .system;
    system.plugin = plugin;
    system.plugin_code = false;
    system.app_plugins = null;
    system.reads = null;

    const output = try registry.SDK.call_json(&system, operation, input);

    ctx.next_operation_id = system.next_operation_id;

    return output;
}

/// What rules opened to `reader` among the records `scope` reaches, as `open_clause` binds
/// it. Only records whose rows or type default name a rule are asked about.
fn opened_json(
    ctx: *Ctx,
    reader: access.Reader,
    scope: Scope,
    live: []const u8,
) Error![]const u8 {
    std.debug.assert(live.len > 1);

    const known = try rules(ctx);

    if (known.len == 0) {
        return "[]";
    }

    const named = switch (scope) {
        .types => |ids| if (ids.len == 0) &.{} else try store.access.named_rules(
            ctx.db,
            ctx.arena,
            try sdk.stringify(ctx.arena, ids),
            null,
            live,
        ),
        .record => |id| try store.access.named_rules(ctx.db, ctx.arena, null, id, live),
    };
    var pairs: std.ArrayList([]const u8) = .empty;

    for (known) |rule| {
        var ids: std.ArrayList([]const u8) = .empty;

        for (named) |one| {
            if (std.mem.eql(u8, one.rule, rule.name)) {
                ids.append(ctx.arena, one.id) catch return error.OutOfMemory;
            }
        }

        if (ids.items.len == 0) {
            continue;
        }

        for (try answers(ctx, reader, rule, ids.items)) |id| {
            const pair = try store.access.opened_pair(ctx.arena, rule.name, id);

            pairs.append(ctx.arena, pair) catch return error.OutOfMemory;
        }
    }

    return sdk.stringify(ctx.arena, pairs.items);
}

/// The ids among `ids` that `rule` opens to `reader`. A static rule's kept answers first,
/// the rest asked and kept; a dynamic rule asked each time, but never one that calls out
/// while the server draws a page (an island asks it after).
fn answers(
    ctx: *Ctx,
    reader: access.Reader,
    rule: access.Rule,
    ids: []const []const u8,
) Error![]const []const u8 {
    std.debug.assert(ids.len > 0);
    std.debug.assert(rule.name.len > 0);

    if (rule.kind == .dynamic and rule.calls_out and ctx.drawing_page) {
        ctx.depends_on(access.reader_key);

        return &.{};
    }

    if (rule.kind == .dynamic) {
        return ask_rule(ctx, reader, rule, ids);
    }

    const kept = try store.access.kept_answers(ctx.db, ctx.arena, rule.name, try sdk.stringify(
        ctx.arena,
        ids,
    ));
    var open: std.ArrayList([]const u8) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;

    for (ids) |id| {
        const answer = kept_of(kept, id) orelse {
            missing.append(ctx.arena, id) catch return error.OutOfMemory;
            continue;
        };

        if (answer) {
            open.append(ctx.arena, id) catch return error.OutOfMemory;
        }
    }

    if (missing.items.len > 0) {
        const fresh = try ask_rule(ctx, .{}, rule, missing.items);

        for (missing.items) |id| {
            const opened = contains(fresh, id);

            keep(ctx, rule.name, id, opened);

            if (opened) {
                open.append(ctx.arena, id) catch return error.OutOfMemory;
            }
        }
    }

    return open.items;
}

fn kept_of(kept: []const store.access.Answer, id: []const u8) ?bool {
    std.debug.assert(id.len > 0);

    for (kept) |answer| {
        if (std.mem.eql(u8, answer.id, id)) {
            return answer.open;
        }
    }

    return null;
}

/// A static rule's answer kept; a read that cannot write it asks again next time.
fn keep(ctx: *Ctx, rule: []const u8, id: []const u8, open: bool) void {
    std.debug.assert(rule.len > 0 and id.len > 0);

    store.access.keep_answer(ctx.db, rule, id, open, ctx.now_ms) catch |err| {
        std.log.debug("access rule {s}: answer not kept: {t}", .{ rule, err });
    };
}

/// The rule's operation over `ids`, a batch at a time; only ids it was asked about count.
/// A rule that fails or does not answer opens nothing.
fn ask_rule(
    ctx: *Ctx,
    reader: access.Reader,
    rule: access.Rule,
    ids: []const []const u8,
) Error![]const []const u8 {
    std.debug.assert(ids.len > 0);

    var open: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;

    while (start < ids.len) : (start += access.rule_batch_max) {
        const batch = ids[start..@min(ids.len, start + access.rule_batch_max)];
        const asked = try asked_of(ctx, reader, rule.name, batch, rule.kind == .static);
        const input = try sdk.stringify(ctx.arena, asked);
        const output = call_as_plugin(ctx, rule.plugin, rule.operation, input) catch |err| {
            std.log.warn("access rule {s} did not answer: {t}", .{ rule.name, err });
            continue;
        };
        const answer = std.json.parseFromSliceLeaky(access.Opened, ctx.arena, output, .{
            .ignore_unknown_fields = true,
        }) catch continue;

        for (answer.open) |id| {
            if (contains(batch, id)) {
                open.append(ctx.arena, id) catch return error.OutOfMemory;
            }
        }
    }

    return open.items;
}

fn contains(list: []const []const u8, id: []const u8) bool {
    std.debug.assert(id.len > 0);

    for (list) |each| {
        if (std.mem.eql(u8, each, id)) {
            return true;
        }
    }

    return false;
}

/// Whether the record `id` is open to the reader of `granted`; always for a staff read.
pub fn opens(ctx: *Ctx, granted: *const Grant, id: []const u8) Error!bool {
    std.debug.assert(granted.allows());
    std.debug.assert(id.len > 0);

    const filter = try filter_of(ctx, granted, .{
        .record = id,
    }) orelse return true;

    return store.access.opens(ctx.db, id, filter.keys_json, filter.live_json, filter.opened_json);
}

/// Why `granted`'s reader may not open a record that is there and live.
pub fn closed(granted: *const Grant) access.Closed {
    std.debug.assert(granted.allows());

    const reader = granted.reader orelse return .access;

    return access.closed_reason(reader);
}

/// While a page for the built site is drawn: notes what what `granted`'s reader read of the
/// type `type_id` depends on. Who reads, unless every who it names opens to every visitor
/// alike (anyone, a static rule); a static rule's answers, so the page is drawn again when
/// they change.
pub fn note_type(
    ctx: *Ctx,
    granted: *const Grant,
    type_id: []const u8,
    public: bool,
) Error!void {
    std.debug.assert(granted.allows());
    std.debug.assert(type_id.len > 0);

    if (ctx.reads == null or granted.reader == null) {
        return;
    }

    if (public and !try store.access.type_has_rows(ctx.db, type_id)) {
        return;
    }

    try note_named(ctx, try store.access.named_by_type(ctx.db, ctx.arena, type_id), public);
}

/// While a page for the built site is drawn: notes what one record read depends on, as
/// `note_type` does for a type: its own rows, else its type's default.
pub fn note_record(
    ctx: *Ctx,
    granted: *const Grant,
    id: []const u8,
    public: bool,
) Error!void {
    std.debug.assert(granted.allows());
    std.debug.assert(id.len > 0);

    if (ctx.reads == null or granted.reader == null) {
        return;
    }

    const own = try store.access.count_of(ctx.db, id) > 0;

    if (public and !own) {
        return;
    }

    try note_named(ctx, try store.access.named_by_record(ctx.db, ctx.arena, id), public and !own);
}

fn note_named(ctx: *Ctx, named: []const []const u8, public: bool) Error!void {
    std.debug.assert(ctx.reads != null);

    // Open to no one but staff: what a reader is told differs (sign in, or no access).
    var varies = named.len == 0 and !public;
    const known = try rules(ctx);

    for (named) |who| {
        if (std.mem.eql(u8, who, access.anyone)) {
            continue;
        }

        const parsed = access.Who.parse(who) orelse {
            varies = true;
            continue;
        };
        const rule = switch (parsed) {
            .rule => |name| find_rule(known, name),
            else => null,
        };

        if (rule != null and rule.?.kind == .static) {
            const key = try std.mem.concat(ctx.arena, u8, &.{ access.rule_prefix, rule.?.name });

            ctx.depends_on(key);
        } else {
            varies = true;
        }
    }

    if (varies) {
        ctx.depends_on(access.reader_key);
    }
}

/// Who `caller` is to access: nobody, or an account and its roles; null for the system,
/// which reads everything.
pub fn reader_of(caller: sdk.Caller) ?access.Reader {
    if (caller == .system) {
        return null;
    }

    const user_id = caller.user_id() orelse return .{};

    std.debug.assert(user_id.len > 0);

    return .{
        .user_id = user_id,
        .roles = caller.roles() orelse &.{},
    };
}

/// Whether the file `id` is open to `reader`.
pub fn file_opens(ctx: *Ctx, asked: access.Reader, id: []const u8) Error!bool {
    std.debug.assert(id.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const reader = try with_held(ctx, asked);
    const keys = try sdk.stringify(ctx.arena, try reader.keys(ctx.arena));
    const live = try live_json(ctx);
    const opened = try opened_json(ctx, reader, .{
        .record = id,
    }, live);

    return store.access.file_opens(ctx.db, id, keys, live, opened);
}

/// Whether the file `id` is open to anyone: only such a file is cached for good. A rule's
/// answer never counts here: a file a rule opens is checked on each download.
pub fn file_open_to_anyone(ctx: *Ctx, id: []const u8) Error!bool {
    std.debug.assert(id.len > 0);

    return store.access.file_opens(ctx.db, id, "[\"anyone\"]", try live_json(ctx), "[]");
}

/// Tests stand in for plugins (none compile into them): the rules and keys operations they
/// declare, and what those answer.
pub const testing = struct {
    pub var declared_rules: []const access.Rule = &.{};
    pub var declared_keys: []const access.KeysBy = &.{};
    pub var answer: ?*const fn (
        arena: std.mem.Allocator,
        operation: []const u8,
        input: []const u8,
    ) anyerror![]const u8 = null;

    pub fn reset() void {
        declared_rules = &.{};
        declared_keys = &.{};
        answer = null;
    }
};
