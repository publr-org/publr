//! `publr.media.define(Document, .{ .name, .title_field, .fields, .public, .roles, .access,
//! .sign_in_message, .access_message, .plural_name, .menu, .vault, .encrypted })`: a plugin's
//! own type of files (a job board's CVs). Each file is one of its records to Publr, but to
//! people it is a file: shown and opened as one, picked from its own files, never written as
//! content. Its document holds what the plugin writes about a file (a title); the bytes are
//! the file's, kept by Publr.
//!
//!     pub const Cvs = publr.media.define(Cv, .{
//!         .name = "jobs.cv",
//!         .encrypted = true,
//!     });
//!
//! `.vault = Confidential` seals its files in the plugin's own vault (`publr.vault.define`),
//! `.encrypted = true` in Publr's (`publr.vault.system`). A reference to it (`Cvs.Ref`) is a
//! file field in the admin.
const std = @import("std");
const record_define = @import("record_define.zig");

const allowed = [_][]const u8{
    "name",        "title_field", "fields",          "public",
    "roles",       "access",      "sign_in_message", "access_message",
    "plural_name", "menu",        "vault",           "encrypted",
};

pub fn define(comptime Document: type, comptime options: anytype) type {
    comptime {
        for (std.meta.fieldNames(@TypeOf(options))) |given| {
            for (allowed) |known| {
                if (std.mem.eql(u8, known, given)) {
                    break;
                }
            } else {
                @compileError("media " ++ options.name ++ ": no option `." ++ given ++ "`; a " ++
                    "type of files takes `.name`, `.title_field`, `.fields`, `.public`, " ++
                    "`.roles`, `.access`, `.vault` or `.encrypted`, and the words of its pages");
            }
        }

        return record_define.defined(Document, options, .media);
    }
}
