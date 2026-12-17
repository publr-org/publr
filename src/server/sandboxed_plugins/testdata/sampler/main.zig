//! A sample of every part of the plugin contract, for the two-mode check.
//!
//! Every part of the plugin contract a sandboxed plugin can declare, once, so the two-mode
//! check sees each part run sandboxed and compiled in: an operation open to anyone, a write
//! with a before hook that reshapes its input and an after hook that emits an event, an
//! `on` hook that answers the event with a record, its own types and a custom field group,
//! and a page of its own in the plugin frame, drawn by a read.
//! Its page has an entry in the top bar (with the notes counted), its types sit under a menu
//! item of its own, and this text is what its page in the admin says about it.
//! Compiled in, it also answers a route, lists it in Settings,
//! keeps a state, takes `--sampler-in <folder>` off a command, notes the port `serve` got,
//! and answers the operator's `ping`: what only a compiled-in plugin does, left out of its
//! sandboxed build.
//! Notes, a log the notes' events leave, and a greeting open to anyone. A note's reminder
//! time queues a job, and another server may ping it through a webhook.
const publr = @import("publr");

const Native = @import("native.zig");

const Notes = @import("records/notes.zig");
const Logs = @import("records/logs.zig");
const Tallies = @import("records/tallies.zig");
const Baskets = @import("records/baskets.zig");
const Reviews = @import("records/reviews.zig");
const Visits = @import("records/visits.zig");
const Profile = @import("records/profile.zig");
const Noted = @import("events/noted.zig");
const Place = @import("kinds/place.zig");
const Weight = @import("kinds/weight.zig");
const Parcel = @import("records/parcel.zig");
const Shelves = @import("taxonomies/shelves.zig");
const Flags = @import("taxonomies/flags.zig");

const Hello = @import("operations/hello.zig");
const Hi = @import("operations/hi.zig");
const Echo = @import("operations/echo.zig");
const Tally = @import("operations/tally.zig");
const Hoard = @import("operations/hoard.zig");
const Leaves = @import("operations/leaves.zig");
const Basket = @import("operations/basket.zig");
const SitePieces = @import("operations/site_pieces.zig");
const Encode = @import("operations/encode.zig");
const Note = @import("operations/note.zig");
const ReadLogs = @import("operations/logs.zig");
const Page = @import("operations/page.zig");
const Count = @import("operations/count.zig");
const Tip = @import("operations/tip.zig");
const Books = @import("ledger.zig");
const NotePanel = @import("operations/note_panel.zig");
const NoteStrength = @import("operations/note_strength.zig");
const Wave = @import("operations/wave.zig");
const Submit = @import("operations/submit.zig");
const Later = @import("operations/later.zig");
const WorkRun = @import("operations/work.zig");
const Price = @import("operations/price.zig");
const Measure = @import("operations/measure.zig");
const Stretch = @import("operations/stretch.zig");
const Reference = @import("operations/reference.zig");
const Motto = @import("operations/motto.zig");
const Outline = @import("operations/outline.zig");
const Referral = @import("operations/referral.zig");
const Settings = @import("operations/settings.zig");
const Greeting = @import("operations/greeting.zig");
const Greetings = @import("records/greeting.zig");
const HasMotto = @import("rules/has_motto.zig");
const NoteCount = @import("hooks/note_count.zig");
const Characters = @import("hooks/characters.zig");
const Letters = @import("hooks/letters.zig");
const BasketBonus = @import("hooks/basket_bonus.zig");

const WriteNote = @import("jobs/write_note.zig");
const Tick = @import("jobs/tick.zig");
const Remind = @import("jobs/remind.zig");
const Quote = @import("jobs/quote.zig");

const Ping = @import("webhooks/ping.zig");

const Editions = @import("dimensions/editions.zig");

const Shout = @import("hooks/shout.zig");
const Announce = @import("hooks/announce.zig");
const LogNote = @import("hooks/log_note.zig");
const NoteTitle = @import("hooks/note_title.zig");
const NoteHelp = @import("hooks/note_help.zig");
const Double = @import("hooks/double.zig");
const RaiseAll = @import("hooks/raise_all.zig");

const manifest: publr.Manifest = .{
    .name = "sampler",
    .version = "0.1.0",
};

/// Its types in a part of the admin of their own.
const notes_menu: publr.MenuItem = .{
    .name = "notes",
    .label = publr.t("Sample notes"),
    .icon = "sampler.note",
};

