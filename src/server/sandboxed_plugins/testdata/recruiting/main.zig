//! Applications read by recruiters alone, for the tests of vaults held by a role.
//!
//! Each application (`recruiting.application`) has its own vault (`recruiting.applications`,
//! opened for it), held by its applicant and by the recruiters: the vault names the role
//! (`.visibility`), so its key is wrapped for the role's key too, and anyone holding the role
//! opens it, recruiters given the role later included. A CV (`recruiting.cv`) is a record
//! sealed in the applicant's browser with that key (`app.recruiting.send_cv`), its name and
//! application in clear. Only the applicant and the recruiters read it, never the site or
//! this plugin; another applicant cannot, though they send theirs the same way.
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "recruiting",
    .version = "0.1.0",
};

/// The role reading every application.
pub const recruiter = "recruiting_recruiter";

/// Each application's own vault: its applicant and the recruiters hold it.
pub const ApplicationVaults = publr.vault.define(.{
    .name = "recruiting.applications",
    .encrypted = .end_to_end,
    .visibility = publr.visibility.role(recruiter),
});

/// Application
///
/// Someone applying: what they send is in the application's vault, never here in clear.
pub const Application = struct {
    /// Name
    name: []const u8,
    /// Applicant
    applicant: publr.Account,
    /// Vault
    vault: ?publr.vault.Held = null,
    /// CVs
    cvs: []const publr.record.AnyRef = &.{},
};

pub const Applications = publr.record.define(Application, .{
    .name = "recruiting.application",
    .title_field = .name,
    .fields = .{
        .name = .{
            .read_only = true,
        },
        .applicant = .{
            .read_only = true,
        },
        .cvs = .{
            .read_only = true,
            .kind = "virtual",
            .options = .{
                .virtual = "referenced_by",
                .to = &.{"recruiting.cv"},
                .via = "application",
            },
        },
    },
});

/// CV
///
/// What an applicant wrote about themselves: sealed in their browser, all but their name.
pub const Cv = struct {
    /// Name
    name: []const u8,
    /// Summary
    summary: []const u8 = "",
    /// Experience
    experience: []const u8 = "",
    /// Application
    application: ?Applications.Ref = null,
};

pub const Cvs = publr.record.define(Cv, .{
    .name = "recruiting.cv",
    .title_field = .name,
    .vault = ApplicationVaults,
});

pub const ApplyIn = struct {
    /// The applicant's name
    name: []const u8,
};

pub const ApplyOut = struct {
    /// The application, whose vault the applicant's browser opens next
    application: []const u8,
};

/// Apply
///
/// Anyone signed in: an application of their own, made the first time, whose vault their
/// browser opens for them and the recruiters (`PublrVault.letIn`).
///
/// Example:
///   in: { "name": "Ann" }
///   out: { "application": "0190a1b2c3d40002a1b2c3d4" }
pub const Apply = publr.operation.define(ApplyIn, ApplyOut, .{
    .name = "apply",
    .kind = .write,
    .untrusted_callers = true,
    .run = apply,
});

fn apply(ctx: *publr.Ctx, in: ApplyIn) publr.Error!ApplyOut {
    const me = ctx.caller().account() orelse return error.Denied;

    std.debug.assert(me.id.len > 0);

    if (in.name.len == 0 or in.name.len > 120) {
        return error.Invalid;
    }

    // Its own grant to keep applications: the applicant only sends.
    const plugin_self = try ctx.as_plugin();

    if (try Applications.find_one(plugin_self, .applicant, me)) |found| {
        return .{
            .application = found.id,
        };
    }

    const id = try Applications.create(plugin_self, .{
        .name = in.name,
        .applicant = me,
    });

    // The vault is opened for the application itself: its id is the vault's.
    try Applications.save(plugin_self, try Applications.get(plugin_self, id, .{}), .{
        .vault = publr.vault.Held{
            .id = id,
        },
    });
    // Live at once: an application is never a draft to finish.
    _ = try Applications.transition(
        plugin_self,
        try Applications.get(plugin_self, id, .{}),
        .publish,
    );

    return .{
        .application = id,
    };
}

pub const SendCvIn = struct {
    /// The application
    application: []const u8,
    /// The CV, sealed in the applicant's browser with the application's key
    cv: publr.Sealed,
};

pub const SendCvOut = struct {
    /// The CV kept
    cv: []const u8,
};

/// Send a CV
///
/// The applicant, from a page that includes Publr's sealing script (`/_app/vault.js`) with
/// the form marked for the application's vault: the browser seals the CV with its key.
///
/// Example:
///   in: { "application": "0190a1b2c3d40002a1b2c3d4",
///     "cv": { "id": "0190a1b2c3d40003a1b2c3d4", "title": "Ann" } }
///   out: { "cv": "0190a1b2c3d40003a1b2c3d4" }
pub const SendCv = publr.operation.define(SendCvIn, SendCvOut, .{
    .name = "send_cv",
    .kind = .write,
    .untrusted_callers = true,
    .fields = .{
        .cv = .{
            .type = "recruiting.cv",
            .max_size = 64 << 10,
        },
    },
    .run = send_cv,
});

fn send_cv(ctx: *publr.Ctx, in: SendCvIn) publr.Error!SendCvOut {
    const me = ctx.caller().account() orelse return error.Denied;

    std.debug.assert(in.cv.sealed.len == 0);

    const plugin_self = try ctx.as_plugin();
    const application = try Applications.get(plugin_self, in.application, .{});

    // Only the applicant sends into their application.
    if (!std.mem.eql(u8, application.value.applicant.id, me.id)) {
        return error.Denied;
    }

    // Its application in clear: what it says stays sealed.
    try Cvs.save(ctx, try Cvs.get(ctx, in.cv.id, .{}), .{
        .application = Applications.Ref{
            .id = in.application,
        },
    });

    // Kept published by Publr: its name goes live with what it links to.
    _ = try Cvs.transition(ctx, try Cvs.get(ctx, in.cv.id, .{}), .publish);

    return .{
        .cv = in.cv.id,
    };
}

const roles = [_]publr.plugin.Role{.{
    .name = recruiter,
    .label = "Recruiter",
    .description = "Reads every application and its CVs, in their own browser",
}};

pub const plugin = publr.plugin.define(manifest, .{
    .roles = &roles,
    .records = &.{
        Applications,
        Cvs,
    },
    .operations = &.{ Apply, SendCv },
});
