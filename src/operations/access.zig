const std = @import("std");
const sdk = @import("../sdk.zig");
const public = @import("../publr/operations/access.zig");
const model = @import("../model.zig");
const store = @import("../store.zig");
const read = @import("access/read.zig");
const deps = @import("../lib/deps.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;
const Row = public.Row;

pub const namespace = public.namespace;

pub const Give = struct {
    pub const shape = public.Give;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        try reach(ctx, granted, in.record);

        if (!model.access.valid_who(in.who)) {
            return error.Invalid;
        }

        if (find_status(ctx, in.status) == null) {
            return ctx.fail(public.unknown_status);
        }

        if (try store.access.count_of(ctx.db, in.record) >= model.access.rows_max) {
            return error.Invalid;
        }

        const id = try store.access.put(ctx.db, ctx.arena, .{
            .id = try store.access.new_id(ctx.db, ctx.io, ctx.arena, ctx.now_ms),
            .target = in.record,
            .who = in.who,
            .status = in.status,
            .created_at = ctx.now_ms,
            .updated_at = ctx.now_ms,
        });

        return .{
            .access = try row_of(ctx, id),
        };
    }
};

pub const Transition = struct {
    pub const shape = public.Transition;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const failures = shape.failures;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const row = try reached_row(ctx, granted, in.id);

        if (find_status(ctx, in.to) == null) {
            return ctx.fail(public.unknown_status);
        }

        if (!model.access.allows_transition(try transitions(ctx), row.status, in.to)) {
            return ctx.fail(public.not_a_move);
        }

        _ = try store.access.set_status(ctx.db, row.id, in.to, ctx.now_ms);

        return .{
            .access = try row_of(ctx, row.id),
        };
    }
};

pub const Remove = struct {
    pub const shape = public.Remove;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const row = try reached_row(ctx, granted, in.id);

        _ = try store.access.remove(ctx.db, row.id);

        return .{
            .removed = row.id,
            .record = row.target,
        };
    }
};

pub const Reset = struct {
    pub const shape = public.Reset;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        try reach(ctx, granted, in.record);

        return .{
            .removed = try store.access.clear(ctx.db, in.record),
        };
    }
};

pub const List = struct {
    pub const shape = public.List;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.now_ms >= 0);

        const def = try reached_def(ctx, granted, in.record);
        const stored = try store.access.of(ctx.db, ctx.arena, in.record);
        const rows = ctx.arena.alloc(Row, stored.len) catch return error.OutOfMemory;

        for (stored, rows) |row, *out| {
            out.* = try answered(ctx, row);
        }

        return .{
            .access = rows,
            .same_as_type = rows.len == 0,
            .type_default = try type_default(ctx, in.record, def),
        };
    }
};

pub const Statuses = struct {
    pub const shape = public.Statuses;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, _: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.now_ms >= 0);

        const known = read.statuses(ctx);
        const statuses = ctx.arena.alloc(public.Status, known.len) catch {
            return error.OutOfMemory;
        };

        for (known, statuses) |status, *out| {
            out.* = .{
                .id = status.id,
                .label = status.label,
                .live = status.live,
                .owner = status.owner,
            };
        }

        const moves = try transitions(ctx);
        const listed = ctx.arena.alloc(public.Move, moves.len) catch {
            return error.OutOfMemory;
        };

        for (moves, listed) |move, *out| {
            out.* = .{
                .from = move.from,
                .to = move.to,
                .label = move.label,
            };
        }

        return .{
            .statuses = statuses,
            .transitions = listed,
        };
    }
};

pub const Site = struct {
    pub const shape = public.Site;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, _: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.now_ms >= 0);

        const site = try site_of(ctx);

        return .{
            .mode = @tagName(site.mode),
            .roles = site.roles,
        };
    }
};

pub const SetSite = struct {
    pub const shape = public.SetSite;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const mode = std.meta.stringToEnum(model.access.Site.Mode, in.mode) orelse {
            return error.Invalid;
        };

        if (in.roles.len > model.role.roles_max) {
            return error.Invalid;
        }

        for (in.roles) |role_name| {
            if (!model.role.valid_name(role_name)) {
                return error.Invalid;
            }
        }

        const site: model.access.Site = .{
            .mode = mode,
            .roles = if (mode == .roles) in.roles else &.{},
        };

        // JSON at the edge: the site's access as its setting stores it.
        const text = try sdk.stringify(ctx.arena, site);

        try store.settings.set(ctx.db, model.access.site_key, text, ctx.now_ms);

        return .{
            .mode = in.mode,
            .roles = site.roles,
        };
    }
};

/// The site's access as kept; open when never set. A setting that does not read refuses:
/// the door never opens because it could not read what it guards.
pub fn site_of(ctx: *Ctx) Error!model.access.Site {
    const memo = @import("../sdk/request_memo.zig");

    return memo.remembered(model.access.Site, ctx, "memo:access.site", site_read, .{});
}

