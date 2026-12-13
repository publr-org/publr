//! What a bulk change takes of the request's memory and of one part's working memory, on
//! records of 50 KB: neither follows how large the records are, or how many.
const std = @import("std");
const sdk = @import("../../sdk.zig");
const model = @import("../../model.zig");
const registry = @import("../../server/registry.zig");
const records = @import("../record.zig");
const types = @import("../content_type.zig");
const Json = @import("../../publr/operation.zig").Json;

const SDK = registry.SDK;

const body_bytes: u32 = 50 << 10;
const many: u32 = 155;

const sheet: model.content_type.Def = .{
    .handle = "sheet",
    .name = "Sheet",
    .fields = &.{
        .{
            .name = "title",
            .label = "Title",
            .kind = "string",
        },
        .{
            .name = "body",
            .label = "Body",
            .kind = "text",
        },
        .{
            .name = "beside",
            .label = "Beside",
            .kind = "reference",
            .options = .{
                .to = &.{"sheet"},
            },
        },
    },
};

const Site = struct {
    harness: sdk.testing.Harness = undefined,
    kept: std.heap.ArenaAllocator = undefined,
    ids: []const []const u8 = &.{},
    body: []u8 = &.{},

    fn init(site: *Site, count: u32) !void {
        std.debug.assert(count > 0);

        site.* = .{};
        try site.harness.init();
        site.kept = .init(std.testing.allocator);

        var system = site.harness.ctx(.system);

        try SDK.bootstrap(&system);
        _ = try SDK.dispatch(&system, types.Create, .{
            .definition = sheet,
        });

        const kept = site.kept.allocator();
        const ids = try kept.alloc([]const u8, count);

        site.body = try kept.alloc(u8, body_bytes);
        @memset(site.body, 'x');

        for (ids) |*id| {
            var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer memory.deinit();

            var ctx = site.admin(memory.allocator());
            const made = try SDK.dispatch(&ctx, records.Create, .{
                .type = "sheet",
                .document = try site.document(memory.allocator(), "First"),
            });

            id.* = try kept.dupe(u8, made.id);
        }

        site.ids = ids;
    }

    fn deinit(site: *Site) void {
        std.debug.assert(site.ids.len > 0);

        site.kept.deinit();
        site.harness.deinit();
    }

    fn admin(site: *Site, memory: std.mem.Allocator) sdk.Ctx {
        var ctx = site.harness.ctx(.{
            .user = .{
                .id = "u_ad",
                .roles = &.{"admin"},
            },
        });

        std.debug.assert(site.body.len == body_bytes);

        ctx.arena = memory;

        return ctx;
    }

    fn document(site: *Site, memory: std.mem.Allocator, title: []const u8) !Json {
        std.debug.assert(title.len > 0);

        return Json.from_text(memory, try std.fmt.allocPrint(
            memory,
            "{{\"title\":\"{s}\",\"body\":\"{s}\"}}",
            .{ title, site.body },
        ));
    }

    /// Every record edited, its edit waiting to go live.
    fn edit(site: *Site) !void {
        std.debug.assert(site.ids.len > 0);

        for (site.ids) |id| {
            var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer memory.deinit();

            var ctx = site.admin(memory.allocator());

            _ = try SDK.dispatch(&ctx, records.Save, .{
                .id = id,
                .document = try site.document(memory.allocator(), "Second"),
            });
        }
    }

    const Taken = struct {
        request: u64,
        part: u64,
    };

    /// Every record named and moved by `transition`, in the memory a request has: what it
    /// took.
    fn moved(site: *Site, transition: []const u8) !Taken {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();

        var ctx = site.admin(memory.allocator());

        std.debug.assert(transition.len > 0);

        site.harness.scratch.peak_reset();

        const out = try SDK.dispatch(&ctx, records.TransitionMany, .{
            .transition = transition,
            .ids = site.ids,
        });

        try std.testing.expectEqual(@as(u32, @intCast(site.ids.len)), out.moved);

        return .{
            .request = memory.queryCapacity(),
            .part = site.harness.scratch.peak_bytes(),
        };
    }
};

test "a bulk change of large records takes no more for their size" {
    var site: Site = undefined;
    try site.init(many);
    defer site.deinit();

    const published = try site.moved("publish");

    try site.edit();

    const unpublished = try site.moved("unpublish");
    // Going live again takes each one's edit, its live copy kept as a revision.
    const again = try site.moved("publish");
    const archived = try site.moved("archive");

    for ([_]Site.Taken{ published, unpublished, again, archived }) |taken| {
        // The records hold 8 MB together, a part of them 5 MB.
        try std.testing.expect(taken.part < 512 << 10);
        try std.testing.expect(taken.request < 1 << 20);
    }
}
