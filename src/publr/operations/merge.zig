//! Merging: a branch merged into the copy it was made from (the live site, or another
//! branch), three ways against its base, reviewed first, and written as one change. And the
//! unit engine it is built on, for whatever else moves a site's data between copies three
//! ways: what one copy changed since another (`merge.changes`), one unit part by part
//! (`merge.inspect_unit`, `merge.compare`), a conflict settled (`merge.resolve_unit`), units
//! as they are now (`merge.capture`), the pages a change rebuilds (`merge.affected`), and units
//! written as one change (`merge.write`), which a plugin keeping the site's history hooks:
//! `after` to record it, `before` to hold it for later (`held`).
//!
//! A unit is one thing changed as a whole (`record:<id>`, `content_type:<handle>`,
//! `app:<name>`, ...); its state is kept in the answering copy by hash (`merge_states`), the
//! empty hash meaning the unit is not there. A side of a comparison is a copy's slug
//! (`staging`, `add-courses`), a branch's base (`add-courses@base`), or empty for the copy
//! answering.
const operation = @import("../operation.zig");
const branch = @import("branch.zig");

pub const namespace: operation.Namespace = .{
    .name = "merge",
    .label = "Merging",
    .area = .system,
    .summary = "A branch merged into the copy it was made from, reviewed, three ways",
    .details =
    \\A branch merges into the copy it was made from (the live site, or another branch),
    \\three ways against its base: what it changed since it was made is applied over what is
    \\there now, so changes made there meanwhile stay, and a part both changed differently is
    \\a conflict, never overwritten. Every change is in unless left out; one left out stays in
    \\the branch to merge later. A conflict is settled by a person, part by part. Accepting
    \\writes the change through `merge.write`, which a plugin keeping the site's history
    \\hooks. The browser build has no branches and merges nothing.
    ,
};

/// What every call here refuses with where the process keeps no copies (the browser build).
pub const unavailable_here = branch.unavailable_here;

pub const elsewhere: operation.Failure = .{
    .name = "Elsewhere",
    .status = 409,
    .message = "Merging runs in the copy merged into: switch to it, or `publr --env <it>`",
};

/// The same refusal where the review runs in the branch itself.
pub const in_the_branch: operation.Failure = .{
    .name = "Elsewhere",
    .status = 409,
    .message = "A branch's review is in the branch itself: switch to it, or `publr --env " ++
        "<branch>`",
};

pub const not_a_branch: operation.Failure = .{
    .name = "NotABranch",
    .status = 422,
    .message = "Only a branch merges, and only one made since merging exists (it keeps its " ++
        "base)",
};

pub const unsettled: operation.Failure = .{
    .name = "Unsettled",
    .status = 409,
    .message = "Changed on both sides: settle each part (ours, theirs or your own), or leave " ++
        "the change out",
};

pub const comparing: operation.Failure = .{
    .name = "Comparing",
    .status = 409,
    .message = "Still comparing {count} of the branch's units: try again in a moment",
};

pub const nothing_to_merge: operation.Failure = .{
    .name = "NothingToMerge",
    .status = 422,
    .message = "Nothing left to merge: every change is here already or left out",
};

/// Its message names the plugin and the command that brings its module back.
pub const module_missing: operation.Failure = .{
    .name = "ModuleMissing",
    .status = 409,
    .message = "A plugin the branch changes has no module there",
};

/// Its message names the units changed on both sides.
pub const conflict: operation.Failure = .{
    .name = "Conflict",
    .status = 409,
    .message = "Changed here since, on both sides",
};

pub const unknown_status: operation.Failure = .{
    .name = "UnknownStatus",
    .status = 422,
    .message = "A review says `approved`, `needs_changes`, `commented` or `withdrawn`",
};

pub const empty_comment: operation.Failure = .{
    .name = "EmptyComment",
    .status = 422,
    .message = "A comment says something: write a `body`",
};

pub const nothing_to_withdraw: operation.Failure = .{
    .name = "NothingToWithdraw",
    .status = 409,
    .message = "No verdict stands on the branch as it is",
};

pub const too_long: operation.Failure = .{
    .name = "TooLong",
    .status = 422,
    .message = "A review says at most 20,000 bytes",
};

/// A part of a unit both sides changed differently, as a person settles it.
pub const Conflict = struct {
    /// The part: `record_values#live.title`, `records.status`, `file:<path>`, or the whole
    /// unit removed on one side (`removed there, changed here`).
    part: []const u8,
    /// What people call it: `Title`, `Title (unpublished edits)`, `Status`.
    label: []const u8,
    /// How it may be settled: `list` (values put together and ordered), `text` (one text
    /// written from both), `single` (one side or the other).
    mode: []const u8,
    /// Each side's values as a JSON array: the base's, here (ours), there (theirs).
    base: []const u8,
    ours: []const u8,
    theirs: []const u8,
    /// The same values as people read them: a document pointed at by what it is called.
    base_shown: []const []const u8 = &.{},
    ours_shown: []const []const u8 = &.{},
    theirs_shown: []const []const u8 = &.{},
    /// Both sides put together where that is clear, a JSON array; empty when it is not.
    both: []const u8 = "",
};

