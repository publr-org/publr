//! The site's two languages, as other plugins' fields say them.

const publr = @import("publr");

/// Whether a field keeps a value per language.
pub const Spoken = enum {
    /// Same in both
    /// One value whatever the language.
    same,
    /// In each
    /// A value per language; one left empty shows the main one's.
    each,
};

fn holds(spoken: Spoken) publr.dimension.Holds {
    return switch (spoken) {
        .same => .one,
        .each => .fallback,
    };
}

/// Translated
pub const field = publr.dimension.field_option(.{
    .name = "bilingual",
    .takes = Spoken,
    .holds = holds,
    .default = .same,
});
