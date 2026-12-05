//! A job board, for the tests of visitor uploads.
//!
//! An app's visitors apply for a job (`app.jobs.apply`) with their name and a CV, a PDF of at
//! most 1 MiB. Publr keeps the CV as a private file of the plugin's own media type before
//! `apply` runs; the application holds it, and only staff open either.
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "jobs",
    .version = "0.1.0",
};

/// CV
///
/// An applicant's CV, as they sent it.
pub const Cv = struct {
    /// Title
    title: []const u8,
};

pub const Cvs = publr.record.define(Cv, .{
    .name = "jobs.cv",
    .kind = .media,
    .title_field = .title,
});

/// Application
///
/// Someone applying for a job, with their CV.
pub const Application = struct {
    /// Name
    name: []const u8,
    /// CV
    cv: Cvs.Ref,
};

pub const Applications = publr.record.define(Application, .{
    .name = "jobs.application",
    .title_field = .name,
});

pub const ApplyIn = struct {
    /// The applicant's name
    name: []const u8,
    /// Their CV, a PDF
    cv: publr.Upload,
};

pub const ApplyOut = struct {
    /// The application
    application: []const u8,
    /// How large the CV is, in bytes
    size: u64,
};

/// Apply for a job with a CV
///
/// Anyone may apply from an app's page that lists jobs. The CV is a PDF of at most 1 MiB;
/// another kind of file, or a larger one, is refused beside the field. The application and
/// its CV are kept privately: only staff open them.
///
/// Example:
///   in: { "name": "Ann", "cv": { "id": "0190a1b2c3d40001a1b2c3d4", "filename": "cv.pdf",
///     "mime_type": "application/pdf", "size": 48213 } }
///   out: { "application": "0190a1b2c3d40002a1b2c3d4", "size": 48213 }
pub const Apply = publr.operation.define(ApplyIn, ApplyOut, .{
    .name = "apply",
    .kind = .write,
    .untrusted_callers = true,
    .fields = .{
        .cv = .{
            .type = "jobs.cv",
            .accept = &.{"application/pdf"},
            .max_size = 1 << 20,
        },
    },
    .run = apply,
});

fn apply(ctx: *publr.Ctx, in: ApplyIn) publr.Error!ApplyOut {
    std.debug.assert(in.cv.size > 0);

    if (in.name.len == 0 or in.name.len > 200) {
        return error.Invalid;
    }

    const application = try Applications.create(ctx, .{
        .name = in.name,
        .cv = .{
            .id = in.cv.id,
        },
    });

    return .{
        .application = application,
        .size = in.cv.size,
    };
}

pub const plugin = publr.plugin.define(manifest, .{
    .records = &.{ Cvs, Applications },
    .operations = &.{Apply},
});
