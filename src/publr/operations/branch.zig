//! Branches: copies of the site to build and check one thing in, then merge or delete. Each
//! is a folder under `data/branches/` with its own database, apps, plugins and server,
//! reached under the site's own address at `/branches/<name>/`. Which copy is live, which
//! kinds of copy are on offer and what each copy shows are mods other plugins change:
//! `branch.live`, `branch.kinds` and `branch.entries`.
const operation = @import("../operation.zig");
const sign_in = @import("../sign_in.zig");

pub const namespace: operation.Namespace = .{
    .name = "branch",
    .label = "Branches",
    .area = .system,
    .summary = "Copies of the site to build and check one thing in, then merge or delete",
    .details =
    \\A branch copies the live site (or another branch): its apps, plugins and database,
    \\content included, taken once, and its base kept beside it for a merge. Each runs its
    \\own server, reached under the site's address at `/branches/<name>/`, signed in as you
    \\are on the site; a branch nobody asks for stops after 15 minutes and starts again when
    \\asked for. Commands run in one with `publr --env <name> <command>`. A copy of the site
    \\sent up from a computer (`publr push`) arrives as a branch. The browser build has none.
    ,
};

/// What every call here refuses with where the process manages no copies: the browser
/// build, which starts no other server.
/// A copy's server on its way, started or stopping, asked of a server that answers requests:
/// it never waits for it, and the `publr` command asks again by itself.
pub const on_its_way: operation.Failure = .{
    .name = "BeingMade",
    .status = 503,
    .message = "The copy's server is on its way: ask again in a moment",
};

pub const unavailable_here: operation.Failure = .{
    .name = "NoBranches",
    .status = 503,
    .message = "Branches are unavailable here",
};

/// The rows of a page a plugin draws listing the copies, for `publr.plugin.RowAction.slot`:
/// each row's `{name}` is the copy's slug, its kind `branch` or `environment`.
pub const slot = "branches";

/// The mod naming the live copy: the one the site's own address serves. `production`
/// unless a plugin says another copy's name.
pub const live_mod = "branch.live";
/// The mod naming the kinds of copy people may make here (`Kinds`).
pub const kinds_mod = "branch.kinds";
/// The mod on each copy as listed (`Entry`): other names for it, where it is reviewed.
pub const entries_mod = "branch.entries";

/// The mod on the slim bar over a copy's admin and its pages (`Bar`): whether it shows, what
/// it says, where its links go.
pub const bar_mod = "branch.bar";

/// The slim bar a person sees inside a copy that is not live. Core shows it in a branch
/// (a session): whose it is, "Not live", its review and the way back to the live site. A
/// plugin may show it in other copies too (a staging environment), say other words, point
/// its links elsewhere, or hide it.
pub const Bar = struct {
    /// Shown at all: core's answer is true in a branch that is not live.
    shown: bool = false,
    /// The copy this server is: its slug, its name, its kind and whether it is live.
    copy: []const u8,
    title: []const u8,
    kind: Kind,
    live: bool = false,
    /// The device working in it (`Claude Code on Ada's Mac`); empty when a person made it.
    made_by: []const u8 = "",
    /// What it says; empty for core's own words (`You're looking at Claude Code's session ·
    /// Not live`).
    says: []const u8 = "",
    /// Its review: a path in this copy's admin (`/admin/merge/<name>/approve`) or a whole
    /// address; empty for none.
    review: []const u8 = "",
    /// The live site's admin, and the live site, to go back to; empty where not known.
    back_admin: []const u8 = "",
    back_site: []const u8 = "",
};

/// A branch is made to build and check one thing, then merged or deleted; an environment is
/// a copy kept for good, made only where a plugin offers it (`branch.kinds`).
pub const Kind = enum { environment, branch };

/// An environment's purpose; a branch has none.
pub const Role = enum { staging, development, none };

/// What kinds of copy people may make here: branches always, environments where a plugin
/// offers them.
pub const Kinds = struct {
    environment: bool = false,
};

