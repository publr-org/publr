//! Site Health's pages drawn for each visitor: pages that would be built files, drawn on
//! every request instead because what they read is open to some readers and not others.
const operation = @import("../../operation.zig");

pub const Page = struct {
    /// The app the page belongs to.
    app: []const u8,
    /// Its path in the app: `/posts`, `/lessons/week-1`.
    path: []const u8,
    /// The types it lists (`getCollection`, a query); a page that lists none reads one
    /// record closed to some readers.
    lists: []const []const u8,
};

pub const PerVisitor = struct {
    pub const name = "health.per_visitor";
    pub const description = "The pages drawn for each visitor because they read gated content";
    pub const details =
        \\Administrators only. A page that would be a built file but reads content open to
        \\some readers and not others (members-only records, a role's lessons) is drawn for
        \\each visitor on every request instead, kept out of shared caches. Correct, but
        \\slower, and one gated record in a listed type does it to every page listing that
        \\type. Keep such pages built: put the reader's part in a dynamic island
        \\(`<Part dynamic />`). A page meant to be per visitor (a members area) can stay.
        \\A page of 200 at a time: `next` continues it.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        after: []const u8 = "",
    };
    pub const Out = struct {
        pages: []const Page,
        next: []const u8 = "",
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .pages = &.{},
    };
    pub const field_docs: operation.Docs(In) = .{
        .after = "The page after this one: the `next` the last page answered",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .pages = "Each page drawn for every visitor: its app, its path, the types it lists",
        .next = "The next page's `after`; empty after the last",
    };
};
