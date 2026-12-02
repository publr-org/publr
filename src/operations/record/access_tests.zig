const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const store = @import("../../store.zig");
const registry = @import("../../server/registry.zig");
const record = @import("../record.zig");
const types = @import("../content_type.zig");
const fixture = @import("fixture.zig");

const SDK = registry.SDK;

/// A public `post` type and a private `lesson` type open to the role `member`, each with
/// one live record; and a private `cert` type open to no one, with one live record.
fn seed(harness: *sdk.testing.Harness) !struct {
    post: []const u8,
    lesson: []const u8,
    cert: []const u8,
} {
    var system = harness.ctx(.system);

    std.debug.assert(system.caller == .system);

    try SDK.bootstrap(&system);
    try fixture.post_type(&system);

    var lesson = model.content_type.test_post;

    lesson.handle = "lesson";
    lesson.name = "Lesson";
    lesson.public = false;
    lesson.access = &.{"role:member"};

    var cert = model.content_type.test_post;

    cert.handle = "cert";
    cert.name = "Cert";
    cert.public = false;

    for ([_]model.content_type.Def{ lesson, cert }) |def| {
        _ = try SDK.dispatch(&system, types.Create, .{
            .definition = def,
        });
    }

    const post = try fixture.published(&system, "post", "{\"title\":\"Open\",\"body\":\"x\"}");
    const one = try fixture.published(&system, "lesson", "{\"title\":\"Week 1\",\"body\":\"x\"}");
    const own = try fixture.published(&system, "cert", "{\"title\":\"Ada's\",\"body\":\"x\"}");

    std.debug.assert(post.id.len > 0);

    return .{
        .post = post.id,
        .lesson = one.id,
        .cert = own.id,
    };
}

fn titles(ctx: *sdk.Ctx, handle: []const u8) !u32 {
    std.debug.assert(handle.len > 0);
    std.debug.assert(ctx.now_ms >= 0);

    const listed = try SDK.dispatch(ctx, record.List, .{
        .type = handle,
    });

    return @intCast(listed.records.len);
}

fn open(ctx: *sdk.Ctx, target: []const u8, who: []const u8, status: []const u8) ![]const u8 {
    std.debug.assert(target.len > 0);
    std.debug.assert(model.access.valid_who(who));

    const id = try std.fmt.allocPrint(ctx.arena, "acc_{s}_{s}", .{ target, who });

    return store.access.put(ctx.db, ctx.arena, .{
        .id = id,
        .target = target,
        .who = who,
        .status = status,
        .created_at = ctx.now_ms,
        .updated_at = ctx.now_ms,
    });
}

test "a type open to a role: its members read its records, visitors are asked to sign in" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    const seeded = try seed(&harness);
    var visitor = harness.ctx(.anonymous);
    var member = harness.ctx(.{
        .user = .{
            .id = "u_ann",
            .roles = &.{"member"},
        },
    });
    var stranger = harness.ctx(.{
        .user = .{
            .id = "u_ben",
            .roles = &.{},
        },
    });

    try std.testing.expectEqual(@as(u32, 1), try titles(&visitor, "post"));
    try std.testing.expectEqual(@as(u32, 0), try titles(&visitor, "lesson"));
    try std.testing.expectEqual(@as(u32, 1), try titles(&member, "lesson"));
    try std.testing.expectEqual(@as(u32, 0), try titles(&stranger, "lesson"));
    try std.testing.expectError(error.NotFound, SDK.dispatch(&visitor, record.Get, .{
        .id = seeded.lesson,
    }));

    const got = try SDK.dispatch(&member, record.Get, .{
        .id = seeded.lesson,
    });

    try std.testing.expectEqualStrings("Week 1", got.record.title);

    const for_visitor = try SDK.dispatch(&visitor, record.Reach, .{
        .id = seeded.lesson,
    });
    const for_stranger = try SDK.dispatch(&stranger, record.Reach, .{
        .id = seeded.lesson,
    });

    try std.testing.expectEqual(.sign_in, for_visitor.reason.?);
    try std.testing.expectEqualStrings(model.access.sign_in_message, for_visitor.message);
    try std.testing.expectEqual(.access, for_stranger.reason.?);
    try std.testing.expectEqualStrings(model.access.access_message, for_stranger.message);
}

