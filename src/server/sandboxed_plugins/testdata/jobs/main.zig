//! A job board, for the tests of visitor uploads.
//!
//! An app's visitors apply for a job (`app.jobs.apply`) with their name and a CV, a PDF of at
//! most 1 MiB. Publr keeps the CV as a private file of the plugin's own media type, encrypted
//! at rest, before `apply` runs; the application holds it, and only staff open either.
//!
//! A visitor may also send a confidential document (`app.jobs.confide`): a file in a vault
//! that is end to end. Their browser seals it before it is sent and gives them the key; the
//! site keeps it sealed and nobody here ever opens it. A letter (`app.jobs.write_letter`) is
//! sealed the same way, a record this time: its sender's name in clear, the rest sealed.
const std = @import("std");
const publr = @import("publr");

const manifest: publr.Manifest = .{
    .name = "jobs",
    .version = "0.10.0",
};

/// CV
///
/// An applicant's CV, as they sent it.
pub const Cv = struct {
    /// Title
    title: []const u8,
};

pub const Cvs = publr.media.define(Cv, .{
    .name = "jobs.cv",
    .encrypted = true,
    .title_field = .title,
});

/// Only the visitor who sends a confidential document opens it.
pub const Confidential = publr.vault.define(.{
    .name = "jobs.confidential",
    .encrypted = .end_to_end,
});

/// Confidential document
///
/// A document an applicant sealed before sending it: only they hold the key.
pub const Document = struct {
    /// Title
    title: []const u8,
};

pub const Documents = publr.media.define(Document, .{
    .name = "jobs.document",
    .vault = Confidential,
    .title_field = .title,
});

/// Letter
///
/// A letter an applicant wrote: sealed by their browser before it was sent, all but their
/// name; only they hold the key.
pub const Letter = struct {
    /// Name
    name: []const u8,
    /// Letter
    body: []const u8 = "",
    /// Expected salary
    salary: []const u8 = "",
};

pub const Letters = publr.record.define(Letter, .{
    .name = "jobs.letter",
    .title_field = .name,
    .vault = Confidential,
});

/// Confidential submission
///
/// A document someone sent that only they can open.
pub const Submission = struct {
    /// Name
    name: []const u8,
    /// Document
    document: Documents.Ref,
};