const pages = [_]publr.plugin.Page{
    .{
        .path = "log",
        .label = "Sampler log",
        .icon = "stack",
        .operation = Page.operation,
        .top_bar = .{
            .count = Count.operation,
        },
    },
    .{
        .path = "reference",
        .label = "SDK reference",
        .icon = "code",
        .operation = Reference.operation,
    },
    Greeting.page,
};

/// Settings › Sampler, compiled in only: the log and the port `serve` got.
const native_pages = [_]publr.plugin.Page{.{
    .path = "settings",
    .label = "Sampler",
    .icon = "stack",
    .operation = Settings.operation,
}} ++ pages;

/// A box on each sample note's form, drawn in the plugin frame.
const panels = [_]publr.plugin.Panel{ .{
    .type = "sampler.sample_note",
    .label = "Sampler",
    .operation = NotePanel.operation,
}, .{
    .type = "sampler.sample_note",
    .label = "Note strength",
    .operation = NoteStrength.operation,
    .field = "note",
} };

/// An action on the rows of any page that names a `sampler` slot.
const row_actions = [_]publr.plugin.RowAction{.{
    .slot = "sampler",
    .label = "Open the log",
    .path = "/admin/plugin/sampler/log",
    .operation = ReadLogs.operation,
}};

/// Secrets sampler declares, listed with it under Settings › Security › Secrets either way it runs.
const Secrets = struct {
    /// Sampler key
    ///
    /// Any text; what the sampler's ping webhook receives carries it.
    SAMPLER_KEY: publr.Secret,
};

const permissions = .{
    .{
        .key = "http.fetch",
        .domains = &.{"sampler.example"},
        .reason = "Holds a key for the sampler service",
    },
    .{
        .key = "request.read",
        .reason = "Knows which referral brought a visitor",
    },
    .{
        .key = "schema.read",
        .reason = "Outlines its note type from the definition Publr holds",
    },
};

/// The query parameter core keeps for each visitor who brings one.
const request = .{
    .query = .{"sampler_ref"},
};

/// A status sampler adds to greeter's salutations: the same flow either way it runs.
const added_statuses = .{.{
    .to = "greeter.salutation",
    .status = "sampled",
    .label = "Sampled",
    .transitions = .{
        .{
            .name = "sample",
            .from = .{"draft"},
            .to = "sampled",
            .label = "Sample it",
        },
        .{
            .name = "release",
            .from = .{"sampled"},
            .to = "published",
            .label = "Release",
        },
    },
}};

/// A type of user, signing in to the `www` app until an administrator chooses.
const user_types = [_]publr.plugin.UserType{.{
    .name = "sampler_member",
    .label = "Sample member",
    .apps = &.{"www"},
}};

/// Its types, one whose field is of the sampler's own kind.
const records = [_]type{
    Notes.record,
    Logs.record,
    Tallies.record,
    Reviews.record,
    Visits.record,
    Baskets.record,
    Greetings.record,
};
const jobs = [_]type{ WriteNote.job, Tick.job, Remind.job, Quote.job };
const taxonomies = [_]type{ Shelves.taxonomy, Flags.taxonomy };

/// Shelves on every one of greeter's types, when greeter is there.
const shelved = .{.{
    .taxonomy = "sampler.shelf",
    .to = &.{"greeter.*"},
}};
const webhooks = [_]type{Ping.webhook};

const operations = [_]type{
    Hello.operation,
    Echo.operation,
    Encode.operation,
    Note.operation,
    ReadLogs.operation,
    Page.operation,
    Count.operation,
    Tip.operation,
    NotePanel.operation,
    NoteStrength.operation,
    Wave.operation,
    Submit.operation,
    Later.operation,
    WorkRun.operation,
    Price.operation,
    Measure.operation,
    Stretch.operation,
    Reference.operation,
    Hi.operation,
    Motto.operation,
    Outline.operation,
    Editions.operation,
    Referral.operation,
    Tally.operation,
    Hoard.operation,
    Leaves.operation,
    Basket.operation,
    SitePieces.operation,
    Greeting.Read,
    Greeting.Save,
};
/// Compiled in, Settings › Sampler drawn by its read.
const native_operations = operations ++ [_]type{Settings.operation};

const hooks = .{
    publr.before(Note.operation, Shout.run),
    publr.after(Note.operation, Announce.run),
    publr.on(Noted.event, LogNote.run),
    publr.modify("sampler.sample_note.title", NoteTitle.run),
    publr.modify("sampler.sample_note.note.help", NoteHelp.run),
    publr.modify("sampler.*", Double.run),
    publr.after(publr.operations.user.List, NoteCount.run),
    publr.hook.about(
        "greeter.salutation",
        publr.after(publr.operations.record.List, Characters.run),
    ),
    publr.hook.about(
        "sampler.sample_note",
        publr.after(publr.operations.record.Create, Remind.created),
    ),
    publr.hook.about(
        "sampler.sample_note",
        publr.after(publr.operations.record.Save, Remind.saved),
    ),
    publr.after(Notes.record.any_transition, Remind.transitioned),
    publr.modify_all("sampler.batch.sizes", RaiseAll.run),
    publr.modify("sampler.basket.size", BasketBonus.run),
    publr.after(publr.operations.media.List, Letters.run),
};

