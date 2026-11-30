//! The words a translation plugin brings: one PO file, and for core's words
//! (`language_publr_<locale>`) what the language says of its grammar.

/// The PO file a translation plugin brings (`.translations`, one): the words of the plugin
/// it translates, in its language. Only a translation plugin brings one; every other plugin
/// ships its words in English and its `i18n/<plugin>.pot`.
pub const Translation = struct {
    /// `pl`, `pt-br`.
    locale: []const u8,
    /// The language in its own words: `Polski`.
    label: []const u8,
    /// The PO file, `@embedFile("i18n/pl.po")`.
    po: []const u8,
    /// What core's translation (`language_publr_<locale>`) says of the language's grammar:
    /// the cases and genders a type's name is given in, for messages that decline it
    /// (`{type:accusative}`, `{type.gender, select, …}`). Empty for a language that does not
    /// decline nouns; a plugin's translation never carries it.
    grammar: Grammar = .{},
};

pub const Grammar = struct {
    /// Each by key (`genitive`) and as people know it (`Dopełniacz (kogo? czego?)`); the
    /// first is the name itself.
    cases: []const Word = &.{},
    genders: []const Word = &.{},
};

pub const Word = struct {
    key: []const u8,
    label: []const u8,
};
