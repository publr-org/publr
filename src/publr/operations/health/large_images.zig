//! Health's large images: every image in the media library of 10 MiB or more, largest
//! first, so the files that slow pages down and fill the disk are found and replaced.
const operation = @import("../../operation.zig");

pub const Image = struct {
    /// The file's record, by id.
    id: []const u8,
    /// The media type it is a file of: `media` for the library.
    type: []const u8,
    filename: []const u8,
    /// In bytes.
    size: u64,
    width: ?u32 = null,
    height: ?u32 = null,
};

pub const LargeImages = struct {
    pub const name = "health.large_images";
    pub const description = "The images in the media library of 10 MiB or more, largest first";
    pub const details =
        \\Administrators only. Every image file (any `image/` type) of 10 MiB or more, in
        \\the library and in plugins' media types, not in the trash: its name, size in
        \\bytes, width and height. Such a file is slow to send and to make sizes of;
        \\put a smaller one in its place, or move it to the trash (`media delete`).
        \\Largest first, a page of 200 at a time: `next` continues it.
    ;
    pub const kind: operation.Kind = .read;
    pub const In = struct {
        after: []const u8 = "",
    };
    pub const Out = struct {
        images: []const Image,
        next: []const u8 = "",
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .images = &.{.{
            .id = "0190a1b2c3d40001a1b2c3d4",
            .type = "media",
            .filename = "harbour.jpg",
            .size = 36_909_875,
            .width = 6000,
            .height = 4000,
        }},
    };
    pub const field_docs: operation.Docs(In) = .{
        .after = "The page after this one: the `next` the last page answered",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .images = "Each image of 10 MiB or more: `id`, `type` (its media type), `filename`, " ++
            "`size` in bytes, `width` and `height` (null when not known)",
        .next = "The next page's `after`; empty after the last",
    };
};
