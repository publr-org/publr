//! `publr.Upload`: a file a visitor hands in with an operation's input (a CV with an
//! application, a photo with a review). The form sends it as `multipart/form-data`; Publr
//! checks it against the field's rule before the operation runs, keeps it as a private file
//! of the plugin's own media type, and the operation gets this reference to it. The bytes
//! never pass through the plugin.
//!
//! ```zig
//! const ApplyIn = struct {
//!     job: Jobs.Ref,
//!     /// CV, a PDF
//!     cv: publr.Upload,
//! };
//!
//! pub const Apply = publr.operation.define(ApplyIn, ApplyOut, .{
//!     .name = "apply",
//!     .kind = .write,
//!     .untrusted_callers = true,
//!     .fields = .{
//!         .cv = .{ .type = "jobs.cv", .accept = &.{"application/pdf"}, .max_size = 5 << 20 },
//!     },
//!     .run = apply,
//! });
//! ```
const std = @import("std");

/// A file a visitor sent, kept by Publr: what the operation stores in a `reference` field
/// to its media type (`.cv = .{ .id = in.cv.id }`).
pub const Upload = struct {
    /// The file's record, of the plugin's media type.
    id: []const u8,
    /// Its name as the visitor's browser gave it.
    filename: []const u8,
    /// What its contents are, checked, never what the browser said.
    mime_type: []const u8,
    /// Its size in bytes.
    size: u64,
};

/// A record a visitor's browser sealed before sending it (its type's vault is end to end):
/// `letter: publr.Sealed`, its rule in the operation's `.fields` (`.type`, `.max_size`).
/// The form names the record's fields under the input's (`letter.name`, `letter.body`); the
/// browser keeps the title in clear and seals the rest. Publr checks only its layout and
/// size, keeps it as a record of the plugin's type, and the operation gets this reference to
/// it. Nobody here ever reads what was sealed.
pub const Sealed = struct {
    /// The record Publr kept, of the plugin's type
    id: []const u8 = "",
    /// Its title, in clear
    title: []const u8 = "",
    /// What the browser sealed; empty by the time the operation runs
    sealed: []const u8 = "",
};

/// The most a sealed record may be, whatever a field asks.
pub const sealed_bytes_max: u64 = 1 << 20;
/// What a sealed record may be when its field does not say.
pub const sealed_bytes_default: u64 = 64 << 10;

/// The most a visitor's file may be, whatever a field asks: what the site keeps of a file
/// (Publr's browser build keeps 32 MiB at most). The file goes to disk as it arrives and is
/// sent from there; a plugin gets only its reference, never its bytes.
pub const bytes_max: u64 = 128 << 20;
/// Most kinds one field may accept.
pub const accept_max: u32 = 32;

/// What an `Upload` field of an operation's input takes (`.fields = .{ .cv = .{ … } }`).
pub const Rule = struct {
    /// The input field.
    field: []const u8,
    /// The plugin's own media type the file is kept as (`jobs.cv`).
    type: []const u8,
    /// The kinds of file taken, by content type (`application/pdf`, `image/*`); empty for
    /// whatever the media type takes.
    accept: []const []const u8 = &.{},
    /// The largest file taken, in bytes.
    max_size: u64 = bytes_max,
    /// A record sealed in the sender's browser (`publr.Sealed`), not a file: `.type` is the
    /// plugin's record type in a vault that is end to end.
    sealed: bool = false,
};

/// Whether `rule` takes a file whose contents are `mime_type`.
pub fn accepts(rule: Rule, mime_type: []const u8) bool {
    std.debug.assert(rule.accept.len <= accept_max);
    std.debug.assert(mime_type.len > 0);

    if (rule.accept.len == 0) {
        return true;
    }

    for (rule.accept) |accepted| {
        if (std.mem.endsWith(u8, accepted, "/*")) {
            const family = accepted[0 .. accepted.len - 1];

            if (std.ascii.startsWithIgnoreCase(mime_type, family)) {
                return true;
            }
        } else if (std.ascii.eqlIgnoreCase(accepted, mime_type)) {
            return true;
        }
    }

    return false;
}

/// The rule for `field` among `rules`; null when the field takes no file.
pub fn rule_of(rules: []const Rule, field: []const u8) ?Rule {
    std.debug.assert(field.len > 0);

    for (rules) |rule| {
        if (std.mem.eql(u8, rule.field, field)) {
            return rule;
        }
    }

    return null;
}

test "a rule takes the kinds it names, a family with `/*`, or anything when it names none" {
    const pdf: Rule = .{
        .field = "cv",
        .type = "jobs.cv",
        .accept = &.{"application/pdf"},
    };
    const images: Rule = .{
        .field = "photo",
        .type = "reviews.photo",
        .accept = &.{"image/*"},
    };
    const any: Rule = .{
        .field = "file",
        .type = "forms.file",
    };

    try std.testing.expect(accepts(pdf, "application/pdf"));
    try std.testing.expect(!accepts(pdf, "application/zip"));
    try std.testing.expect(accepts(images, "image/png"));
    try std.testing.expect(!accepts(images, "application/pdf"));
    try std.testing.expect(accepts(any, "text/plain"));
    try std.testing.expect(rule_of(&.{ pdf, images }, "photo") != null);
    try std.testing.expect(rule_of(&.{pdf}, "photo") == null);
}