/// One unit's change between two copies.
pub const Change = struct {
    unit: []const u8,
    label: []const u8,
    /// `content` or `structure`.
    kind: []const u8,
    /// What it belongs to: a record's type, a term's taxonomy, `apps`, `plugins`, `types`.
    group: []const u8,
    /// `added`, `changed` or `removed`.
    change: []const u8,
    /// What it says beyond its name: the records a type change touches, a plugin's version.
    detail: []const u8 = "",
    /// The states' hashes: in the base, on the other side (theirs), here (ours), merged.
    base: []const u8 = "",
    theirs: []const u8 = "",
    ours: []const u8 = "",
    merged: []const u8 = "",
    /// The parts both sides changed differently; empty when it merges cleanly.
    conflicts: []const []const u8 = &.{},
    /// Those parts, each with its values on every side, to settle.
    conflict_parts: []const Conflict = &.{},
    /// It is here as merging would leave it: nothing to apply.
    unchanged: bool = false,
};

/// The most units one list of changes moves between copies as one piece: the SDK's ceiling
/// for a list that moves a site's data, past what any copy here holds.
pub const changes_max: u32 = operation.bulk_max;

/// The order a list of changes walks its units in: by the unit's name, or the review's
/// (records, terms, types, taxonomies, field groups, then apps, files, plugins).
pub const Order = enum { unit, kinds };

/// The kinds of unit in the review's order, each named by its prefix.
pub const kinds_order = [_][]const u8{
    "record:",
    "term:",
    "content_type:",
    "taxonomy:",
    "field_group:",
    "app:",
    "file:",
    "plugin:",
};

/// The most kinds of unit a review counts.
pub const kinds_max: u32 = 16;

/// The most changed units a counted list of changes names: the first ones.
pub const units_max: u32 = 1000;

/// How many changes of one kind of unit (`record:`) a review lists.
pub const KindCount = struct {
    kind: []const u8,
    count: u32,
};

/// One value of a part as people see it: as written (JSON), as text, or, for a document
/// pointed at, as its card.
pub const Value = struct {
    /// `base`, `ours` or `theirs`.
    side: []const u8,
    /// Any unit's value as it is stored: its shape is the unit's.
    json: []const u8,
    text: []const u8 = "",
    card_title: []const u8 = "",
    card_type: []const u8 = "",
    card_status: []const u8 = "",
    card_href: []const u8 = "",
    /// A file's picture, small: a media field's file, or a media record's own.
    card_thumb: []const u8 = "",
};

/// One part of a unit (a field in a slot, a column) on every side, and who changed it:
/// `same`, `ours` (here only), `theirs` (there only) or `conflict` (both, differently).
pub const Part = struct {
    part: []const u8,
    label: []const u8,
    /// `list`, `text` or `single`, as for a conflict.
    mode: []const u8,
    /// The field's kind and whether it holds many values: what a value of one's own is
    /// written in. Empty for a part that is not a field.
    kind: []const u8 = "",
    many: bool = false,
    /// For a reference, the types it may point at, by handle; none means any.
    targets: []const []const u8 = &.{},
    state: []const u8,
    /// Every side's values, in order, each saying its side.
    values: []const Value,
    /// For a conflict: both sides put together where that is clear, a JSON array.
    both: []const u8 = "",
};

/// One unit compared part by part: what a person reads to settle it. `base`, `ours` and
/// `theirs` are the states' hashes it was read from, which choices made on it are kept
/// against.
pub const Inspected = struct {
    /// The unit
    unit: []const u8,
    /// What it is called
    label: []const u8,
    /// Its state in the base, by hash
    base: []const u8,
    /// Its state here, by hash
    ours: []const u8,
    /// Its state on the other side, by hash
    theirs: []const u8,
    /// Each part: part, label, mode, state, values (each with its side), both
    parts: []const Part,
};

/// How a person settled one conflicting part: `take` is `ours`, `theirs`, or `values`, the
/// part made `values` (a JSON array: both sides' changes put together).
pub const Choice = struct {
    part: []const u8,
    take: []const u8,
    values: []const u8 = "",
};

/// How a person settled one conflicting part of a unit, given with a merge.
pub const Resolution = struct {
    unit: []const u8,
    part: []const u8,
    take: []const u8,
    values: []const u8 = "",
};

/// One unit to write: what it must be here now (`from`) and what it becomes (`to`), both
/// state hashes kept here.
pub const Move = struct {
    unit: []const u8,
    label: []const u8,
    from: []const u8,
    to: []const u8,
};

/// One unit written: what it was here (`before`) and what it became (`after`), by hash.
pub const Item = struct {
    unit: []const u8,
    label: []const u8,
    before: []const u8,
    after: []const u8,
};

/// A unit that could not be written: changed here since, on both sides.
pub const Unwritten = struct {
    unit: []const u8,
    label: []const u8,
    parts: []const []const u8,
};