pub const Submissions = publr.record.define(Submission, .{
    .name = "jobs.submission",
    .title_field = .name,
    .fields = .{
        // The document stays with what was sent: staff neither swap nor drop it.
        .document = .{
            .options = .{
                .media = .{
                    .replaceable = false,
                    .removable = false,
                },
            },
        },
    },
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

/// Case note
///
/// What staff note about an applicant: kept sealed in the system vault, its case number
/// alone in clear.
pub const CaseNote = struct {
    /// Case
    case: []const u8,
    /// Note
    note: []const u8 = "",
    /// Interviews
    interviews: i64 = 0,
};

pub const CaseNotes = publr.record.define(CaseNote, .{
    .name = "jobs.case_note",
    .title_field = .case,
    .encrypted = true,
    // The hiring team's alone: contributors do not reach the type at all.
    .roles = &.{"editor"},
});

/// Interview
///
/// What was said in an interview: sealed in the system vault when it is marked
/// confidential, kept in clear otherwise.
pub const Interview = struct {
    /// Candidate
    candidate: []const u8,
    /// Notes
    notes: []const u8 = "",
    /// Confidential
    confidential: bool = false,
};

pub const Interviews = publr.record.define(Interview, .{
    .name = "jobs.interview",
    .title_field = .candidate,
    .vaults = &.{publr.vault.system},
    .vault_rule = "sealed_interview",
});

/// What Publr asks a vault rule (`publr.vault.Asked`).
pub const VaultAsked = struct {
    /// The record's type
    type: []const u8,
    /// The record's document, as it will be stored
    document: publr.operation.Json,
};

/// A vault rule's answer (`publr.vault.Chosen`).
pub const VaultChosen = struct {
    /// The vault to seal it in, or empty to keep it in clear
    vault: []const u8 = "",
};

/// Which vault an interview goes into
///
/// Asked by Publr as an interview is written: a confidential one goes into the system
/// vault; any other stays in clear.
///
/// Example:
///   in: { "type": "jobs.interview", "document": { "candidate": "Ann", "notes": "Strong",
///     "confidential": true } }
///   out: { "vault": "system" }
pub const SealedInterview = publr.operation.define(VaultAsked, VaultChosen, .{
    .name = "sealed_interview",
    .kind = .read,
    .run = sealed_interview,
});

fn sealed_interview(ctx: *publr.Ctx, in: VaultAsked) publr.Error!VaultChosen {
    std.debug.assert(in.type.len > 0);

    const Marked = struct {
        confidential: bool = false,
    };
    const marked = try in.document.as(Marked, ctx.arena());

    return .{
        .vault = if (marked.confidential) publr.vault.system.name else "",
    };
}

/// Candidate
///
/// Someone the hiring team knows of: their PESEL kept sealed, found only by the whole
/// number; their name and city in clear.
pub const Candidate = struct {
    /// Name
    name: []const u8,
    /// PESEL
    pesel: []const u8 = "",
    /// City
    city: []const u8 = "",
    /// Expected salary
    salary: []const u8 = "",
};

pub const Candidates = publr.record.define(Candidate, .{
    .name = "jobs.candidate",
    .title_field = .name,
    .fields = .{
        .pesel = .{
            .encrypted = true,
            .lookup = true,
        },
        // Seen by editors (the hiring team) and administrators, locked for anyone else.
        .salary = .{
            .visibility = publr.visibility.role("editor"),
        },
    },
});

pub const FindIn = struct {
    /// The whole PESEL
    pesel: []const u8,
};

pub const FindOut = struct {
    /// Whether a candidate holds it
    found: bool,
};

/// Check whether a PESEL is registered
///
/// Anyone may ask with a whole PESEL; the answer says only whether a candidate holds it.
/// The number is kept sealed: part of it finds nothing.
///
/// Example:
///   in: { "pesel": "90010112345" }
///   out: { "found": true }
pub const FindCandidate = publr.operation.define(FindIn, FindOut, .{
    .name = "find_candidate",
    .kind = .read,
    .untrusted_callers = true,
    .run = find_candidate,
});

fn find_candidate(ctx: *publr.Ctx, in: FindIn) publr.Error!FindOut {
    std.debug.assert(in.pesel.len <= 1 << 20);

    if (in.pesel.len != 11) {
        return .{
            .found = false,
        };
    }

    const held = try Candidates.find_one(ctx, .pesel, in.pesel);

    return .{
        .found = held != null,
    };
}

pub const HiringIn = struct {};

/// What a bar of the plugin's says
pub const BarSaid = struct {
    /// In bold before the text
    title: []const u8 = "",
    /// The bar's words; empty for no bar
    text: []const u8 = "",
    /// An icon of the set
    icon: []const u8 = "",
};

/// Say that hiring is open
///
/// The bar over the admin while applications are taken.
///
/// Example:
///   in: {}
///   out: { "title": "Hiring is open.", "text": "Applications close on 31 December." }
pub const HiringBar = publr.operation.define(HiringIn, BarSaid, .{
    .name = "hiring_bar",
    .kind = .read,
    .run = hiring_bar,
});

fn hiring_bar(ctx: *publr.Ctx, in: HiringIn) publr.Error!BarSaid {
    _ = ctx;
    _ = in;

    return .{
        .title = "Hiring is open.",
        .text = "Applications close on 31 December.",
        .icon = "info-circle",
    };
}

pub const RecordBarIn = struct {
    /// The record
    record: []const u8,
    /// Its type
    type: []const u8,
};

/// Remind about a candidate's consent
///
/// The bar over a candidate: how long their data may be kept.
///
/// Example:
///   in: { "record": "01…", "type": "jobs.candidate" }
///   out: { "text": "Consent to keep this candidate's data lasts a year from when it was given." }
pub const ConsentBar = publr.operation.define(RecordBarIn, BarSaid, .{
    .name = "consent_bar",
    .kind = .read,
    .run = consent_bar,
});

fn consent_bar(ctx: *publr.Ctx, in: RecordBarIn) publr.Error!BarSaid {
    std.debug.assert(in.type.len <= 1 << 16);
    _ = ctx;

    if (!std.mem.eql(u8, in.type, "jobs.candidate")) {
        return .{};
    }

    return .{
        .title = "Consent.",
        .text = "Keeping this candidate's data is agreed for a year from when they gave it.",
        .icon = "calendar-check",
    };
}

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

pub const ConfideIn = struct {
    /// The sender's name
    name: []const u8,
    /// The document, sealed by the applicant
    document: publr.Upload,
};

pub const ConfideOut = struct {
    /// The submission
    submission: []const u8,
};

/// Send a confidential document
///
/// Anyone may send one from an app's page that includes Publr's sealing script
/// (`/_app/vault.js`): the browser seals the document before it is sent and gives the sender
/// its key. The site keeps it sealed; only that key opens it, at `/_app/vault`.
///
/// Example:
///   in: { "name": "Ann", "document": { "id": "0190a1b2c3d40001a1b2c3d4",
///     "filename": "sealed-file.sealed", "mime_type": "application/octet-stream",
///     "size": 48213 } }
///   out: { "submission": "0190a1b2c3d40002a1b2c3d4" }
pub const Confide = publr.operation.define(ConfideIn, ConfideOut, .{
    .name = "confide",
    .kind = .write,
    .untrusted_callers = true,
    .fields = .{
        .document = .{
            .type = "jobs.document",
            .max_size = 5 << 20,
        },
    },
    .run = confide,
});

fn confide(ctx: *publr.Ctx, in: ConfideIn) publr.Error!ConfideOut {
    std.debug.assert(in.document.size > 0);

    if (in.name.len == 0 or in.name.len > 200) {
        return error.Invalid;
    }

    const submission = try Submissions.create(ctx, .{
        .name = in.name,
        .document = .{
            .id = in.document.id,
        },
    });

    return .{
        .submission = submission,
    };
}

pub const WriteLetterIn = struct {
    /// The letter, sealed by its sender's browser
    letter: publr.Sealed,
};

pub const WriteLetterOut = struct {
    /// The letter kept
    letter: []const u8,
};

/// Send a sealed letter
///
/// Anyone may send one from an app's page that includes Publr's sealing script
/// (`/_app/vault.js`), its fields named `letter.name`, `letter.body`, `letter.salary`: the
/// browser keeps the name in clear, seals the rest and gives the sender its key. Only that key
/// opens it, at `/_app/vault`.
///
/// Example:
///   in: { "letter": { "id": "0190a1b2c3d40001a1b2c3d4", "title": "Ann" } }
///   out: { "letter": "0190a1b2c3d40001a1b2c3d4" }
pub const WriteLetter = publr.operation.define(WriteLetterIn, WriteLetterOut, .{
    .name = "write_letter",
    .kind = .write,
    .untrusted_callers = true,
    .fields = .{
        .letter = .{
            .type = "jobs.letter",
        },
    },
    .run = write_letter,
});

fn write_letter(ctx: *publr.Ctx, in: WriteLetterIn) publr.Error!WriteLetterOut {
    std.debug.assert(in.letter.sealed.len == 0);
    _ = ctx;

    if (in.letter.id.len == 0) {
        return error.Invalid;
    }

    return .{
        .letter = in.letter.id,
    };
}

const permissions = .{
    .{
        .key = "users.names",
        .reason = "Shows who reviewed an application",
    },
    .{
        .key = "users.read",
        .reason = "Matches an applicant to an account by email",
    },
};

pub const plugin = publr.plugin.define(manifest, .{
    .permissions = permissions,
    .records = &.{
        Cvs,
        Applications,
        Documents,
        Submissions,
        CaseNotes,
        Interviews,
        Candidates,
        Letters,
    },
    .operations = &.{
        Apply,
        Confide,
        WriteLetter,
        SealedInterview,
        FindCandidate,
        HiringBar,
        ConsentBar,
    },
    .bars = &[_]publr.plugin.Bar{
        .{
            .place = .admin,
            .operation = HiringBar,
        },
        .{
            .place = .record,
            .operation = ConsentBar,
        },
    },
});
