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