/// One unit's state now, kept by hash, and what it is called.
pub const Captured = struct {
    unit: []const u8,
    /// Its state's hash; empty when it is not there
    state: []const u8,
    /// What it is called; empty unless asked for
    label: []const u8 = "",
};

/// A review's changes counted, every page's together.
pub const Totals = struct {
    /// Every change listed, those here already among them
    changes: u32 = 0,
    /// Records and terms
    content: u32 = 0,
    /// Everything else: types, taxonomies, field groups, apps, plugins
    structure: u32 = 0,
    added: u32 = 0,
    changed: u32 = 0,
    removed: u32 = 0,
    /// Changed here too, differently
    conflicts: u32 = 0,
    /// Of those, settled already
    settled: u32 = 0,
    /// Here already: nothing to merge
    unchanged: u32 = 0,
};

/// One review said about a branch.
pub const Said = struct {
    /// `approved`, `needs_changes`, `commented` or `withdrawn` (the verdict before, taken back)
    status: []const u8,
    /// What they wrote; empty for nothing
    body: []const u8,
    /// The branch's newest write when it was said
    seq: i64,
    /// Milliseconds since 1970, as the reviews table keeps them
    at: i64,
    /// Who said it, by user id
    by: ?[]const u8,
};

/// The most changes one page of the review holds.
pub const page_max: u32 = operation.page_limit_max;

/// The most artifacts one page of `merge.affected` answers.
pub const affected_page_max: u32 = operation.page_limit_max;

const example_hash = "9f2c4a1b77de0c3e";
const example_unit = "record:a1b2c3d4e5f60718293a4b5c";

const branch_doc = "The branch, by its slug";
const into_doc = "The copy merged into, answering this call; the branch's base when empty";
const unit_doc = "The unit (`record:<id>`)";

pub const Review = struct {
    pub const name = "merge.review";
    pub const description = "Everything merging a branch would change here";
    pub const details =
        \\Administrators only, in the copy merged into (the branch's base unless `into` names
        \\another). Every unit the branch changed since it was made: records and terms, content
        \\types, taxonomies and field groups (with the records a type change touches), apps,
        \\plugins. Each says what it is, whether it was added, changed or removed, and the
        \\parts changed here too, differently: a conflict, each with its values here, in the
        \\branch and in the base, to settle (or leave out) when accepting. The states are kept
        \\here for `merge accept`. `warnings` names each installed plugin whose module is
        \\missing: bring it back before accepting. A page at a time, by unit: `totals` counts
        \\every page's.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{
        elsewhere,
        not_a_branch,
        unavailable_here,
    };
    pub const In = struct {
        branch: []const u8,
        into: []const u8 = "",
        after: []const u8 = "",
    };
    pub const Out = struct {
        branch: []const u8,
        into: []const u8,
        totals: Totals,
        changes: []const Change,
        settled: []const []const u8,
        next: []const u8 = "",
        warnings: []const []const u8 = &.{},
        comparing: u32 = 0,
    };
    pub const example: In = .{
        .branch = "add-courses",
    };
    pub const example_out: Out = .{
        .branch = "add-courses",
        .into = "production",
        .totals = .{
            .changes = 1,
            .content = 1,
            .structure = 0,
            .added = 0,
            .changed = 1,
            .removed = 0,
            .conflicts = 0,
            .settled = 0,
            .unchanged = 0,
        },
        .changes = &.{example_change},
        .settled = &.{},
    };
    pub const field_docs: operation.Docs(In) = .{
        .branch = branch_doc,
        .into = into_doc,
        .after = "The page after this unit: the `next` the last page answered; empty for the " ++
            "first",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .branch = "The branch",
        .into = "The copy merged into",
        .totals = "How many changes every page holds together, by what they are and what " ++
            "they do",
        .changes = "This page's units, by unit: unit, label, kind, group, change, detail, " ++
            "conflicts, unchanged (here already)",
        .settled = "This page's conflicting units settled already (`merge settle`)",
        .next = "The next page's `after`; empty after the last",
        .warnings = "Each plugin whose module is missing, and the command that brings it " ++
            "back: merged as it is, the plugin does not run",
        .comparing = "Units the branch touched still being compared: the review is whole, and " ++
            "`merge accept` takes it, at 0",
    };
};

