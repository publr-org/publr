//! Health's pages drawn for each visitor: pages that would be built files, drawn on
//! every request instead because what they read is open to some readers and not others.
//! The dependency index knows them: such a page's reads stay recorded, the reader among
//! them.
const std = @import("std");
const public = @import("../../publr/operations/health/dynamic_pages.zig");
const sdk = @import("../../sdk.zig");
const deps = @import("../../lib/deps.zig");
const db_module = @import("../../lib/db.zig");
const access = @import("../../model/access.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const Page = public.Page;

const type_prefix = "type:";
const islands_part = "/_islands/";

/// At most `limit` pages drawn for each visitor, past `after` (an index name, `app:/path`),
/// with the types each lists; `next` is the last name when more follow.
pub fn pages(
    db: *db_module.Db,
    arena: std.mem.Allocator,
    after: []const u8,
    limit: u32,
) !struct {
    pages: []const Page,
    next: []const u8,
} {
    std.debug.assert(limit > 0);
    std.debug.assert(limit <= sdk.operation.page_limit_max);

    var index: deps.Index = .{
        .db = db,
        .options = .{
            .quiet_ms = deps.quiet_ms,
        },
    };
    const page = try index.affected_page(arena, &.{access.reader_key}, after, limit);
    var out: std.ArrayList(Page) = .empty;

    for (page.artifacts) |artifact| {
        const colon = std.mem.indexOfScalar(u8, artifact, ':') orelse continue;
        const path = artifact[colon + 1 ..];

        // An island is drawn for each visitor already when it is dynamic; a static one
        // reading gated content shows here as its own fragment.
        if (path.len == 0 or (path[0] != '/' and !std.mem.startsWith(u8, path, islands_part))) {
            continue;
        }

        var lists: std.ArrayList([]const u8) = .empty;

        for (try index.keys_of(arena, artifact)) |key| {
            if (std.mem.startsWith(u8, key, type_prefix)) {
                try lists.append(arena, key[type_prefix.len..]);
            }
        }

        try out.append(arena, .{
            .app = artifact[0..colon],
            .path = path,
            .lists = lists.items,
        });
    }

    return .{
        .pages = out.items,
        .next = page.next,
    };
}

pub const DynamicPages = struct {
    pub const shape = public.DynamicPages;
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

        const limit = sdk.operation.page_limit_max;
        const found = pages(ctx.db, ctx.arena, in.after, limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NameTooLong, error.InvalidLimit => return error.Invalid,
            else => return error.Sqlite,
        };

        return .{
            .pages = found.pages,
            .next = found.next,
        };
    }
};