fn site_read(ctx: *Ctx) Error!model.access.Site {
    std.debug.assert(ctx.now_ms >= 0);

    const text = try store.settings.get(ctx.db, ctx.arena, model.access.site_key) orelse {
        return .{};
    };
    const options: std.json.ParseOptions = .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    };

    const json = std.json;

    // JSON at the edge: the site's access as its setting stored it.
    return json.parseFromSliceLeaky(model.access.Site, ctx.arena, text, options) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    };
}

pub const RuleChanged = struct {
    pub const shape = public.RuleChanged;
    pub const name = shape.name;
    pub const description = shape.description;
    pub const details = shape.details;
    pub const kind = shape.kind;
    pub const In = shape.In;
    pub const Out = shape.Out;
    pub const example = shape.example;
    pub const example_out = shape.example_out;
    pub const field_docs = shape.field_docs;
    pub const output_docs = shape.output_docs;

    pub fn run(ctx: *Ctx, in: In, granted: *const Grant) Error!Out {
        std.debug.assert(granted.allows());
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const rule = read.find_rule(try read.rules(ctx), in.rule) orelse return error.NotFound;

        // A plugin says so for its own rules only.
        if (ctx.plugin.len > 0 and !std.mem.eql(u8, ctx.plugin, rule.plugin)) {
            return error.Denied;
        }

        if (granted.reader != null) {
            return error.Denied;
        }

        const forgotten = try store.access.forget_answers(ctx.db, rule.name);
        const key = try std.mem.concat(ctx.arena, u8, &.{ model.access.rule_prefix, rule.name });
        var index: deps.Index = .{
            .db = ctx.db,
            .options = .{
                .quiet_ms = deps.quiet_ms,
            },
        };

        // As any change's keys: a page left unmarked is caught by the next full build.
        index.invalidate(&.{key}, ctx.now_ms) catch |err| {
            ctx.dependency_failure = true;
            std.log.warn("access rule {s}: pages not marked: {t}", .{ rule.name, err });
        };

        return .{
            .forgotten = forgotten,
        };
    }
};

pub const operations = [_]type{
    Give,
    Transition,
    Remove,
    Reset,
    List,
    Statuses,
    Site,
    SetSite,
    RuleChanged,
};

/// Every move rows may make: core's, then what plugins add.
pub fn transitions(ctx: *Ctx) Error![]const model.access.Transition {
    std.debug.assert(ctx.now_ms >= 0);
    std.debug.assert(model.access.core_transitions.len > 0);

    return read.transitions(ctx);
}

fn find_status(ctx: *Ctx, id: []const u8) ?model.access.Status {
    std.debug.assert(ctx.now_ms >= 0);

    if (id.len == 0 or id.len > model.access.status_len_max) {
        return null;
    }

    return model.access.find_status(read.statuses(ctx), id);
}

/// That the record or file `id` is there and in the caller's reach: its type one the grant
/// reaches. A reader without a staff grant reaches none.
fn reach(ctx: *Ctx, granted: *const Grant, id: []const u8) Error!void {
    std.debug.assert(granted.allows());

    _ = try reached_def(ctx, granted, id);
}

fn reached_def(ctx: *Ctx, granted: *const Grant, id: []const u8) Error!model.content_type.Def {
    std.debug.assert(granted.allows());
    std.debug.assert(ctx.now_ms >= 0);

    if (id.len == 0 or id.len > model.validate.id_len_max or granted.reader != null) {
        return error.NotFound;
    }

    const record = try store.records.get(ctx.db, ctx.arena, id) orelse return error.NotFound;
    const row = try store.content_types.get_by_id(ctx.db, ctx.arena, record.type_id) orelse {
        return error.NotFound;
    };
    const def = row.def;
    const in_reach = granted.allows_type(def.handle) and granted.allows_owner(def.owner) and
        (def.public or granted.reaches_roles(def.roles));

    if (!in_reach) {
        return error.NotFound;
    }

    std.debug.assert(def.handle.len > 0);

    return def;
}

fn reached_row(ctx: *Ctx, granted: *const Grant, id: []const u8) Error!store.access.Row {
    std.debug.assert(granted.allows());

    if (id.len == 0 or id.len > model.validate.id_len_max) {
        return error.NotFound;
    }

    const row = try store.access.get(ctx.db, ctx.arena, id) orelse return error.NotFound;

    try reach(ctx, granted, row.target);

    return row;
}

fn row_of(ctx: *Ctx, id: []const u8) Error!Row {
    std.debug.assert(id.len > 0);

    const row = try store.access.get(ctx.db, ctx.arena, id) orelse return error.NotFound;

    return answered(ctx, row);
}

fn answered(ctx: *Ctx, row: store.access.Row) Error!Row {
    std.debug.assert(row.id.len > 0);

    const status = find_status(ctx, row.status);

    return .{
        .id = row.id,
        .record = row.target,
        .who = row.who,
        .status = row.status,
        .live = if (status) |known| known.live else false,
        .created_at = row.created_at,
        .updated_at = row.updated_at,
    };
}