pub const Accept = struct {
    pub const name = "merge.accept";
    pub const description = "Merge a branch here, as one change";
    pub const details =
        \\Administrators only, in the copy merged into. Writes every change the review lists
        \\but those in `exclude` (units, or groups: a type's handle, `Apps`), as one change
        \\(`merge.write`); a plugin keeping this copy's history may hold it for later, and then
        \\nothing is written yet (`held`). Every conflicting part of a change merged needs a
        \\choice in `resolve`, or one kept with `merge settle`: `ours` (as here), `theirs` (as
        \\in the branch), or `values` (a JSON array, both sides put together). The branch
        \\keeps everything, merged or not, and can be merged again. Fails `ModuleMissing`,
        \\with nothing written, when a plugin it changes has no module in the branch.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{
        elsewhere,
        not_a_branch,
        unsettled,
        nothing_to_merge,
        comparing,
        conflict,
        module_missing,
        unavailable_here,
    };
    pub const In = struct {
        branch: []const u8,
        into: []const u8 = "",
        exclude: []const []const u8 = &.{},
        resolve: []const Resolution = &.{},

        /// A merge is applied whole: as many as a review lists.
        pub const bulk_limits = .{
            .exclude = changes_max,
            .resolve = changes_max,
        };
    };
    pub const Out = struct {
        state: []const u8,
        merged: u32,
        left_out: u32,
    };
    pub const example: In = .{
        .branch = "add-courses",
        .exclude = &.{example_unit},
    };
    pub const example_out: Out = .{
        .state = "applied",
        .merged = 4,
        .left_out = 1,
    };
    pub const field_docs: operation.Docs(In) = .{
        .branch = branch_doc,
        .into = into_doc,
        .exclude = "Units (`record:<id>`, `app:<name>`) or groups to leave out",
        .resolve = "Each conflicting part settled: unit, part, take (`ours`, `theirs`, " ++
            "`values`), values (a JSON array)",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .state = "`applied`, or `held` when a plugin keeps it for later (nothing written yet)",
        .merged = "How many units were merged",
        .left_out = "How many were left out",
    };
};

pub const nothing_pulled: operation.Failure = .{
    .name = "NothingPulled",
    .status = 404,
    .message = "Nothing pulled waits here: `publr pull` in a copy brings the live site's " ++
        "changes",
};

pub const Pull = struct {
    pub const name = "merge.pull";
    pub const description = "Merge the live site's changes pulled into this copy";
    pub const details =
        \\Administrators only, in a folder that is a copy of a site elsewhere, after `publr
        \\pull` put the site as it is now beside it (`.publr/pulled/`). Merges it here three
        \\ways against the copy's base (the site as the copy last took it), keeping the
        \\copy's own work: every change that merges cleanly is written as one change
        \\(`merge.write`); a change both made differently waits on this copy's review, the
        \\branch `pulled` (`/admin/merge/pulled`), settled and merged there as any branch's.
        \\Once all of it is in, here or there, the copy's base becomes what was pulled.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{
        nothing_pulled,
        conflict,
        module_missing,
        unavailable_here,
    };
    pub const In = struct {};
    pub const Out = struct {
        state: []const u8,
        merged: u32,
        conflicts: u32,
        review: []const u8 = "",
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .state = "settling",
        .merged = 4,
        .conflicts = 1,
        .review = "/admin/merge/pulled",
    };
    pub const field_docs: operation.Docs(In) = .{};
    pub const output_docs: operation.Docs(Out) = .{
        .state = "`taken`: all of it is in and the base moved; `settling`: conflicts wait " ++
            "on the review; `held`: a plugin keeps the write for later",
        .merged = "How many units were merged",
        .conflicts = "How many changes wait to be settled",
        .review = "Where they are settled; empty when none wait",
    };
};

pub const Diff = struct {
    pub const name = "merge.diff";
    pub const description = "Compare a batch of the branch's changes now";
    pub const details =
        \\Administrators only, in the branch itself. A branch keeps what merging it would
        \\change as it is written: each unit a write touches is compared with the branch's base
        \\and the copy it merges into by queued work, a batch at a time. This compares the
        \\next batch now, without waiting for the queue, and answers how many units still
        \\wait; `merge review` is whole once none do.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{
        in_the_branch,
        unavailable_here,
    };
    pub const In = struct {};
    pub const Out = struct {
        waiting: u32,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .waiting = 0,
    };
    pub const field_docs: operation.Docs(In) = .{};
    pub const output_docs: operation.Docs(Out) = .{
        .waiting = "Units still to compare once this batch is done",
    };
};

pub const Reset = struct {
    pub const name = "merge.reset";
    pub const description = "Make units in this branch what they were when it was made";
    pub const details =
        \\In the branch itself. Each unit (`record:<id>`) becomes what the branch's base holds:
        \\what was changed since is undone, and a unit the branch made is gone. Written as one
        \\change (`merge.write`, source `reset`). A device resets only its own work: units every
        \\write to since the branch was made is its own; any other is refused, and nothing is
        \\written.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{
        in_the_branch,
        unavailable_here,
        not_own_work,
    };
    pub const In = struct {
        units: []const []const u8,

        pub const limits = .{
            .units = reset_max,
        };
    };
    pub const Out = struct {
        items: []const Item,

        pub const limits = .{
            .items = reset_max,
        };
    };
    pub const example: In = .{
        .units = &.{example_unit},
    };
    pub const example_out: Out = .{
        .items = &.{.{
            .unit = example_unit,
            .label = "Pricing",
            .before = "4a1b9f2c77de0c3e",
            .after = example_hash,
        }},
    };
    pub const field_docs: operation.Docs(In) = .{
        .units = "The units to reset (`record:<id>`), at most 200",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .items = "Each unit written: unit, label, before, after (state hashes; empty when gone)",
    };
};

