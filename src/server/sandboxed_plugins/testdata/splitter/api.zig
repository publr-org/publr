//! The splitter's variations, as other plugins' fields and reads say them.

const publr = @import("publr");

/// Whether a field keeps a value per variation.
pub const Split = enum {
    /// Same for all
    /// One value whatever the variation.
    same,
    /// Split
    /// A value per variation; one left empty shows the main one's.
    split,
};

fn holds(split: Split) publr.dimension.Holds {
    return switch (split) {
        .same => .one,
        .split => .fallback,
    };
}

/// Split
pub const field = publr.dimension.field_option(.{
    .name = "splitter",
    .takes = Split,
    .holds = holds,
    .default = .split,
});