/// Who the type's default opens the record to: `anyone` for a Public type, or a file not
/// kept private; then what its definition lists.
fn type_default(
    ctx: *Ctx,
    id: []const u8,
    def: model.content_type.Def,
) Error![]const []const u8 {
    std.debug.assert(id.len > 0);
    std.debug.assert(def.handle.len > 0);

    var list: std.ArrayList([]const u8) = .empty;
    const file = try store.media.get(ctx.db, ctx.arena, id);
    const anyone = if (file) |row| !row.private else def.public;

    if (anyone) {
        list.append(ctx.arena, model.access.anyone) catch return error.OutOfMemory;
    }

    list.appendSlice(ctx.arena, def.access) catch return error.OutOfMemory;

    return list.items;
}

test "give, move, list and reset: a record follows its own rows, then its type again" {
    const registry = @import("../server/registry.zig");
    const fixture = @import("record/fixture.zig");
    const SDK = registry.SDK;
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);
    try fixture.post_type(&system);

    const post = try fixture.published(&system, "post", "{\"title\":\"Week 1\",\"body\":\"x\"}");
    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });
    var member = harness.ctx(.{
        .user = .{
            .id = "u_ann",
            .roles = &.{"member"},
        },
    });

    const given = try SDK.dispatch(&editor, Give, .{
        .record = post.id,
        .who = "role:member",
        .status = model.access.scheduled,
    });

    try std.testing.expect(!given.access.live);
    try std.testing.expectError(error.Denied, SDK.dispatch(&member, Give, .{
        .record = post.id,
        .who = "anyone",
    }));
    try std.testing.expectError(error.Failed, SDK.dispatch(&editor, Give, .{
        .record = post.id,
        .who = "anyone",
        .status = "paused",
    }));
    try std.testing.expectError(error.Invalid, SDK.dispatch(&editor, Give, .{
        .record = post.id,
        .who = "everyone",
    }));

    const opened = try SDK.dispatch(&editor, Transition, .{
        .id = given.access.id,
        .to = model.access.active,
    });

    try std.testing.expect(opened.access.live);
    try std.testing.expectError(error.Failed, SDK.dispatch(&editor, Transition, .{
        .id = given.access.id,
        .to = model.access.scheduled,
    }));

    const listed = try SDK.dispatch(&editor, List, .{
        .record = post.id,
    });

    try std.testing.expectEqual(@as(usize, 1), listed.access.len);
    try std.testing.expect(!listed.same_as_type);
    try std.testing.expectEqualStrings("anyone", listed.type_default[0]);

    const reset = try SDK.dispatch(&editor, Reset, .{
        .record = post.id,
    });

    try std.testing.expectEqual(@as(u32, 1), reset.removed);
    try std.testing.expect((try SDK.dispatch(&editor, List, .{
        .record = post.id,
    })).same_as_type);

    const known = try SDK.dispatch(&editor, Statuses, .{});

    try std.testing.expectEqual(model.access.core_statuses.len, known.statuses.len);
}

test "site access: open until set; administrators set it, editors may not" {
    const registry = @import("../server/registry.zig");
    const SDK = registry.SDK;
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);

    var admin = harness.ctx(.{
        .user = .{
            .id = "u_admin",
            .roles = &.{"admin"},
        },
    });
    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });

    try std.testing.expectEqualStrings("open", (try SDK.dispatch(&admin, Site, .{})).mode);
    try std.testing.expectError(error.Denied, SDK.dispatch(&editor, SetSite, .{
        .mode = "staff",
    }));
    try std.testing.expectError(error.Invalid, SDK.dispatch(&admin, SetSite, .{
        .mode = "closed",
    }));

    _ = try SDK.dispatch(&admin, SetSite, .{
        .mode = "roles",
        .roles = &.{"tester"},
    });

    const site = try SDK.dispatch(&admin, Site, .{});

    try std.testing.expectEqualStrings("roles", site.mode);
    try std.testing.expectEqualStrings("tester", site.roles[0]);
}

test "site access: a setting that does not read refuses, never opens the site" {
    const registry = @import("../server/registry.zig");
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try registry.SDK.bootstrap(&system);

    // A mode a newer Publr knows, and a setting cut short: neither is "open".
    for ([_][]const u8{ "{\"mode\":\"members\"}", "{\"mode\":\"staff\"" }) |text| {
        try store.settings.set(system.db, model.access.site_key, text, system.now_ms);
        try std.testing.expectError(error.Invalid, site_of(&system));
    }

    try store.settings.set(system.db, model.access.site_key, "{\"mode\":\"staff\"}", 1);
    try std.testing.expectEqual(model.access.Site.Mode.staff, (try site_of(&system)).mode);
}