/// Units one reset takes.
pub const reset_max: u32 = 200;

/// A device resetting what someone else wrote too.
pub const not_own_work: operation.Failure = .{
    .name = "NotOwnWork",
    .status = 403,
    .message = "A device resets only what it alone wrote in this branch: a person resets the rest",
};

pub const Status = struct {
    pub const name = "merge.status";
    pub const description = "What the review of a branch found";
    pub const details =
        \\Administrators only, in the branch itself. The last `approved` or `needs_changes` (a
        \\comment is no verdict), and whether it is about the branch as it is now (`current`)
        \\or an older version of it; empty when nothing was said yet. With every review said,
        \\comments and what each wrote, oldest first. On the command line, `--wait <seconds>`
        \\(up to 3600) answers once a review is said, or when the time is up.
    ;
    pub const kind: operation.Kind = .read;
    /// `--wait`: new once a review was said since.
    pub fn waited(before: Out, now: Out) bool {
        return now.reviews.len > before.reviews.len;
    }
    pub const failures = [_]operation.Failure{
        in_the_branch,
        unavailable_here,
    };
    pub const In = struct {
        branch: []const u8,
    };
    pub const Out = struct {
        status: []const u8,
        seq: i64,
        current: bool,
        newest: i64 = 0,
        reviews: []const Said = &.{},
    };
    pub const example: In = .{
        .branch = "add-courses",
    };
    pub const example_out: Out = .{
        .status = "approved",
        .seq = 7,
        .current = true,
        .newest = 7,
        .reviews = &.{.{
            .status = "approved",
            .body = "",
            .seq = 7,
            .at = 1790000000000,
            .by = "3f9c1e0a5b7d2c4e6f8a9b0c",
        }},
    };
    pub const field_docs: operation.Docs(In) = .{
        .branch = branch_doc,
    };
    pub const output_docs: operation.Docs(Out) = status_docs;
};

const status_docs: operation.Docs(Status.Out) = .{
    .status = "`approved`, `needs_changes`, or empty for none standing",
    .seq = "The branch's newest write when it was said",
    .current = "Whether the branch is still as it was then",
    .newest = "The branch's newest write now, by its activity entry: what a page open on its " ++
        "review watches",
    .reviews = "Every review said, oldest first: status, body, seq, at, by",
};

pub const Mark = struct {
    pub const name = "merge.mark";
    pub const description = "Say what the review of a branch found: approved, changes " ++
        "needed, a comment, or withdrawn";
    pub const details =
        \\Administrators only, in the branch itself. `approved` (fine as it is: the work goes
        \\on, or it is merged), `needs_changes` (more work expected from whoever made it),
        \\`commented` (a word without a verdict, which needs a `body`) or `withdrawn` (the
        \\verdict standing taken back: the review is open again, and both stay in its history),
        \\with what the reviewer wrote, kept with the branch's newest write. An agent reads it
        \\with `merge status`; once the branch changes past a verdict, it was said about an
        \\older version.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{
        in_the_branch,
        unknown_status,
        empty_comment,
        nothing_to_withdraw,
        too_long,
        unavailable_here,
    };
    pub const In = struct {
        branch: []const u8,
        status: []const u8,
        body: []const u8 = "",
    };
    pub const Out = Status.Out;
    pub const example: In = .{
        .branch = "add-courses",
        .status = "needs_changes",
        .body = "Make the recipes page list the newest first.",
    };
    pub const example_out: Out = .{
        .status = "needs_changes",
        .seq = 7,
        .current = true,
        .newest = 7,
    };
    pub const field_docs: operation.Docs(In) = .{
        .branch = branch_doc,
        .status = "`approved`, `needs_changes`, `commented` or `withdrawn`",
        .body = "What the reviewer wrote: why, what to change; needed for a comment",
    };
    pub const output_docs: operation.Docs(Out) = status_docs;
};

pub const Inspect = struct {
    pub const name = "merge.inspect";
    pub const description = "One change of a branch read part by part, to settle it";
    pub const details =
        \\Administrators only, in the copy merged into. The unit in the branch's base, in the
        \\branch and here, part by part, with who changed each (`same`, `ours`, `theirs`,
        \\`conflict`) and each side's values, and the choices already made for it while they
        \\still fit both sides.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{
        not_a_branch,
        unavailable_here,
    };
    pub const In = struct {
        branch: []const u8,
        unit: []const u8,
    };
    pub const Out = struct {
        inspected: Inspected,
        choices: []const Choice,
    };
    pub const example: In = .{
        .branch = "add-courses",
        .unit = example_unit,
    };
    pub const example_out: Out = .{
        .inspected = example_inspected,
        .choices = &.{},
    };
    pub const field_docs: operation.Docs(In) = .{
        .branch = branch_doc,
        .unit = unit_doc,
    };
    pub const output_docs: operation.Docs(Out) = .{
        .inspected = "The unit part by part: label, the states' hashes, parts",
        .choices = "The choices kept for it: part, take, values",
    };
};