/// One copy of the site, as listed.
pub const Entry = struct {
    /// Its slug: the folder, `--env`, the address of its operations.
    name: []const u8,
    /// Its display name.
    title: []const u8,
    /// `environment` or `branch`.
    kind: Kind,
    /// An environment's purpose: `staging` or `development`; `none` for a branch.
    role: Role = .none,
    /// The copy the site's own address serves (`branch.live`): production unless a plugin
    /// says otherwise.
    live: bool = false,
    /// The site's own folder, which every other copy was made from, directly or not: never
    /// removed.
    root: bool = false,
    /// Its aliases (`branch.alias`), and other names plugins give it (`branch.entries`).
    aliases: []const []const u8 = &.{},
    /// The copy it was made from; empty for production.
    from: []const u8 = "",
    /// When it was made, Unix milliseconds; 0 for production.
    created_at_ms: i64 = 0,
    /// The one this server is.
    current: bool = false,
    /// Its address while its server runs, or where it starts when asked for; empty when it
    /// cannot be reached.
    address: []const u8 = "",
    /// Its server runs now; one at rest starts when its address is asked for.
    running: bool = false,
    /// The device that made it; empty when a person did.
    made_by: []const u8 = "",
    /// Where a person reviews a branch: its merge review on the live admin, which signs them
    /// in to the branch (`http://admin.localhost:8080/admin/merge/<name>/approve`; only the
    /// path where no server has said its address), unless a plugin says another
    /// (`branch.entries`); empty for an environment.
    review: []const u8 = "",
};

/// A copy and where it is on this machine: what reading or comparing copies needs.
pub const Located = struct {
    /// As `branch list` shows it.
    entry: Entry,
    /// Its folder: the site's shape (`apps/`, `plugins/`, `publr.zon`, `data/`).
    folder: []const u8,
    /// Its database.
    db_path: []const u8,
    /// A branch's base: what it was made from as it was then, of the same shape, its
    /// database included; empty for an environment.
    base: []const u8 = "",
};

const example_entry: Entry = .{
    .name = "add-courses",
    .title = "Add courses",
    .kind = .branch,
    .from = "production",
    .created_at_ms = 1790000000000,
    .address = "http://127.0.0.1:8080/branches/add-courses",
    .running = true,
    .aliases = &.{"address"},
    .review = "http://admin.localhost:8080/admin/merge/add-courses/approve",
};

const entry_docs = "Its slug, title, kind, role, whether it is live, the copy it was made " ++
    "from, when, whether it is this one, its address, whether its server runs, the device " ++
    "that made it, and what plugins add (other names, where it is reviewed)";

pub const taken: operation.Failure = .{
    .name = "Taken",
    .status = 409,
    .message = "That name is taken: a copy or another name for one already has its slug",
};

pub const wrong_base: operation.Failure = .{
    .name = "WrongBase",
    .status = 422,
    .message = "An environment is made from an environment, never from a branch, and its " ++
        "name needs letters or digits",
};

pub const not_offered: operation.Failure = .{
    .name = "NotOffered",
    .status = 422,
    .message = "Only branches are made here",
};

/// Its message names the megabytes needed and free as the call finds them.
pub const no_room: operation.Failure = .{
    .name = "NoRoom",
    .status = 409,
    .message = "Not enough space for another copy",
};

/// A folder that is a copy of a remote site (`.publr/clone.json`) makes no branches: the
/// copy is the branch. The message names the site it is a copy of.
pub const in_a_copy: operation.Failure = .{
    .name = "InACopy",
    .status = 409,
    .message = "This folder is a copy of another site; its work goes up as one branch with " ++
        "`publr push`.",
};

pub const wrong_title: operation.Failure = .{
    .name = "WrongTitle",
    .status = 422,
    .message = "A name is 1 to 80 characters",
};

pub const kept: operation.Failure = .{
    .name = "Kept",
    .status = 409,
    .message = "It stays: the live copy, the one you are in, production and one others " ++
        "were made from cannot be deleted",
};

pub const List = struct {
    pub const name = "branch.list";
    pub const description = "List the site and its branches";
    pub const details =
        \\Administrators only. Production first, then the environments (where a plugin
        \\offers them) and the branches by name, each with its address: under the site's own
        \\(`/branches/<name>`), started when asked for.
    ;
    pub const kind: operation.Kind = .read;
    pub const failures = [_]operation.Failure{unavailable_here};
    pub const In = struct {};
    pub const Out = struct {
        copies: []const Entry,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .copies = &.{example_entry},
    };
    pub const field_docs: operation.Docs(In) = .{};
    pub const output_docs: operation.Docs(Out) = .{
        .copies = "Every copy, production first: " ++ entry_docs,
    };
};

