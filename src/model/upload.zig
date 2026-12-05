//! A visitor's file sent with an operation's input, as core checks and keeps it.
const public = @import("../publr/model/upload.zig");

pub const Upload = public.Upload;
pub const Rule = public.Rule;
pub const bytes_max = public.bytes_max;
pub const accept_max = public.accept_max;
pub const accepts = public.accepts;
pub const rule_of = public.rule_of;

test {
    _ = public;
}
