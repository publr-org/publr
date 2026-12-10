const std = @import("std");
const admin = @import("../admin.zig");
const view = @import("../../model.zig").view;

/// The page a list request asks for: `?page=` (from 1) of `?per_page=` items, one of
/// `view.per_page_choices`; the list's own size when it asks for none.
pub const Page = struct {
    number: u32 = 1,
    size: u32,
    /// The list's own size: the address leaves it out.
    default_size: u32,

    pub fn offset(page: Page) u32 {
        std.debug.assert(page.number >= 1);

        return (page.number - 1) * page.size;
    }
};

/// Past this many pages the bar has a number field in place of the page dropdown: a longer
/// dropdown is scrolled, not read.
pub const pages_listed_max: u32 = 100;

/// What a paged list's `PaginationBar` shows, `Size` and `Option` the view's own item types
/// for a page size and a page (`label`, `href`, `selected`): nothing (an empty range) while
/// the list has no more items than the smallest page holds.
pub fn Bar(comptime Size: type, comptime Option: type) type {
    return struct {
        range: []const u8 = "",
        page: f64 = 1,
        pages: f64 = 1,
        page_options: []const Option = &.{},
        page_href: []const u8 = "",
        sizes: []const Size = &.{},
    };
}

/// The page the request asks for, `default_size` a page when it names no size it offers.
pub fn page_of(session: *const admin.Session, default_size: u32) Page {
    std.debug.assert(session.signed_in());
    std.debug.assert(default_size > 0);

    return parse(
        admin.query_param(session, "page"),
        admin.query_param(session, "per_page"),
        default_size,
    );
}

fn parse(page_text: ?[]const u8, size_text: ?[]const u8, default_size: u32) Page {
    std.debug.assert(default_size > 0);

    // Dropped error: a size that is not a number is not one offered: the list's own.
    const asked_size = std.fmt.parseInt(u32, size_text orelse "", 10) catch 0;
    const offered = std.mem.indexOfScalar(u32, &view.per_page_choices, asked_size) != null;
    const size = if (offered) asked_size else default_size;
    const last_page = std.math.maxInt(u32) / size;
    // Dropped error: a page that is not a number is the first.
    const asked_page = std.fmt.parseInt(u32, page_text orelse "", 10) catch 1;

    return .{
        .number = std.math.clamp(asked_page, 1, last_page),
        .size = size,
        .default_size = default_size,
    };
}

/// The bar of a list on `page` at `path` (which carries its own query, if any, without
/// `page` or `per_page`), `shown` of `total` items on it.
pub fn bar(
    comptime Size: type,
    comptime Option: type,
    session: *const admin.Session,
    path: []const u8,
    page: Page,
    shown: u32,
    total: u32,
) error{OutOfMemory}!Bar(Size, Option) {
    std.debug.assert(path.len > 0);
    std.debug.assert(shown <= page.size);

    if (!needed(page, total)) {
        return .{};
    }

    const range = try range_of(session, page, shown, total);

    return fill(Size, Option, session.arena, path, page, total, range);
}

/// "51–100 of 230 items": the `shown` items of `page` among `total`.
pub fn range_of(
    session: *const admin.Session,
    page: Page,
    shown: u32,
    total: u32,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(shown <= page.size);

    if (shown == 0) {
        // Past the last page (an old link, items gone since).
        return session.translated_count(
            "{count} item, none on this page",
            "{count} items, none on this page",
            total,
        ) catch return error.OutOfMemory;
    }

    const arena = session.arena;
    const first = page.offset() + 1;
    const last = first + shown - 1;

    return session.translated_counted(
        "{first}–{last} of {count} item",
        "{first}–{last} of {count} items",
        total,
        .{
            .values = &.{
                .{
                    .name = "first",
                    .value = try std.fmt.allocPrint(arena, "{d}", .{first}),
                },
                .{
                    .name = "last",
                    .value = try std.fmt.allocPrint(arena, "{d}", .{last}),
                },
            },
        },
    ) catch return error.OutOfMemory;
}

/// Whether a list needs its bar: more items than the smallest page holds, or a later page.
pub fn needed(page: Page, total: u32) bool {
    return total > view.per_page_choices[0] or page.number > 1;
}