pub const Create = struct {
    pub const name = "branch.create";
    pub const description = "Make a branch: a copy of the site, or of another branch";
    pub const details =
        \\Administrators only. A branch copies any copy: production or another branch
        \\(branches nest); an environment, made only where a plugin offers them
        \\(`branch.kinds`), copies an environment. The copy takes its base's apps, plugins and
        \\database, content included, once; afterwards they share nothing they change, but a
        \\branch remembers its base, to be merged back into it. Its server starts at once.
        \\Its slug is made from its name; one already taken is a conflict. A copy that would
        \\not fit on the drive is refused before anything is written, and so is a branch in
        \\a folder that is itself a copy of another site: its work goes up with `publr push`.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{
        taken,
        wrong_base,
        not_offered,
        no_room,
        in_a_copy,
        unavailable_here,
    };
    pub const In = struct {
        name: []const u8,
        from: []const u8 = "production",
        kind: Kind = .branch,
        role: Role = .none,
    };
    pub const Out = Entry;
    pub const example: In = .{
        .name = "Add courses",
    };
    pub const example_out: Out = example_entry;
    pub const field_docs: operation.Docs(In) = .{
        .name = "Its display name; the slug is made from it",
        .from = "The copy to make it from (default: production)",
        .kind = "`branch` (the default), or `environment` where environments are offered",
        .role = "An environment's purpose: `staging` (the default) or `development`",
    };
    pub const output_docs: operation.Docs(Out) = entry_output_docs;
};

pub const Update = struct {
    pub const name = "branch.update";
    pub const description = "Rename a copy, or change an environment's role";
    pub const details =
        \\Administrators only. Changes its display name and, for an environment, its role
        \\(`staging` or `development`); a branch has none. Its slug, the name of its folder,
        \\stays as it was made.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{
        wrong_title,
        unavailable_here,
    };
    pub const In = struct {
        name: []const u8,
        title: []const u8,
        role: ?Role = null,
    };
    pub const Out = Entry;
    pub const example: In = .{
        .name = "add-courses",
        .title = "Add courses",
    };
    pub const example_out: Out = example_entry;
    pub const field_docs: operation.Docs(In) = .{
        .name = "Its slug: lowercase letters, digits and dashes",
        .title = "Its new display name, up to 80 characters",
        .role = "An environment's role, `staging` or `development`; unchanged when not given",
    };
    pub const output_docs: operation.Docs(Out) = entry_output_docs;
};

pub const Delete = struct {
    pub const name = "branch.delete";
    pub const description = "Stop a copy's server and remove it";
    pub const details =
        \\Administrators only. Removes its folder with its database: what it held is gone.
        \\Never the live copy, production, the copy answering this call, or a copy another
        \\was made from (delete those first).
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{
        kept,
        unavailable_here,
        on_its_way,
    };
    pub const In = Named;
    pub const Out = struct {
        deleted: bool,
    };
    pub const example: In = named_example;
    pub const example_out: Out = .{
        .deleted = true,
    };
    pub const field_docs: operation.Docs(In) = named_docs;
    pub const output_docs: operation.Docs(Out) = .{
        .deleted = "Always true",
    };
};

pub const Open = struct {
    pub const name = "branch.open";
    pub const description = "Start a copy's server";
    pub const details =
        \\Administrators only. Starts its server on a free port, apart from this one (its
        \\output in `data/serve.log` in its folder), and answers with its address; one
        \\already running answers as it is. A copy at rest also starts by itself when its
        \\address is asked for.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{ unavailable_here, on_its_way };
    pub const In = Named;
    pub const Out = Entry;
    pub const example: In = named_example;
    pub const example_out: Out = example_entry;
    pub const field_docs: operation.Docs(In) = named_docs;
    pub const output_docs: operation.Docs(Out) = entry_output_docs;
};

pub const Stop = struct {
    pub const name = "branch.stop";
    pub const description = "Stop a copy's server";
    pub const details =
        \\Administrators only. Asks its server to finish what it is answering and stop; it
        \\starts again when asked for. Never the live copy, and never the copy answering
        \\this call.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{unavailable_here};
    pub const In = Named;
    pub const Out = struct {
        stopped: bool,
    };
    pub const example: In = named_example;
    pub const example_out: Out = .{
        .stopped = true,
    };
    pub const field_docs: operation.Docs(In) = named_docs;
    pub const output_docs: operation.Docs(Out) = .{
        .stopped = "False when none ran",
    };
};