const example_change: Change = .{
    .unit = example_unit,
    .label = "post · Yoga for beginners",
    .kind = "content",
    .group = "post",
    .change = "changed",
    .base = example_hash,
    .theirs = "77de0c3e9f2c4a1b",
    .ours = example_hash,
    .merged = "77de0c3e9f2c4a1b",
};
const example_inspected: Inspected = .{
    .unit = example_unit,
    .label = "post · Hello",
    .base = example_hash,
    .ours = example_hash,
    .theirs = "77de0c3e9f2c4a1b",
    .parts = &.{.{
        .part = "record_values#live.title",
        .label = "Title",
        .mode = "text",
        .kind = "string",
        .state = "theirs",
        .values = &.{
            .{
                .side = "base",
                .json = "\"Hello\"",
                .text = "Hello",
            },
            .{
                .side = "ours",
                .json = "\"Hello\"",
                .text = "Hello",
            },
            .{
                .side = "theirs",
                .json = "\"Yoga for beginners\"",
                .text = "Yoga for beginners",
            },
        },
    }},
};

pub const Settle = struct {
    pub const name = "merge.settle";
    pub const description = "Keep how a person settled one change's conflicts";
    pub const details =
        \\Administrators only, in the copy merged into. A choice for every part the unit
        \\changed on both sides: `ours` (as here), `theirs` (as in the branch) or `values` (a
        \\JSON array). Checked by merging the unit with them; kept until the merge, against
        \\the two states they were made on. A part left without a choice refuses it.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{
        not_a_branch,
        unsettled,
        unavailable_here,
    };
    pub const In = struct {
        branch: []const u8,
        unit: []const u8,
        choices: []const Choice,
    };
    pub const Out = struct {
        settled: u32,
    };
    pub const example: In = .{
        .branch = "add-courses",
        .unit = example_unit,
        .choices = &.{.{
            .part = "record_values#live.title",
            .take = "theirs",
        }},
    };
    pub const example_out: Out = .{
        .settled = 1,
    };
    pub const field_docs: operation.Docs(In) = .{
        .branch = branch_doc,
        .unit = unit_doc,
        .choices = "Each conflicting part: part, take (`ours`, `theirs`, `values`), values",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .settled = "How many parts were settled",
    };
};

const side_doc = "a copy's slug, `<branch>@base`, or empty for this one";

pub const Changes = struct {
    pub const name = "merge.changes";
    pub const description = "What one copy changed since another, merged with this one";
    pub const details =
        \\Administrators only. Every unit `to` holds differently from `from`, each in three
        \\states (`from`, `to`, and the copy merged into, `into`, this one when empty) and
        \\merged three ways, with the parts both sides changed as conflicts. Each side is a
        \\copy's slug, `<branch>@base` for a branch's base, or empty for this copy. The states
        \\are kept here, for `merge.write`.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{unavailable_here};
    pub const In = struct {
        from: []const u8,
        to: []const u8,
        into: []const u8 = "",
        /// The order the units are walked in, and a page follows.
        order: Order = .unit,
        /// The page starts past this unit; empty for the first.
        after: []const u8 = "",
        /// The most changes answered; 0 for every one, as one piece.
        limit: u32 = 0,
        /// Leave out changes here already (nothing to merge) from the page.
        skip_unchanged: bool = false,
        /// Walk every unit to count them all (`totals`, `kinds`, `conflicted`, `units`), not
        /// only to the page's end.
        count: bool = false,
        /// Only this unit (`record:<id>`); empty for every unit.
        only: []const u8 = "",
    };
    pub const Out = struct {
        changes: []const Change,
        /// The page past this one starts after this unit; empty on the last page.
        next: []const u8 = "",
        /// Every change counted, with `count`.
        totals: Totals = .{},
        /// The changes listed on any page, by kind of unit (`record:`), with `count`.
        kinds: []const KindCount = &.{},
        /// Every change with a conflict, on any page, with `count`.
        conflicted: []const Change = &.{},
        /// The first changes' units, on any page, with `count`: up to `units_max`.
        units: []const []const u8 = &.{},

        pub const limits = .{
            .kinds = kinds_max,
        };

        /// Every change at once: a merge reads and applies them as one piece.
        pub const bulk_limits = .{
            .changes = changes_max,
            .conflicted = changes_max,
            .units = units_max,
        };
    };
    pub const example: In = .{
        .from = "add-courses@base",
        .to = "add-courses",
    };
    pub const example_out: Out = .{
        .changes = &.{example_change},
    };
    pub const field_docs: operation.Docs(In) = .{
        .from = "The base: " ++ side_doc,
        .to = "What changed: " ++ side_doc,
        .into = "The copy each change is merged with: a copy, or empty for this one",
        .order = "`unit` (by the unit's name) or `kinds` (records, terms, types, taxonomies, " ++
            "field groups, then the site's code), the order the review lists them in",
        .after = "The page starts past this unit; empty for the first",
        .limit = "The most changes answered; 0 for every one, as one piece",
        .skip_unchanged = "Leave out changes here already from the page",
        .count = "Walk every unit to count them all, not only to the page's end",
        .only = "Only this unit; empty for every unit",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .changes = "Each unit: unit, label, kind, group, change, detail, the four states' " ++
            "hashes, conflicts, unchanged",
        .next = "The next page starts after this unit; empty on the last page",
        .totals = "Every change counted (with `count`)",
        .kinds = "The changes listed, counted by kind of unit (with `count`)",
        .conflicted = "Every change with a conflict, on any page (with `count`)",
        .units = "The first changes' units, up to 1000, on any page (with `count`)",
    };
};

