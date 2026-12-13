const std = @import("std");
const sdk = @import("../../sdk.zig");
const public = @import("../../publr/operations/apps/rename.zig");
const registry = @import("../../server/registry.zig");
const apps = @import("../apps.zig");
const system = @import("../design/system.zig");
const model_app = @import("../../model/app.zig");
const zon_fields = @import("../../model/app/zon_fields.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const Rename = struct {
    pub const shape = public.Rename;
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

    pub fn run(ctx: *Ctx, in: In, _: *const Grant) Error!Out {
        std.debug.assert(ctx.db.transaction_depth >= 1);

        const label = std.mem.trim(u8, in.label, " \t\r\n");

        if (!model_app.valid_name(in.app) or label.len == 0 or !model_app.valid_label(label)) {
            return error.Invalid;
        }

        const found = try system.find_zon(ctx, in.app);
        const content = try relabelled(ctx.arena, found.content, label);

        _ = try registry.SDK.dispatch(ctx, apps.Write, .{
            .path = found.path,
            .content = content,
        });

        return .{
            .app = in.app,
            .label = label,
        };
    }

    /// Once the file is kept, the apps are read again: the new name shows everywhere.
    pub fn committed(ctx: *Ctx, in: In, out: Out) Error!void {
        std.debug.assert(ctx.db.transaction_depth == 0);
        std.debug.assert(std.mem.eql(u8, in.app, out.app));

        _ = try registry.SDK.dispatch(ctx, apps.Load, .{});
    }
};

/// `content` with its `.label` set, everything else byte for byte; refused when that would
/// not read back as the same app with the new name.
fn relabelled(arena: std.mem.Allocator, content: []const u8, label: []const u8) Error![]const u8 {
    std.debug.assert(label.len > 0);

    const value = try std.fmt.allocPrint(arena, "\"{f}\"", .{std.zig.fmtString(label)});
    const changed = zon_fields.replace(arena, content, "label", value) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    };
    const before = try system.parsed(arena, content);
    const after = try system.parsed(arena, changed);

    if (!std.mem.eql(u8, after.label, label) or !std.mem.eql(u8, after.name, before.name)) {
        return error.Invalid;
    }

    return changed;
}

test "a new name changes the label only: comments, the id and the address stay" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const before =
        \\.{
        \\    .name = "www",
        \\    // what the admin shows
        \\    .label = "Website",
        \\    .mount = .{ .path = "/" },
        \\}
    ;

    try std.testing.expectEqualStrings(
        \\.{
        \\    .name = "www",
        \\    // what the admin shows
        \\    .label = "Ada's \"Bakery\" ż",
        \\    .mount = .{ .path = "/" },
        \\}
    , try relabelled(arena, before, "Ada's \"Bakery\" ż"));

    // An app that has no label yet gets one.
    const bare = ".{ .name = \"pos\", .mount = .{ .subdomain = \"pos\" } }";
    const named = try system.parsed(arena, try relabelled(arena, bare, "Till"));

    try std.testing.expectEqualStrings("Till", named.label);
    try std.testing.expectEqualStrings("pos", named.name);
    try std.testing.expectEqualStrings("pos", named.mount.subdomain);
}
