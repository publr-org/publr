//! Site Health's translations: what a language leaves untranslated in each domain. Each
//! domain's words are its own translation plugin's, so two plugins never disagree.
const operation = @import("../../operation.zig");

pub const MissingTranslations = struct {
    pub const name = "health.missing_translations";
    pub const description = "The messages a language does not translate yet, as a PO template";
    pub const details =
        \\Administrators only. For one language and one domain (`publr` for the core, a
        \\plugin's name for its words), every message no installed plugin translates, as a
        \\gettext template to fill in a PO editor and ship as a plugin of translations.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        locale: []const u8,
        domain: []const u8,
    };
    pub const Out = struct {
        template: []const u8,
        missing: u32,
    };
    pub const example: In = .{
        .locale = "pl",
        .domain = "publr",
    };
    pub const example_out: Out = .{
        .template = "msgid \"AI usage\"\nmsgstr \"\"\n",
        .missing = 1,
    };
    pub const field_docs: operation.Docs(In) = .{
        .locale = "The language (`pl`)",
        .domain = "Whose words: `publr`, or a plugin's name",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .template = "The missing messages as a `.pot` file",
        .missing = "How many there are",
    };
};