/// Two columns on People: the motto the sampler stores on each account, sortable, and how
/// many notes each person kept, worked out by `NoteCount`; one on greeter's lists, each
/// salutation's length, from `Characters`; one in the media library, each title's letters,
/// from `Letters`.
const columns = .{
    .{
        .list = "users",
        .field = "sampler.motto",
        .label = "Motto",
        .kind = .text,
    },
    .{
        .list = "users",
        .field = "sampler.notes",
        .label = "Notes",
        .kind = .number,
    },
    .{
        .list = "greeter.*",
        .field = "sampler.characters",
        .label = "Characters",
        .kind = .number,
    },
    .{
        .list = "media",
        .field = "sampler.letters",
        .label = "Letters",
        .kind = .number,
    },
};

const field_groups = .{
    .{
        .fields = Profile.Fields,
        .location = Profile.location,
    },
    .{
        .fields = Parcel.Fields,
        .location = Parcel.location,
    },
};

/// The scripts the sampler may put on pages, each once an administrator approves it.
const site_scripts = .{
    .{
        .name = "hello",
        .reason = "Says which page it is in the browser's console",
        .file = @embedFile("scripts/hello.js"),
    },
    .{
        .name = "pixel",
        .reason = "Counts page views for the sampler's made-up ad service",
        .src = "https://cdn.sampler.example/pixel.js?account={account}",
        .settings = .{
            .{
                .name = "account",
                .label = "Account ID",
                .help = "Any text; the made-up ad service's account the views count for.",
                .required = true,
            },
            .{
                .name = "region",
                .label = "Region",
            },
        },
    },
};

/// What the sampler adds to every page of every app.
const providers = .{.{
    .contract = publr.site.output,
    .name = "sampler",
    .operations = .{
        .pieces = SitePieces.operation,
    },
}};

const icons = .{
    .{
        .name = "note",
        .svg = @embedFile("icons/note.svg"),
    },
};

/// What only a compiled-in plugin carries (routes, operator commands, a state, process hooks,
/// the page reading that state) takes the host's own modules, which the sandbox lacks: its
/// sandboxed build registers the rest.
pub const plugin = if (publr.compiled_in)
    publr.plugin.define(manifest, .{
        .records = &records,
        .ledger = Books.Ledger,
        .taxonomies = &taxonomies,
        .register_taxonomies = shelved,
        .field_kinds = &.{ Place.kind, Weight.kind },
        .register_location_rules = .{HasMotto.location_rule},
        .register_columns = columns,
        .jobs = &jobs,
        .webhooks = &webhooks,
        .dimensions = &.{Editions.dimension},
        .register_fields = field_groups,
        .operations = native_operations,
        .hooks = hooks,
        .events = &.{Noted.event},
        .secrets = Secrets,
        .permissions = permissions,
        .request = request,
        .register_statuses = added_statuses,
        .menu = &.{notes_menu},
        .icons = icons,
        .pages = native_pages,
        .onboarding = &.{Greeting.step},
        .panels = panels,
        .row_actions = row_actions,
        .user_types = &user_types,
        .register_providers = providers,
        .site_scripts = site_scripts,
        .extend = Native.extend,
    })
else
    publr.plugin.define(manifest, .{
        .records = &records,
        .ledger = Books.Ledger,
        .taxonomies = &taxonomies,
        .register_taxonomies = shelved,
        .field_kinds = &.{ Place.kind, Weight.kind },
        .register_location_rules = .{HasMotto.location_rule},
        .jobs = &jobs,
        .webhooks = &webhooks,
        .dimensions = &.{Editions.dimension},
        .register_fields = field_groups,
        .register_columns = columns,
        .operations = operations,
        .hooks = hooks,
        .events = &.{Noted.event},
        .secrets = Secrets,
        .permissions = permissions,
        .request = request,
        .register_statuses = added_statuses,
        .menu = &.{notes_menu},
        .icons = icons,
        .pages = pages,
        .onboarding = &.{Greeting.step},
        .panels = panels,
        .row_actions = row_actions,
        .user_types = &user_types,
        .register_providers = providers,
        .site_scripts = site_scripts,
    });
