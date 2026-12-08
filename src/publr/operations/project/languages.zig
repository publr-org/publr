const operation = @import("../../operation.zig");

/// One of the site's languages.
pub const Language = struct {
    /// Its code (`pl`, `en`): what `ctx.language()` answers in it.
    code: []const u8,
    /// Its own name (`Polski`).
    label: []const u8,
    /// The main language: the one with no address of its own.
    main: bool = false,
    /// Where its pages are (`/pl`); empty for the main language.
    address: []const u8 = "",
};

pub const Languages = struct {
    pub const name = "project.languages";
    pub const open = true;
    pub const description = "The site's languages, the main one first";
    pub const details =
        \\Anyone. What a plugin's `ctx.languages()` answers: each language the site's pages
        \\are in, the main one first, with the address its pages are under. A site without
        \\languages of its own has one, the language it speaks (English unless an
        \\administrator chose another with `project.set_admin_language`). The codes are the
        \\ones `ctx.language()` answers, so a plugin keeps words per language and picks the
        \\call's.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {};
    pub const Out = struct {
        languages: []const Language,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .languages = &.{
            .{
                .code = "pl",
                .label = "Polski",
                .main = true,
            },
            .{
                .code = "en",
                .label = "English",
                .address = "/en",
            },
        },
    };
    pub const output_docs: operation.Docs(Out) = .{
        .languages = "Each language: `code`, `label`, `main`, and `address` (`/en`, empty " ++
            "for the main one)",
    };
};
