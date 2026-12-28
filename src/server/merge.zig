//! Merging a branch into the copy it was made from, reviewed, three ways.
//!
//! A branch merges into its base (or another copy) three ways: what it changed since it was
//! made is applied over what the base has now, so changes made there meanwhile stay, and a
//! part both changed differently is a conflict, never overwritten. The review lists every
//! change, content and structure: records and terms, content types and fields, apps,
//! plugins. Every change is in unless left out; one left out stays in the branch, which a
//! merge never deletes, to merge later. A part both sides changed is settled by a person:
//! kept as here, taken from the branch, or both put together. Accepting writes the change
//! through `merge.write`, which a plugin keeping the site's history hooks. The calls are
//! `operations/merge.zig`, the admin's pages `adapters/admin/merge.zig`; unit states are kept
//! once by hash (`merge_states`), files by the hash of their bytes in `data/merge/files/`.
const std = @import("std");
const builtin = @import("builtin");
const extend_process = @import("../publr/extend/process.zig");
const reload = @import("merge/reload.zig");

/// Core's hooks for merging: the apps and plugins a merge wrote, taken in once it commits.
pub const hooks = if (builtin.os.tag == .wasi) [_]type{} else [_]type{reload.Ended};

/// `serve` listening: the server kept, for the apps to be read again after a merge.
pub fn serving(serve: extend_process.Serving) void {
    std.debug.assert(serve.port > 0);

    reload.serving(serve);
}

test {
    std.testing.refAllDecls(@import("../operations/merge.zig"));
    std.testing.refAllDecls(@import("merge/operations.zig"));
    std.testing.refAllDecls(@import("merge/settling.zig"));
    std.testing.refAllDecls(@import("merge/unit_operations.zig"));
    std.testing.refAllDecls(@import("merge/files.zig"));
    std.testing.refAllDecls(@import("merge/units.zig"));
    std.testing.refAllDecls(@import("merge/listed.zig"));
    std.testing.refAllDecls(@import("merge/rows.zig"));
    std.testing.refAllDecls(@import("merge/documents.zig"));
    std.testing.refAllDecls(@import("merge/labels.zig"));
    std.testing.refAllDecls(@import("merge/three_way.zig"));
    std.testing.refAllDecls(@import("merge/settle.zig"));
    std.testing.refAllDecls(@import("merge/definitions.zig"));
    std.testing.refAllDecls(@import("merge/shown_files.zig"));
    std.testing.refAllDecls(@import("merge/shown_types.zig"));
    std.testing.refAllDecls(@import("merge/compare.zig"));
    std.testing.refAllDecls(@import("merge/work.zig"));
    std.testing.refAllDecls(@import("merge/states.zig"));
    std.testing.refAllDecls(@import("merge/held.zig"));
    std.testing.refAllDecls(@import("merge/pulled.zig"));
}