pub const Write = struct {
    pub const name = "merge.write";
    pub const description = "Write units here as one change, three ways";
    pub const details =
        \\Administrators only. Each move makes a unit what `to` names, from what `from` names
        \\(states kept here). A unit changed since merges three ways; a part changed on both
        \\sides is a conflict, and then nothing is written. Records nothing itself: a plugin
        \\keeping the site's history hooks it (`after`), and may hold it for later (`before`,
        \\setting `held`), and then nothing is written either.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{unavailable_here};
    pub const In = struct {
        title: []const u8,
        source: []const u8,
        origin: []const u8 = "",
        moves: []const Move,
        held: bool = false,

        /// Every move at once: one change is written whole.
        pub const bulk_limits = .{
            .moves = changes_max,
        };
    };
    pub const Out = struct {
        items: []const Item,
        conflicts: []const Unwritten,
        held: bool = false,

        pub const bulk_limits = .{
            .items = changes_max,
            .conflicts = changes_max,
        };
    };
    pub const example: In = .{
        .title = "Merge add-courses",
        .source = "merge",
        .origin = "add-courses",
        .moves = &.{.{
            .unit = "app:www",
            .label = "www",
            .from = example_hash,
            .to = "4a1b9f2c77de0c3e",
        }},
    };
    pub const example_out: Out = .{
        .items = &.{.{
            .unit = "app:www",
            .label = "www",
            .before = example_hash,
            .after = "4a1b9f2c77de0c3e",
        }},
        .conflicts = &.{},
    };
    pub const field_docs: operation.Docs(In) = .{
        .title = "What the change is called (`Merge add-courses`)",
        .source = "What made it: `merge` or `promote`, or what takes one back (`revert`)",
        .origin = "The branch it came from; empty when none",
        .moves = "Each unit: unit, label, from, to (state hashes)",
        .held = "Kept for later by a plugin hooking the write: nothing is written",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .items = "Each unit written: unit, label, before, after",
        .conflicts = "The units changed on both sides; nothing was written when there are any",
        .held = "Whether a plugin held it: nothing written",
    };
};

pub const Capture = struct {
    pub const name = "merge.capture";
    pub const description = "Units as they are here, each kept by hash";
    pub const details =
        \\Administrators only. Each unit's state as the write running sees it, or as last
        \\committed (`committed`: what it was before the write running changed it), kept here
        \\by hash, the empty hash for one that is not there; with what each is called when
        \\`labels` asks.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{unavailable_here};
    pub const In = struct {
        units: []const []const u8,
        committed: bool = false,
        labels: bool = false,

        pub const bulk_limits = .{
            .units = changes_max,
        };
    };
    pub const Out = struct {
        captured: []const Captured,

        pub const bulk_limits = .{
            .captured = changes_max,
        };
    };
    pub const example: In = .{
        .units = &.{example_unit},
        .labels = true,
    };
    pub const example_out: Out = .{
        .captured = &.{.{
            .unit = example_unit,
            .state = example_hash,
            .label = "post · Hello",
        }},
    };
    pub const field_docs: operation.Docs(In) = .{
        .units = "The units (`record:<id>`)",
        .committed = "As last committed, not as the write running sees them",
        .labels = "With what each is called",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .captured = "Each unit, in order: unit, state, label",
    };
};

pub const ResolveUnit = struct {
    pub const name = "merge.resolve_unit";
    pub const description = "Merge a unit again, with conflicting parts settled by choices";
    pub const details =
        \\Administrators only. The unit's three states (hashes `merge.changes` kept) merged
        \\three ways, each conflicting part settled as chosen: kept as here (`ours`), taken
        \\from there (`theirs`), or made the values given (`values`, a JSON array). The merged
        \\state is kept here, for `merge.write`; a part with no choice is still a conflict.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{unavailable_here};
    pub const In = struct {
        unit: []const u8,
        base: []const u8,
        ours: []const u8,
        theirs: []const u8,
        choices: []const Choice,
    };
    pub const Out = struct {
        merged: []const u8,
        conflicts: []const []const u8,
    };
    pub const example: In = .{
        .unit = example_unit,
        .base = example_hash,
        .ours = "4a1b9f2c77de0c3e",
        .theirs = "77de0c3e9f2c4a1b",
        .choices = &.{.{
            .part = "record_values#live.title",
            .take = "theirs",
        }},
    };
    pub const example_out: Out = .{
        .merged = "c03e77de9f2c4a1b",
        .conflicts = &.{},
    };
    pub const field_docs: operation.Docs(In) = .{
        .unit = unit_doc,
        .base = "Its state in the base",
        .ours = "Its state here",
        .theirs = "Its state on the other side",
        .choices = "Each part settled: part, take (`ours`, `theirs`, `values`), values",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .merged = "The merged state's hash",
        .conflicts = "The parts still in conflict",
    };
};