test "a record's own rows replace its type's default; only a live row opens it" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    const seeded = try seed(&harness);
    var system = harness.ctx(.system);
    var visitor = harness.ctx(.anonymous);
    var ada = harness.ctx(.{
        .user = .{
            .id = "u_ada",
            .roles = &.{},
        },
    });
    var member = harness.ctx(.{
        .user = .{
            .id = "u_ann",
            .roles = &.{"member"},
        },
    });

    try std.testing.expectEqual(@as(u32, 0), try titles(&ada, "cert"));

    const row = try open(&system, seeded.cert, "person:u_ada", model.access.scheduled);

    try std.testing.expectEqual(@as(u32, 0), try titles(&ada, "cert"));
    try std.testing.expect(try store.access.set_status(system.db, row, "active", 2));
    try std.testing.expectEqual(@as(u32, 1), try titles(&ada, "cert"));
    try std.testing.expectEqual(@as(u32, 0), try titles(&member, "cert"));

    // A post opened to members alone is no longer anyone's.
    _ = try open(&system, seeded.post, "role:member", model.access.active);

    try std.testing.expectEqual(@as(u32, 0), try titles(&visitor, "post"));
    try std.testing.expectEqual(@as(u32, 1), try titles(&member, "post"));

    // Suspended, the members' row opens nothing, and the type's default does not return.
    _ = try open(&system, seeded.post, "role:member", model.access.suspended);

    try std.testing.expectEqual(@as(u32, 0), try titles(&member, "post"));
    try std.testing.expectEqual(@as(u32, 0), try titles(&visitor, "post"));
}

test "staff read every record whatever access says" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    const seeded = try seed(&harness);
    var system = harness.ctx(.system);
    var editor = harness.ctx(.{
        .user = .{
            .id = "u_ed",
            .roles = &.{"editor"},
        },
    });

    _ = try open(&system, seeded.post, "person:u_nobody", model.access.revoked);

    try std.testing.expectEqual(@as(u32, 1), try titles(&editor, "post"));
    try std.testing.expectEqual(@as(u32, 1), try titles(&editor, "cert"));
}

const access_read = @import("../access/read.zig");
const access_operations = @import("../access.zig");

/// A private type `name` whose records carry an `owner` field, open by `access` alone.
fn owned_type(system: *sdk.Ctx, name: []const u8, access: []const []const u8) !void {
    std.debug.assert(name.len > 0);
    std.debug.assert(access.len > 0);

    const Field = @TypeOf(model.content_type.test_post.fields[0]);
    const fields = try system.arena.dupe(Field, &.{
        model.content_type.test_post.fields[0],
        .{
            .name = "owner",
            .label = "Owner",
            .kind = "string",
        },
    });
    var def = model.content_type.test_post;

    def.handle = name;
    def.name = name;
    def.public = false;
    def.fields = fields;
    def.access = access;

    _ = try SDK.dispatch(system, types.Create, .{
        .definition = def,
    });
}

fn reader(harness: *sdk.testing.Harness, id: []const u8) sdk.Ctx {
    std.debug.assert(id.len > 0);

    return harness.ctx(.{
        .user = .{
            .id = id,
            .roles = &.{},
        },
    });
}

test "a field key: each order is open to the person it names, rows add to it" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);
    try owned_type(&system, "order", &.{"field:owner"});

    const ann_order = try fixture.published(
        &system,
        "order",
        "{\"title\":\"#1\",\"owner\":\"u_ann\"}",
    );
    _ = try fixture.published(&system, "order", "{\"title\":\"#2\",\"owner\":\"u_ben\"}");

    var visitor = harness.ctx(.anonymous);
    var ann = reader(&harness, "u_ann");
    var cy = reader(&harness, "u_cy");

    try std.testing.expectEqual(@as(u32, 0), try titles(&visitor, "order"));
    try std.testing.expectEqual(@as(u32, 1), try titles(&ann, "order"));
    try std.testing.expectEqual(@as(u32, 0), try titles(&cy, "order"));
    _ = try SDK.dispatch(&ann, record.Get, .{
        .id = ann_order.id,
    });

    // Shared with an accountant: the owner still reads it.
    _ = try open(&system, ann_order.id, "person:u_cy", model.access.active);

    try std.testing.expectEqual(@as(u32, 1), try titles(&ann, "order"));
    try std.testing.expectEqual(@as(u32, 1), try titles(&cy, "order"));
}

test "a field key names a field of the type holding a person's id" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);
    try std.testing.expectError(error.Invalid, owned_type(&system, "order", &.{"field:buyer"}));
}

/// Plugins stood in for: `crm.keys` says Ann holds `gold`; `crm.vip` opens to Ann alone;
/// `catalog.listed` opens everything it is asked about. Counts what it was asked.
const StandIn = struct {
    asked: u32 = 0,

    fn answer(
        context: *anyopaque,
        arena: std.mem.Allocator,
        operation: []const u8,
        input: []const u8,
    ) anyerror![]const u8 {
        std.debug.assert(operation.len > 0);

        const self: *StandIn = @ptrCast(@alignCast(context));
        const in = try std.json.parseFromSliceLeaky(model.access.Asked, arena, input, .{
            .ignore_unknown_fields = true,
        });

        self.asked += 1;

        if (std.mem.eql(u8, operation, "crm.keys")) {
            const keys: []const []const u8 = if (std.mem.eql(u8, in.user, "u_ann"))
                &.{"gold"}
            else
                &.{};

            return std.json.Stringify.valueAlloc(arena, model.access.Keys{
                .keys = keys,
            }, .{});
        }

        const opens_all = std.mem.eql(u8, operation, "catalog.listed") or
            std.mem.eql(u8, in.user, "u_ann");

        return std.json.Stringify.valueAlloc(arena, model.access.Opened{
            .open = if (opens_all) in.ids else &.{},
        }, .{});
    }

    fn on(
        self: *StandIn,
        rules: []const model.access.Rule,
        keys: []const model.access.KeysBy,
    ) sdk.AccessStandIn {
        std.debug.assert(rules.len + keys.len > 0);

        return .{
            .rules = rules,
            .keys = keys,
            .context = self,
            .answer = answer,
        };
    }
};