pub const Switch = struct {
    pub const name = "branch.switch";
    pub const description = "Go to another copy, signed in";
    pub const details =
        \\Administrators with an account only (not `--as-admin`). Starts its server when it
        \\is stopped (`BeingMade` until it answers: ask again), and answers with a one-time
        \\address that signs you in to its admin as the same account; it works once, within a
        \\minute. The account is found there by email: a copy takes production's people
        \\first. It opens `path` there, the page you are on, so switching keeps you where you
        \\were.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{ unavailable_here, on_its_way };
    pub const In = struct {
        name: []const u8,
        path: []const u8 = "/admin",
    };
    pub const Out = struct {
        url: []const u8,
    };
    pub const example: In = .{
        .name = "add-courses",
    };
    pub const example_out: Out = .{
        .url = "http://admin.localhost:8080/branches/add-courses/auth/branch/callback?code=Xb3k",
    };
    pub const field_docs: operation.Docs(In) = .{
        .name = "Its slug: lowercase letters, digits and dashes",
        .path = "The page to open there, a path on the site (default: /admin)",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .url = "Open it in the browser; `path` itself when it is this one",
    };
};

pub const Locate = struct {
    pub const name = "branch.locate";
    pub const description = "Where a copy is: its folder and database";
    pub const details =
        \\Administrators only. Its entry as listed, its folder and database on this machine,
        \\and for a branch its base: the folder of what it was copied from, as it was then,
        \\database included, for a merge to compare against. With no name, the copy
        \\answering.
    ;
    pub const kind: operation.Kind = .read;
    pub const failures = [_]operation.Failure{unavailable_here};
    pub const In = struct {
        name: []const u8 = "",
    };
    pub const Out = Located;
    pub const example: In = .{
        .name = "add-courses",
    };
    pub const example_out: Out = .{
        .entry = example_entry,
        .folder = "/srv/site/data/branches/add-courses",
        .db_path = "/srv/site/data/branches/add-courses/data/publr.db",
        .base = "/srv/site/data/branches/add-courses/base",
    };
    pub const field_docs: operation.Docs(In) = .{
        .name = "A copy's slug; empty for the copy answering",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .entry = "The copy as `branch list` shows it",
        .folder = "Its folder",
        .db_path = "Its database",
        .base = "A branch's base folder; empty for an environment",
    };
};

pub const Room = struct {
    pub const name = "branch.room";
    pub const description = "What a new copy of a copy lacks on the drive";
    pub const details =
        \\Administrators only. What making a branch, and an environment, of `from` would
        \\write, against what the drive holding the site's data has free, so a page offering
        \\to make one can say beforehand that it does not fit. Zeros where it fits, and where
        \\the drive's free space cannot be read; `branch create` refuses such a copy anyway.
    ;
    pub const kind: operation.Kind = .read;
    pub const failures = [_]operation.Failure{unavailable_here};
    pub const In = struct {
        from: []const u8 = "production",
    };
    pub const Out = struct {
        branch: Lack,
        environment: Lack,
    };
    pub const example: In = .{};
    pub const example_out: Out = .{
        .branch = .{},
        .environment = .{
            .needed_mb = 420,
            .free_mb = 310,
        },
    };
    pub const field_docs: operation.Docs(In) = .{
        .from = "The copy it would be made from (default: production)",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .branch = "A branch of it: `needed_mb` and `free_mb`, both 0 where it fits",
        .environment = "An environment of it, the same",
    };
};

/// What a copy that does not fit needs and what is free, in MB (needed rounded up, free
/// down); both 0 where it fits.
pub const Lack = struct {
    needed_mb: u64 = 0,
    free_mb: u64 = 0,
};

const Named = struct {
    name: []const u8,
};

const named_example: Named = .{
    .name = "add-courses",
};

const named_docs: operation.Docs(Named) = .{
    .name = "Its slug: lowercase letters, digits and dashes",
};

const entry_output_docs: operation.Docs(Entry) = .{
    .name = "Its slug",
    .title = "Its display name",
    .kind = "`branch` or `environment`",
    .role = "An environment's purpose; `none` for a branch",
    .live = "The site's own address serves it",
    .root = "The site's own folder, never removed",
    .aliases = "Other names for it: `master` on the live copy, `address` on the branch " ++
        "this computer's address shows, and any an environment is given",
    .from = "The copy it was made from; empty for production",
    .created_at_ms = "When it was made, Unix milliseconds",
    .current = "It is the copy answering",
    .address = "Its address; empty when it cannot be reached",
    .running = "Its server runs now",
    .made_by = "The device that made it; empty when a person did",
    .review = "Where a person reviews a branch: its merge review on the live admin, a whole " ++
        "address where the admin's is known, or where a plugin says",
};