pub const InspectUnit = struct {
    pub const name = "merge.inspect_unit";
    pub const description = "One unit compared part by part, to settle a merge";
    pub const details =
        \\Administrators only. The unit in `from`, in `to` and in the copy merged into, part
        \\by part: every field of a document's type in its order, with each side's values (a
        \\document pointed at named as its card) and who changed it (`same`, `ours`, `theirs`,
        \\`conflict`); a column or a pending copy only when it changed. For a conflict, both
        \\sides put together where that is clear. The states are kept here; `ours` and
        \\`theirs` are their hashes.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{unavailable_here};
    pub const In = struct {
        from: []const u8,
        to: []const u8,
        unit: []const u8,
        into: []const u8 = "",
    };
    pub const Out = Inspected;
    pub const example: In = .{
        .from = "add-courses@base",
        .to = "add-courses",
        .unit = example_unit,
    };
    pub const example_out: Out = example_inspected;
    pub const field_docs: operation.Docs(In) = .{
        .from = "The base: " ++ side_doc,
        .to = "The other side: a copy, or empty for this one",
        .unit = unit_doc,
        .into = "The copy it is merged with: a copy, or empty for this one",
    };
    pub const output_docs: operation.Docs(Out) = inspected_docs;
};

const inspected_docs: operation.Docs(Inspected) = .{
    .unit = "The unit",
    .label = "What it is called",
    .base = "Its state in the base, by hash",
    .ours = "Its state here, by hash",
    .theirs = "Its state on the other side, by hash",
    .parts = "Each part: part, label, mode, state, values (each with its side), both",
};

pub const Compare = struct {
    pub const name = "merge.compare";
    pub const description = "One unit's change between two of its states, part by part";
    pub const details =
        \\Administrators only. The unit's states `was` and `became`, kept in the copy named
        \\(this one when empty): every field of a document's type in its order, a column only
        \\when it changed, with the values it replaced (`ours`, also the base) and the values it
        \\put there (`theirs`), a document pointed at named as its card, looked up on that
        \\copy. `theirs` marks a part it changed, `same` one it left.
    ;
    pub const kind: operation.Kind = .read;
    pub const failures = [_]operation.Failure{unavailable_here};
    pub const In = struct {
        copy: []const u8 = "",
        unit: []const u8,
        label: []const u8,
        was: []const u8,
        became: []const u8,
    };
    pub const Out = Inspected;
    pub const example: In = .{
        .unit = example_unit,
        .label = "post · Hello",
        .was = example_hash,
        .became = "77de0c3e9f2c4a1b",
    };
    pub const example_out: Out = example_inspected;
    pub const field_docs: operation.Docs(In) = .{
        .copy = "The copy keeping the states: a copy, or empty for this one",
        .unit = unit_doc,
        .label = "What it is called",
        .was = "Its state before, by hash",
        .became = "Its state after, by hash",
    };
    pub const output_docs: operation.Docs(Out) = inspected_docs;
};

pub const Affected = struct {
    pub const name = "merge.affected";
    pub const description = "The pages a change to some keys rebuilds in a copy";
    pub const details =
        \\Administrators only. Reads the dependency index of the copy named (every built page
        \\and island records what it read) for every artifact that read any of `keys`: a
        \\record's `record:<id>`, a type's `type:<handle>`, a template's
        \\`template:<app>/<path>`, an app's stylesheet `asset:<app>`. Nothing is written. A
        \\copy that renders live, or was never built, answers none. A page at a time, by name:
        \\`next` is the next page's `after`, empty after the last.
    ;
    pub const kind: operation.Kind = .read;
    pub const failures = [_]operation.Failure{unavailable_here};
    pub const In = struct {
        copy: []const u8 = "",
        keys: []const []const u8,
        after: []const u8 = "",
    };
    pub const Out = struct {
        artifacts: []const []const u8,
        next: []const u8 = "",
    };
    pub const example: In = .{
        .copy = "production",
        .keys = &.{"type:post"},
    };
    pub const example_out: Out = .{
        .artifacts = &.{"www:/posts"},
    };
    pub const field_docs: operation.Docs(In) = .{
        .copy = "The copy whose index is read: a copy, or empty for this one",
        .keys = "Dependency keys: `record:<id>`, `type:<handle>`, `template:<app>/<path>`, ...",
        .after = "The page after this artifact: the `next` the last page answered; empty " ++
            "for the first",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .artifacts = "This page's artifacts, each once, by name (`www:/posts/hello`), sorted",
        .next = "The next page's `after`; empty after the last",
    };
};