test "reader keys: a plugin says who someone counts as, rows and defaults name the key" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var stand_in: StandIn = .{};
    const plugins = stand_in.on(&.{}, &.{.{
        .plugin = "crm",
        .operation = "crm.keys",
    }});
    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);
    try owned_type(&system, "lesson", &.{"crm:gold"});
    _ = try fixture.published(&system, "lesson", "{\"title\":\"Gold\",\"owner\":\"\"}");

    var ann = reader(&harness, "u_ann");
    var ben = reader(&harness, "u_ben");

    ann.access_stand_in = &plugins;
    ben.access_stand_in = &plugins;

    try std.testing.expectEqual(@as(u32, 1), try titles(&ann, "lesson"));
    try std.testing.expectEqual(@as(u32, 0), try titles(&ben, "lesson"));
}

const rules_stood_in = [_]model.access.Rule{
    .{
        .name = "crm.vip",
        .plugin = "crm",
        .kind = .dynamic,
        .operation = "crm.vip",
    },
    .{
        .name = "catalog.listed",
        .plugin = "catalog",
        .kind = .static,
        .operation = "catalog.listed",
    },
};

test "rules: a dynamic one asked each read; a static one kept until it changed" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var stand_in: StandIn = .{};
    const plugins = stand_in.on(&rules_stood_in, &.{});
    var system = harness.ctx(.system);

    system.access_stand_in = &plugins;

    try SDK.bootstrap(&system);
    try owned_type(&system, "deal", &.{"rule:crm.vip"});
    try owned_type(&system, "item", &.{"rule:catalog.listed"});
    _ = try fixture.published(&system, "deal", "{\"title\":\"VIP\",\"owner\":\"\"}");
    _ = try fixture.published(&system, "item", "{\"title\":\"Kettle\",\"owner\":\"\"}");

    var ann = reader(&harness, "u_ann");
    var ben = reader(&harness, "u_ben");
    var visitor = harness.ctx(.anonymous);

    ann.access_stand_in = &plugins;
    ben.access_stand_in = &plugins;
    visitor.access_stand_in = &plugins;

    try std.testing.expectEqual(@as(u32, 1), try titles(&ann, "deal"));
    try std.testing.expectEqual(@as(u32, 0), try titles(&ben, "deal"));

    stand_in.asked = 0;

    try std.testing.expectEqual(@as(u32, 1), try titles(&visitor, "item"));
    try std.testing.expectEqual(@as(u32, 1), try titles(&ben, "item"));
    // Asked once, kept for the second read.
    try std.testing.expectEqual(@as(u32, 1), stand_in.asked);

    const changed = try SDK.dispatch(&system, access_operations.RuleChanged, .{
        .rule = "catalog.listed",
    });

    try std.testing.expectEqual(@as(u32, 1), changed.forgotten);
    try std.testing.expectEqual(@as(u32, 1), try titles(&visitor, "item"));
    try std.testing.expectEqual(@as(u32, 2), stand_in.asked);

    const gone = SDK.dispatch(&system, access_operations.RuleChanged, .{
        .rule = "catalog.gone",
    });

    try std.testing.expectError(error.NotFound, gone);
}

test "a rule that calls out is not asked while a page is drawn: an island asks it" {
    var harness: sdk.testing.Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var stand_in: StandIn = .{};
    const plugins = stand_in.on(&.{.{
        .name = "crm.vip",
        .plugin = "crm",
        .kind = .dynamic,
        .calls_out = true,
        .operation = "crm.vip",
    }}, &.{});
    var system = harness.ctx(.system);

    try SDK.bootstrap(&system);
    try owned_type(&system, "deal", &.{"rule:crm.vip"});
    _ = try fixture.published(&system, "deal", "{\"title\":\"VIP\",\"owner\":\"\"}");

    var on_page = reader(&harness, "u_ann");
    var in_island = reader(&harness, "u_ann");

    on_page.access_stand_in = &plugins;
    on_page.drawing_page = true;
    in_island.access_stand_in = &plugins;

    try std.testing.expectEqual(@as(u32, 0), try titles(&on_page, "deal"));
    try std.testing.expectEqual(@as(u32, 1), try titles(&in_island, "deal"));
}