pub const Exchange = struct {
    pub const name = "branch.exchange";
    pub const description = "Who a sign-in link another copy asked for stands for";
    pub const details =
        \\The `branch` sign-in provider's exchange, run by core once the link
        \\(`/auth/branch/callback?code=`) was used: another copy of this site on this
        \\machine asked for the link for an email, with its operator key, and that email,
        \\vouched for, is the person. Core finds the account that holds it, or refuses.
    ;
    pub const kind: operation.Kind = .read;
    pub const failures = [_]operation.Failure{unavailable_here};
    pub const In = sign_in.Callback;
    pub const Out = sign_in.Claims;
    pub const example: In = .{
        .code = "Xb3k9Qe0v1sR7mPq2LzT5yNw8HcJd4FgA6oUiE_K-Rs",
        .value = "ada@example.com",
    };
    pub const example_out: Out = .{
        .provider = "branch",
        .subject = "ada@example.com",
        .email = "ada@example.com",
        .verified = true,
    };
    pub const field_docs: operation.Docs(In) = .{
        .code = "The one-time link's code",
        .value = "The email the link was made for",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .provider = "Always `branch`",
        .subject = "The email",
        .email = "The email",
        .verified = "Always true",
    };
};

pub const not_aliasable: operation.Failure = .{
    .name = "NotAliasable",
    .status = 422,
    .message = "`master` names an environment, `address` a branch, and any other alias an " ++
        "environment, never under a name a copy has",
};

/// A site served anywhere but on this computer (Publr Cloud, a server of your own) never
/// shows a branch at its own address.
pub const not_on_this_computer: operation.Failure = .{
    .name = "NotOnThisComputer",
    .status = 409,
    .message = "Only a site served on this computer shows a branch at its address; a site " ++
        "served elsewhere never does: give your person the branch's address instead",
};

pub const Alias = struct {
    pub const name = "branch.alias";
    pub const description = "Give a copy another name: the live one, the one this " ++
        "computer's address shows, or one of your own";
    pub const details =
        \\Administrators only. Takes effect at once, restarting nothing. Two names mean
        \\different things. `master` names the live copy: what visitors get, where people sign
        \\in, the one a device never writes; it names production unless an environment is
        \\made live (only where a plugin offers environments); the environment it named
        \\before becomes `staging`. `address` names the branch the site's own address and its
        \\admin show on this computer while an agent works in it: pages and admin open there,
        \\with the slim bar and its way back to the live site, and what visitors get stays as
        \\it is; `branch create` sets it on this computer and deleting the branch (a merge
        \\closing it, or a discard) gives it back. It is refused on a site served elsewhere.
        \\Any other alias is a stable name for an environment that `--env` and every
        \\operation naming a copy take.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{
        not_aliasable,
        not_on_this_computer,
        unavailable_here,
    };
    pub const In = struct {
        alias: []const u8 = "master",
        name: []const u8,
    };
    pub const Out = Entry;
    pub const example: In = .{
        .alias = "address",
        .name = "add-courses",
    };
    pub const example_out: Out = example_entry;
    pub const field_docs: operation.Docs(In) = .{
        .alias = "`master` (the default), `address`, or a slug of your own (`preview`)",
        .name = "The copy it names: its slug",
    };
    pub const output_docs: operation.Docs(Out) = entry_output_docs;
};

pub const Unalias = struct {
    pub const name = "branch.unalias";
    pub const description = "Remove another name for a copy";
    pub const details =
        \\Administrators only. The copy it named stays as it is. Without `master`, production
        \\is live; without `address`, the site's own address shows the live site again.
    ;
    pub const kind: operation.Kind = .write;
    pub const failures = [_]operation.Failure{unavailable_here};
    pub const In = struct {
        alias: []const u8,
    };
    pub const Out = struct {
        removed: bool,
    };
    pub const example: In = .{
        .alias = "address",
    };
    pub const example_out: Out = .{
        .removed = true,
    };
    pub const field_docs: operation.Docs(In) = .{
        .alias = "The alias: `master`, `address` or one of your own",
    };
    pub const output_docs: operation.Docs(Out) = .{
        .removed = "False when there was no such alias",
    };
};
