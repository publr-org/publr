//! The Set up flow's calls besides the plugins' own (`publr/operations/plugin/setup.zig`):
//! a session's work done, so the steps it queued open; and the pages built anew since a
//! revision, so the preview beside the flow shows where an answer surfaces.
const std = @import("std");
const public = @import("../../publr/operations/plugin/setup.zig");
const sdk = @import("../../sdk.zig");
const deps = @import("../../lib/deps.zig");
const onboarding = @import("onboarding.zig");

const Ctx = sdk.Ctx;
const Grant = sdk.Grant;
const Error = sdk.Error;

pub const operations = [_]type{ SetupReady, SetupChanged };

pub const SetupReady = struct {
    pub const shape = public.SetupReady;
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
        _ = in;

        return .{
            .waiting = try onboarding.ready(ctx),
        };
    }
};

pub const SetupChanged = struct {
    pub const shape = public.SetupChanged;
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
        std.debug.assert(public.pages_max > 0);

        var index: deps.Index = .{
            .db = ctx.db,
            .options = .{
                .quiet_ms = deps.quiet_ms,
            },
        };
        const since = in.since orelse return .{
            .revision = try revision_of(&index),
            .reset = false,
            .pages = &.{},
        };
        const found = index.published_since(ctx.arena, since) catch |err| {
            return failed(err);
        };

        return .{
            .revision = found.revision,
            .reset = found.reset,
            .pages = try pages_of(ctx.arena, found.names),
        };
    }
};

fn revision_of(index: *deps.Index) Error!u64 {
    std.debug.assert(index.options.quiet_ms > 0);

    return index.published_revision() catch |err| failed(err);
}

/// The index's own failures as the core's: memory as it is, the rest a log that could not be
/// read (a site with no app built has none).
fn failed(err: deps.Error) Error {
    std.debug.assert(@errorName(err).len > 0);

    return if (err == error.OutOfMemory) error.OutOfMemory else error.Unavailable;
}

/// Each published name that is a page (`www:/products/mug`) as its address, once, at most
/// `pages_max`: islands, files and whole apps left out.
fn pages_of(arena: std.mem.Allocator, names: []const []const u8) Error![]const []const u8 {
    std.debug.assert(names.len <= 1 << 20);

    var pages: std.ArrayList([]const u8) = .empty;

    for (names) |name| {
        const colon = std.mem.indexOfScalar(u8, name, ':') orelse continue;
        const address = name[colon + 1 ..];

        if (!is_page(address) or pages.items.len == public.pages_max) {
            continue;
        }

        const seen = for (pages.items) |one| {
            if (std.mem.eql(u8, one, address)) {
                break true;
            }
        } else false;

        if (!seen) {
            pages.append(arena, address) catch return error.OutOfMemory;
        }
    }

    return pages.items;
}

/// A page's address: under the root, not Publr's own (`/_…`), with no file extension in its
/// last part but `.html`.
fn is_page(address: []const u8) bool {
    std.debug.assert(address.len <= 1 << 16);

    if (address.len == 0 or address[0] != '/' or std.mem.startsWith(u8, address, "/_")) {
        return false;
    }

    const last = address[(std.mem.lastIndexOfScalar(u8, address, '/') orelse 0)..];
    const dot = std.mem.lastIndexOfScalar(u8, last, '.') orelse return true;

    return std.mem.eql(u8, last[dot..], ".html");
}

test "only pages are followed: islands, files and Publr's own left out" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const pages = try pages_of(arena_state.allocator(), &.{
        "www:/products/mug",
        "www:/_islands/cart",
        "www:/style.css",
        "www",
        "www:/products/mug",
        "shop:/",
    });

    try std.testing.expectEqual(@as(usize, 2), pages.len);
    try std.testing.expectEqualStrings("/products/mug", pages[0]);
    try std.testing.expectEqualStrings("/", pages[1]);
}