/// The bar's numbers and addresses, `range` its text.
pub fn fill(
    comptime Size: type,
    comptime Option: type,
    arena: std.mem.Allocator,
    path: []const u8,
    page: Page,
    total: u32,
    range: []const u8,
) error{OutOfMemory}!Bar(Size, Option) {
    std.debug.assert(path.len > 0);

    const joiner: []const u8 = if (std.mem.indexOfScalar(u8, path, '?') == null) "?" else "&";
    const sizes = try arena.alloc(Size, view.per_page_choices.len);

    for (view.per_page_choices, sizes) |choice, *size| {
        size.* = .{
            .label = try std.fmt.allocPrint(arena, "{d}", .{choice}),
            .href = if (choice == page.default_size)
                path
            else
                try std.fmt.allocPrint(arena, "{s}{s}per_page={d}", .{ path, joiner, choice }),
            .selected = choice == page.size,
        };
    }

    const pages = @max(1, std.math.divCeil(u32, total, page.size) catch unreachable);
    const page_href = if (page.size == page.default_size)
        try std.fmt.allocPrint(arena, "{s}{s}page=", .{ path, joiner })
    else
        try std.fmt.allocPrint(arena, "{s}{s}per_page={d}&page=", .{ path, joiner, page.size });

    return .{
        .range = range,
        .page = @floatFromInt(page.number),
        .pages = @floatFromInt(pages),
        .page_options = try options_of(Option, arena, page_href, page.number, pages),
        .page_href = page_href,
        .sizes = sizes,
    };
}

/// Every page of `pages` for the page dropdown, each its address (`page_href` and its number);
/// none past `pages_listed_max`.
pub fn options_of(
    comptime Option: type,
    arena: std.mem.Allocator,
    page_href: []const u8,
    number: u32,
    pages: u32,
) error{OutOfMemory}![]const Option {
    std.debug.assert(number >= 1);
    std.debug.assert(page_href.len > 0);

    if (pages > pages_listed_max) {
        return &.{};
    }

    const options = try arena.alloc(Option, pages);

    for (options, 1..) |*option, index| {
        option.* = .{
            .label = try std.fmt.allocPrint(arena, "{d}", .{index}),
            .href = try std.fmt.allocPrint(arena, "{s}{d}", .{ page_href, index }),
            .selected = index == number,
        };
    }

    return options;
}

test "the page asked for: a size offered, else the list's own; never past the last" {
    const plain = parse(null, null, 50);
    try std.testing.expectEqual(@as(u32, 1), plain.number);
    try std.testing.expectEqual(@as(u32, 50), plain.size);
    try std.testing.expectEqual(@as(u32, 0), plain.offset());

    const sized = parse("3", "20", 50);
    try std.testing.expectEqual(@as(u32, 40), sized.offset());

    try std.testing.expectEqual(@as(u32, 50), parse("2", "7", 50).size);
    try std.testing.expectEqual(@as(u32, 1), parse("0", null, 50).number);
    try std.testing.expectEqual(@as(u32, 1), parse("x", null, 50).number);
    try std.testing.expect(parse("4294967295", "100", 50).offset() <= std.math.maxInt(u32) - 100);
}

test "a bar's addresses keep the query and name the size only when it is not the list's own" {
    const Size = struct {
        label: []const u8,
        href: []const u8,
        selected: bool,
    };
    const Option = struct {
        label: []const u8,
        href: []const u8,
        selected: bool,
    };
    var buffer: [8192]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const arena = fixed.allocator();

    const own = try fill(Size, Option, arena, "/a", parse("2", null, 50), 120, "51–100");
    try std.testing.expectEqual(@as(f64, 3), own.pages);
    try std.testing.expectEqual(@as(f64, 2), own.page);
    try std.testing.expectEqualStrings("/a?page=", own.page_href);
    try std.testing.expectEqualStrings("/a?per_page=10", own.sizes[0].href);
    try std.testing.expectEqualStrings("/a", own.sizes[2].href);
    try std.testing.expect(own.sizes[2].selected);
    try std.testing.expectEqual(@as(usize, 3), own.page_options.len);
    try std.testing.expectEqualStrings("/a?page=3", own.page_options[2].href);
    try std.testing.expect(own.page_options[1].selected);

    const sized = try fill(Size, Option, arena, "/a?sort=x", parse("1", "10", 50), 0, "");
    try std.testing.expectEqual(@as(f64, 1), sized.pages);
    try std.testing.expectEqualStrings("/a?sort=x&per_page=10&page=", sized.page_href);

    const many = try fill(Size, Option, arena, "/a", parse("7", "10", 50), 5000, "");
    try std.testing.expectEqual(@as(f64, 500), many.pages);
    try std.testing.expectEqual(@as(usize, 0), many.page_options.len);
}
